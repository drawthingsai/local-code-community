import Foundation
import LLM
import NNC
import ProjectHistoryManager

extension Mistral5ModelConfiguration {
  var contextCacheNamespace: String { self == .nano ? "mistral5nano" : "mistral5flash" }
}

/// Stores append-only KV and indexer rows in 4,096-token slices.
///
/// Each checkpoint also stores the convolution rows and FP32 DeltaProduct matrices.
public final class Mistral5ContextCache: ContextCache {
  static let checkpointStorageStride = 4_096
  /// Tokens between checkpoints, a positive multiple of 4,096.
  public let checkpointStride: Int
  private let storePath: String?
  private let isReadOnly: Bool
  private let maximumRestoredTokenLength: Int
  /// Tokens restored on the last attempt, or nil before the first attempt.
  public private(set) var restoredTokenLength: Int?

  /// Uses the project's cache store, or disables persistence when the path is nil.
  public init(projectPath: String?, checkpointStride: Int) {
    precondition(
      checkpointStride > 0 && checkpointStride.isMultiple(of: Self.checkpointStorageStride))
    self.checkpointStride = checkpointStride
    storePath = contextCacheStorePath(projectPath: projectPath)
    isReadOnly = false
    maximumRestoredTokenLength = .max
  }

  /// Uses an explicit store with a limit on the prefix length that can be restored.
  ///
  /// Read-only access skips both checkpoint writes and eviction bookkeeping.
  public init(
    storePath: String, checkpointStride: Int, isReadOnly: Bool, maximumRestoredTokenLength: Int
  ) {
    precondition(
      checkpointStride > 0 && checkpointStride.isMultiple(of: Self.checkpointStorageStride))
    self.checkpointStride = checkpointStride
    self.storePath = storePath
    self.isReadOnly = isReadOnly
    self.maximumRestoredTokenLength = maximumRestoredTokenLength
  }

  func saveSuspension(_ data: Data, threadId: Int64) {
    guard let storePath else { return }
    var tensor = Tensor<UInt8>(.CPU, .C(data.count))
    tensor.withUnsafeMutableBytes { destination in
      data.withUnsafeBytes { destination.copyMemory(from: $0) }
    }
    DynamicGraph().openStore(storePath, flags: []) { store in
      store.withTransaction {
        store.write("suspension/\(threadId)/state", tensor: tensor)
      }
    }
  }

  func loadSuspension(threadId: Int64) -> Data? {
    guard let storePath, FileManager.default.fileExists(atPath: storePath) else { return nil }
    let result = DynamicGraph().openStore(storePath, flags: .readOnly) { store -> Data? in
      guard let stored = store.read("suspension/\(threadId)/state", kind: .CPU) else {
        return nil
      }
      return Tensor<UInt8>(stored).withUnsafeBytes { Data($0) }
    }
    guard case .success(let data) = result else { return nil }
    return data
  }

  func removeSuspension(threadId: Int64) {
    guard let storePath else { return }
    removeContextCacheSuspension(storePath: storePath, threadId: threadId)
  }

