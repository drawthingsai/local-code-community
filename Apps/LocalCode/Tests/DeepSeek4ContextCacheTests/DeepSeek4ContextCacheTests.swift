import Dflat
import Diffusion
import Foundation
import LLM
import NNC
import SQLiteDflat
import XCTest

final class DeepSeek4ContextCacheTests: XCTestCase {
  private let modelPath = "/models/deepseek4-test.ckpt"

  private var configuration: DeepSeek4ModelConfiguration {
    var configuration = DeepSeek4ModelConfiguration.deepSeekV4Flash
    configuration.attentionHeadDim = 2
    configuration.indexerHeadDim = 1
    configuration.hiddenSize = 2
    return configuration
  }

  // Raw rows hold their row index and `value`; compressed, indexer, and compressor rows hold
  // `value`, `value + 1`, and `value + 2`.
  private func makeCache(
    graph: DynamicGraph, checkpoint: Int, value: FloatType = 1, capacity: Int = 16_384
  ) -> DeepSeek4TextGenerator.KVCache {
    let config = configuration
    var cache = DeepSeek4TextGenerator.KVCache()
    cache.tokenLength = checkpoint
    cache.rawTokenLength = 160
    cache.compressorInputLengths = Dictionary(
      uniqueKeysWithValues: config.compressionRatios.map { ($0, 8) })
    cache.layers = (0..<config.layers).map { layerIndex in
      let raw = (0..<160).flatMap { row in [FloatType(row), value] }
      var layer = DeepSeek4TextGenerator.KVCache.Layer(
        rawKeyValue: graph.variable(Tensor<FloatType>(raw, .CPU, .NHWC(1, 160, 1, 2)).toGPU(0)))
      switch config.attentionKind(layerIndex: layerIndex) {
      case .raw:
        break
      case .compressed(let ratio), .indexed(let ratio):
        let rows = capacity / ratio
        layer.compressedKeyValue = graph.variable(
          Tensor<FloatType>(Array(repeating: value, count: rows * 2), .CPU, .WC(rows, 2)).toGPU(0))
        layer.compressorInputCache = graph.variable(
          Tensor<FloatType>(Array(repeating: value + 2, count: 16), .CPU, .WC(8, 2)).toGPU(0))
        if case .indexed = config.attentionKind(layerIndex: layerIndex) {
          layer.indexerKeyValue = graph.variable(
            Tensor<Float16>(
              Array(repeating: Float16(value + 1), count: rows), .CPU, .WC(rows, 1)
            ).toGPU(0))
        }
      }
      return layer
    }
    return cache
  }

