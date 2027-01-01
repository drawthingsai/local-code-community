import Foundation
import LLM
import NNC
import ProjectHistoryManager

public final class DeepSeek4_1ContextCache: DeepSeekContextCache {
  private struct LayerState {
    var rawKeyValue: Tensor<Float16>?
    var compressedKeyValue: Tensor<Float16>?
    var indexerKeyValue: Tensor<Float16>?
  }

  // Global KV is stored in fixed slices, which both compressor ratios divide, so there is no
  // compressor carry to save and any checkpoint stride reads and writes the same slices.
  static let checkpointStorageStride = 512
  // The periodic decode interval. Prefill and decode also save the last complete slice.
  public let checkpointStride: Int
  private let storePath: String?
  // Model Speed restores without saving, so checkpoint writes stay out of its timings.
  private let isReadOnly: Bool
  var canSave: Bool { storePath != nil && !isReadOnly }
  private let maximumRestoredTokenLength: Int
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

  static func history(tokens: [Int32], to end: Int, embeddingSpans: [EmbedSpan], count: Int)
    -> [Int32]
  {
    let image = embeddingSpans.last { $0.kind == .image && $0.start < end }
    if let image, image.end >= end { return [] }
    let start = max(max(0, end - count), Int(image?.end ?? 0))
    return Array(tokens[start..<end])
  }

