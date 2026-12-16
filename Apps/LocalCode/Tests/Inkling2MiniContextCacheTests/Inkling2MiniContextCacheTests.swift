import DataModels
import Dflat
import Foundation
import LLM
import NNC
import SQLiteDflat
import XCTest

final class Inkling2MiniContextCacheTests: XCTestCase {
  private let modelPath = "/models/inkling_2_mini-test.ckpt"
  private let slidingCapacity = 32
  // Layers 0-5, then three passes over layers 6-17: 42 layer applications, every sixth of them
  // full attention.
  private var configuration: Inkling2MiniConfiguration {
    var configuration = Inkling2MiniConfiguration.inkling2Mini
    configuration.layers = 18
    configuration.keyValueHeads = 1
    configuration.headDim = 2
    configuration.hiddenSize = 4
    configuration.slidingWindow = 8
    return configuration
  }

  // Full-attention keys hold `value` and values `value + 0.5`. Row r of a sliding-window cache
  // holds r + 100 * value in its keys and its values hold `value + 0.5`, with 20 rows in use.
  // Convolution row buffer i holds value + i.
  private func makeCache(_ graph: DynamicGraph, length: Int, value: Float)
    -> Inkling2MiniTextGenerator.KVCache
  {
    var cache = Inkling2MiniTextGenerator.KVCache()
    Inkling2MiniTextGenerator.resizeCaches(
      graph: graph, kvCache: &cache, cacheCapacity: 20_480, slidingCapacity: slidingCapacity,
      configuration: configuration)
    for (index, layer) in cache.layers.enumerated() {
      layer.values.full(value + 0.5)
      if configuration.isFullAttention(application: index) {
        layer.keys.full(value)
      } else {
        var keys = layer.keys
        let rows = (0..<slidingCapacity).flatMap {
          [Float16](repeating: Float16(Float($0) + 100 * value), count: 2)
        }
        keys[0..<1, 0..<slidingCapacity, 0..<1, 0..<2] = graph.variable(
          Tensor<Float16>(rows, .CPU, .NHWC(1, slidingCapacity, 1, 2)).toGPU(0))
      }
      for (bufferIndex, rows) in layer.convolutionRows.enumerated() {
        if bufferIndex % 4 < 2 {
          rows.as(of: Float16.self).full(value + Float(bufferIndex))
        } else {
          rows.as(of: Float.self).full(value + Float(bufferIndex))
        }
      }
    }
    cache.tokenLength = length
    cache.slidingTokenLength = 20
    return cache
  }

  func testMinimalAlwaysStreamsWithSmallestPlan() {
    XCTAssertEqual(
      Inkling2MiniTextGenerator.streamingExpertResidentSlots(for: .minimal),
      Inkling2MiniTextGenerator.expertResidentSlotsAt2_3GiB)
    let minimal = Inkling2MiniTextGenerator(
      filePath: modelPath, chunkedPrefillMaxLength: 2_048, weightsStreaming: .minimal)
    XCTAssertEqual(minimal.chunkedPrefillMaxLength, 1_024)
    XCTAssertEqual(minimal.residentWeightsSize, 3 * 1_024 * 1_024 * 1_024)
    let numeric = Inkling2MiniTextGenerator(
      filePath: modelPath, chunkedPrefillMaxLength: 2_048, weightsStreaming: ._8GiB)
    XCTAssertEqual(numeric.chunkedPrefillMaxLength, 2_048)
  }

  func testInklingSmallMinimalUsesEightGiBTier() {
    let minimal = DeviceCapability.WeightsStreaming.minimal
    XCTAssertEqual(minimal.residentTierForInkling2Small(availableMemory: .max, draft: true), ._8GiB)
    XCTAssertEqual(
      minimal.residentSizeForInkling2Small(draft: false),
      DeviceCapability.WeightsStreaming._8GiB.residentSizeForInkling2Small(draft: false))
  }