  /// Restores the latest complete checkpoint, leaving at least one prompt token to evaluate.
  ///
  /// An incomplete slice breaks the prefix. A missing checkpoint still allows
  /// a restore from an earlier snapshot.
  func restore(
    graph: DynamicGraph, tokens: [Int32], kvCache: inout Mistral5TextGenerator.KVCache,
    hasher: inout ContextCachePrefixHasher, embeddingSpans: [EmbedSpan] = []
  ) {
    restoredTokenLength = 0
    let stride = Self.checkpointStorageStride
    guard let storePath, kvCache.indexed, kvCache.tokenLength == 0,
      tokens.count > stride, kvCache.capacity >= tokens.count, maximumRestoredTokenLength >= stride,
      FileManager.default.fileExists(atPath: storePath)
    else { return }
    var manager: Mistral5ContextCacheEvictionManager?
    defer { manager?.joined() }
    let _ = graph.openStore(storePath, flags: .readOnly) { store in
      let limit = min(tokens.count - 1, maximumRestoredTokenLength)
      var prefix = hasher
      var keys = [String]()
      var snapshot: (length: Int, key: String, prefix: ContextCachePrefixHasher)?
      for end in Swift.stride(from: stride, through: limit, by: stride) {
        let hash: String = prefix.hash(tokens: tokens, to: end, embeddingSpans: embeddingSpans)
        let key = "\(hash)/\(kvCache.configuration.contextCacheNamespace)"
        var slices = [Tensor<Float16>]()
        for i in kvCache.attention.indices {
          let width = kvCache.attention[i].shape[3]
          guard let tensor = store.read("\(key)/attention/\(i)", kind: .CPU),
            tensor.dataType == .Float16, Array(tensor.shape) == [1, stride, 1, width]
          else { break }
          slices.append(Tensor<Float16>(tensor))
        }
        guard slices.count == kvCache.attention.count else { break }
        for (i, slice) in slices.enumerated() {
          kvCache.attention[i][0..<1, (end - stride)..<end, 0..<1, 0..<slice.shape[3]] =
            graph.variable(slice.toGPU(0))
        }
        keys.append(key)
        if let marker = store.read("\(key)/snapshot", kind: .CPU), marker.dataType == .Int32,
          Array(marker.shape) == [1], Tensor<Int32>(marker)[0] == Int32(end)
        {
          snapshot = (end, key, prefix)
        }
      }
      guard let snapshot else { return }
      var states = [(Tensor<Float16>, Tensor<Float>)]()
      for (i, state) in kvCache.current.enumerated() {
        guard let conv = store.read("\(snapshot.key)/conv/\(i)", kind: .CPU),
          conv.dataType == .Float16, conv.shape == state.conv.shape,
          let recurrent = store.read("\(snapshot.key)/recurrent/\(i)", kind: .CPU),
          recurrent.dataType == .Float32, recurrent.shape == state.recurrent.shape
        else { return }
        states.append((Tensor<Float16>(conv), Tensor<Float>(recurrent)))
      }
      kvCache.current = states.map {
        .init(conv: graph.variable($0.0.toGPU(0)), recurrent: graph.variable($0.1.toGPU(0)))
      }
      kvCache.tokenLength = snapshot.length
      hasher = snapshot.prefix
      restoredTokenLength = snapshot.length
      if !isReadOnly {
        manager = Mistral5ContextCacheEvictionManager(
          storePath: storePath, configuration: kvCache.configuration,
          checkpointStride: checkpointStride)
        manager?.restore(
          store: store, context: .init(keys: Array(keys.prefix(snapshot.length / stride))))
      }
    }
  }

  func save(
    graph: DynamicGraph, tokens: [Int32],
    kvCache: Mistral5TextGenerator.KVCache,
    hasher: inout ContextCachePrefixHasher, embeddingSpans: [EmbedSpan] = []
  ) {
    let end = kvCache.tokenLength
    let stride = Self.checkpointStorageStride
    guard !isReadOnly, let storePath, kvCache.indexed, end > 0, end <= tokens.count,
      end.isMultiple(of: checkpointStride), hasher.hashedTokenCount.isMultiple(of: stride),
      hasher.hashedTokenCount < end
    else { return }
    var prefix = hasher
    let first = prefix.hashedTokenCount + stride
    var context = Mistral5ContextCacheEvictionManager.Context()
    if prefix.hashedTokenCount > 0 {
      let hash: String = prefix.hash(
        tokens: tokens, to: prefix.hashedTokenCount, embeddingSpans: embeddingSpans)
      context.parentKey = "\(hash)/\(kvCache.configuration.contextCacheNamespace)"
    }
    graph.joined()
    var manager: Mistral5ContextCacheEvictionManager?
    defer { manager?.joined() }
    let result = try? graph.openStore(storePath, flags: []) { store in
      let existing = Set(store.keys)
      try store.withTransaction {
        for position in Swift.stride(from: first, through: end, by: stride) {
          let hash: String = prefix.hash(
            tokens: tokens, to: position, embeddingSpans: embeddingSpans)
          let key = "\(hash)/\(kvCache.configuration.contextCacheNamespace)"
          context.keys.append(key)
          for (i, rows) in kvCache.attention.enumerated() {
            let name = "\(key)/attention/\(i)"
            guard !existing.contains(name) else { continue }
            let width = rows.shape[3]
            let slice = rows.reshaped(
              .NHWC(1, stride, 1, width), offset: [0, position - stride, 0, 0],
              strides: [kvCache.capacity * width, width, width, 1]
            ).toCPU()
            graph.joined()
            try store.write(name, tensor: slice.rawValue, strict: true)
          }
        }
        guard let key = context.keys.last else { return }
        for (i, state) in kvCache.current.enumerated() {
          let conv = state.conv.toCPU()
          let recurrent = state.recurrent.toCPU()
          graph.joined()
          try store.write("\(key)/conv/\(i)", tensor: conv.rawValue, strict: true)
          try store.write("\(key)/recurrent/\(i)", tensor: recurrent.rawValue, strict: true)
        }
        try store.write(
          "\(key)/snapshot", tensor: Tensor<Int32>([Int32(end)], .CPU, .C(1)), strict: true)
      }
      manager = Mistral5ContextCacheEvictionManager(
        storePath: storePath, configuration: kvCache.configuration,
        checkpointStride: checkpointStride)
      manager?.save(store: store, context: context)
    }
    if case .success? = result { hasher = prefix }
  }
}
