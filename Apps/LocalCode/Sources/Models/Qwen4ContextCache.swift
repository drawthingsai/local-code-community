import Foundation
import LLM
import NNC
import ProjectHistoryManager

/// QSA layers store their key/value, indexer and pooled rows in fixed 512-token slices, which
/// every checkpoint stride shares. Gated DeltaNet states and the PLE convolution rows cannot be
/// rewound, so each checkpoint also stores a snapshot of them with the cache's rotary position
/// delta, and a restore resumes at the latest checkpoint that has one.
public final class Qwen4ContextCache: ContextCache {
  // A multiple of the indexer's 4-token pools, so each slice holds whole pools.
  static let checkpointStorageStride = 512
  /// The periodic snapshot interval during decode. Prefill can use a multiple of this interval.
  /// Both also save a snapshot at the last complete slice.
  public let checkpointStride: Int
  private let storePath: String?
  // Model Speed restores without saving, so checkpoint writes stay out of its timings.
  private let isReadOnly: Bool
  var canSave: Bool { storePath != nil && !isReadOnly }
  private let maximumRestoredTokenLength: Int
  /// How many tokens the latest restore brought back, or nil before any restore.
  public private(set) var restoredTokenLength: Int?

  public init(projectPath: String?, checkpointStride: Int) {
    precondition(
      checkpointStride > 0 && checkpointStride.isMultiple(of: Self.checkpointStorageStride))
    self.checkpointStride = checkpointStride
    storePath = contextCacheStorePath(projectPath: projectPath)
    isReadOnly = false
    maximumRestoredTokenLength = .max
  }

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

