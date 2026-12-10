import Dflat
import Diffusion
import Foundation
import LLM
import NNC
import SQLiteDflat
import XCTest

final class Qwen3_5ContextCacheTests: XCTestCase {
  private let modelPath = "/models/qwen3_5-test.ckpt"
  // A linear-attention layer, then a full-attention layer.
  private let configuration = Qwen3_5ModelConfiguration(
    vocabularySize: 32, hiddenSize: 128, intermediateSize: 256, layers: 2,
    fullAttentionInterval: 2, attentionHeads: 2, keyValueHeads: 1,
    attentionHeadDim: 64, rotaryDim: 64, mropeSection: (11, 11, 10),
    ropeTheta: 10_000, linearNumKeyHeads: 1, linearNumValueHeads: 1,
    linearKeyHeadDim: 64, linearValueHeadDim: 64, linearConvKernel: 4)
  private let checkpointStride = 4

  /// The layers' caches, the linear-attention states then the keys and values, and the drafter's
  /// keys, values and last hidden state, all holding `value`.
  private func makeCaches(_ graph: DynamicGraph, value: Float)
    -> (kv: [DynamicGraph.AnyTensor], draft: [DynamicGraph.AnyTensor])
  {
    let capacity = 20
    let conv = graph.variable(
      .GPU(0), .NHWC(1, 3, 1, configuration.linearConvDim), of: FloatType.self)
    let recurrent = graph.variable(.GPU(0), .NHWC(1, 1, 64, 64), of: Float.self)
    let keys = graph.variable(.GPU(0), .NHWC(1, capacity, 1, 64), of: FloatType.self)
    let values = graph.variable(like: keys)
    let draftKeys = graph.variable(.GPU(0), .NHWC(1, capacity, 1, 64), of: BFloat16.self)
    let draftValues = graph.variable(like: draftKeys)
    let hidden = graph.variable(.GPU(0), .NC(1, 128), of: BFloat16.self)
    conv.full(value)
    recurrent.full(value)
    keys.full(value)
    values.full(value)
    draftKeys.full(value)
    draftValues.full(value)
    hidden.full(value)
    return ([conv, recurrent, keys, values], [draftKeys, draftValues, hidden])
  }

  // X saves a slice and its checkpoint every 4 tokens up to 16. Y shares X's first 8 tokens,
  // resumes from X's second slice and saves to 16. With X's first slice standing in for a cache
  // over its budget by three checkpoints and a slice, Y's last save thins the three checkpoints no
  // restore resumed from, X's first and third and Y's third, then removes X's last slice, the
  // coldest one nothing extends. A restore past X's third slice then resumes at X's second.
  func testEvictionThinsAndRemovesSlicesAndRestoresFromAnEarlierCheckpoint() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storePath = try XCTUnwrap(contextCacheStorePath(projectPath: directory.path))
    let graph = DynamicGraph()
    let x = (0..<17).map(Int32.init)
    let y = Array(x.prefix(8)) + (8..<17).map { Int32($0 + 100) }
    let contextCache = Qwen3_5ContextCache(
      projectPath: directory.path, checkpointStride: checkpointStride)
    let caches = makeCaches(graph, value: 1)
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    for length in [4, 8, 12, 16] {
      contextCache.save(
        graph: graph, tokens: x, checkpointLength: length, configuration: configuration,
        isMTPEnabled: true, kvCache: caches.kv, draftCache: caches.draft, hasher: &hasher)
    }
    let xKeys = sliceKeys(x, count: 4)
    var entries = entries(storePath)
    XCTAssertEqual(xKeys.map { entries[$0]?.parentKey ?? "missing" }, [""] + xKeys.dropLast())
    // A slice records the bytes the cache wrote for it.
    let x1 = try XCTUnwrap(entries[xKeys[0]])
    let (sliceBytes, checkpointBytes) = (Int(x1.segmentBytes), Int(x1.snapshotBytes))
    for key in xKeys {
      XCTAssertEqual(tensorBytes(storePath, key), sliceBytes + checkpointBytes)
    }

