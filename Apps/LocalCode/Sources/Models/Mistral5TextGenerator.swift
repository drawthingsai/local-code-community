import BinaryResources
import Foundation
import LLM
import NNC
import ProjectHistoryManager
import QuartzCore
import Tokenizer
import os.lock

/// Copies share model weights. Each conversation owns its graph, recurrent state and attention rows.
public struct Mistral5TextGenerator: TextGenerator {
  // Local Code runs Nano with a 256K working window.
  public static let estimatedKVCacheSize = kvCacheSize(
    configuration: .nano, tokenLength: contextWindowLength)

  static func kvCacheSize(
    configuration config: Mistral5ModelConfiguration, tokenLength: Int
  ) -> UInt64 {
    let recurrent = config.layerKinds.filter { $0 == .deltaProduct }.count
    let attention = config.layerKinds.filter { $0 == .attention }.count
    let capacity = (tokenLength + 4_095) / 4_096 * 4_096
    return UInt64(
      2 * recurrent * config.recurrentStateBytes
        + attention * config.attentionBytesPerToken * capacity)
  }

  public var residentWeightsSize: UInt64 {
    let url = URL(fileURLWithPath: filePath).resolvingSymlinksInPath()
    return UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
  }

  static let messageEndToken: Int32 = 2
  static let instructionStartToken: Int32 = 3
  static let instructionEndToken: Int32 = 4
  static let toolResultsStartToken: Int32 = 7
  static let toolResultsEndToken: Int32 = 8
  static let toolCallStartToken: Int32 = 9
  static let argumentsToken: Int32 = 32
  static let thinkStartToken: Int32 = 34
  static let thinkEndToken: Int32 = 35

  public static let contextWindowLength = 256 * 1_024
  public static let maximumContextLength = Mistral5ModelConfiguration.nano.maximumContextLength

  private static let specialTokens: [String: Int32] = [
    "<unk>": 0, "<s>": 1, "</s>": 2, "[INST]": 3, "[/INST]": 4,
    "[AVAILABLE_TOOLS]": 5, "[/AVAILABLE_TOOLS]": 6, "[TOOL_RESULTS]": 7,
    "[/TOOL_RESULTS]": 8, "[TOOL_CALLS]": 9, "[IMG]": 10, "<pad>": 11,
    "[IMG_BREAK]": 12, "[IMG_END]": 13, "[PREFIX]": 14, "[MIDDLE]": 15, "[SUFFIX]": 16,
    "[SYSTEM_PROMPT]": 17, "[/SYSTEM_PROMPT]": 18, "[TOOL_CONTENT]": 19,
    "[AUDIO]": 24, "[BEGIN_AUDIO]": 25, "[ARGS]": 32, "[CALL_ID]": 33,
    "[THINK]": 34, "[/THINK]": 35, "[MODEL_SETTINGS]": 36, "[/MODEL_SETTINGS]": 37,
  ]

