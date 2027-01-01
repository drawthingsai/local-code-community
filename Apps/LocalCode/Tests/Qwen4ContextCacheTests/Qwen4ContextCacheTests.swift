import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat
import XCTest

final class Qwen4ContextCacheTests: XCTestCase {
  private let modelPath = "/models/qwen4-test.ckpt"
  private var configuration: Qwen4ModelConfiguration {
    var config = Qwen4ModelConfiguration.qwen4_35BA3B
    config.layers = 4
    config.hiddenSize = 2
    config.keyValueHeads = 1
    config.headDim = 2
    config.indexerHeadDim = 1
    config.linearKeyHeads = 1
    config.linearValueHeads = 1
    config.linearHeadDim = 2
    return config
  }

  private func makeCache(_ graph: DynamicGraph, length: Int, value: Float)
    -> Qwen4TextGenerator.KVCache
  {
    var cache = Qwen4TextGenerator.KVCache()
    Qwen4TextGenerator.resizeCaches(
      graph: graph, kvCache: &cache, capacity: 20_480, configuration: configuration)
    for layer in cache.layers {
      layer.keyValues?.full(value)
      layer.indexer?.full(value + 1)
      layer.pooled?.full(value + 2)
      for state in layer.convStates { state.full(value + 3) }
      for state in layer.recurrentStates { state.full(value + 4) }
      for state in layer.pleStates { state.full(value + 5) }
    }
    cache.tokenLength = length
    cache.ropeDelta = Int(value) * 10
    return cache
  }

  func testQwen4DFlash2DefaultsMatchCheckpoint() {
    let draft = Qwen4DFlash2Configuration()
    let target = Qwen4ModelConfiguration.qwen4_35BA3B
    XCTAssertEqual(draft.hiddenSize, target.hiddenSize)
    XCTAssertEqual(draft.vocabularySize, target.vocabularySize)
    XCTAssertEqual(draft.targetLayers, [20, 24, 28, 32, 36])
    XCTAssertEqual(draft.maskTokenID, 248_077)
    XCTAssertEqual(draft.keyValueWidth, 256)

    // The draft rotates the full 128-wide head, including the second half.
    let rotary = Qwen4DFlash2RotaryEmbedding(rows: 1, firstPosition: 2_048, of: Float.self)
    let angle = 2_048 / sqrt(10_000_000.0)
    XCTAssertEqual(rotary[0, 64], Float(cos(angle)), accuracy: 1e-6)
    XCTAssertEqual(rotary[0, 65], Float(sin(angle)), accuracy: 1e-6)
  }