  func restore(
    graph: DynamicGraph, tokens: [Int32], configuration: Qwen4ModelConfiguration,
    kvCache: inout Qwen4TextGenerator.KVCache, hasher: inout ContextCachePrefixHasher,
    embeddingSpans: [EmbedSpan] = []
  ) -> Int {
    restoredTokenLength = 0
    let stride = Self.checkpointStorageStride
    guard let storePath, FileManager.default.fileExists(atPath: storePath),
      tokens.count > stride, kvCache.capacity >= tokens.count
    else { return 0 }
    let heads = configuration.keyValueHeads
    let width = 2 * configuration.headDim
    let indexerWidth = configuration.indexerHeadDim
    let poolRows = stride / configuration.indexerPool
    let attentionLayers = (0..<configuration.layers).filter {
      !configuration.isLinearAttentionLayer($0)
    }
    var evictionManager: Qwen4ContextCacheEvictionManager? = nil
    let result = graph.openStore(storePath, flags: .readOnly) { store -> Int in
      // At least one token stays to prefill, for the logits of the next.
      let lastSegmentEnd =
        (min(tokens.count - 1, maximumRestoredTokenLength) / stride) * stride
      var segmentHasher = hasher
      var snapshots = [(end: Int, key: String, hasher: ContextCachePrefixHasher)]()
      var sliceKeys = [String]()
      // Keep the CPU slices alive for streamed uploads. Wait once per checkpoint interval.
      var uploads = [Tensor<Float16>]()
      for segmentEnd in Swift.stride(from: stride, through: lastSegmentEnd, by: stride) {
        let hash: String = segmentHasher.hash(
          tokens: tokens, to: segmentEnd, embeddingSpans: embeddingSpans)
        let key = "\(hash)/\(stride)/qwen4"
        sliceKeys.append(key)
        var slices = [
          (keyValues: Tensor<Float16>, indexer: Tensor<Float16>, pooled: Tensor<Float16>)
        ]()
        for layer in attentionLayers {
          guard let keyValues = store.read("\(key)/kv/\(layer)", kind: .CPU),
            keyValues.dataType == .Float16, Array(keyValues.shape) == [1, stride, heads, width],
            let indexer = store.read("\(key)/indexer/\(layer)", kind: .CPU),
            indexer.dataType == .Float16, Array(indexer.shape) == [1, stride, 1, indexerWidth],
            let pooled = store.read("\(key)/pooled/\(layer)", kind: .CPU),
            pooled.dataType == .Float16, Array(pooled.shape) == [poolRows, indexerWidth]
          else { break }
          slices.append(
            (Tensor<Float16>(keyValues), Tensor<Float16>(indexer), Tensor<Float16>(pooled)))
        }
        guard slices.count == attentionLayers.count else { break }
        let start = segmentEnd - stride
        for (layer, slice) in zip(attentionLayers, slices) {
          uploads.append(contentsOf: [slice.keyValues, slice.indexer, slice.pooled])
          var keyValues = kvCache.layers[layer].keyValues!
          keyValues[0..<1, start..<segmentEnd, 0..<heads, 0..<width] =
            graph.variable(slice.keyValues).toGPU(0)
          var indexer = kvCache.layers[layer].indexer!
          indexer[0..<1, start..<segmentEnd, 0..<1, 0..<indexerWidth] =
            graph.variable(slice.indexer).toGPU(0)
          var pooled = kvCache.layers[layer].pooled!
          pooled[
            (start / configuration.indexerPool)..<(segmentEnd / configuration.indexerPool),
            0..<indexerWidth] = graph.variable(slice.pooled).toGPU(0)
        }
        if segmentEnd.isMultiple(of: checkpointStride) {
          graph.joined()
          uploads.removeAll(keepingCapacity: true)
        }
        if let marker = store.read("\(key)/snapshot", kind: .CPU), marker.dataType == .Int32,
          Array(marker.shape) == [1], Tensor<Int32>(marker)[0] == Int32(segmentEnd)
        {
          snapshots.append((segmentEnd, key, segmentHasher))
        }
      }
      if !uploads.isEmpty { withExtendedLifetime(uploads) { graph.joined() } }
      let convShape = [1, configuration.linearConvKernel - 1, 1, configuration.linearConvDim]
      let recurrentShape = [
        1, configuration.linearValueHeads, configuration.linearHeadDim, configuration.linearHeadDim,
      ]
      let pleShape = [1, configuration.pleConvTaps - 1, 1, configuration.hcHiddenSize]
      let scaleShape = [1, configuration.linearValueHeads, configuration.linearHeadDim, 1]
      var states = [
        (layer: Int, conv: Tensor<Float16>, values: Tensor<Float16>, scales: Tensor<Float>)
      ]()
      // The latest snapshot whose states are numbers. GPU work that was dropped, as in a GPU
      // restart, leaves NaN in a Gated DeltaNet state for good, so a snapshot with one is passed
      // over for the one before it. The saves that follow replace the slices after that.
      var latestSnapshot: (end: Int, key: String, hasher: ContextCachePrefixHasher)?
      candidates: while let snapshot = snapshots.popLast() {
        states.removeAll()
        for layer in 0..<configuration.layers where configuration.isLinearAttentionLayer(layer) {
          guard let conv = store.read("\(snapshot.key)/conv/\(layer)", kind: .CPU),
            conv.dataType == .Float16, Array(conv.shape) == convShape,
            let recurrent = store.read("\(snapshot.key)/recurrent/\(layer)", kind: .CPU),
            recurrent.dataType == .Float16, Array(recurrent.shape) == recurrentShape,
            let scale = store.read("\(snapshot.key)/recurrent_scale/\(layer)", kind: .CPU),
            scale.dataType == .Float32, Array(scale.shape) == scaleShape
          else { continue candidates }
          let values = Tensor<Float16>(recurrent)
          guard Self.isFinite(values) else { continue candidates }
          states.append((layer, Tensor<Float16>(conv), values, Tensor<Float>(scale)))
        }
        latestSnapshot = snapshot
        break
      }
      guard let snapshot = latestSnapshot else { return 0 }
      guard let ple = store.read("\(snapshot.key)/ple", kind: .CPU), ple.dataType == .Float16,
        Array(ple.shape) == pleShape,
        let ropeDelta = store.read("\(snapshot.key)/rope_delta", kind: .CPU),
        ropeDelta.dataType == .Int32, Array(ropeDelta.shape) == [1]
      else { return 0 }
      for state in states {
        let values = graph.variable(state.values).toGPU(0)
        let scales = graph.variable(state.scales).toGPU(0)
        kvCache.layers[state.layer].convStates[0] = graph.variable(state.conv).toGPU(0)
        kvCache.layers[state.layer].recurrentStates[0] = DynamicGraph.Tensor<Float>(from: values)
          .* scales
      }
      kvCache.layers[configuration.pleLayer].pleStates[0] = graph.variable(Tensor<Float16>(ple))
        .toGPU(0)
      // Keep the CPU inputs alive until all layers have been uploaded.
      withExtendedLifetime((states, ple)) { graph.joined() }
      // Model Speed reads a store of its own and records nothing in it.
      if !isReadOnly {
        let manager = Qwen4ContextCacheEvictionManager(
          storePath: storePath, configuration: configuration, checkpointStride: checkpointStride)
        manager.restore(
          store: store,
          context: Qwen4ContextCacheEvictionManager.Context(
            keys: Array(sliceKeys.prefix(snapshot.end / stride))))
        evictionManager = manager
      }
      kvCache.tokenLength = snapshot.end
      kvCache.ropeDelta = Int(Tensor<Int32>(ropeDelta)[0])
      // A checkpoint ends on a whole pool.
      kvCache.openGroupPosition = nil
      hasher = snapshot.hasher
      return snapshot.end
    }
    evictionManager?.joined()
    switch result {
    case .success(let restoredLength):
      restoredTokenLength = restoredLength
      return restoredLength
    case .failure:
      return 0
    }
  }