  func testCheckpointStridesShareSlices() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<16_385).map(Int32.init)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    // A 4,096-token stride snapshots its slice, as every checkpoint did before, then an 8,192-token
    // stride continues the same prefix and snapshots only at multiples of 8,192.
    DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 4_096).save(
      graph: graph, tokens: tokens, checkpointLength: 4_096, configuration: configuration,
      kvCache: makeCache(graph: graph, checkpoint: 4_096), hasher: &hasher)
    let contextCache = DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 8_192)
    for (checkpoint, value) in [(8_192, FloatType(2)), (16_384, 3)] {
      contextCache.save(
        graph: graph, tokens: tokens, checkpointLength: checkpoint, configuration: configuration,
        kvCache: makeCache(graph: graph, checkpoint: checkpoint, value: value), hasher: &hasher)
    }

    var restored = makeCache(graph: graph, checkpoint: 0, value: -1)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 16_384)
    graph.joined()
    XCTAssertEqual(restored.tokenLength, 16_384)
    XCTAssertEqual(restored.rawTokenLength, 128)
    XCTAssertEqual(restored.compressorInputLengths[4], 4)
    XCTAssertEqual(restored.compressorInputLengths[128], 0)
    XCTAssertEqual(restoredHasher.hashedTokenCount, 16_384)
    for (layerIndex, layer) in restored.layers.enumerated() {
      let raw = layer.rawKeyValue.as(of: FloatType.self).toCPU().rawValue
      XCTAssertEqual(raw[0, 0, 0, 0], 32)
      XCTAssertEqual(raw[0, 127, 0, 0], 159)
      XCTAssertEqual(raw[0, 0, 0, 1], 3)
      switch configuration.attentionKind(layerIndex: layerIndex) {
      case .raw:
        continue
      case .compressed(let ratio), .indexed(let ratio):
        let global = layer.compressedKeyValue!.as(of: FloatType.self).toCPU().rawValue
        XCTAssertEqual(global[4_096 / ratio - 1, 1], 1)
        XCTAssertEqual(global[8_192 / ratio - 1, 1], 2)
        // This slice has no snapshot of its own.
        XCTAssertEqual(global[12_288 / ratio - 1, 1], 3)
        XCTAssertEqual(global[16_384 / ratio - 1, 1], 3)
        let compressor = layer.compressorInputCache!.as(of: FloatType.self).toCPU().rawValue
        XCTAssertEqual(compressor[0, 0], ratio == 4 ? 5 : 1)
        if case .indexed = configuration.attentionKind(layerIndex: layerIndex) {
          let indexer = layer.indexerKeyValue!.as(of: Float16.self).toCPU().rawValue
          XCTAssertEqual(indexer[4_096 / ratio - 1, 0], 2)
          XCTAssertEqual(indexer[16_384 / ratio - 1, 0], 4)
        }
      }
    }
    // Shorter prompts resume at the latest snapshot, past slices that have none.
    for (count, expected) in [(14_000, 8_192), (6_000, 4_096)] {
      restored = makeCache(graph: graph, checkpoint: 0, value: -1)
      restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
          kvCache: &restored, hasher: &restoredHasher), expected)
    }
  }

  func testFreshHasherKeepsStoredSlices() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<12_289).map(Int32.init)
    let contextCache = DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 4_096)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 4_096, configuration: configuration,
      kvCache: makeCache(graph: graph, checkpoint: 4_096), hasher: &hasher)
    // A warm continuation saves with a fresh hasher. It keeps the stored slice and fills the
    // missing one before its snapshot.
    var continuationHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 12_288, configuration: configuration,
      kvCache: makeCache(graph: graph, checkpoint: 12_288, value: 3), hasher: &continuationHasher)

    var restored = makeCache(graph: graph, checkpoint: 0, value: -1)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 12_288)
    graph.joined()
    for (layerIndex, layer) in restored.layers.enumerated() {
      switch configuration.attentionKind(layerIndex: layerIndex) {
      case .raw:
        continue
      case .compressed(let ratio), .indexed(let ratio):
        let global = layer.compressedKeyValue!.as(of: FloatType.self).toCPU().rawValue
        XCTAssertEqual(global[4_096 / ratio - 1, 1], 1)
        XCTAssertEqual(global[8_192 / ratio - 1, 1], 3)
        XCTAssertEqual(global[12_288 / ratio - 1, 1], 3)
      }
    }
  }

  func testRemovingSuspensionLeavesOtherThreads() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let contextCache = DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 4_096)
    contextCache.saveSuspension(Data([1]), threadId: 1)
    contextCache.saveSuspension(Data([2]), threadId: 2)
    removeContextCacheSuspension(
      storePath: try XCTUnwrap(contextCacheStorePath(projectPath: directory.path)), threadId: 1)
    XCTAssertNil(contextCache.loadSuspension(threadId: 1))
    XCTAssertEqual(contextCache.loadSuspension(threadId: 2), Data([2]))
  }

  func testMissingSliceStopsRestore() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<12_289).map(Int32.init)
    let contextCache = DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 4_096)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for checkpoint in [4_096, 8_192, 12_288] {
      contextCache.save(
        graph: graph, tokens: tokens, checkpointLength: checkpoint, configuration: configuration,
        kvCache: makeCache(graph: graph, checkpoint: checkpoint), hasher: &hasher)
    }
    // Later snapshots can't be reached without every slice before them.
    let layerIndex = try XCTUnwrap(
      (0..<configuration.layers).first {
        configuration.attentionKind(layerIndex: $0) != .raw
      })
    var segmentHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    let hash: String = segmentHasher.hash(tokens: tokens, to: 8_192)
    _ = graph.openStore(contextCacheStorePath(projectPath: directory.path)!, flags: []) { store in
      store.remove("\(hash)/deepseek4/compressed/\(layerIndex)/kv")
    }
    var restored = makeCache(graph: graph, checkpoint: 0, value: -1)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 4_096)
  }

  // X runs to 16,384 tokens with checkpoints at 8,192 and 16,384. Y shares X's first 8,192 tokens,
  // resumes from X's first checkpoint and saves to 16,384. With X's first slice standing in for a
  // full cache, Y's save evicts all it can: X's tail goes whole, and X's first checkpoint loses
  // its raw windows and compressor input but keeps what Y's slices extend.
  func testEvictionRemovesAndThinsTheSlicesTheCacheWrote() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let x = (0..<16_385).map(Int32.init)
    let y = Array(x.prefix(8_192)) + (8_192..<16_385).map { Int32($0 + 100_000) }
    let contextCache = DeepSeek4ContextCache(projectPath: directory.path, checkpointStride: 8_192)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for length in [8_192, 16_384] {
      contextCache.save(
        graph: graph, tokens: x, checkpointLength: length, configuration: configuration,
        kvCache: makeCache(graph: graph, checkpoint: length), hasher: &hasher)
    }
    let xKeys = sliceKeys(x, count: 4)
    var entries = entries(storePath)
    XCTAssertEqual(xKeys.map { entries[$0]?.parentKey ?? "missing" }, [""] + xKeys.dropLast())
    // A slice records the bytes the cache wrote for it.
    let x1 = try XCTUnwrap(entries[xKeys[0]])
    let x2 = try XCTUnwrap(entries[xKeys[1]])
    XCTAssertEqual(x1.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[0]), Int(x1.segmentBytes))
    XCTAssertEqual(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes + x2.snapshotBytes))

    var restored = makeCache(graph: graph, checkpoint: 0, value: -1)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: y, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 8_192)
    overfill(storePath, key: xKeys[0])
    contextCache.save(
      graph: graph, tokens: y, checkpointLength: 16_384, configuration: configuration,
      kvCache: makeCache(graph: graph, checkpoint: 16_384, value: 2), hasher: &restoredHasher)

    let yKeys = sliceKeys(y, count: 4)
    entries = self.entries(storePath)
    XCTAssertEqual(Set(entries.keys), Set(yKeys))
    XCTAssertEqual(entries[yKeys[2]]?.parentKey, xKeys[1])
    XCTAssertEqual(entries[xKeys[1]]?.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes))
    XCTAssertEqual(tensorBytes(storePath, xKeys[2]), 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[3]), 0)
    // X has no checkpoint left, and Y resumes from its own.
    for (tokens, expected) in [(x, 0), (y, 16_384)] {
      restored = makeCache(graph: graph, checkpoint: 0, value: -1)
      restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: tokens, configuration: configuration, kvCache: &restored,
          hasher: &restoredHasher), expected)
    }
  }

  /// The keys of the first `count` slices of `tokens`, as the cache names them.
  private func sliceKeys(_ tokens: [Int32], count: Int) -> [String] {
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    return (1...count).map {
      let hash: String = hasher.hash(tokens: tokens, to: $0 * 4_096)
      return "\(hash)/deepseek4"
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
