import Dflat
import Foundation
import LLM
import NNC
import ProjectHistoryManager
import SQLiteDflat
import XCTest

final class Mistral5ContextCacheTests: XCTestCase {
  private let file = "mistral_5_nano_q8.ckpt"

  func testEvictionPreservesSharedRowsAndOtherModels() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let other = "a/mistral5flash"
    let parent = "a/mistral5nano"
    let old = "b/mistral5nano"
    let new = "c/mistral5nano"
    let attention = ["attention/0", "attention/15"]
    let checkpoint = [
      "snapshot", "conv/0", "conv/31", "recurrent/0", "recurrent/31",
      "recurrent_scale/0", "recurrent_scale/31",
    ]
    try graph.openStore(path, flags: []) { store in
      for key in [other, parent, old, new] {
        for name in attention + checkpoint {
          store.write("\(key)/\(name)", tensor: Tensor<Int32>([1], .CPU, .C(1)))
        }
      }
    }.get()

    // Inflate the parent's checkpoint so the next save must evict the older leaf
    // and drop the shared checkpoint, without allocating gigabytes of tensors.
    let workspace = SQLiteWorkspace(
      filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    workspace.performChanges([ContextCacheEntry.self]) { transaction in
      for (i, key) in [other, old, parent].enumerated() {
        transaction.try(
          submit: ContextCacheEntryChangeRequest.creationRequest(
            ContextCacheEntry(
              key: key, parentKey: key == old ? parent : "", segmentBytes: 8,
              snapshotBytes: key == parent ? 1 << 50 : 4, lastAccess: Int64(i),
              lastRestore: Int64(i))))
      }
    }
    workspace.shutdown(flags: .truncate, completion: nil)
    let stride = Mistral5ContextCache.checkpointStorageStride
    let manager = Mistral5ContextCacheEvictionManager(
      storePath: path, configuration: .nano, checkpointStride: stride)
    try graph.openStore(path, flags: []) { store in
      manager.save(store: store, context: .init(parentKey: parent, keys: [new]))
      let expected =
        (attention + checkpoint).map { "\(other)/\($0)" } + attention.map { "\(parent)/\($0)" }
        + (attention + checkpoint).map { "\(new)/\($0)" }
      XCTAssertEqual(Set(store.keys), Set(expected))
    }.get()
    manager.joined()

    let reader = SQLiteWorkspace(
      filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    defer { reader.shutdown(flags: [], completion: nil) }
    let entries = Dictionary(
      uniqueKeysWithValues: reader.fetch(for: ContextCacheEntry.self).all().map { ($0.key, $0) })
    XCTAssertNil(entries[old])
    XCTAssertEqual(entries[other]?.snapshotBytes, 4)
    XCTAssertEqual(entries[parent]?.snapshotBytes, 0)
    XCTAssertEqual(entries[new]?.parentKey, parent)
    let config = Mistral5ModelConfiguration.nano
    XCTAssertEqual(entries[new]?.segmentBytes, Int64(8 * stride * config.attentionBytesPerToken))
    // Each Nano layer stores three FP16 convolution rows, 24 × 64 FP16 rows and their FP32 scales.
    let stateBytes = 3 * 16_896 * 2 + 24 * 64 * (128 * 2 + 4)
    XCTAssertEqual(entries[new]?.snapshotBytes, Int64(32 * stateBytes + MemoryLayout<Int32>.size))
  }

  func testPrefillChunkAndCheckpointStride() {
    for config in Mistral5ModelConfiguration.all {
      for chunk in [2_048, 4_096, 8_192] {
        let generator = Mistral5TextGenerator(
          filePath: file, configuration: config, chunkedPrefillMaxLength: chunk)
        XCTAssertEqual(generator.chunkedPrefillMaxLength, chunk)
        XCTAssertEqual(generator.checkpointStride, 4_096)
      }
    }
  }

  func testWorkingCacheSizeIncludesBothRecurrentStatesAndAllocatedRows() {
    let nano = Mistral5ModelConfiguration.nano
    let states = UInt64(2 * 32 * nano.recurrentStateBytes)
    XCTAssertEqual(Mistral5TextGenerator.estimatedKVCacheSize, states + 262_144 * 10_240)
    XCTAssertEqual(
      Mistral5TextGenerator.kvCacheSize(configuration: nano, tokenLength: 4097),
      states + 8192 * 10_240)
    XCTAssertEqual(
      Mistral5TextGenerator.kvCacheSize(configuration: .flash, tokenLength: 4096),
      UInt64(2 * 40 * Mistral5ModelConfiguration.flash.recurrentStateBytes + 4096 * 15_360))
  }

  func testCacheAllocationGrowthAndSnapshot() {
    XCTAssertEqual(Mistral5ModelConfiguration.nano.linearProjectionDim, 18_528)
    XCTAssertEqual(Mistral5ModelConfiguration.nano.linearConvDim, 16_896)
    XCTAssertEqual(Mistral5ModelConfiguration.flash.linearProjectionDim, 30_880)
    XCTAssertEqual(Mistral5ModelConfiguration.flash.linearConvDim, 28_160)
    for config in Mistral5ModelConfiguration.all {
      let graph = DynamicGraph()
      graph.withNoGrad {
        for indexed in [false, true] {
          var cache = Mistral5TextGenerator.KVCache(configuration: config)
          cache.resize(graph: graph, capacity: 3, indexed: indexed)
          XCTAssertEqual(cache.current.count, config == .nano ? 32 : 40)
          XCTAssertEqual(cache.attention.count, config == .nano ? 16 : 24)
          XCTAssertEqual(
            cache.inputs(length: 1).count, 4 * cache.current.count + cache.attention.count)
          XCTAssertEqual(cache.indexed, indexed)
          XCTAssertEqual(cache.current[0].recurrent.toCPU()[0, 0, 0, 0], 0)
          XCTAssertEqual(cache.current[0].conv.toCPU()[0, 0, 0, 0], 0)
          for (i, row) in cache.attention.enumerated() { row.full(Float(i + 1)) }
          cache.next[0].conv.full(21)
          cache.next[0].recurrent.full(42)
          cache.advance(by: 2)
          let snapshot = cache.snapshot()
          cache.current[0].conv.full(0)
          cache.current[0].recurrent.full(0)
          cache.resize(graph: graph, capacity: 7, indexed: indexed)
          graph.joined()
          XCTAssertEqual(cache.tokenLength, 2)
          XCTAssertEqual(cache.capacity, 7)
          XCTAssertEqual(snapshot.current[0].conv.toCPU()[0, 2, 0, 123], 21)
          XCTAssertEqual(
            snapshot.current[0].recurrent.toCPU()[0, config.linearHeads - 1, 63, 127], 42)
          for (i, row) in cache.attention.enumerated() {
            XCTAssertEqual(row.toCPU()[0, 1, 0, row.shape[3] - 1], Float16(i + 1))
          }
        }
      }
    }
  }

  func testRestoreUsesOnlyCompleteMatchingPrefixes() throws {
    for config in Mistral5ModelConfiguration.all {
      try checkRestore(config)
    }
  }

  // With a checkpoint every 1,024 tokens, a turn can also end on a 512-token slice in between.
  func testTurnCheckpointsShareSlicesWithPeriodicOnes() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let config = Mistral5ModelConfiguration.nano
    let tokens = (0..<2_561).map(Int32.init)
    var keyHasher = ContextCachePrefixHasher(modelFilePath: file)
    let keys = (1...5).map {
      let hash: String = keyHasher.hash(tokens: tokens, to: $0 * 512)
      return "\(hash)/512/mistral5nano"
    }
    let context = Mistral5ContextCache(projectPath: directory.path, checkpointStride: 1_024)
    let graph = DynamicGraph()
    try graph.withNoGrad {
      var cache = Mistral5TextGenerator.KVCache(configuration: config)
      cache.resize(graph: graph, capacity: tokens.count, indexed: true)
      var hasher = ContextCachePrefixHasher(modelFilePath: file)
      func save(_ length: Int, value: Float) {
        cache.tokenLength = length
        for state in cache.current {
          state.conv.full(value)
          state.recurrent.full(value)
        }
        for rows in cache.attention { rows.full(value) }
        graph.withStream(StreamContext(.GPU(0))) {
          context.save(graph: graph, tokens: tokens, kvCache: cache, hasher: &hasher)
        }
        XCTAssertEqual(hasher.hashedTokenCount, length)
      }
      // Checks the state restored from a prompt, and the last row of each slice.
      func restore(_ count: Int, state: Float, rows: [Float16]) {
        var restored = Mistral5TextGenerator.KVCache(configuration: config)
        restored.resize(graph: graph, capacity: tokens.count, indexed: true)
        var prefix = ContextCachePrefixHasher(modelFilePath: file)
        graph.withStream(StreamContext(.GPU(0))) {
          context.restore(
            graph: graph, tokens: Array(tokens.prefix(count)), kvCache: &restored, hasher: &prefix)
        }
        XCTAssertEqual(restored.tokenLength, rows.count * 512)
        XCTAssertEqual(prefix.hashedTokenCount, rows.count * 512)
        XCTAssertEqual(restored.current[31].conv.toCPU()[0, 2, 0, 0], Float16(state))
        XCTAssertEqual(restored.current[31].recurrent.toCPU()[0, 0, 0, 0], state)
        for attention in restored.attention {
          let stored = attention.toCPU()
          for (i, row) in rows.enumerated() {
            XCTAssertEqual(stored[0, (i + 1) * 512 - 1, 0, 0], row)
          }
        }
      }
      save(1_024, value: 1)
      save(1_536, value: 2)
      // A live continuation starts with a fresh hasher and keeps the rows already stored.
      hasher = ContextCachePrefixHasher(modelFilePath: file)
      save(2_048, value: 3)
      try graph.openStore(path, flags: .readOnly) { store in
        let rows = try XCTUnwrap(store.read("\(keys[0])/attention/0", kind: .CPU))
        XCTAssertEqual(Array(rows.shape), [1, 512, 1, 2 * config.headDim])
        XCTAssertNil(store.read("\(keys[0])/snapshot", kind: .CPU))
        XCTAssertNil(store.read("\(keys[0])/recurrent/0", kind: .CPU))
      }.get()
      restore(2_561, state: 3, rows: [1, 1, 2, 3])
      restore(2_048, state: 2, rows: [1, 1, 2])
      restore(1_536, state: 1, rows: [1, 1])
      restore(1_024, state: 0, rows: [])

      // Over budget, the next live continuation thins every checkpoint before its own. The
      // slices it extends keep their rows.
      let workspace = SQLiteWorkspace(
        filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
      let entry = try XCTUnwrap(
        workspace.fetch(for: ContextCacheEntry.self).where(ContextCacheEntry.key == keys[0]).first)
      workspace.performChanges([ContextCacheEntry.self]) { transaction in
        if let request = ContextCacheEntryChangeRequest.changeRequest(entry) {
          request.segmentBytes = 1 << 50
          transaction.try(submit: request)
        }
      }
      workspace.shutdown(flags: .truncate, completion: nil)
      hasher = ContextCachePrefixHasher(modelFilePath: file)
      save(2_560, value: 4)
      let reader = SQLiteWorkspace(
        filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
      defer { reader.shutdown(flags: [], completion: nil) }
      let entries = Dictionary(
        uniqueKeysWithValues: reader.fetch(for: ContextCacheEntry.self).all().map { ($0.key, $0) })
      for (i, key) in keys.enumerated() {
        XCTAssertEqual(entries[key]?.parentKey, i > 0 ? keys[i - 1] : "")
        XCTAssertEqual((entries[key]?.snapshotBytes ?? 0) > 0, i == 4)
      }
      restore(2_561, state: 4, rows: [1, 1, 2, 3, 4])
      restore(2_560, state: 0, rows: [])
    }
  }

  private func checkRestore(_ config: Mistral5ModelConfiguration) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stride = Mistral5ContextCache.checkpointStorageStride
    let tokens = (0..<(stride * 2 + 1)).map(Int32.init)
    let context = Mistral5ContextCache(projectPath: directory.path, checkpointStride: stride)
    let graph = DynamicGraph()
    try graph.withNoGrad {
      var cache = Mistral5TextGenerator.KVCache(configuration: config)
      cache.resize(graph: graph, capacity: tokens.count, indexed: true)
      var hasher = ContextCachePrefixHasher(modelFilePath: file)
      for n in 1...2 {
        cache.tokenLength = n * stride
        for (i, state) in cache.current.enumerated() {
          state.conv.full(Float(i + 10 * n))
          state.recurrent.full(Float(i + 20 * n))
        }
        for (i, tensor) in cache.attention.enumerated() { tensor.full(Float(i + n)) }
        cache.current[0].recurrent.full(1e-10)
        graph.withStream(StreamContext(.GPU(0))) {
          context.save(graph: graph, tokens: tokens, kvCache: cache, hasher: &hasher)
        }
        XCTAssertEqual(cache.current[0].recurrent.toCPU()[0, 0, 0, 0], 1e-10)
        XCTAssertEqual(hasher.hashedTokenCount, n * stride)
      }
      func restore(
        _ prompt: [Int32], model: String, expected: Int,
        from source: Mistral5ContextCache? = nil, embeddingSpans: [EmbedSpan] = []
      ) {
        let reader = source ?? context
        var restored = Mistral5TextGenerator.KVCache(configuration: config)
        restored.resize(graph: graph, capacity: tokens.count, indexed: true)
        var prefix = ContextCachePrefixHasher(modelFilePath: model)
        graph.withStream(StreamContext(.GPU(0))) {
          reader.restore(
            graph: graph, tokens: prompt, kvCache: &restored, hasher: &prefix,
            embeddingSpans: embeddingSpans)
        }
        XCTAssertEqual(reader.restoredTokenLength, expected)
        XCTAssertEqual(restored.tokenLength, expected)
        XCTAssertEqual(prefix.hashedTokenCount, expected)
        guard expected > 0 else { return }
        let n = expected / stride
        XCTAssertEqual(restored.current[0].conv.toCPU()[0, 1, 0, 1], Float16(n * 10))
        XCTAssertEqual(restored.current[0].recurrent.toCPU()[0, 0, 0, 0], 1e-10, accuracy: 1e-13)
        XCTAssertEqual(restored.current[1].recurrent.toCPU()[0, 0, 0, 1], Float(n * 20 + 1))
        XCTAssertEqual(restored.attention[0].toCPU()[0, 0, 0, 0], 1)
        XCTAssertEqual(restored.attention[1].toCPU()[0, expected - 1, 0, 1], Float16(n + 1))
      }
      let path = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
      let hash: String = hasher.hash(tokens: tokens, to: stride * 2)
      let key = "\(hash)/\(stride)/\(config.contextCacheNamespace)"
      try graph.openStore(path, flags: .readOnly) { store in
        let values = try XCTUnwrap(store.read("\(key)/recurrent/0", kind: .CPU))
        let scales = try XCTUnwrap(store.read("\(key)/recurrent_scale/0", kind: .CPU))
        XCTAssertEqual(values.dataType, .Float16)
        XCTAssertEqual(scales.dataType, .Float32)
        XCTAssertEqual(Array(scales.shape), [1, config.linearHeads, config.linearValueHeadDim, 1])
      }.get()
      // Simulate an interrupted save after the tensors committed but before the eviction row did.
      do {
        let workspace = SQLiteWorkspace(
          filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
        defer { workspace.shutdown(flags: .truncate, completion: nil) }
        let entry = try XCTUnwrap(
          workspace.fetch(for: ContextCacheEntry.self).where(
            ContextCacheEntry.key == key
          ).first)
        workspace.performChanges([ContextCacheEntry.self]) { transaction in
          if let request = ContextCacheEntryChangeRequest.deletionRequest(entry) {
            transaction.try(submit: request)
          }
        }
      }
      restore(tokens, model: file, expected: stride * 2)
      let readOnly = Mistral5ContextCache(
        storePath: path, checkpointStride: stride, isReadOnly: true,
        maximumRestoredTokenLength: stride)
      restore(tokens, model: file, expected: stride, from: readOnly)
      // Both slices were read, but only the checkpoint resumed by the writable cache
      // should count as a restore for eviction.
      do {
        let workspace = SQLiteWorkspace(
          filePath: path, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
        defer { workspace.shutdown(flags: [], completion: nil) }
        let entries = workspace.fetch(for: ContextCacheEntry.self).all()
        let resumed = try XCTUnwrap(entries.first { $0.key == key })
        let prefix = try XCTUnwrap(entries.first { $0.key != resumed.key })
        XCTAssertEqual(resumed.parentKey, prefix.key)
        XCTAssertEqual(resumed.segmentBytes, prefix.segmentBytes)
        XCTAssertEqual(resumed.snapshotBytes, prefix.snapshotBytes)
        XCTAssertGreaterThan(resumed.lastRestore, 0)
        XCTAssertEqual(resumed.lastRestore, resumed.lastAccess)
        XCTAssertEqual(prefix.lastAccess, resumed.lastAccess)
        XCTAssertEqual(prefix.lastRestore, 0)
      }
      // An image in the second segment changes its identity even with identical token IDs.
      let image = EmbedSpan(
        start: Int64(stride + 1), length: 2, digest: [UInt8](repeating: 7, count: 32), kind: .image)
      restore(tokens, model: file, expected: stride, embeddingSpans: [image])
      restore(Array(tokens.dropLast()), model: file, expected: stride)
      restore(tokens, model: "different.ckpt", expected: 0)
      var changed = tokens
      changed[stride] = 123
      restore(changed, model: file, expected: stride)
      changed[0] = 321
      restore(changed, model: file, expected: 0)

      // A read-only session cannot overwrite an existing checkpoint.
      var replacement = ContextCachePrefixHasher(modelFilePath: file)
      cache.current[0].conv.full(123)
      readOnly.save(graph: graph, tokens: tokens, kvCache: cache, hasher: &replacement)
      XCTAssertEqual(replacement.hashedTokenCount, 0)
      restore(tokens, model: file, expected: stride * 2)

      // Eviction can drop a checkpoint while retaining the shared attention rows.
      try graph.openStore(path, flags: []) { store in
        store.remove("\(key)/snapshot")
      }.get()
      restore(tokens, model: file, expected: stride)

      // States that are not FP16, or not finite, fall back to the checkpoint before.
      let recurrent = cache.current[1].recurrent.toCPU().rawValue
      try graph.openStore(path, flags: []) { store in
        store.write("\(key)/snapshot", tensor: Tensor<Int32>([Int32(stride * 2)], .CPU, .C(1)))
        store.write("\(key)/recurrent/1", tensor: recurrent)
      }.get()
      restore(tokens, model: file, expected: stride)

      var invalid = Tensor<Float16>(from: recurrent)
      invalid[0, 0, 0, 0] = .nan
      try graph.openStore(path, flags: []) { store in
        store.write("\(key)/recurrent/1", tensor: invalid)
      }.get()
      restore(tokens, model: file, expected: stride)

      let first: String = replacement.hash(tokens: tokens, to: stride)
      try graph.openStore(path, flags: []) { store in
        store.remove("\(first)/\(stride)/\(config.contextCacheNamespace)/attention/0")
      }.get()
      restore(tokens, model: file, expected: 0)
    }
  }
}