  func testCheckpointsShareSlicesAndRestoreLatestSnapshot() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<16_385).map(Int32.init)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for (length, stride, value) in [(4096, 4096, Float(1)), (8192, 8192, 2), (16384, 8192, 3)] {
      Inkling2MiniContextCache(projectPath: directory.path, checkpointStride: stride).save(
        graph: graph, tokens: tokens, checkpointLength: length, configuration: configuration,
        kvCache: makeCache(graph, length: length, value: value), hasher: &hasher)
    }
    XCTAssertEqual(hasher.hashedTokenCount, 16_384)
    let context = Inkling2MiniContextCache(projectPath: directory.path, checkpointStride: 4096)
    func restore(_ count: Int) -> (length: Int, cache: Inkling2MiniTextGenerator.KVCache) {
      var cache = makeCache(graph, length: 0, value: -5)
      var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      let length = context.restore(
        graph: graph, tokens: Array(tokens.prefix(count)), configuration: configuration,
        kvCache: &cache, hasher: &restoredHasher)
      graph.joined()
      XCTAssertEqual(restoredHasher.hashedTokenCount, length)
      XCTAssertEqual(context.restoredTokenLength, length)
      return (length, cache)
    }
    for (count, expected, value) in [
      (16385, 16384, Float(3)), (14000, 8192, 2), (8192, 4096, 1), (4096, 0, -5),
    ] {
      let (length, cache) = restore(count)
      XCTAssertEqual(length, expected)
      XCTAssertEqual(cache.tokenLength, expected)
      XCTAssertEqual(cache.slidingTokenLength, expected > 0 ? 7 : 20)
      // The window was the 7 rows before the 20th, and it restores to the start.
      let window = cache.layers[0].keys.toCPU().rawValue
      XCTAssertEqual(window[0, 0, 0, 0], Float16(expected > 0 ? 13 + 100 * value : -500))
      XCTAssertEqual(window[0, 6, 0, 1], Float16(expected > 0 ? 19 + 100 * value : -494))
      XCTAssertEqual(window[0, 7, 0, 0], -493)
      XCTAssertEqual(cache.layers[4].values.toCPU().rawValue[0, 3, 0, 0], Float16(value + 0.5))
      XCTAssertEqual(
        cache.layers[2].convolutionRows[1].as(of: Float16.self).toCPU().rawValue[0, 2, 0, 0],
        Float16(value + 1))
      XCTAssertEqual(
        cache.layers[2].convolutionRows[3].as(of: Float.self).toCPU().rawValue[0, 2, 0, 3],
        value + 3)
      // The buffers the next rows go to are not part of a snapshot.
      XCTAssertEqual(
        cache.layers[2].convolutionRows[4].as(of: Float16.self).toCPU().rawValue[0, 0, 0, 0],
        -1)
      if expected > 0 {
        let keys = cache.layers[5].keys.toCPU().rawValue
        XCTAssertEqual(keys[0, 4095, 0, 0], 1)
        if expected >= 8192 { XCTAssertEqual(keys[0, 8191, 0, 1], 2) }
        XCTAssertEqual(keys[0, expected - 1, 0, 0], Float16(value))
        XCTAssertEqual(
          cache.layers[5].values.toCPU().rawValue[0, expected - 1, 0, 0], Float16(value + 0.5))
        // Layer 17's third pass has slices of its own.
        XCTAssertEqual(
          cache.layers[41].keys.toCPU().rawValue[0, expected - 1, 0, 1], Float16(value))
      }
      // Layer 8's second pass has its own window and convolution rows.
      XCTAssertEqual(
        cache.layers[20].keys.toCPU().rawValue[0, 0, 0, 0],
        Float16(expected > 0 ? 13 + 100 * value : -500))
      XCTAssertEqual(
        cache.layers[20].convolutionRows[2].as(of: Float.self).toCPU().rawValue[0, 1, 0, 2],
        value + 2)
    }
    // A snapshot without its completion marker, or missing a state, is not restored.
    var keyHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    let latest: String = keyHasher.hash(tokens: tokens, to: 16_384)
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    _ = graph.openStore(storePath, flags: []) { store in
      store.remove("\(latest)/inkling2_mini/snapshot")
    }
    XCTAssertEqual(restore(16385).length, 8192)
    keyHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    let previous: String = keyHasher.hash(tokens: tokens, to: 8192)
    _ = graph.openStore(storePath, flags: []) { store in
      store.remove("\(previous)/inkling2_mini/window/values/3")
    }
    let (length, cache) = restore(16385)
    XCTAssertEqual(length, 0)
    XCTAssertEqual(cache.tokenLength, 0)
    XCTAssertEqual(cache.slidingTokenLength, 20)
  }

  func testSpeedStoreRestoresUpToItsLimitAndSavesOnlyWhenWritable() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = directory.appendingPathComponent("speed_context_cache.sqlite3").path
    let graph = DynamicGraph()
    let tokens = (0..<12_289).map(Int32.init)
    func save(_ length: Int, isReadOnly: Bool) {
      var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      Inkling2MiniContextCache(
        storePath: storePath, checkpointStride: 4096, isReadOnly: isReadOnly,
        maximumRestoredTokenLength: .max
      ).save(
        graph: graph, tokens: tokens, checkpointLength: length, configuration: configuration,
        kvCache: makeCache(graph, length: length, value: 1), hasher: &hasher)
    }
    func restore(limit: Int) -> Int {
      var cache = makeCache(graph, length: 0, value: -5)
      var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      return Inkling2MiniContextCache(
        storePath: storePath, checkpointStride: 4096, isReadOnly: true,
        maximumRestoredTokenLength: limit
      ).restore(
        graph: graph, tokens: tokens, configuration: configuration, kvCache: &cache,
        hasher: &hasher)
    }
    // A read-only cache saves nothing.
    save(4096, isReadOnly: true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: storePath))
    for length in [4096, 8192, 12_288] {
      save(length, isReadOnly: false)
    }
    // Restoring stops at the latest checkpoint within the limit.
    XCTAssertEqual(restore(limit: .max), 12_288)
    XCTAssertEqual(restore(limit: 8192), 8192)
    XCTAssertEqual(restore(limit: 8191), 4096)
    XCTAssertEqual(restore(limit: 0), 0)
  }

  func testSaveNeedsTheCheckpointAndAFullWindow() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let graph = DynamicGraph()
    let tokens = (0..<8_193).map(Int32.init)
    let context = Inkling2MiniContextCache(projectPath: directory.path, checkpointStride: 4096)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    var cache = makeCache(graph, length: 4100, value: 1)
    context.save(
      graph: graph, tokens: tokens, checkpointLength: 4096, configuration: configuration,
      kvCache: cache, hasher: &hasher)
    cache = makeCache(graph, length: 4096, value: 1)
    cache.slidingTokenLength = 6
    context.save(
      graph: graph, tokens: tokens, checkpointLength: 4096, configuration: configuration,
      kvCache: cache, hasher: &hasher)
    XCTAssertEqual(hasher.hashedTokenCount, 0)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent(".localc/context_cache.sqlite3").path))
  }

  // X runs to 16,384 tokens with checkpoints at 8,192 and 16,384. Y shares X's first 8,192 tokens,
  // resumes from X's first checkpoint and saves to 16,384. With X's first slice standing in for a
  // full cache, Y's save evicts all it can: X's tail goes whole, and X's first checkpoint loses
  // its sliding windows and convolution rows but keeps what Y's slices extend.
  func testEvictionRemovesAndThinsTheSlicesTheCacheWrote() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let x = (0..<16_385).map(Int32.init)
    let y = Array(x.prefix(8_192)) + (8_192..<16_385).map { Int32($0 + 100_000) }
    let contextCache = Inkling2MiniContextCache(
      projectPath: directory.path, checkpointStride: 8_192)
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
    XCTAssertEqual(tensorBytes(storePath, xKeys[1]), Int(x2.segmentBytes + x2.snapshotBytes))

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
      return "\(hash)/inkling2_mini"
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
