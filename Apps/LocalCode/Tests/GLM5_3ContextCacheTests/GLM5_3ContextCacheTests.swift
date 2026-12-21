import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat
import XCTest

final class GLM5_3ContextCacheTests: XCTestCase {
  private let modelPath = "/models/glm5_3-test.ckpt"
  private var configuration: GLM5_3ModelConfiguration {
    var config = GLM5_3ModelConfiguration.glm5_3Flash
    config.layers = 4
    config.keyValueLowRank = 2
    config.indexerHeadDim = 1
    config.linearHeads = 1
    config.linearHeadDim = 2
    return config
  }

  private func makeCache(_ graph: DynamicGraph, length: Int, value: Float)
    -> GLM5_3TextGenerator.KVCache
  {
    var cache = GLM5_3TextGenerator.KVCache()
    GLM5_3TextGenerator.resizeCaches(
      graph: graph, kvCache: &cache, capacity: 20_480, configuration: configuration)
    for layer in cache.layers {
      layer.latent?.full(value)
      layer.indexer?.full(value + 1)
      layer.pooled?.full(value + 2)
      for state in layer.convStates { state.full(value + 3) }
      for state in layer.recurrentStates { state.full(Float(value) + 4) }
    }
    cache.tokenLength = length
    return cache
  }