  private enum SaveError: Error {
    case nonFiniteState
  }

  /// Saves every slice up to `checkpointLength` not saved yet, then the snapshot there. The cache
  /// held `startLength` tokens when the call that saves began. A slice that ends by the last
  /// checkpoint at or before that stays as the store has it. A later one holds rows no save has
  /// covered, and replaces the store's, which may come from a checkpoint no restore has checked.
  func save(
    graph: DynamicGraph, tokens: [Int32], checkpointLength: Int, startLength: Int,
    configuration: Qwen4ModelConfiguration, kvCache: Qwen4TextGenerator.KVCache,
    hasher: inout ContextCachePrefixHasher, embeddingSpans: [EmbedSpan] = []
  ) {
    let stride = Self.checkpointStorageStride
    guard !isReadOnly, let storePath, checkpointLength > 0,
      checkpointLength.isMultiple(of: stride), checkpointLength <= tokens.count,
      checkpointLength == kvCache.tokenLength,
      hasher.hashedTokenCount.isMultiple(of: stride),
      hasher.hashedTokenCount <= checkpointLength
    else { return }
    let heads = configuration.keyValueHeads
    let width = 2 * configuration.headDim
    let indexerWidth = configuration.indexerHeadDim
    let capacity = kvCache.capacity
    var nextHasher = hasher
    let firstSliceEnd = nextHasher.hashedTokenCount + stride
    // The slice the last save or restore ended at, which this save extends.
    var context = Qwen4ContextCacheEvictionManager.Context()
    if nextHasher.hashedTokenCount > 0 {
      let hash: String = nextHasher.hash(
        tokens: tokens, to: nextHasher.hashedTokenCount, embeddingSpans: embeddingSpans)
      context.parentKey = "\(hash)/\(stride)/qwen4"
    }
    var evictionManager: Qwen4ContextCacheEvictionManager? = nil
    // A state that is not finite throws, and the store keeps nothing of this checkpoint.
    let result = try? graph.openStore(storePath, flags: []) { store in
      let existing = firstSliceEnd <= startLength ? Set(store.keys) : []
      // Keep the live matrices in FP32. Scale the disk copy with one FP32
      // scale per row. Multiplication broadcasts the reciprocal over the row's last dimension.
      var states = [
        (
          layer: Int, conv: DynamicGraph.Tensor<Float16>,
          values: DynamicGraph.Tensor<Float16>, scales: DynamicGraph.Tensor<Float>
        )
      ]()
      for (i, layer) in kvCache.layers.enumerated() where !layer.convStates.isEmpty {
        let recurrent = layer.recurrentStates[0]
        let scales = (Functional.abs(recurrent).reduced(.max, axis: [3]) / 32_768)
          .clamped(Float(1e-30)...)
        let values = DynamicGraph.Tensor<Float16>(from: recurrent .* Functional.reciprocal(scales))
        states.append((i, layer.convStates[0].toCPU(), values.toCPU(), scales.toCPU()))
      }
      let ple = kvCache.layers[configuration.pleLayer].pleStates[0].toCPU()
      graph.joined()
      try store.withTransaction {
        var checkpointHasher = nextHasher
        // A live continuation may have saved a turn boundary after the periodic checkpoint.
        var rewriteAfter = startLength / checkpointStride * checkpointStride
        let lastSlice = min(startLength, checkpointLength) / stride * stride
        if lastSlice > rewriteAfter, lastSlice >= firstSliceEnd {
          let hash: String = checkpointHasher.hash(
            tokens: tokens, to: lastSlice, embeddingSpans: embeddingSpans)
          if existing.contains("\(hash)/\(stride)/qwen4/snapshot") { rewriteAfter = lastSlice }
        }
        let checkpointHash: String = checkpointHasher.hash(
          tokens: tokens, to: checkpointLength, embeddingSpans: embeddingSpans)
        let checkpointKey = "\(checkpointHash)/\(stride)/qwen4"
        for state in states {
          let values = state.values.rawValue
          guard Self.isFinite(values) else { throw SaveError.nonFiniteState }
          store.write("\(checkpointKey)/conv/\(state.layer)", tensor: state.conv.rawValue)
          store.write("\(checkpointKey)/recurrent/\(state.layer)", tensor: values)
          store.write(
            "\(checkpointKey)/recurrent_scale/\(state.layer)", tensor: state.scales.rawValue)
        }
        store.write("\(checkpointKey)/ple", tensor: ple.rawValue)
        for end in Swift.stride(from: firstSliceEnd, through: checkpointLength, by: stride) {
          let hash: String = nextHasher.hash(
            tokens: tokens, to: end, embeddingSpans: embeddingSpans)
          let key = "\(hash)/\(stride)/qwen4"
          let start = end - stride
          var slices = [(String, DynamicGraph.Tensor<Float16>)]()
          for (layerIndex, layer) in kvCache.layers.enumerated() {
            guard let keyValues = layer.keyValues, let indexer = layer.indexer,
              let pooled = layer.pooled
            else { continue }
            for (name, tensor, heads, width) in [
              ("kv", keyValues, heads, width), ("indexer", indexer, 1, indexerWidth),
            ] {
              let tensorKey = "\(key)/\(name)/\(layerIndex)"
              guard end > rewriteAfter || !existing.contains(tensorKey) else { continue }
              let slice = tensor.reshaped(
                .NHWC(1, stride, heads, width), offset: [0, start, 0, 0],
                strides: [capacity * heads * width, heads * width, width, 1]
              ).toCPU()
              slices.append((tensorKey, slice))
            }
            let pooledKey = "\(key)/pooled/\(layerIndex)"
            if end > rewriteAfter || !existing.contains(pooledKey) {
              let rows = stride / configuration.indexerPool
              let slice = pooled.reshaped(
                .WC(rows, indexerWidth), offset: [start / configuration.indexerPool, 0],
                strides: [indexerWidth, 1]
              ).toCPU()
              slices.append((pooledKey, slice))
            }
          }
          // Leave the already stored prefix eligible for snapshot thinning.
          if context.keys.isEmpty, slices.isEmpty, end < checkpointLength {
            context.parentKey = key
            continue
          }
          context.keys.append(key)
          if !slices.isEmpty {
            graph.joined()
            for (name, slice) in slices { store.write(name, tensor: slice.rawValue) }
          }
        }
        store.write(
          "\(checkpointKey)/rope_delta",
          tensor: Tensor<Int32>([Int32(kvCache.ropeDelta)], .CPU, .C(1)))
        // Written last: a snapshot counts only once all of its states are in.
        store.write(
          "\(checkpointKey)/snapshot",
          tensor: Tensor<Int32>([Int32(checkpointLength)], .CPU, .C(1)))
      }
      let manager = Qwen4ContextCacheEvictionManager(
        storePath: storePath, configuration: configuration, checkpointStride: checkpointStride)
      manager.save(store: store, context: context)
      evictionManager = manager
    }
    evictionManager?.joined()
    if case .success? = result { hasher = nextHasher }
  }

  private static func isFinite(_ tensor: Tensor<Float16>) -> Bool {
    tensor.withUnsafeBytes { $0.bindMemory(to: Float16.self).allSatisfy { $0.isFinite } }
  }
}