  func restore(
    graph: DynamicGraph, tokens: [Int32], configuration: DeepSeek4_1ModelConfiguration,
    boundedReplay: Bool, kvCache: inout DeepSeek4_1TextGenerator.KVCache,
    hasher: inout ContextCachePrefixHasher, embeddingSpans: [EmbedSpan] = []
  ) -> Int {
    restoredTokenLength = 0
    guard let storePath, FileManager.default.fileExists(atPath: storePath),
      tokens.count > Self.checkpointStorageStride
    else { return 0 }
    let mode = boundedReplay ? "boundedReplay" : "full"
    var evictionManager: DeepSeek4_1ContextCacheEvictionManager? = nil
    let result = graph.openStore(storePath, flags: .readOnly) { store -> Int in
      let lastSegmentEnd =
        (min(tokens.count - 1, maximumRestoredTokenLength) / Self.checkpointStorageStride)
        * Self.checkpointStorageStride
      var restoredTokenLength = 0
      var segmentHasher = hasher
      var sliceKeys = [String]()
      var snapshots = [(end: Int, key: String, hasher: ContextCachePrefixHasher)]()
      // Keep the CPU slices alive until their streamed uploads finish.
      var uploads = [Tensor<Float16>]()
      for segmentEnd in stride(
        from: Self.checkpointStorageStride, through: lastSegmentEnd,
        by: Self.checkpointStorageStride)
      {
        let segmentHash: String = segmentHasher.hash(
          tokens: tokens, to: segmentEnd, embeddingSpans: embeddingSpans)
        let key = "\(segmentHash)/\(Self.checkpointStorageStride)/deepseek4_1/\(mode)"
        sliceKeys.append(key)
        var states = [LayerState](repeating: LayerState(), count: configuration.layers)
        var complete = true
        // Global/index slices are mandatory and contiguous, independently of local snapshots.
        for layer in configuration.kvSourceLayers {
          let ratio = configuration.compressionRatios[layer]
          precondition(Self.checkpointStorageStride.isMultiple(of: ratio))
          let rows = Self.checkpointStorageStride / ratio
          guard let global = store.read("\(key)/compressed/\(layer)/kv", kind: .CPU),
            global.dataType == .Float16,
            Array(global.shape) == [rows, configuration.attentionHeadDim],
            let indexer = store.read("\(key)/indexer/\(layer)/kv", kind: .CPU),
            indexer.dataType == .Float16,
            Array(indexer.shape) == [rows, configuration.indexerHeadDim]
          else {
            complete = false
            break
          }
          states[layer].compressedKeyValue = Tensor<Float16>(global)
          states[layer].indexerKeyValue = Tensor<Float16>(indexer)
        }
        guard complete else { break }
        for layer in configuration.kvSourceLayers {
          let ratio = configuration.compressionRatios[layer]
          let start = (segmentEnd - Self.checkpointStorageStride) / ratio
          let end = segmentEnd / ratio
          var global = kvCache.layers[layer].compressedKeyValue!
          var indexer = kvCache.layers[layer].indexerKeyValue!
          let compressed = states[layer].compressedKeyValue!
          let indices = states[layer].indexerKeyValue!
          uploads.append(contentsOf: [compressed, indices])
          global[start..<end, 0..<configuration.attentionHeadDim] = graph.variable(compressed)
            .toGPU(0)
          indexer[start..<end, 0..<configuration.indexerHeadDim] = graph.variable(indices).toGPU(0)
        }
        if segmentEnd.isMultiple(of: checkpointStride) {
          graph.joined()
          uploads.removeAll(keepingCapacity: true)
        }
        snapshots.append((segmentEnd, key, segmentHasher))
      }
      // Only the newest usable snapshot needs its local windows and drafter state uploaded.
      for (segmentEnd, key, prefix) in snapshots.reversed() {
        // Slices between snapshots, such as inside an image or a longer prefill chunk, have no
        // resumable local snapshot.
        guard let storedLengths = store.read("\(key)/raw_lengths", kind: .CPU),
          storedLengths.dataType == .Int32, Array(storedLengths.shape) == [configuration.layers]
        else { continue }
        let lengths = Tensor<Int32>(storedLengths)
        let rawLengths = (0..<configuration.layers).map { Int(lengths[$0]) }
        guard
          rawLengths.enumerated().allSatisfy({ layer, length in
            if !boundedReplay || layer < configuration.candidateSourceLayer {
              return length == configuration.rawWindow
            }
            // A slice inside the final replay has only the rows before its boundary.
            return (0...configuration.rawWindow).contains(length)
              && length + (tokens.count - segmentEnd) >= configuration.rawWindow
          })
        else { continue }
        var states = [LayerState](repeating: LayerState(), count: configuration.layers)
        var complete = true
        for layer in 0..<configuration.layers where rawLengths[layer] > 0 {
          guard let raw = store.read("\(key)/raw/\(layer)/kv", kind: .CPU),
            raw.dataType == .Float16,
            Array(raw.shape) == [rawLengths[layer], configuration.attentionHeadDim]
          else {
            complete = false
            break
          }
          states[layer].rawKeyValue = Tensor<Float16>(raw)
        }
        guard complete else { continue }
        for layer in 0..<configuration.layers {
          if let raw = states[layer].rawKeyValue {
            var destination = kvCache.layers[layer].rawKeyValue
            uploads.append(raw)
            destination[0..<rawLengths[layer], 0..<configuration.attentionHeadDim] = graph.variable(
              raw
            ).toGPU(0)
          }
          kvCache.layers[layer].rawTokenLength = rawLengths[layer]
        }
        // The drafter's state saved with this snapshot, restored into an allocated draft cache only
        // when every part is present; a later snapshot without it clears an earlier one's.
        kvCache.draftData = nil
        if !kvCache.draftCache.isEmpty {
          let width =
            DeepSeek4_1DSparkConfiguration.deepSeekV4_1Flash.targetLayers.count
            * configuration.hiddenSize
          let keys = kvCache.draftCache.indices.compactMap {
            store.read("\(key)/dspark/keys/\($0)", kind: .CPU)
          }
          if let targets = store.read("\(key)/dspark/targets", kind: .CPU),
            targets.dataType == .Float32, (1...configuration.rawWindow).contains(targets.shape[0]),
            Array(targets.shape) == [targets.shape[0], width],
            keys.count == kvCache.draftCache.count,
            keys.allSatisfy({
              $0.dataType == .Float16
                && Array($0.shape) == [configuration.rawWindow, configuration.attentionHeadDim]
            })
          {
            let rows = targets.shape[0]
            for (stage, keys) in keys.enumerated() {
              var cache = kvCache.draftCache[stage]
              cache[0..<configuration.rawWindow, 0..<configuration.attentionHeadDim] =
                graph.variable(Tensor<Float16>(keys).toGPU(0))
            }
            kvCache.draftCacheOrigin = segmentEnd - rows - configuration.rawWindow
            kvCache.draftData = (
              graph.variable(Tensor<Float>(targets).toGPU(0)), rows, segmentEnd - rows
            )
          }
        }
        restoredTokenLength = segmentEnd
        hasher = prefix
        break
      }
      if !uploads.isEmpty { withExtendedLifetime(uploads) { graph.joined() } }
      guard restoredTokenLength > 0 else { return 0 }
      // Model Speed reads a store of its own and records nothing in it.
      if !isReadOnly {
        let manager = DeepSeek4_1ContextCacheEvictionManager(
          storePath: storePath, configuration: configuration, checkpointStride: checkpointStride)
        manager.restore(
          store: store,
          context: DeepSeek4_1ContextCacheEvictionManager.Context(
            keys: Array(sliceKeys.prefix(restoredTokenLength / Self.checkpointStorageStride))))
        evictionManager = manager
      }
      kvCache.tokenLength = restoredTokenLength
      kvCache.history = Self.history(
        tokens: tokens, to: restoredTokenLength,
        embeddingSpans: embeddingSpans, count: configuration.engram.maxNgramSize - 1)
      return restoredTokenLength
    }
    evictionManager?.joined()
    switch result {
    case .success(let restoredLength):
      restoredTokenLength = restoredLength
      return restoredLength
    case .failure: return 0
    }
  }