  func testCheckpointsShareSlicesAndRestoreLatestSnapshot() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<16_385).map(Int32.init)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for (length, stride, value) in [(4096, 4096, Float(1)), (8192, 8192, 2), (16384, 8192, 3)] {
      GLM5_3ContextCache(projectPath: directory.path, checkpointStride: stride).save(
        graph: graph, tokens: tokens, checkpointLength: length, configuration: configuration,
        kvCache: makeCache(graph, length: length, value: value), hasher: &hasher)
    }
    let context = GLM5_3ContextCache(projectPath: directory.path, checkpointStride: 4096)
    for (count, expected, value) in [
      (16385, 16384, Float(3)), (14000, 8192, 2), (8192, 4096, 1), (4096, 0, -5),
    ] {
      var cache = makeCache(graph, length: 0, value: -5)
      var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        context.restore(
          graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
          kvCache: &cache, hasher: &restoredHasher), expected)
      graph.joined()
      XCTAssertEqual(cache.tokenLength, expected)
      XCTAssertEqual(restoredHasher.hashedTokenCount, expected)
      XCTAssertEqual(context.restoredTokenLength, expected)
      XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], value + 4)
      XCTAssertEqual(cache.layers[0].convStates[0].toCPU().rawValue[0, 0, 0, 0], Float16(value + 3))
      if expected > 0 {
        let latent = cache.layers[3].latent!.toCPU().rawValue
        XCTAssertEqual(latent[0, 4095, 0, 0], 1)
        if expected >= 8192 { XCTAssertEqual(latent[0, 8191, 0, 0], 2) }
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
      store.remove("\(hash)/glm5_3/snapshot")
    }
    var cache = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      context.restore(
        graph: graph, tokens: tokens, configuration: configuration,
        kvCache: &cache, hasher: &restoredHasher), 8192)
    XCTAssertEqual(cache.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 6)
  }

  func testSnapshotCopiesRecurrentStateAndCacheGrowthPreservesRows() {
    let graph = DynamicGraph()
    var cache = makeCache(graph, length: 4096, value: 7)
    let snapshot = cache.snapshot()
    cache.layers[0].convStates[0].full(100)
    cache.layers[0].recurrentStates[0].full(100)
    GLM5_3TextGenerator.resizeCaches(
      graph: graph, kvCache: &cache, capacity: 24_576, configuration: configuration)
    graph.joined()
    XCTAssertEqual(snapshot.layers[0].convStates[0].toCPU().rawValue[0, 0, 0, 0], 10)
    XCTAssertEqual(snapshot.layers[0].recurrentStates[0].toCPU().rawValue[0, 0, 0, 0], 11)
    XCTAssertEqual(cache.layers[3].latent!.toCPU().rawValue[0, 4095, 0, 0], 7)
    XCTAssertEqual(cache.capacity, 24576)
    XCTAssertEqual(cache.tokenLength, 4096)
  }

  func testDrafterStateRoundTripAndIsolation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let contextCache = GLM5_3ContextCache(projectPath: directory.path, checkpointStride: 4096)
    let graph = DynamicGraph()
    let tokens = (0..<8_193).map(Int32.init)
    let draft = GLM5_3DFlash2Configuration.glm5_3Flash
    let window = draft.windowRows - 1
    let cacheRows = window + 20
    let keyValueWidth = draft.keyValueWidth
    let width = draft.targetLayers.count * configuration.hiddenSize
    // Row r of a layer's caches holds r % 1,024, the layer, and 0 for keys or 1 for values.
    func draftCaches(kind: Float16) -> [DynamicGraph.Tensor<Float16>] {
      (0..<draft.layers).map { layer in
        var values = [Float16](repeating: 0, count: cacheRows * keyValueWidth)
        for row in 0..<cacheRows {
          values[row * keyValueWidth] = Float16(row % 1_024)
          values[row * keyValueWidth + 1] = Float16(layer)
          values[row * keyValueWidth + 2] = kind
        }
        return graph.variable(Tensor<Float16>(values, .CPU, .WC(cacheRows, keyValueWidth)).toGPU(0))
      }
    }
    let targets = graph.variable(
      Tensor<BFloat16>((0..<(3 * width)).map { BFloat16($0) }, .CPU, .WC(3, width)).toGPU(0))
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    // The window before the target rows sits 10 rows into the caches.
    var first = makeCache(graph, length: 4_096, value: 1)
    first.draftKeys = draftCaches(kind: 0)
    first.draftValues = draftCaches(kind: 1)
    first.draftCacheOrigin = 4_093 - window - 10
    first.draftData = (targets, 3, 4_093)
    first.draftHistoryStart = 1_000
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 4_096, configuration: configuration,
      kvCache: first, hasher: &hasher)
    // Draft data that stops short of the checkpoint is not saved.
    var second = makeCache(graph, length: 8_192, value: 2)
    second.draftKeys = draftCaches(kind: 0)
    second.draftValues = draftCaches(kind: 1)
    second.draftData = (targets, 3, 8_000)
    contextCache.save(
      graph: graph, tokens: tokens, checkpointLength: 8_192, configuration: configuration,
      kvCache: second, hasher: &hasher)
    // Only a session that allocated drafter caches restores the drafter's state.
    for (count, drafting, restoresDrafter) in [
      (4_097, true, true), (4_097, false, false), (8_193, true, false),
    ] {
      var restored = makeCache(graph, length: 0, value: -5)
      if drafting {
        let empty = { () -> [DynamicGraph.Tensor<Float16>] in
          (0..<draft.layers).map { _ in
            graph.variable(
              Tensor<Float16>(
                Array(repeating: -1, count: cacheRows * keyValueWidth), .CPU,
                .WC(cacheRows, keyValueWidth)
              ).toGPU(0))
          }
        }
        restored.draftKeys = empty()
        restored.draftValues = empty()
      }
      var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
          kvCache: &restored, hasher: &restoredHasher), count - 1)
      guard restoresDrafter else {
        XCTAssertNil(restored.draftData)
        continue
      }
      let draftData = try XCTUnwrap(restored.draftData)
      XCTAssertEqual(draftData.rows, 3)
      XCTAssertEqual(draftData.first, 4_093)
      XCTAssertEqual(restored.draftCacheOrigin, 4_093 - window)
      XCTAssertEqual(restored.draftHistoryStart, 1_000)
      XCTAssertEqual(draftData.targets.toCPU().rawValue[2, width - 1], BFloat16(3 * width - 1))
      for (layer, (keys, values)) in zip(restored.draftKeys, restored.draftValues).enumerated() {
        let keyRows = keys.toCPU().rawValue
        let valueRows = values.toCPU().rawValue
        XCTAssertEqual(keyRows[0, 0], 10)
        XCTAssertEqual(keyRows[window - 1, 0], Float16((window - 1 + 10) % 1_024))
        XCTAssertEqual(keyRows[window - 1, 1], Float16(layer))
        XCTAssertEqual(keyRows[0, 2], 0)
        XCTAssertEqual(valueRows[0, 2], 1)
        XCTAssertEqual(keyRows[window, 0], -1)
      }
    }
    // Recreate an older snapshot with FP32 features. Include a value that rounds up in BF16
    // and one outside the FP16 range.
    let targetKey = sliceKeys(tokens, count: 1)[0] + "/dflash2/targets"
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    var features = Tensor<Float>(Array(repeating: 1.005, count: 3 * width), .CPU, .WC(3, width))
    features[2, width - 1] = 131_072
    try graph.openStore(storePath, flags: []) { store in
      XCTAssertEqual(store.read(targetKey, kind: .CPU)?.dataType, .BFloat16)
      store.write(targetKey, tensor: features)
    }.get()
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    first.draftData = nil
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: Array(tokens.prefix(4_097)), configuration: configuration,
        kvCache: &first, hasher: &restoredHasher), 4_096)
    let restored = try XCTUnwrap(first.draftData).targets.toCPU().rawValue
    XCTAssertEqual(restored[0, 0], BFloat16(features[0, 0]))
    XCTAssertEqual(restored[2, width - 1].floatValue, 131_072)
  }

  func testSuspensionsAreIsolatedByThread() {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = GLM5_3ContextCache(projectPath: directory.path, checkpointStride: 4096)
    cache.saveSuspension(Data([1, 2]), threadId: 1)
    cache.saveSuspension(Data([3]), threadId: 2)
    XCTAssertEqual(cache.loadSuspension(threadId: 1), Data([1, 2]))
    cache.removeSuspension(threadId: 1)
    XCTAssertNil(cache.loadSuspension(threadId: 1))
    XCTAssertEqual(cache.loadSuspension(threadId: 2), Data([3]))
  }

  // X runs to 16,384 tokens with checkpoints at 8,192 and 16,384. Y shares X's first 8,192 tokens,
  // resumes from X's first checkpoint and saves to 16,384. With X's first slice standing in for a
  // full cache, Y's save evicts all it can: X's tail goes whole, and X's first checkpoint loses
  // its KDA states but keeps what Y's slices extend.
  func testEvictionRemovesAndThinsTheSlicesTheCacheWrote() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let x = (0..<16_385).map(Int32.init)
    let y = Array(x.prefix(8_192)) + (8_192..<16_385).map { Int32($0 + 100_000) }
    let contextCache = GLM5_3ContextCache(projectPath: directory.path, checkpointStride: 8_192)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for length in [8_192, 16_384] {
      contextCache.save(
        graph: graph, tokens: x, checkpointLength: length, configuration: configuration,
        kvCache: makeCache(graph, length: length, value: 1), hasher: &hasher)
    }
    let xKeys = sliceKeys(x, count: 4)
    var entries = entries(storePath)
    XCTAssertEqual(xKeys.map { entries[$0]?.parentKey ?? "missing" }, [""] + xKeys.dropLast())
    // A slice records the bytes the cache wrote for it.
    let x1 = try XCTUnwrap(entries[xKeys[0]])
    let x2 = try XCTUnwrap(entries[xKeys[1]])
    XCTAssertEqual(x1.snapshotBytes, 0)
    XCTAssertEqual(tensorBytes(storePath, xKeys[0]), Int(x1.segmentBytes))
    // These caches have no drafter, whose state a checkpoint counts at its largest.
    XCTAssertGreaterThan(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes))
    XCTAssertLessThan(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes + x2.snapshotBytes))

    var restored = makeCache(graph, length: 0, value: -5)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: y, configuration: configuration, kvCache: &restored,
        hasher: &restoredHasher), 8_192)
    overfill(storePath, key: xKeys[0])
    contextCache.save(
      graph: graph, tokens: y, checkpointLength: 16_384, configuration: configuration,
      kvCache: makeCache(graph, length: 16_384, value: 2), hasher: &restoredHasher)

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
      restored = makeCache(graph, length: 0, value: -5)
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
      return "\(hash)/glm5_3"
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