  func testRowScaledRecurrentStateOnStream() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let context = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4_096)
    let path = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let tokens = (0..<4_097).map(Int32.init)
    let keys = sliceKeys(tokens, count: 8)
    let key = keys[7]
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    var cache = makeCache(graph, length: 4_096, value: 2)
    cache.layers[0].recurrentStates[0] = graph.variable(
      Tensor<Float>([-3, 0.123456, 1e-10, -2e-10], .CPU, .NHWC(1, 1, 2, 2)).toGPU(0))
    cache.layers[1].recurrentStates[0].full(0)
    var restored = makeCache(graph, length: 0, value: -5)
    graph.withStream(StreamContext(.GPU(0))) {
      graph.withNoGrad {
        context.save(
          graph: graph, tokens: tokens, checkpointLength: 4_096, startLength: 0,
          configuration: configuration, kvCache: cache, hasher: &hasher)
        var prefix = ContextCachePrefixHasher(modelFilePath: modelPath)
        XCTAssertEqual(
          context.restore(
            graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
            hasher: &prefix), 4_096)
      }
    }
    XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU()[0, 0, 0, 1], 0.123456)
    let state = restored.layers[0].recurrentStates[0].toCPU()
    XCTAssertEqual(state[0, 0, 0, 0], -3)
    XCTAssertEqual(state[0, 0, 0, 1], 0.123456, accuracy: 0.0001)
    XCTAssertEqual(state[0, 0, 1, 0], 1e-10, accuracy: 1e-13)
    XCTAssertEqual(restored.layers[1].recurrentStates[0].toCPU()[0, 0, 1, 1], 0)
    try graph.openStore(path, flags: .readOnly) { store in
      let first = try XCTUnwrap(store.read("\(keys[0])/kv/3", kind: .CPU))
      XCTAssertEqual(Array(first.shape), [1, 512, 1, 4])
      for slice in keys.dropLast() {
        XCTAssertNil(store.read("\(slice)/snapshot", kind: .CPU))
        XCTAssertNil(store.read("\(slice)/recurrent/0", kind: .CPU))
      }
      let values = try XCTUnwrap(store.read("\(key)/recurrent/0", kind: .CPU))
      let scales = try XCTUnwrap(store.read("\(key)/recurrent_scale/0", kind: .CPU))
      XCTAssertEqual(values.dataType, .Float16)
      XCTAssertEqual(scales.dataType, .Float32)
      XCTAssertEqual(Array(scales.shape), [1, 1, 2, 1])
      XCTAssertEqual(Tensor<Float16>(values)[0, 0, 0, 0], -32_768)
      XCTAssertEqual(Tensor<Float>(scales)[0, 0, 0, 0], 3 / 32_768)
    }.get()
  }

  func testCheckpointsShareSlicesAndRestoreLatestSnapshot() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<16_385).map(Int32.init)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    // The call from 4,700 starts with a live cache and a fresh hasher. Keep the 4,608 checkpoint.
    for (length, stride, start, value) in [
      (4096, 4096, 0, Float(1)), (4608, 4096, 0, 4), (8192, 8192, 4700, 2), (16384, 8192, 0, 3),
    ] {
      if start > 0 { hasher = ContextCachePrefixHasher(modelFilePath: modelPath) }
      Qwen4ContextCache(projectPath: directory.path, checkpointStride: stride).save(
        graph: graph, tokens: tokens, checkpointLength: length, startLength: start,
        configuration: configuration, kvCache: makeCache(graph, length: length, value: value),
        hasher: &hasher)
    }
    let context = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
    for (count, expected, value) in [
      (16385, 16384, Float(3)), (14000, 8192, 2), (8192, 4608, 4), (4608, 4096, 1), (4096, 0, -5),
    ] {
      var cache = makeCache(graph, length: 0, value: -5)
      // A group left open by an earlier session ends at a checkpoint.
      cache.openGroupPosition = (1, 1, 1)
      var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        context.restore(
          graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
          kvCache: &cache, hasher: &restoredHasher), expected)
      graph.joined()
      XCTAssertEqual(cache.tokenLength, expected)
      XCTAssertEqual(restoredHasher.hashedTokenCount, expected)
      XCTAssertEqual(context.restoredTokenLength, expected)
      XCTAssertEqual(cache.ropeDelta, Int(value) * 10)
      XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], value + 4)
      XCTAssertEqual(cache.layers[0].convStates[0].toCPU().rawValue[0, 0, 0, 0], Float16(value + 3))
      XCTAssertEqual(cache.layers[1].pleStates[0].toCPU().rawValue[0, 8, 0, 7], Float16(value + 5))
      if expected > 0 {
        XCTAssertNil(cache.openGroupPosition)
        let keyValues = cache.layers[3].keyValues!.toCPU().rawValue
        XCTAssertEqual(keyValues[0, 4095, 0, 3], 1)
        if expected >= 8192 { XCTAssertEqual(keyValues[0, 8191, 0, 3], 2) }
        XCTAssertEqual(
          cache.layers[3].indexer!.toCPU().rawValue[0, expected - 1, 0, 0], Float16(value + 1))
        XCTAssertEqual(
          cache.layers[3].pooled!.toCPU().rawValue[expected / 4 - 1, 0], Float16(value + 2))
      }
    }
    // An interrupted snapshot without its completion marker must not be restored.
    var keyHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    let hash: String = keyHasher.hash(tokens: tokens, to: 16_384)
    _ = graph.openStore(contextCacheStorePath(projectPath: directory.path)!, flags: []) { store in
      store.remove("\(hash)/512/qwen4/snapshot")
    }
    var cache = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      context.restore(
        graph: graph, tokens: tokens, configuration: configuration,
        kvCache: &cache, hasher: &restoredHasher), 8192)
    XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 6)
  }

  func testSnapshotCopiesStatesAndCacheGrowthPreservesRows() {
    let graph = DynamicGraph()
    var cache = makeCache(graph, length: 4096, value: 7)
    let snapshot = cache.snapshot()
    cache.layers[0].convStates[0].full(100)
    cache.layers[0].recurrentStates[0].full(100)
    cache.layers[1].pleStates[0].full(100)
    Qwen4TextGenerator.resizeCaches(
      graph: graph, kvCache: &cache, capacity: 24_576, configuration: configuration)
    graph.joined()
    XCTAssertEqual(snapshot.layers[0].convStates[0].toCPU().rawValue[0, 0, 0, 0], 10)
    XCTAssertEqual(snapshot.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 11)
    XCTAssertEqual(snapshot.layers[1].pleStates[0].toCPU().rawValue[0, 0, 0, 0], 12)
    XCTAssertEqual(cache.layers[3].keyValues!.toCPU().rawValue[0, 4095, 0, 3], 7)
    XCTAssertEqual(cache.layers[3].indexer!.toCPU().rawValue[0, 4095, 0, 0], 8)
    XCTAssertEqual(cache.layers[3].pooled!.toCPU().rawValue[1023, 0], 9)
    XCTAssertEqual(cache.capacity, 24576)
    XCTAssertEqual(cache.tokenLength, 4096)
  }

  func testSuspensionsAreIsolatedByThread() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
    cache.saveSuspension(Data([1, 2]), threadId: 1)
    cache.saveSuspension(Data([3]), threadId: 2)
    XCTAssertEqual(cache.loadSuspension(threadId: 1), Data([1, 2]))
    cache.removeSuspension(threadId: 1)
    XCTAssertNil(cache.loadSuspension(threadId: 1))
    XCTAssertEqual(cache.loadSuspension(threadId: 2), Data([3]))
  }

  // X runs to 2,048 tokens with checkpoints at 1,024 and 2,048. Y shares X's first 1,024 tokens,
  // resumes from X's first checkpoint and saves to 2,048. With X's first slice standing in for a
  // full cache, Y's save evicts all it can: X's tail goes whole, and X's first checkpoint loses
  // its states but keeps what Y's slices extend.
  func testEvictionRemovesAndThinsTheSlicesTheCacheWrote() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let x = (0..<2_049).map(Int32.init)
    let y = Array(x.prefix(1_024)) + (1_024..<2_049).map { Int32($0 + 100_000) }
    let contextCache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 1_024)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for length in [1_024, 2_048] {
      contextCache.save(
        graph: graph, tokens: x, checkpointLength: length, startLength: 0,
        configuration: configuration, kvCache: makeCache(graph, length: length, value: 1),
        hasher: &hasher)
    }
    let xKeys = sliceKeys(x, count: 4)
    var entries = entries(storePath)
    XCTAssertEqual(xKeys.map { entries[$0]?.parentKey ?? "missing" }, [""] + xKeys.dropLast())
    // A slice records the bytes the cache wrote for it.
    let x1 = try XCTUnwrap(entries[xKeys[0]])
    let x2 = try XCTUnwrap(entries[xKeys[1]])
    XCTAssertEqual(x1.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[0]), Int(x1.segmentBytes))
    XCTAssertGreaterThan(x2.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes + x2.snapshotBytes))

    var restored = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: y, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 1_024)
    overfill(storePath, key: xKeys[0])
    contextCache.save(
      graph: graph, tokens: y, checkpointLength: 2_048, startLength: 1_024,
      configuration: configuration, kvCache: makeCache(graph, length: 2_048, value: 2),
      hasher: &restoredHasher)

    let yKeys = sliceKeys(y, count: 4)
    entries = self.entries(storePath)
    XCTAssertEqual(Set(entries.keys), Set(yKeys))
    XCTAssertEqual(entries[yKeys[2]]?.parentKey, xKeys[1])
    XCTAssertEqual(entries[xKeys[1]]?.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes))
    XCTAssertEqual(tensorBytes(storePath, xKeys[2]), 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[3]), 0)
    // X has no checkpoint left, and Y resumes from its own.
    for (tokens, expected) in [(x, 0), (y, 2_048)] {
      restored = makeCache(graph, length: 0, value: -5)
      restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
          hasher: &restoredHasher), expected)
    }

    // The store is still over budget. A live continuation starts with a fresh hasher and
    // must let eviction thin Y's checkpoint while keeping its rows.
    let extended = y + Array(repeating: Int32(0), count: 512)
    var liveHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: extended, checkpointLength: 2_560, startLength: 2_048,
      configuration: configuration, kvCache: makeCache(graph, length: 2_560, value: 3),
      hasher: &liveHasher)
    entries = self.entries(storePath)
    XCTAssertEqual(entries[yKeys[3]]?.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, yKeys[3]), Int(x2.segmentBytes))
    let lastKey = try XCTUnwrap(sliceKeys(extended, count: 5).last)
    XCTAssertEqual(entries[lastKey]?.parentKey, yKeys[3])
  }

  // GPU work that was dropped leaves NaN in a recurrent state. A cache in that state saves
  // nothing. A checkpoint like it that the store already has is passed over, and replaced whole
  // once a call computes its rows again, also when no restore read that far.
  func testNonFiniteCheckpointsAreNotSavedAndAreReplaced() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let tokens = (0..<12_289).map(Int32.init)
    let key = try XCTUnwrap(sliceKeys(tokens, count: 16).last)
    let contextCache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4_096)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 4_096, startLength: 0,
      configuration: configuration, kvCache: makeCache(graph, length: 4_096, value: 1),
      hasher: &hasher)
    let poisoned = makeCache(graph, length: 8_192, value: 2)
    poisoned.layers[2].recurrentStates[0].full(.nan)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, startLength: 0,
      configuration: configuration, kvCache: poisoned, hasher: &hasher)
    XCTAssertEqual(hasher.hashedTokenCount, 4_096)
    XCTAssertEqual(tensorBytes(storePath, key), 0)
    XCTAssertNil(entries(storePath)[key])

    // The checkpoint as a build without the check stored it.
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, startLength: 0,
      configuration: configuration, kvCache: makeCache(graph, length: 8_192, value: 2),
      hasher: &hasher)
    _ = graph.openStore(storePath, flags: []) { store in
      store.write(
        "\(key)/kv/3",
        tensor: Tensor<Float16>(
          [Float16](repeating: .nan, count: 512 * 4), .CPU, .NHWC(1, 512, 1, 4)))
      store.write(
        "\(key)/recurrent/0",
        tensor: Tensor<Float16>([Float16](repeating: .nan, count: 4), .CPU, .NHWC(1, 1, 2, 2)))
    }
    // A longer prompt reads it and resumes at the checkpoint before. A prompt that ends on it
    // never reads it.
    for count in [12_289, 8_192] {
      var cache = makeCache(graph, length: 0, value: -5)
      var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
          kvCache: &cache, hasher: &restoredHasher), 4_096)
      XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 5)
      hasher = restoredHasher
    }
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, startLength: 4_096,
      configuration: configuration, kvCache: makeCache(graph, length: 8_192, value: 3),
      hasher: &hasher)
    var cache = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: Array(tokens.prefix(8_193)), configuration: configuration,
        kvCache: &cache, hasher: &restoredHasher), 8_192)
    XCTAssertEqual(cache.layers[3].keyValues!.toCPU().rawValue[0, 8_191, 0, 3], 3)
    XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 7)
    // With no turn checkpoint at 5,632, a continuation from 6,000 replaces rows after 4,096.
    hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 12_288, startLength: 6_000,
      configuration: configuration, kvCache: makeCache(graph, length: 12_288, value: 4),
      hasher: &hasher)
    // One that goes on from 12,288 tokens computed none of them.
    hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 12_288, startLength: 12_288,
      configuration: configuration, kvCache: makeCache(graph, length: 12_288, value: 6),
      hasher: &hasher)
    cache = makeCache(graph, length: 0, value: -5)
    restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &cache,
        hasher: &restoredHasher), 12_288)
    let keyValues = cache.layers[3].keyValues!.toCPU().rawValue
    XCTAssertEqual(keyValues[0, 4_095, 0, 3], 1)
    XCTAssertEqual(keyValues[0, 8_191, 0, 3], 4)
    XCTAssertEqual(keyValues[0, 12_287, 0, 3], 4)
    // The snapshot is the latest save's.
    XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 10)
  }

  // A continuation from 6,000 without a saved checkpoint replaces the first slice too.
  func testSaveReplacesSlicesSinceTheLastCheckpoint() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<16_385).map(Int32.init)
    let contextCache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 8_192)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, startLength: 0,
      configuration: configuration, kvCache: makeCache(graph, length: 8_192, value: 1),
      hasher: &hasher)
    hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, startLength: 6_000,
      configuration: configuration, kvCache: makeCache(graph, length: 8_192, value: 2),
      hasher: &hasher)
    // A call that goes on from 14,000 tokens leaves the slices up to the checkpoint at 8,192.
    hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 16_384, startLength: 14_000,
      configuration: configuration, kvCache: makeCache(graph, length: 16_384, value: 3),
      hasher: &hasher)
    var cache = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &cache,
        hasher: &restoredHasher), 16_384)
    let keyValues = cache.layers[3].keyValues!.toCPU().rawValue
    XCTAssertEqual(keyValues[0, 4_095, 0, 3], 2)
    XCTAssertEqual(keyValues[0, 8_191, 0, 3], 2)
    XCTAssertEqual(keyValues[0, 12_287, 0, 3], 3)
    XCTAssertEqual(keyValues[0, 16_383, 0, 3], 3)
  }

  /// The keys of the first `count` slices of `tokens`, as the cache names them.
  private func sliceKeys(_ tokens: [Int32], count: Int) -> [String] {
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    return (1...count).map {
      let hash: String = hasher.hash(tokens: tokens, to: $0 * 512)
      return "\(hash)/512/qwen4"
    }
  }

  private func entries(_ storePath: String) -> [String: ContextCacheEntry] {
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    defer { workspace.shutdown(flags: [], completion: nil) }
    return Dictionary(
      workspace.fetch(for: ContextCacheEntry.self).all().map { ($0.key, $0) },
      uniquingKeysWith: { $1 })
  }

  /// Makes `key` stand in for a cache far over its budget, so the next save evicts all it can.
  private func overfill(_ storePath: String, key: String) {
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    workspace.performChanges([ContextCacheEntry.self]) { transactionContext in
      guard
        let entry = workspace.fetch(for: ContextCacheEntry.self).where(
          ContextCacheEntry.key == key
        ).first, let request = ContextCacheEntryChangeRequest.changeRequest(entry)
      else { return }
      request.segmentBytes = 1 << 50
      transactionContext.try(submit: request)
    }
    workspace.shutdown(flags: .truncate, completion: nil)
  }

  /// The bytes of the tensors stored under `key`.
  private func tensorBytes(_ storePath: String, _ key: String) -> Int {
    let result = DynamicGraph().openStore(storePath, flags: .readOnly) { store in
      store.keys.filter { $0.hasPrefix("\(key)/") }.reduce(0) { bytes, tensorKey in
        guard let tensor = store.read(tensorKey, kind: .CPU) else { return bytes }
        let size: Int
        switch tensor.dataType {
        case .Float64, .Int64: size = 8
        case .Float32, .Int32: size = 4
        case .Float16, .BFloat16: size = 2
        case .UInt8: size = 1
        }
        return bytes + tensor.shape.reduce(1, *) * size
      }
    }
    guard case .success(let bytes) = result else { return 0 }
    return bytes
  }
}