  func save(
    graph: DynamicGraph, tokens: [Int32], checkpointLength: Int,
    configuration: DeepSeek4_1ModelConfiguration, boundedReplay: Bool,
    kvCache: DeepSeek4_1TextGenerator.KVCache, hasher: inout ContextCachePrefixHasher,
    embeddingSpans: [EmbedSpan] = []
  ) {
    guard !isReadOnly, let storePath, checkpointLength > 0,
      checkpointLength.isMultiple(of: Self.checkpointStorageStride),
      checkpointLength <= tokens.count,
      checkpointLength <= kvCache.tokenLength
    else { return }
    precondition(hasher.hashedTokenCount.isMultiple(of: Self.checkpointStorageStride))
    // A prefill chunk or the last decode page can extend past the saved boundary.
    let tail = kvCache.tokenLength - checkpointLength
    let rawLengths = kvCache.layers.map {
      min(max(0, $0.rawTokenLength - tail), configuration.rawWindow)
    }
    var nextHasher = hasher
    let firstStorageEnd = nextHasher.hashedTokenCount + Self.checkpointStorageStride
    let mode = boundedReplay ? "boundedReplay" : "full"
    // The slice the last save or restore ended at, which this save extends.
    var context = DeepSeek4_1ContextCacheEvictionManager.Context()
    if nextHasher.hashedTokenCount > 0 {
      let hash: String = nextHasher.hash(
        tokens: tokens, to: nextHasher.hashedTokenCount, embeddingSpans: embeddingSpans)
      context.parentKey = "\(hash)/\(Self.checkpointStorageStride)/deepseek4_1/\(mode)"
    }
    var evictionManager: DeepSeek4_1ContextCacheEvictionManager? = nil
    let result = graph.openStore(storePath, flags: []) { store in
      let existing = Set(store.keys)
      store.withTransaction {
        // Fill every deferred fixed-size slice before publishing the current local snapshot.
        for end in stride(
          from: firstStorageEnd, through: checkpointLength, by: Self.checkpointStorageStride)
        {
          let hash: String = nextHasher.hash(
            tokens: tokens, to: end, embeddingSpans: embeddingSpans)
          let key = "\(hash)/\(Self.checkpointStorageStride)/deepseek4_1/\(mode)"
          var slices = [(String, DynamicGraph.Tensor<Float16>)]()
          for layerIndex in configuration.kvSourceLayers {
            let layer = kvCache.layers[layerIndex]
            let ratio = configuration.compressionRatios[layerIndex]
            precondition(Self.checkpointStorageStride.isMultiple(of: ratio))
            let start = (end - Self.checkpointStorageStride) / ratio
            let rows = Self.checkpointStorageStride / ratio
            for (name, tensor, width) in [
              ("compressed", layer.compressedKeyValue!, configuration.attentionHeadDim),
              ("indexer", layer.indexerKeyValue!, configuration.indexerHeadDim),
            ] {
              let tensorKey = "\(key)/\(name)/\(layerIndex)/kv"
              if existing.contains(tensorKey) { continue }
              let slice = tensor.reshaped(
                .WC(rows, width), offset: [start, 0], strides: [width, 1]
              ).toCPU()
              slices.append((tensorKey, slice))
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
        let hash: String = nextHasher.hash(
          tokens: tokens, to: checkpointLength, embeddingSpans: embeddingSpans)
        let key = "\(hash)/\(Self.checkpointStorageStride)/deepseek4_1/\(mode)"
        var windows = [(String, DynamicGraph.Tensor<Float16>)]()
        for (layerIndex, layer) in kvCache.layers.enumerated() {
          let length = rawLengths[layerIndex]
          if length > 0 {
            let raw = layer.rawKeyValue.reshaped(
              .WC(length, configuration.attentionHeadDim),
              offset: [layer.rawTokenLength - tail - length, 0],
              strides: [configuration.attentionHeadDim, 1]
            ).toCPU()
            windows.append(("\(key)/raw/\(layerIndex)/kv", raw))
          } else {
            store.remove("\(key)/raw/\(layerIndex)/kv")
          }
        }
        // The drafter's state when it reaches the checkpoint: each stage's keys of the rawWindow
        // positions before the target rows, then the target rows.
        var targets: DynamicGraph.Tensor<Float>?
        if let draftData = kvCache.draftData, draftData.first < checkpointLength,
          draftData.first + draftData.rows >= checkpointLength
        {
          let base = draftData.first - configuration.rawWindow - kvCache.draftCacheOrigin
          for (stage, keys) in kvCache.draftCache.enumerated() {
            let window = keys.reshaped(
              .WC(configuration.rawWindow, configuration.attentionHeadDim), offset: [base, 0],
              strides: [configuration.attentionHeadDim, 1]
            ).toCPU()
            windows.append(("\(key)/dspark/keys/\(stage)", window))
          }
          let width = draftData.targets.shape[1]
          targets = draftData.targets.reshaped(
            .WC(checkpointLength - draftData.first, width), offset: [0, 0], strides: [width, 1]
          ).toCPU()
        } else if existing.contains("\(key)/dspark/targets") {
          store.remove("\(key)/dspark/targets")
          for stage in 0..<DeepSeek4_1DSparkConfiguration.deepSeekV4_1Flash.stages {
            store.remove("\(key)/dspark/keys/\(stage)")
          }
        }
        graph.joined()
        for (name, window) in windows { store.write(name, tensor: window.rawValue) }
        if let targets { store.write("\(key)/dspark/targets", tensor: targets.rawValue) }
        store.write(
          "\(key)/raw_lengths",
          tensor: Tensor<Int32>(rawLengths.map(Int32.init), .CPU, .C(configuration.layers)))
      }
      let manager = DeepSeek4_1ContextCacheEvictionManager(
        storePath: storePath, configuration: configuration, checkpointStride: checkpointStride)
      manager.save(store: store, context: context)
      evictionManager = manager
    }
    evictionManager?.joined()
    if case .success = result { hasher = nextHasher }
  }
}