  public static let unsafeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_mistral5_json, merges: BinaryResources.merges_mistral5_txt,
    specialTokens: specialTokens, unknownToken: "<unk>", startToken: "<s>", endToken: "</s>",
    pretokenizer: .mistral5, ignoreMerges: true)

  public static let safeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_mistral5_json, merges: BinaryResources.merges_mistral5_txt,
    specialTokens: ["<unk>": 0, "<s>": 1, "</s>": 2], unknownToken: "<unk>", startToken: "<s>",
    endToken: "</s>", pretokenizer: .mistral5, ignoreMerges: true, splitSpecialTokens: true)

  public var safeTokenizer: TiktokenTokenizer { Self.safeTokenizer }

  public enum ContinuationState {
    case `continue`
    case pause
    case abort
  }

  public struct Statistics: Sendable {
    public var prefillDurationSoFar: Float = 0
    public var prefillTokensSoFar = 0
    public var tokenGenerationDurationSoFar: Float = 0
    public var tokenGeneratedSoFar = 0

    public var prefillTokensPerSecond: Float {
      guard prefillDurationSoFar > 0 else { return 0 }
      return Float(prefillTokensSoFar) / prefillDurationSoFar
    }

    public var tokenGeneratedPerSecond: Float {
      guard tokenGenerationDurationSoFar > 0 else { return 0 }
      return Float(tokenGeneratedSoFar) / tokenGenerationDurationSoFar
    }

    public init() {}
  }

  public enum Error: LocalizedError {
    case invalidLength
    case invalidTokens
    case invalidCache
    case invalidCheckpoint
    case missingVision

    public var errorDescription: String? {
      switch self {
      case .invalidLength: return "Invalid prompt, prefill or context length for Mistral 5."
      case .invalidTokens: return "Expected valid Mistral 5 token IDs."
      case .invalidCache: return "The supplied cache does not match the conversation prefix."
      case .missingVision: return "The Mistral 5 checkpoint does not include vision weights."
      case .invalidCheckpoint:
        return "The checkpoint does not match the selected Mistral 5 configuration."
      }
    }
  }

  public struct KVCache {
    struct RecurrentState {
      var conv: DynamicGraph.Tensor<Float16>
      var recurrent: DynamicGraph.Tensor<Float>
    }

    let configuration: Mistral5ModelConfiguration
    var current = [RecurrentState]()
    var next = [RecurrentState]()
    // Pairs of packed KV and indexer keys. A short, dense session uses K and V instead.
    var attention = [DynamicGraph.Tensor<Float16>]()
    var hasPaddedImages = false
    public internal(set) var tokenLength = 0
    var capacity: Int { attention.first?.shape[1] ?? 0 }
    var isEmpty: Bool { attention.isEmpty }
    var indexed: Bool { attention.first?.shape[3] == 2 * configuration.headDim }

    public init(configuration: Mistral5ModelConfiguration) {
      self.configuration = configuration
    }

    /// Recurrent states are overwritten. Only their current buffers need copying to
    /// resume from here. Attention rows before tokenLength are immutable.
    public func snapshot() -> KVCache {
      var snapshot = self
      snapshot.current = current.map {
        RecurrentState(conv: $0.conv.copied(), recurrent: $0.recurrent.copied())
      }
      return snapshot
    }

    mutating func resize(graph: DynamicGraph, capacity: Int, indexed: Bool) {
      let config = configuration
      guard capacity > self.capacity else { return }
      if isEmpty {
        graph.garbageCollect()
        func state() -> RecurrentState {
          let state = RecurrentState(
            conv: graph.variable(
              .GPU(0), .NHWC(1, config.linearConvKernel - 1, 1, config.linearConvDim),
              of: Float16.self),
            recurrent: graph.variable(
              .GPU(0),
              .NHWC(
                1, config.linearHeads, config.linearValueHeadDim,
                config.linearKeyHeadDim), of: Float.self))
          state.conv.full(0)
          state.recurrent.full(0)
          return state
        }
        for layer in config.layerKinds {
          if layer == .deltaProduct {
            current.append(state())
            next.append(state())
          } else if layer == .attention {
            let widths =
              indexed
              ? [2 * config.headDim, config.indexerHeadDim] : [config.headDim, config.headDim]
            for width in widths {
              attention.append(
                graph.variable(.GPU(0), .NHWC(1, capacity, 1, width), of: Float16.self))
            }
          }
        }
        return
      }
      for i in attention.indices {
        let width = attention[i].shape[3]
        var rows = graph.variable(.GPU(0), .NHWC(1, capacity, 1, width), of: Float16.self)
        if tokenLength > 0 {
          rows[0..<1, 0..<tokenLength, 0..<1, 0..<width] =
            attention[i].reshaped(.NHWC(1, tokenLength, 1, width))
        }
        attention[i] = rows
      }
      graph.garbageCollect()
    }

    func inputs(length: Int) -> [DynamicGraph.AnyTensor] {
      var inputs = [DynamicGraph.AnyTensor]()
      inputs.reserveCapacity(current.count * 4 + attention.count)
      var state = 0
      var kv = 0
      for layer in configuration.layerKinds {
        if layer == .deltaProduct {
          inputs.append(current[state].conv)
          inputs.append(current[state].recurrent)
          inputs.append(next[state].conv)
          inputs.append(next[state].recurrent)
          state += 1
        } else if layer == .attention {
          for _ in 0..<2 {
            let rows = attention[kv]
            inputs.append(rows.reshaped(.NHWC(1, length, 1, rows.shape[3])))
            kv += 1
          }
        }
      }
      return inputs
    }

    mutating func advance(by count: Int) {
      swap(&current, &next)
      tokenLength += count
    }
  }

  // Copies share models, not the graph or conversation caches.
  private final class Storage {
    var lock = os_unfair_lock()
    private let configuration: Mistral5ModelConfiguration
    let indexed: Bool
    var isLoaded = false
    private var cachedModel: ModelBuilder<(cached: Int, count: Int)>?

    var model: ModelBuilder<(cached: Int, count: Int)> {
      if let cachedModel { return cachedModel }
      let configuration = self.configuration
      let indexed = self.indexed
      let model = ModelBuilder { (shape: (cached: Int, count: Int), _) in
        Mistral5CausalLM(
          tokenLength: shape.count, cachedTokenLength: shape.cached, indexed: indexed,
          configuration: configuration)
      }
      model.maxConcurrency = .limit(4)
      cachedModel = model
      return model
    }

    var isVisionLoaded = false
    var imageMarkers = [Tensor<Float16>]()
    private var cachedVision: ModelBuilder<(height: Int, width: Int)>?

    var vision: ModelBuilder<(height: Int, width: Int)> {
      if let cachedVision { return cachedVision }
      let configuration = self.configuration
      let vision = ModelBuilder { (grid: (height: Int, width: Int), _) in
        Mistral5VisionTransformer(grid: grid, configuration: configuration)
      }
      cachedVision = vision
      return vision
    }

    init(configuration: Mistral5ModelConfiguration, indexed: Bool) {
      self.configuration = configuration
      self.indexed = indexed
    }

    func reset() {
      os_unfair_lock_lock(&lock)
      defer { os_unfair_lock_unlock(&lock) }
      cachedModel = nil
      isLoaded = false
      cachedVision = nil
      isVisionLoaded = false
      imageMarkers = []
    }
  }

  private let storage: Storage
  public let filePath: String
  let configuration: Mistral5ModelConfiguration
  public internal(set) var chunkedPrefillMaxLength: Int
  private let contextLimit: Int
  private let sampleThinking: Bool
  /// Decode saves a checkpoint at each cache page boundary.
  public var checkpointStride: Int { 4_096 }

  public init(
    filePath: String, configuration: Mistral5ModelConfiguration, chunkedPrefillMaxLength: Int
  ) {
    precondition(chunkedPrefillMaxLength > 0)
    self.filePath = filePath
    self.configuration = configuration
    self.chunkedPrefillMaxLength = chunkedPrefillMaxLength
    contextLimit = configuration.maximumContextLength
    sampleThinking = true
    storage = Storage(configuration: configuration, indexed: true)
  }

  public init(
    filePath: String, configuration config: Mistral5ModelConfiguration,
    chunkedPrefillMaxLength: Int, maximumContextLength: Int, sampleThinking: Bool
  ) throws {
    guard chunkedPrefillMaxLength > 0,
      (1...config.maximumContextLength).contains(maximumContextLength)
    else { throw Error.invalidLength }
    self.filePath = filePath
    self.configuration = config
    self.chunkedPrefillMaxLength = chunkedPrefillMaxLength
    self.contextLimit = maximumContextLength
    self.sampleThinking = sampleThinking
    storage = Storage(configuration: config, indexed: maximumContextLength > config.indexerTopK)
  }

  private static let recentStatisticsLimit = 3
  private var recentInteractionStatistics = [Statistics]()

  public var statistics: Statistics {
    guard !recentInteractionStatistics.isEmpty else { return Statistics() }
    let count = Float(recentInteractionStatistics.count)
    var statistics = Statistics()
    for interaction in recentInteractionStatistics {
      statistics.prefillDurationSoFar += interaction.prefillDurationSoFar / count
      statistics.prefillTokensSoFar += interaction.prefillTokensSoFar
      statistics.tokenGenerationDurationSoFar += interaction.tokenGenerationDurationSoFar / count
      statistics.tokenGeneratedSoFar += interaction.tokenGeneratedSoFar
    }
    statistics.prefillTokensSoFar = Int((Float(statistics.prefillTokensSoFar) / count).rounded())
    statistics.tokenGeneratedSoFar = Int(
      (Float(statistics.tokenGeneratedSoFar) / count).rounded())
    return statistics
  }

  /// The latest decode on its own; `statistics` averages the recent ones.
  public var lastInteractionStatistics: Statistics {
    recentInteractionStatistics.last ?? Statistics()
  }

  public func unload() { storage.reset() }

  public static func imageTokenCount(filePath: String) -> Int? {
    Mistral5Image.grid(filePath: filePath).map { Mistral5VisionTokenCount(grid: $0) }
  }

  private func encodeImage(graph: DynamicGraph, image: Mistral5Image)
    -> DynamicGraph.Tensor<Float16>?
  {
    guard let patches = image.patches() else { return nil }
    let inputs: [DynamicGraph.AnyTensor] = [
      graph.variable(Tensor<Float16>(from: patches).toGPU(0)),
      graph.variable(Mistral5VisionRotaryEmbedding(grid: image.grid, of: Float16.self).toGPU(0)),
    ]
    let vision = storage.vision
    let hidden = configuration.hiddenSize
    if !storage.isVisionLoaded {
      vision.compile(image.grid, inputs: inputs)
      let result = try? graph.openStore(filePath, flags: .readOnly) { store in
        guard let row = store.read("image_break", kind: .CPU),
          let end = store.read("image_end", kind: .CPU),
          row.dataType == .Float16, end.dataType == .Float16,
          row.shape == [1, hidden], end.shape == [1, hidden]
        else { throw Error.missingVision }
        try store.read(
          "vision_model", model: vision, strict: true, codec: [.jit, .externalData(.wholeFile)])
        storage.imageMarkers = [Tensor<Float16>(row), Tensor<Float16>(end)]
      }
      guard let result, (try? result.get()) != nil else { return nil }
      storage.isVisionLoaded = true
    }
    let features = vision(image.grid, inputs: inputs[0], Array(inputs.dropFirst()))[0].as(
      of: Float16.self
    ).toCPU()
    graph.joined()
    let merge = Mistral5VisionConfiguration.mistral5.spatialMergeSize
    let height = image.grid.height / merge
    let width = image.grid.width / merge
    guard features.shape == [height * width, hidden] else { return nil }
    // Each merged row ends in a learned text embedding, including the final [IMG_END].
    var embeddings = Tensor<Float16>(.CPU, .WC(image.tokenCount, hidden))
    for row in 0..<height {
      let offset = row * (width + 1)
      embeddings[offset..<(offset + width), 0..<hidden] =
        features.rawValue[(row * width)..<((row + 1) * width), 0..<hidden]
      embeddings[(offset + width)..<(offset + width + 1), 0..<hidden] =
        storage.imageMarkers[row == height - 1 ? 1 : 0]
    }
    return graph.variable(embeddings.toGPU(0))
  }

  /// Prefill the uncached suffix and return the generated tokens, including EOS. On pause
  /// the last token is a prediction still to be evaluated. Abort returns only committed tokens.
  /// As with other Local Code generators, run on the conversation's stream without gradients.
  public mutating func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    thinkingBudget: Int, deterministic: Bool = true, kvCache: inout KVCache,
    contextTokens: [Int32], contextCache: Mistral5ContextCache, embedSpans: [EmbedSpan] = [],
    projectPath: String? = nil, shouldSaveCheckpoint: () -> Bool = { true },
    continuationHandler: (Int, Int, [Int32], Statistics) -> ContinuationState
  ) throws -> [Int32] {
    let config = configuration
    let indexed = storage.indexed
    let length = tokens.shape[0]
    guard tokenOffset >= 0, length > 0, length <= contextLimit - tokenOffset,
      chunkedPrefillMaxLength > 0,
      contextTokens.count == tokenOffset + length, thinkingBudget >= 0
    else { throw Error.invalidLength }
    guard tokens.graph === graph, kvCache.tokenLength == tokenOffset,
      kvCache.configuration == config,
      kvCache.isEmpty
        ? tokenOffset == 0
        : (kvCache.indexed == indexed && kvCache.attention.first?.graph === graph)
    else { throw Error.invalidCache }
    guard contextTokens.suffix(length).allSatisfy({ $0 >= 0 && $0 < config.vocabularySize })
    else { throw Error.invalidTokens }

    os_unfair_lock_lock(&storage.lock)
    defer { os_unfair_lock_unlock(&storage.lock) }
    let originalFlags = DynamicGraph.flags
    DynamicGraph.flags.insert(.disableMFAAttentionSpecializingC)
    defer {
      graph.joined()
      DynamicGraph.flags = originalFlags
    }
    recentInteractionStatistics.append(Statistics())
    if recentInteractionStatistics.count > Self.recentStatisticsLimit {
      recentInteractionStatistics.removeFirst()
    }
    let index = recentInteractionStatistics.count - 1
    guard continuationHandler(0, length, [], statistics) == .continue else { return [] }

    let shouldRestore = kvCache.isEmpty
    kvCache.resize(
      graph: graph, capacity: cacheCapacity(for: contextTokens.count + 1), indexed: indexed)
    let model = storage.model
    var hasher = ContextCachePrefixHasher(modelFilePath: filePath)
    if shouldRestore {
      contextCache.restore(
        graph: graph, tokens: contextTokens, kvCache: &kvCache, hasher: &hasher,
        embeddingSpans: embedSpans)
    }
    var offset = kvCache.tokenLength - tokenOffset
    let checkpointStride = contextCache.checkpointStride
    let sliceStride = Mistral5ContextCache.checkpointStorageStride
    let prefillStride = max(
      checkpointStride, chunkedPrefillMaxLength / checkpointStride * checkpointStride)
    let prefillCheckpoint =
      contextCache.canSave ? contextTokens.count / sliceStride * sliceStride : 0
    var runningContextTokens = contextTokens
    func saveCheckpoint(_ cache: KVCache) {
      contextCache.save(
        graph: graph, tokens: runningContextTokens, kvCache: cache, hasher: &hasher,
        embeddingSpans: embedSpans)
    }

    // Reserve the arena with the whole cache visible. Each call still builds the graph for
    // its exact causal prefix, including the indexer's query offset.
    let emptyTokens = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Int32.self)
    let emptyInjected = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Float16.self)
    func compileHeadroom(count: Int, isEager: Bool) {
      let capacity = kvCache.capacity
      let ids = graph.variable(.GPU(0), format: .NHWC, shape: [count], of: Int32.self)
      model.compile(
        (cached: capacity - count, count: count),
        inputs: [ids, emptyInjected, emptyTokens] + kvCache.inputs(length: capacity),
        isEager: isEager)
    }

    // A resumed generation keeps both the current turn's thinking state and its budget.
    var thinkingEnded = thinkingBudget <= 0
    var thinkingTokenCount = 0
    if !thinkingEnded {
      let turnStart = contextTokens.lastIndex {
        $0 == Self.instructionEndToken || $0 == Self.toolResultsEndToken || $0 == config.eosTokenID
      }
      let turn = contextTokens[((turnStart ?? -1) + 1)...]
      if turn.contains(Self.thinkEndToken) || turn.contains(Self.toolCallStartToken) {
        thinkingEnded = true
      } else if let thinkStart = turn.firstIndex(of: Self.thinkStartToken) {
        thinkingTokenCount = contextTokens.count - thinkStart - 1
      } else {
        // A raw CLI prompt can omit the reasoning block entirely.
        thinkingEnded = true
      }
    }
    func select(_ logits: DynamicGraph.Tensor<Float16>) -> DynamicGraph.Tensor<Int32> {
      // The standalone CLI uses greedy decoding throughout unless --sample is set.
      let temperature: Float
      if !thinkingEnded && sampleThinking {
        temperature = 1
      } else if !deterministic {
        temperature = 0.7
      } else {
        return Functional.argmax(logits, axis: 1).reshaped(format: .NHWC, shape: [1])
      }
      let maximum = logits.reduced(.max, axis: [1])
      logits.fill(-Float.infinity, if: logits < (maximum - temperature * log(1 / 0.05)))
      return Functional.gumbelArgmax(logits, axis: 1, scale: temperature).reshaped(
        format: .NHWC, shape: [1])
    }
    func forcingThinkingEnd(_ token: DynamicGraph.Tensor<Int32>) -> DynamicGraph.Tensor<Int32> {
      guard !thinkingEnded, thinkingTokenCount >= thinkingBudget else { return token }
      return graph.variable(
        Tensor<Int32>([Self.thinkEndToken], kind: .CPU, format: .NHWC, shape: [1]).toGPU(0))
    }

    // The largest chunk on either side of the last complete slice, where prefill splits.
    let prefillCount = min(
      chunkedPrefillMaxLength,
      max(
        prefillCheckpoint - kvCache.tokenLength,
        contextTokens.count - max(prefillCheckpoint, kvCache.tokenLength)))
    if !storage.isLoaded {
      compileHeadroom(count: prefillCount, isEager: false)
      try graph.openStore(filePath, flags: .readOnly) { store in
        guard
          store.read(like: "__text_model__[t-layers.0.attention.in_proj-0-0]")?.shape
            == [config.linearProjectionDim, config.hiddenSize]
        else { throw Error.invalidCheckpoint }
        try store.read(
          "text_model", model: model, strict: true, codec: [.jit, .i8x, .externalData(.wholeFile)])
      }.get()
      model.pinMemory = true
      storage.isLoaded = true
    }
    compileHeadroom(count: prefillCount, isEager: true)
    guard continuationHandler(offset, length, [], statistics) == .continue else { return [] }
    var encodedImages = [[UInt8]: DynamicGraph.Tensor<Float16>]()
    var unavailableImages = Set<[UInt8]>()
    var shouldCompilePrefill = false
    let prefillStart = CACurrentMediaTime()
    var checkpointDuration: CFTimeInterval = 0
    var pending: DynamicGraph.Tensor<Int32>?
    while offset < length {
      autoreleasepool {
        if GenerationMemoryWarning.take() { graph.garbageCollect() }
        let position = kvCache.tokenLength
        let remaining = prefillStride - position % prefillStride
        // DeltaProduct returns its state only at the end of a chunk. Keep full prefill chunks
        // and split off the tail so we can checkpoint the last complete slice.
        let prefillEnd = position < prefillCheckpoint ? prefillCheckpoint : contextTokens.count
        var count = min(remaining, chunkedPrefillMaxLength, prefillEnd - position)
        // A chunk holds text, at most one image, then more text. Encode each
        // image only when the first uncached chunk reaches it.
        let images = embedSpans.filter {
          Int($0.start) < position + count && Int($0.end) > position
        }.sorted { $0.start < $1.start }
        if images.count > 1 { count = Int(images[1].start) - position }
        let end = position + count
        var ids: DynamicGraph.Tensor<Int32>
        var injected = emptyInjected
        var postTokens = emptyTokens
        if let span = images.first, encodedImages[span.digest] == nil,
          !unavailableImages.contains(span.digest)
        {
          if span.kind == .image, span.digest.count == 32, let projectPath {
            let path = EmbedsFileStore(projectPath: projectPath).filePath(for: Data(span.digest))
            if let image = Mistral5Image(filePath: path), image.tokenCount == span.length,
              Array(image.digest) == span.digest
            {
              encodedImages[span.digest] = encodeImage(graph: graph, image: image)
            }
          }
          if encodedImages[span.digest] == nil {
            unavailableImages.insert(span.digest)
            kvCache.hasPaddedImages = true
          }
        }
        if let span = images.first, let encoded = encodedImages[span.digest] {
          let start = max(position, Int(span.start))
          let post = min(end, Int(span.end))
          ids =
            start > position
            ? tokens.reshaped(
              format: .NHWC, shape: [start - position], offset: [offset], strides: [1]
            ).copied()
            : emptyTokens
          injected = encoded.reshaped(
            .WC(post - start, config.hiddenSize),
            offset: [start - Int(span.start), 0], strides: [config.hiddenSize, 1]
          ).copied()
          if post < end {
            postTokens = tokens.reshaped(
              format: .NHWC, shape: [end - post], offset: [post - tokenOffset], strides: [1]
            )
            .copied()
          }
          shouldCompilePrefill = true
        } else {
          if shouldCompilePrefill {
            graph.joined()
            compileHeadroom(count: prefillCount, isEager: true)
            shouldCompilePrefill = false
          }
          let chunk =
            tokens.reshaped(format: .NHWC, shape: [count], offset: [offset], strides: [1])
          ids = chunk.rawValue.isTensorView ? chunk.copied() : chunk
        }
        let flags = DynamicGraph.flags
        // As in Qwen4, avoid specializing every GEMM for a partial chunk.
        if count != prefillCount { DynamicGraph.flags.insert(.disableMFAGEMMSpecializingM) }
        let outputs = model(
          (cached: position, count: count), inputs: ids,
          [injected, postTokens] + kvCache.inputs(length: end))
        DynamicGraph.flags = flags
        kvCache.advance(by: count)
        offset += count
        if offset == length && contextTokens.last != config.eosTokenID
          && kvCache.tokenLength < contextLimit
        {
          pending = forcingThinkingEnd(select(outputs[0].as(of: Float16.self)))
        }
        if contextCache.canSave, !kvCache.hasPaddedImages,
          kvCache.tokenLength == prefillCheckpoint
            || kvCache.tokenLength.isMultiple(of: prefillStride)
        {
          // Count queued prefill work before timing the checkpoint separately.
          graph.joined()
          let saveStart = CACurrentMediaTime()
          saveCheckpoint(kvCache)
          checkpointDuration += CACurrentMediaTime() - saveStart
        }
        recentInteractionStatistics[index].prefillTokensSoFar += count
      }
      if offset == length { graph.joined() }
      recentInteractionStatistics[index].prefillDurationSoFar = Float(
        CACurrentMediaTime() - prefillStart - checkpointDuration)
      switch continuationHandler(offset, length, [], statistics) {
      case .continue: break
      case .pause:
        guard let pending else { return [] }
        return [pending.toCPU()[0]]
      case .abort: return []
      }
    }
    guard var pendingToken = pending else { return [] }
    pending = nil
    let watermark = DynamicGraph.queueWatermark
    DynamicGraph.queueWatermark = watermark * 16
    defer { DynamicGraph.queueWatermark = watermark }
    compileHeadroom(count: 1, isEager: true)
    var generated = [Int32]()
    let decodeStart = CACurrentMediaTime()
    // The pending snapshot shares the KV buffers. Clear it every 4,096 tokens so it cannot
    // keep the old buffers alive when the cache grows on the next step.
    var pendingCheckpoint: KVCache?
    defer {
      recentInteractionStatistics[index].tokenGenerationDurationSoFar =
        Float(CACurrentMediaTime() - decodeStart)
      if let pendingCheckpoint, shouldSaveCheckpoint() {
        autoreleasepool { saveCheckpoint(pendingCheckpoint) }
      }
    }
    while kvCache.tokenLength < contextLimit {
      let stop = autoreleasepool { () -> Bool in
        if GenerationMemoryWarning.take() { graph.garbageCollect() }
        let position = kvCache.tokenLength
        if position == kvCache.capacity {
          graph.joined()
          kvCache.resize(graph: graph, capacity: cacheCapacity(for: position + 1), indexed: indexed)
          compileHeadroom(count: 1, isEager: true)
        }
        // Delay the CPU read by one step. Feed the GPU prediction straight back to the model
        // before asking the CPU for its value, overlapping graph compilation with execution.
        let cpu = pendingToken.toCPU()
        let outputs = model(
          (cached: position, count: 1), inputs: pendingToken,
          [emptyInjected, emptyTokens] + kvCache.inputs(length: position + 1))
        kvCache.advance(by: 1)
        let token = cpu[0]
        generated.append(token)
        runningContextTokens.append(token)
        if token == Self.thinkEndToken || token == Self.toolCallStartToken {
          thinkingEnded = true
        } else if !thinkingEnded {
          thinkingTokenCount += 1
        }
        let complete = token == config.eosTokenID || kvCache.tokenLength == contextLimit
        if !complete {
          pendingToken = forcingThinkingEnd(select(outputs[0].as(of: Float16.self)))
        }
        if contextCache.canSave, !kvCache.hasPaddedImages,
          kvCache.tokenLength.isMultiple(of: sliceStride)
        {
          pendingCheckpoint = nil
          if kvCache.tokenLength.isMultiple(of: checkpointStride) {
            saveCheckpoint(kvCache)
          } else {
            pendingCheckpoint = kvCache.snapshot()
          }
        }
        recentInteractionStatistics[index].tokenGeneratedSoFar += 1
        recentInteractionStatistics[index].tokenGenerationDurationSoFar =
          Float(CACurrentMediaTime() - decodeStart)
        guard token != config.eosTokenID else { return true }
        switch continuationHandler(kvCache.tokenLength, kvCache.tokenLength, generated, statistics)
        {
        case .continue: return complete
        case .pause:
          if !complete { generated.append(pendingToken.toCPU()[0]) }
          return true
        case .abort: return true
        }
      }
      if stop { break }
    }
    return generated
  }

  private func cacheCapacity(for tokenLength: Int) -> Int {
    min(contextLimit, (tokenLength + 4_095) / 4_096 * 4_096)
  }
}