    var restored = makeCaches(graph, value: -1)
    var restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    var ropeDelta = 0
    XCTAssertEqual(
      contextCache.restore(
        graph: graph, tokens: y, configuration: configuration, isMTPEnabled: true,
        kvCache: &restored.kv, draftCache: &restored.draft, hasher: &restoredHasher,
        ropeDelta: &ropeDelta), 8)
    contextCache.save(
      graph: graph, tokens: y, checkpointLength: 12, configuration: configuration,
      isMTPEnabled: true, kvCache: caches.kv, draftCache: caches.draft, hasher: &restoredHasher)
    // X's first slice takes the cache three checkpoints and a slice over the limit. Besides it, the
    // cache holds X's first checkpoint, and a slice and checkpoint each for X's other three slices,
    // Y's third and the slice Y saves next. The tests run on a Mac, where the limit is 32 GiB if
    // that is more than one full context.
    let limit = max(
      Qwen3_5TextGenerator.maximumContextLength / checkpointStride * (sliceBytes + checkpointBytes),
      32 << 30)
    setSegmentBytes(
      storePath, key: xKeys[0],
      to: limit + 4 * checkpointBytes + sliceBytes - checkpointBytes
        - 5 * (sliceBytes + checkpointBytes))
    contextCache.save(
      graph: graph, tokens: y, checkpointLength: 16, configuration: configuration,
      isMTPEnabled: true, kvCache: caches.kv, draftCache: caches.draft, hasher: &restoredHasher)

    let yKeys = sliceKeys(y, count: 4)
    entries = self.entries(storePath)
    XCTAssertEqual(Set(entries.keys), Set(xKeys.prefix(3) + yKeys.suffix(2)))
    XCTAssertEqual(entries[yKeys[2]]?.parentKey, xKeys[1])
    for key in [xKeys[0], xKeys[2], yKeys[2]] {
      XCTAssertEqual(entries[key]?.snapshotBytes, 0)
      XCTAssertEqual(tensorBytes(storePath, key), sliceBytes)
    }
    for key in [xKeys[1], yKeys[3]] {
      XCTAssertEqual(entries[key]?.snapshotBytes, Int64(checkpointBytes))
      XCTAssertEqual(tensorBytes(storePath, key), sliceBytes + checkpointBytes)
    }
    XCTAssertEqual(tensorBytes(storePath, xKeys[3]), 0)
    // X and a prompt that leaves it after its third slice resume at its second, and Y at its own.
    let w = Array(x.prefix(12)) + (12..<17).map { Int32($0 + 200) }
    for (tokens, expected) in [(x, 8), (w, 8), (y, 16)] {
      restored = makeCaches(graph, value: -1)
      restoredHasher = ContextCachePrefixHasher(modelFilePath: modelPath)
      XCTAssertEqual(
        contextCache.restore(
          graph: graph, tokens: tokens, configuration: configuration, isMTPEnabled: true,
          kvCache: &restored.kv, draftCache: &restored.draft, hasher: &restoredHasher,
          ropeDelta: &ropeDelta), expected)
      XCTAssertEqual(restoredHasher.hashedTokenCount, expected)
    }
    graph.joined()
    XCTAssertEqual(restored.kv[0].as(of: FloatType.self).toCPU().rawValue[0, 0, 0, 0], 1)
  }

  /// The keys of the first `count` slices of `tokens`, as the cache names them.
  private func sliceKeys(_ tokens: [Int32], count: Int) -> [String] {
    var hasher = ContextCachePrefixHasher(modelFilePath: modelPath)
    return (1...count).map { hasher.hash(tokens: tokens, to: $0 * checkpointStride) }
  }

  private func entries(_ storePath: String) -> [String: ContextCacheEntry] {
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    defer { workspace.shutdown(flags: [], completion: nil) }
    return Dictionary(
      workspace.fetch(for: ContextCacheEntry.self).all().map { ($0.key, $0) },
      uniquingKeysWith: { $1 })
  }

  private func setSegmentBytes(_ storePath: String, key: String, to bytes: Int) {
    let workspace = SQLiteWorkspace(
      filePath: storePath, fileProtectionLevel: .noProtection, writeConcurrency: .serial)
    workspace.performChanges([ContextCacheEntry.self]) { transactionContext in
      guard
        let entry = workspace.fetch(for: ContextCacheEntry.self).where(
          ContextCacheEntry.key == key
        ).first, let request = ContextCacheEntryChangeRequest.changeRequest(entry)
      else { return }
      request.segmentBytes = Int64(bytes)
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
