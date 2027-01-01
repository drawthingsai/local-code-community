import BinaryResources
import DataModels
import Foundation
import LLM
import NNC
import ProjectHistoryManager
import QuartzCore
import Tokenizer
import os.lock

/// Loaded model storage is shared by copies. KV state belongs to the caller's session; use the same
/// graph and generator while continuing a session.
public struct Qwen4TextGenerator: TextGenerator {
  // Each of 10 QSA layers keeps 1,024 FP16 key/value elements and 128 indexer elements
  // per token, plus 128 pooled elements per four tokens. The two sets of Gated DeltaNet
  // and PLE states take another 123 MiB, including the FP32 recurrent matrices.
  public static var estimatedKVCacheSize: UInt64 {
    return UInt64(maximumContextLength) * 23_680 + 123 * 1_024 * 1_024
  }
  private static var ngramMapping: TensorFileMapping {
    return ProcessInfo.processInfo.physicalMemory > 72 * 1_024 * 1_024 * 1_024 ? .mapped : .onDemand
  }

  static let endOfTextToken: Int32 = 248_044
  static let messageStartToken: Int32 = 248_045
  static let messageEndToken: Int32 = 248_046
  static let visionStartToken: Int32 = 248_053
  static let visionEndToken: Int32 = 248_054
  /// One `<|image_pad|>` per merged image token; its rows take the vision tower's embeddings.
  static let imageToken: Int32 = 248_056
  static let toolCallStartToken: Int32 = 248_058
  static let thinkStartToken: Int32 = 248_068
  static let thinkEndToken: Int32 = 248_069
  /// generation_config.json: `<|im_end|>` and `<|endoftext|>`.
  static let stopTokens: Set<Int32> = [messageEndToken, endOfTextToken]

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

  /// QSA layers keep append-only key/value and indexer rows and the indexer's 4-token pools. Gated
  /// DeltaNet layers keep their convolution and recurrent states, and the PLE layer its convolution
  /// rows: the current ones first, then the ones a call writes (a graph cannot write the buffers it
  /// reads).
  public struct KVCache {
    struct Layer {
      var keyValues: DynamicGraph.Tensor<Float16>?
      var indexer: DynamicGraph.Tensor<Float16>?
      var pooled: DynamicGraph.Tensor<Float16>?
      var convStates = [DynamicGraph.Tensor<Float16>]()
      var recurrentStates = [DynamicGraph.Tensor<Float>]()
      var pleStates = [DynamicGraph.Tensor<Float16>]()
    }
    var layers = [Layer]()
    /// How many tokens it holds, which is where the next decode continues from.
    public internal(set) var tokenLength = 0
    /// An unavailable image kept its placeholder rows, so checkpoints would not match its digest.
    var hasPaddedImages = false
    /// What a text row's index is short of its position, for the rows after every image so far: an
    /// image advances the position by the longer side of its merged grid, not by its rows.
    var ropeDelta = 0
    /// The position of the first token of the 4-token group `tokenLength` is within, which the
    /// group's pooled key takes once it completes.
    var openGroupPosition: (temporal: Int, height: Int, width: Int)?

    public init() {}

    var isEmpty: Bool { layers.isEmpty }
    var capacity: Int { layers.lazy.compactMap(\.keyValues).first?.shape[1] ?? 0 }

    /// Gated DeltaNet states and PLE rows are rewritten, so they are copied. The other buffer of
    /// each pair is written before it is read, and QSA rows past `tokenLength` are never read back,
    /// so they stay shared.
    public func snapshot() -> KVCache {
      var cache = self
      for index in cache.layers.indices {
        if !cache.layers[index].convStates.isEmpty {
          cache.layers[index].convStates[0] = cache.layers[index].convStates[0].copied()
          cache.layers[index].recurrentStates[0] = cache.layers[index].recurrentStates[0].copied()
        }
        if !cache.layers[index].pleStates.isEmpty {
          cache.layers[index].pleStates[0] = cache.layers[index].pleStates[0].copied()
        }
      }
      return cache
    }
  }

  private static let specialTokens: [String: Int32] = [
    "<|endoftext|>": 248_044, "<|im_start|>": 248_045, "<|im_end|>": 248_046,
    "<|object_ref_start|>": 248_047, "<|object_ref_end|>": 248_048, "<|box_start|>": 248_049,
    "<|box_end|>": 248_050, "<|quad_start|>": 248_051, "<|quad_end|>": 248_052,
    "<|vision_start|>": 248_053, "<|vision_end|>": 248_054, "<|vision_pad|>": 248_055,
    "<|image_pad|>": 248_056, "<|video_pad|>": 248_057, "<tool_call>": 248_058,
    "</tool_call>": 248_059, "<|fim_prefix|>": 248_060, "<|fim_middle|>": 248_061,
    "<|fim_suffix|>": 248_062, "<|fim_pad|>": 248_063, "<|repo_name|>": 248_064,
    "<|file_sep|>": 248_065, "<tool_response>": 248_066, "</tool_response>": 248_067,
    "<think>": 248_068, "</think>": 248_069, "<|audio_start|>": 248_070, "<|audio_end|>": 248_071,
    "<tts_pad>": 248_072, "<tts_text_bos>": 248_073, "<tts_text_eod>": 248_074,
    "<tts_text_bos_single>": 248_075, "<|audio_pad|>": 248_076,
  ]

  // Qwen4 keeps Qwen3.5's BPE vocabulary, merges and split pattern, and tokenizes with tiktoken:
  // the text is not normalized to NFC, and a piece that is in the vocabulary is one token. Every
  // control token is matched in raw text.
  public static let unsafeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_qwen3_5_json, merges: BinaryResources.merges_qwen3_5_txt,
    specialTokens: specialTokens, unknownToken: "<|endoftext|>", startToken: "<|endoftext|>",
    endToken: "<|im_end|>", pretokenizer: .qwen4, ignoreMerges: true)

  // User and tool text cannot spell control tokens.
  public static let safeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_qwen3_5_json, merges: BinaryResources.merges_qwen3_5_txt,
    specialTokens: ["<|endoftext|>": 248_044], unknownToken: "<|endoftext|>",
    startToken: "<|endoftext|>", endToken: "<|endoftext|>", pretokenizer: .qwen4,
    ignoreMerges: true, splitSpecialTokens: true)

  public var safeTokenizer: TiktokenTokenizer { Self.safeTokenizer }

  // Keep this storage model-only: no DynamicGraph, graph tensors, or closures capturing them.
  private final class Storage {
    // Tools may start before the decoder continuation returns. Reset waits for that decode to
    // finish; subsequent decoding can immediately reload.
    var lock = os_unfair_lock()
    private let configuration: Qwen4ModelConfiguration
    var isLoaded = false
    var ngramTable: Tensor<UInt8>?
    private var cachedModel: ModelBuilder<(cached: Int, count: Int)>?

    // One whole-model graph for every chunk and decode step. It hashes each token's n-grams and
    // decodes their rows from the table itself, and takes image rows in place of placeholders.
    var model: ModelBuilder<(cached: Int, count: Int)> {
      if let cachedModel { return cachedModel }
      let configuration = self.configuration
      let model = ModelBuilder { (shape: (cached: Int, count: Int), _) in
        Qwen4CausalLM(
          Float16.self, tokenLength: shape.count, cachedTokenLength: shape.cached,
          configuration: configuration)
      }
      model.maxConcurrency = .limit(4)
      cachedModel = model
      return model
    }

    var isVisionLoaded = false
    var visionPositionEmbedding: AnyTensor?
    private var cachedVision: ModelBuilder<(t: Int, h: Int, w: Int)>?

    // The grid enters through the inputs' shapes, so one builder serves every image geometry.
    var vision: ModelBuilder<(t: Int, h: Int, w: Int)> {
      if let cachedVision { return cachedVision }
      let vision = ModelBuilder { (grid: (t: Int, h: Int, w: Int), _) in
        Qwen3_5VisionTransformer(
          Float.self, gridThw: [grid], configuration: .qwen4_35BA3B, attentionDataType: .Float32)
      }
      cachedVision = vision
      return vision
    }

    init(configuration: Qwen4ModelConfiguration) {
      self.configuration = configuration
    }

    func reset() {
      os_unfair_lock_lock(&lock)
      defer { os_unfair_lock_unlock(&lock) }
      cachedModel = nil
      isLoaded = false
      ngramTable = nil
      cachedVision = nil
      isVisionLoaded = false
      visionPositionEmbedding = nil
    }
  }

  // Copies share model storage. Graphs and conversation caches stay on the generation queue.
  private let storage: Storage
  private let configuration: Qwen4ModelConfiguration
  public let filePath: String
  /// The n-gram table Qwen4Converter writes beside the store (`--ngram-output`).
  public let ngramFilePath: String
  public let chunkedPrefillMaxLength: Int
  private static let recentStatisticsLimit = 3
  private var recentInteractionStatistics = [Statistics]()

  private let weightsStreamingWatermarkBytes: Int?

  /// As for Inkling 2 Mini, a streaming configuration takes precedence. Otherwise stream
  /// below 32 GiB, when the checkpoint exceeds a numeric tier, or always for Minimal.
  public init(
    filePath: String, ngramFilePath: String, configuration: Qwen4ModelConfiguration = .qwen4_35BA3B,
    chunkedPrefillMaxLength: Int = 2_048, weightsStreaming: DeviceCapability.WeightsStreaming? = nil
  ) {
    precondition(chunkedPrefillMaxLength > 0)
    var configuration = configuration
    let isStreaming: Bool
    switch weightsStreaming {
    case .minimal:
      isStreaming = true
    case .disabled:
      isStreaming = false
    case .none:
      isStreaming = Self.isWeightsStreamingPreferred
    case .some(let tier):
      let storeSize =
        ((try? FileManager.default.attributesOfItem(atPath: filePath))?[.size] as? NSNumber)?
        .uint64Value ?? 0
      isStreaming = storeSize > UInt64(tier.rawValue) * 1_024 * 1_024 * 1_024
    }
    self.filePath = filePath
    self.ngramFilePath = ngramFilePath
    if isStreaming, !(0..<configuration.layers).contains(where: configuration.isStreamingLayer) {
      configuration.expertResidentSlots = Self.streamingExpertResidentSlots(for: weightsStreaming)
      // Stage one bank at a time during prefill.
      weightsStreamingWatermarkBytes = 1
      self.chunkedPrefillMaxLength = min(chunkedPrefillMaxLength, 1_024)
    } else {
      weightsStreamingWatermarkBytes = nil
      self.chunkedPrefillMaxLength = chunkedPrefillMaxLength
    }
    self.configuration = configuration
    storage = Storage(configuration: configuration)
  }

  public static var isWeightsStreamingPreferred: Bool {
    return ProcessInfo.processInfo.physicalMemory < 32 * 1_024 * 1_024 * 1_024
  }

  /// The same device tiers as Inkling 2 Mini. At 64K, Qwen 4's caches use 1.565 GiB
  /// versus Mini's 2.318 GiB with 1,024-token chunks, leaving 0.75 GiB more for weights.
  /// Minimal overrides the device's pool sizes with the 3.05 GiB plan.
  static func streamingExpertResidentSlots(for tier: DeviceCapability.WeightsStreaming?) -> [Int] {
    let gibibyte: UInt64 = 1_024 * 1_024 * 1_024
    let physicalMemory = ProcessInfo.processInfo.physicalMemory
    if tier == .minimal || DeviceCapability.isPhone() { return expertResidentSlotsAt3_05GiB }
    // A Mac has 8 GiB, or 16 GiB and more. An iPad reports somewhat less than it has: a 12 GiB one
    // more than 11 GiB, a 16 GiB one more than 15 GiB. An iPad app on a Mac counts as a Mac.
    #if os(macOS)
      let isMac = true
    #else
      let isMac = ProcessInfo.processInfo.isMacCatalystApp
    #endif
    if physicalMemory < 15 * gibibyte {
      return isMac || physicalMemory < 11 * gibibyte
        ? expertResidentSlotsAt3_05GiB : expertResidentSlotsAt3_75GiB
    }
    return physicalMemory < 24 * gibibyte
      ? expertResidentSlotsAt5_25GiB : expertResidentSlotsAt6_75GiB
  }

  public static var contextWindowLength: Int {
    return isWeightsStreamingPreferred ? 64 * 1_024 : 256 * 1_024
  }

  public static var maximumContextLength: Int {
    return ProcessInfo.processInfo.physicalMemory < 24 * 1_024 * 1_024 * 1_024
      ? 64 * 1_024 : 256 * 1_024
  }

  // Fitted on qwen_4_35b_a3b_i2x.ckpt with 2.052 GiB of resident text weights.
  // Replay the ds4 corpus to minimize routed bytes read per decoded token at each budget
  // (benchmark-results/qwen4-interleaved-eval-20261223/moe). The shared expert stays resident.
  static var expertResidentSlotsAt3_05GiB: [Int] {
    return [
      26, 23, 23, 21, 27, 21, 20, 21, 23, 23,
      23, 25, 25, 25, 27, 24, 25, 26, 27, 22,
      23, 23, 25, 27, 23, 23, 27, 22, 23, 25,
      26, 25, 23, 25, 27, 25, 25, 25, 26, 25,
    ]
  }

  static var expertResidentSlotsAt3_75GiB: [Int] {
    return [
      64, 41, 41, 31, 42, 33, 26, 31, 35, 41,
      33, 41, 41, 41, 52, 35, 41, 41, 47, 31,
      33, 43, 42, 45, 37, 41, 47, 36, 43, 42,
      46, 41, 41, 43, 45, 52, 52, 44, 52, 47,
    ]
  }

  static var expertResidentSlotsAt5_25GiB: [Int] {
    return [
      116, 76, 84, 64, 72, 64, 44, 52, 64, 64,
      56, 68, 72, 72, 104, 60, 68, 68, 84, 52,
      56, 84, 76, 80, 72, 80, 92, 80, 84, 76,
      96, 80, 84, 88, 88, 108, 108, 88, 108, 108,
    ]
  }

  static var expertResidentSlotsAt6_75GiB: [Int] {
    return [
      156, 116, 120, 92, 108, 100, 68, 84, 100, 100,
      80, 100, 104, 104, 144, 88, 100, 100, 128, 76,
      80, 128, 108, 116, 100, 120, 128, 120, 128, 116,
      140, 120, 124, 140, 128, 156, 156, 128, 148, 156,
    ]
  }

  public var filePaths: [String] { [filePath, ngramFilePath] }

  /// Decode saves a checkpoint at each cache page boundary.
  public var checkpointStride: Int { 4_096 }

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

  /// Budget for the whole n-gram table only when Metal maps it into one buffer.
  public var residentWeightsSize: UInt64 {
    let weightsSize: UInt64
    if weightsStreamingWatermarkBytes != nil {
      // Round up the fitted text weights and vision tower to whole MiB. The same
      // slots hold more bytes in the 4-bit store.
      let fourBit = filePath.hasSuffix("_i4x.ckpt")
      let mebibytes: UInt64
      switch configuration.expertResidentSlots {
      case Self.expertResidentSlotsAt6_75GiB: mebibytes = fourBit ? 10_743 : 7_762
      case Self.expertResidentSlotsAt5_25GiB: mebibytes = fourBit ? 8_458 : 6_228
      case Self.expertResidentSlotsAt3_75GiB: mebibytes = fourBit ? 6_143 : 4_692
      default: mebibytes = fourBit ? 5_069 : 3_975
      }
      weightsSize = mebibytes * 1_024 * 1_024
    } else {
      weightsSize = UInt64(
        (try? URL(fileURLWithPath: filePath).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
      )
    }
    guard Self.ngramMapping == .mapped else { return weightsSize }
    let tableSize =
      (try? URL(fileURLWithPath: ngramFilePath).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
      ?? 0
    return weightsSize + UInt64(tableSize)
  }

  /// Drops only shared model weights, waiting for an active decode to return.
  /// Safe from a tool worker; graph-owned conversation caches stay with the agent.
  public func unload() { storage.reset() }

  /// `<|image_pad|>` placeholders for an image file, or nil when it is not a readable image.
  public static func imageTokenCount(filePath: String) -> Int? {
    Qwen3_5Image.grid(filePath: filePath, configuration: .qwen4_35BA3B).map {
      Qwen3_5VisionTokenCount(gridThw: $0, configuration: .qwen4_35BA3B)
    }
  }

  /// Image embeddings `[tokenCount, hiddenSize]`, loading the vision tower from the same store on
  /// the first image. Nil when the image or the tower cannot load. The tower runs FP32 off the
  /// neural accelerators: their reduced-precision FP32 GEMMs move its rows by 24% over the 27
  /// layers, and FP16 activations by 8%.
  private func encodeImage(graph: DynamicGraph, image: Qwen3_5Image)
    -> DynamicGraph.Tensor<Float16>?
  {
    guard let patches = image.patches() else { return nil }
    let configuration = Qwen3_5VisionConfiguration.qwen4_35BA3B
    if storage.visionPositionEmbedding == nil {
      graph.openStore(filePath, flags: .readOnly) { store in
        storage.visionPositionEmbedding = store.read(
          "model.visual.pos_embed.weight", codec: [.externalData])
      }
    }
    guard let positionEmbedding = storage.visionPositionEmbedding else { return nil }
    let flags = DynamicGraph.flags
    DynamicGraph.flags.insert(.disableMFANeuralAccelerators)
    defer { DynamicGraph.flags = flags }
    let grid = [image.grid]
    let inputs: [DynamicGraph.AnyTensor] = [
      graph.variable(patches.toGPU(0)),
      graph.variable(
        Qwen3_5VisionPositionEmbedding(
          weight: positionEmbedding, gridThw: grid, configuration: configuration, of: Float.self
        ).toGPU(0)),
      graph.variable(
        Qwen3_5VisionRotaryEmbedding(gridThw: grid, configuration: configuration, of: Float.self)
          .toGPU(0)),
      graph.variable(Qwen3_5VisionSequenceOffsets(gridThw: grid).offsets.toGPU(0)),
    ]
    let vision = storage.vision
    if !storage.isVisionLoaded {
      vision.compile(image.grid, inputs: inputs)
      let result = try? graph.openStore(filePath, flags: .readOnly) { store in
        try store.read("vision_model", model: vision, strict: true, codec: [.jit, .externalData])
      }
      guard let result, (try? result.get()) != nil else { return nil }
      storage.isVisionLoaded = true
    }
    // A conversion of its own, as the model reuses its outputs in its next call.
    let embeddings = DynamicGraph.Tensor<Float16>(
      from: vision(image.grid, inputs: inputs[0], Array(inputs.dropFirst()))[0].as(of: Float.self))
    // The tower has run before the flags go back.
    graph.joined()
    return embeddings
  }

  /// Prefills `tokens` after the `tokenOffset` tokens `kvCache` holds, then generates until a stop
  /// token, which is evaluated and returned last. Every returned token is in the cache, except the
  /// one pending prediction a pause returns; an abort returns only evaluated tokens. The handler
  /// gets the prefilled count and length during prefill, then the cached length twice and the
  /// tokens so far. Thinking samples at T = 1 with min-p 0.05; the output after it decodes greedily
  /// when `deterministic`, and otherwise samples at T = 0.7 with min-p 0.05.
  public mutating func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    thinkingBudget: Int, deterministic: Bool = true, kvCache: inout KVCache,
    contextTokens: [Int32], contextCache: Qwen4ContextCache, embedSpans: [EmbedSpan] = [],
    projectPath: String? = nil, shouldSaveCheckpoint: () -> Bool = { true },
    continuationHandler: (Int, Int, [Int32], Statistics) -> ContinuationState
  ) -> [Int32] {
    os_unfair_lock_lock(&storage.lock)
    defer { os_unfair_lock_unlock(&storage.lock) }
    let originalFlags = DynamicGraph.flags
    // The caches grow every step; specializing attention on their length compiles a kernel each.
    DynamicGraph.flags.insert(.disableMFAAttentionSpecializingC)
    // A read of the n-gram file can take longer than an iPad's GPU lets a kernel wait, so a device
    // under 32 GiB waits for the rows on the CPU.
    if ProcessInfo.processInfo.physicalMemory < 32 * 1_024 * 1_024 * 1_024 {
      DynamicGraph.flags.insert(.disableMFANGramLookupFastFence)
    }
    defer { DynamicGraph.flags = originalFlags }
    let originalWeightsStreamingWatermarkBytes = DynamicGraph.weightsStreamingWatermarkBytes
    if let weightsStreamingWatermarkBytes {
      DynamicGraph.weightsStreamingWatermarkBytes = weightsStreamingWatermarkBytes
    }
    defer { DynamicGraph.weightsStreamingWatermarkBytes = originalWeightsStreamingWatermarkBytes }
    recentInteractionStatistics.append(Statistics())
    if recentInteractionStatistics.count > Self.recentStatisticsLimit {
      recentInteractionStatistics.removeFirst()
    }
    let statisticsIndex = recentInteractionStatistics.count - 1
    let tokenLength = tokens.shape[0]
    guard continuationHandler(0, tokenLength, [], statistics) == .continue else { return [] }
    let totalLength = tokenOffset + tokenLength
    guard tokenLength > 0, totalLength < Self.maximumContextLength,
      contextTokens.count == totalLength,
      kvCache.isEmpty ? tokenOffset == 0 : kvCache.tokenLength == tokenOffset
    else { return [] }
    let configuration = self.configuration
    let visionConfiguration = Qwen3_5VisionConfiguration.qwen4_35BA3B
    let headDim = configuration.headDim
    let indexerDim = configuration.indexerHeadDim
    let pool = configuration.indexerPool
    let model = storage.model
    let shouldRestore = kvCache.isEmpty
    var capacity = Self.cacheCapacity(for: totalLength + 1)
    Self.resizeCaches(
      graph: graph, kvCache: &kvCache, capacity: capacity, configuration: configuration)
    var hasher = ContextCachePrefixHasher(modelFilePath: filePath)
    let restoredTokenLength =
      shouldRestore
      ? contextCache.restore(
        graph: graph, tokens: contextTokens, configuration: configuration, kvCache: &kvCache,
        hasher: &hasher, embeddingSpans: embedSpans) : 0
    let prefillStart = min(restoredTokenLength, tokenLength - 1)
    kvCache.tokenLength = tokenOffset + prefillStart

    let table = Qwen4NGramTable(configuration: configuration)
    if storage.ngramTable == nil {
      storage.ngramTable = Tensor<UInt8>(
        .GPU(0), format: .NHWC, shape: [table.rows, configuration.ngramRowBytes],
        filePath: ngramFilePath, mode: Self.ngramMapping)
    }
    guard let ngramTable = storage.ngramTable else { return [] }
    // The hash's multipliers, each head's table size and first row, and the table.
    let ngramInputs: [DynamicGraph.AnyTensor] = [
      graph.variable(
        Tensor<Int64>(
          table.multipliers.map { Int64(bitPattern: $0) }, kind: .CPU, format: .NHWC,
          shape: [table.multipliers.count]
        ).toGPU(0)),
      graph.variable(
        Tensor<Int32>(
          table.sizes.map { Int32($0) }, kind: .CPU, format: .NHWC, shape: [table.sizes.count]
        ).toGPU(0)),
      graph.variable(
        Tensor<Int32>(
          table.offsets.map { Int32($0) }, kind: .CPU, format: .NHWC, shape: [table.offsets.count]
        ).toGPU(0)),
      graph.variable(ngramTable),
    ]
    // NNC stops reading dimensions at the first zero, so an empty input starts with zero.
    let emptyTokens = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Int32.self)
    let emptyInjected = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Float16.self)
    let emptyPoolRotary = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Float16.self)
    // Tensor.toGPU waits for the GPU, so a step's copies to it run on the stream instead, from CPU
    // tensors kept here until the step has run.
    var tensorsToGPU = [AnyTensor]()
    func upload<Element: TensorNumeric>(_ tensor: Tensor<Element>) -> DynamicGraph.Tensor<Element> {
      tensorsToGPU.append(tensor)
      return graph.variable(tensor).toGPU(0)
    }
    // The indexer's unit head weights, by row count.
    var headWeights = [Int: DynamicGraph.Tensor<Float16>]()
    func unitHeadWeights(_ count: Int) -> DynamicGraph.Tensor<Float16> {
      if let weights = headWeights[count] { return weights }
      let weights = graph.variable(
        .GPU(0), .WC(count, configuration.indexerHeads), of: Float16.self)
      weights.full(1)
      headWeights[count] = weights
      return weights
    }
    // The tokens the n-gram hash reads before `position`, end of text when there are fewer.
    var runningContextTokens = contextTokens
    func ngramContext(before position: Int) -> DynamicGraph.Tensor<Int32> {
      let count = configuration.ngramSize - 1
      return upload(
        Tensor<Int32>(
          Array(repeating: configuration.eosTokenID, count: max(0, count - position))
            + runningContextTokens[max(0, position - count)..<position], kind: .CPU,
          format: .NHWC, shape: [count]))
    }
    let checkpointStride = contextCache.checkpointStride
    let sliceStride = Qwen4ContextCache.checkpointStorageStride
    let prefillStride = max(
      checkpointStride, chunkedPrefillMaxLength / checkpointStride * checkpointStride)
    let prefillCheckpoint = contextCache.canSave ? totalLength / sliceStride * sliceStride : 0
    func saveCheckpoint(_ cache: KVCache) {
      contextCache.save(
        graph: graph, tokens: runningContextTokens, checkpointLength: cache.tokenLength,
        startLength: tokenOffset + prefillStart, configuration: configuration,
        kvCache: cache, hasher: &hasher, embeddingSpans: embedSpans)
    }
    func chunkLength(start: Int) -> Int {
      let position = tokenOffset + start
      let nextCheckpoint = (position / prefillStride + 1) * prefillStride
      // Gated DeltaNet returns its state only at the end of a chunk. Keep full prefill chunks
      // and split off the tail so we can checkpoint the last complete slice.
      let end = position < prefillCheckpoint ? prefillCheckpoint : totalLength
      return min(chunkedPrefillMaxLength, end - position, nextCheckpoint - position)
    }
    // Compile the largest chunk with the whole cache visible, and decode at the largest cached
    // length, so the tensor arena is reserved once per capacity: an arena a later shape outgrows is
    // rebuilt from scratch. Only the inputs' shapes matter here.
    func compile(cached: Int, count: Int, isEager: Bool) {
      let ids = graph.variable(.GPU(0), format: .NHWC, shape: [count], of: Int32.self)
      let newPools = (cached + count) / pool - cached / pool
      model.compile(
        (cached: cached, count: count),
        inputs: [
          ids, emptyInjected, emptyTokens,
          graph.variable(.GPU(0), .NHWC(1, count, 1, headDim), of: Float16.self),
          graph.variable(
            .GPU(0), format: .NHWC,
            shape: newPools > 0 ? [1, newPools, 1, indexerDim] : [0],
            of: Float16.self),
          unitHeadWeights(count),
          graph.variable(
            .GPU(0), format: .NHWC, shape: [configuration.ngramSize - 1], of: Int32.self),
          ids,
        ] + ngramInputs + Self.cacheInputs(kvCache, cached: cached, count: count),
        isEager: isEager)
    }
    func compilePrefill(isEager: Bool) {
      let chunk = min(chunkedPrefillMaxLength, capacity - 1)
      compile(cached: capacity - chunk, count: chunk, isEager: isEager)
    }
    if !storage.isLoaded {
      compilePrefill(isEager: false)
      DynamicGraph.setWholeFileMappingSizeLimit(
        Qwen4ResidentMappingSize(checkpoint: filePath, configuration: configuration))
      let result = try? graph.openStore(filePath, flags: .readOnly) { store in
        try store.read(
          "text_model", model: model, strict: true,
          codec: [.jit, .i8x, .ezm7, .externalData(.wholeFile)]
        ) { name, _, _, _ in
          // Streaming layers read only the routed banks on demand. Map the separate
          // shared expert back to its slots in the checkpoint's fused projections.
          guard name.contains(".mlp."),
            let layer = name.components(separatedBy: "layers.").last?
              .components(separatedBy: ".").first.flatMap(Int.init),
            configuration.isStreamingLayer(layer)
          else { return .continue(name) }
          if name.contains(".mlp.experts") {
            return .continue(
              name
                .replacingOccurrences(
                  of: ".mlp.experts.streaming_gate-0-0]", with: ".mlp.experts-0-0]"
                )
                .replacingOccurrences(
                  of: ".mlp.experts.streaming_up-0-0]", with: ".mlp.experts-0-1]"),
              codec: [.jit, .externalOnDemand, .i8x])
          }
          return .continue(
            name
              .replacingOccurrences(of: ".mlp.shared_experts-0-0]", with: ".mlp.experts-0-2]")
              .replacingOccurrences(of: ".mlp.shared_experts-0-1]", with: ".mlp.experts-0-3]")
              .replacingOccurrences(
                of: ".mlp.shared_experts.down_proj-0-0]", with: ".mlp.experts.down_proj-0-1]"))
        }
      }
      DynamicGraph.setWholeFileMappingSizeLimit(0)
      guard let result, (try? result.get()) != nil else { return [] }
      // Keep whole-file weights pinned across interactions; model destruction releases them.
      model.pinMemory = true
      storage.isLoaded = true
    }
    compilePrefill(isEager: true)
    // With the context restored and the weights loaded, before the timed prefill.
    guard continuationHandler(prefillStart, tokenLength, [], statistics) == .continue else {
      return []
    }

    // The current assistant turn decides whether thinking is still open and how much of the budget
    // it used, so a resumed generation keeps both.
    var thinkingEnded = thinkingBudget <= 0
    var thinkingTokenCount = 0
    if !thinkingEnded, let turnStart = contextTokens.lastIndex(of: Self.messageStartToken) {
      let turn = contextTokens[(turnStart + 1)...]
      if turn.contains(Self.thinkEndToken) || turn.contains(Self.toolCallStartToken) {
        thinkingEnded = true
      } else if let thinkStart = turn.firstIndex(of: Self.thinkStartToken) {
        thinkingTokenCount = contextTokens.count - thinkStart - 1
      }
    }
    func select(_ logits: DynamicGraph.Tensor<Float16>) -> DynamicGraph.Tensor<Int32> {
      // A temperature and a min-p of 0.05 over the tempered distribution, as a window below the
      // largest logit.
      let temperature: Float
      if !thinkingEnded {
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
    // Out of thinking budget, the next token closes thinking.
    func forcingThinkingEnd(_ token: DynamicGraph.Tensor<Int32>) -> DynamicGraph.Tensor<Int32> {
      guard !thinkingEnded, thinkingTokenCount >= thinkingBudget else { return token }
      return graph.variable(
        Tensor<Int32>([Self.thinkEndToken], kind: .CPU, format: .NHWC, shape: [1]).toGPU(0))
    }

    // Images encode when a chunk first reaches them. One that cannot keeps its placeholder rows.
    var encodedImages =
      [[UInt8]: (embeddings: DynamicGraph.Tensor<Float16>, grid: (t: Int, h: Int, w: Int))]()
    var unavailableImages = Set<[UInt8]>()
    func encodeImages(overlapping range: Range<Int>) {
      for span in embedSpans
      where Int(span.start) < range.upperBound
        && Int(span.end) > range.lowerBound && encodedImages[span.digest] == nil
        && !unavailableImages.contains(span.digest)
      {
        if span.kind == .image, span.digest.count == 32, let projectPath {
          let path = EmbedsFileStore(projectPath: projectPath).filePath(for: Data(span.digest))
          if let image = Qwen3_5Image(filePath: path, configuration: visionConfiguration) {
            if Array(image.digest) != span.digest {
              print("Warning: Qwen4 image digest mismatch at \(path).")
            }
            if image.tokenCount == span.length {
              if let embeddings = encodeImage(graph: graph, image: image) {
                encodedImages[span.digest] = (embeddings, image.grid)
              }
            } else {
              print(
                "Warning: Qwen4 image token count changed from \(span.length) to \(image.tokenCount) at \(path)."
              )
            }
          }
        }
        if encodedImages[span.digest] == nil {
          print(
            "Warning: Qwen4 image at token \(span.start) is unavailable; using image placeholder tokens."
          )
          unavailableImages.insert(span.digest)
        }
      }
    }
    // The rotary rows of `range`, and of the first tokens of the 4-token groups it completes, by
    // their M-RoPE positions. A text row's three positions are its index plus the cache's delta. An
    // image's rows share the temporal position its first row would have as text and count their
    // rows and columns from it along the other two, and the text after it continues past the longer
    // of the two (Qwen3_5MakeMultimodalPositionIDs).
    func rotary(
      _ range: Range<Int>, image: (span: EmbedSpan, grid: (t: Int, h: Int, w: Int))? = nil
    ) -> (rows: Tensor<Float16>, pools: Tensor<Float16>?) {
      var rows = Qwen3_5MultimodalPositionIDs(temporal: [], height: [], width: [], ropeDelta: 0)
      func text(_ range: Range<Int>) {
        let positions = range.map { $0 + kvCache.ropeDelta }
        rows.temporal += positions
        rows.height += positions
        rows.width += positions
      }
      if let image {
        let start = Int(image.span.start)
        let end = Int(image.span.end)
        let columns = image.grid.w / visionConfiguration.spatialMergeSize
        let extent = max(image.grid.h, image.grid.w) / visionConfiguration.spatialMergeSize
        text(range.lowerBound..<max(range.lowerBound, start))
        // A chunk that resumes within the image finds its first row's position from the delta the
        // image's first chunk left.
        let base: Int
        if start >= range.lowerBound {
          base = start + kvCache.ropeDelta
          kvCache.ropeDelta = base + extent - end
        } else {
          base = end + kvCache.ropeDelta - extent
        }
        for row in max(range.lowerBound, start)..<min(range.upperBound, end) {
          rows.temporal.append(base)
          rows.height.append(base + (row - start) / columns)
          rows.width.append(base + (row - start) % columns)
        }
        text(min(range.upperBound, end)..<range.upperBound)
      } else {
        text(range)
      }
      func position(_ row: Int) -> (temporal: Int, height: Int, width: Int) {
        let index = row - range.lowerBound
        return (rows.temporal[index], rows.height[index], rows.width[index])
      }
      // A group opened before `range` has its first token's position from the cache.
      let groups = ((range.lowerBound / pool)..<(range.upperBound / pool)).map {
        $0 * pool >= range.lowerBound ? position($0 * pool) : kvCache.openGroupPosition!
      }
      let open = range.upperBound / pool * pool
      if open == range.upperBound {
        kvCache.openGroupPosition = nil
      } else if open >= range.lowerBound {
        kvCache.openGroupPosition = position(open)
      }
      return (
        Qwen4RotaryEmbedding(
          Float16.self, positions: rows, width: headDim, configuration: configuration),
        groups.isEmpty
          ? nil
          : Qwen4RotaryEmbedding(
            Float16.self,
            positions: Qwen3_5MultimodalPositionIDs(
              temporal: groups.map(\.temporal), height: groups.map(\.height),
              width: groups.map(\.width), ropeDelta: 0), width: indexerDim,
            configuration: configuration)
      )
    }

    var pendingToken: DynamicGraph.Tensor<Int32>?
    // A chunk with image rows does not fit the tensor arena compilePrefill reserved, so ccv plans
    // one for that chunk alone, which a text chunk or decode at a longer cache then outgrows and
    // plans again. Restore the reservation once, at the first text-only chunk after image chunks
    // or at the end of prefill, after the queued reads of the old arena finish.
    var shouldCompilePrefill = false
    var chunkStart = prefillStart
    let prefillStartTime = CACurrentMediaTime()
    var checkpointDuration: CFTimeInterval = 0
    let initialPrefillDuration = recentInteractionStatistics[statisticsIndex].prefillDurationSoFar
    let isStreaming = (0..<configuration.layers).contains(where: configuration.isStreamingLayer)
    do {
      if isStreaming { GenerationBackgroundPause.begin() }
      defer { if isStreaming { GenerationBackgroundPause.end(graph: graph) } }
      while chunkStart < tokenLength {
        // Each chunk drains what it autoreleases too.
        autoreleasepool {
          if GenerationMemoryWarning.take() { graph.garbageCollect() }
          let position = tokenOffset + chunkStart
          var end = position + chunkLength(start: chunkStart)
          encodeImages(overlapping: position..<end)
          // A chunk holds at most one image, with text rows before and after it, the order
          // Qwen4CausalLM takes, so it ends where the next image starts. Unavailable images stay
          // text rows.
          let images = embedSpans.filter {
            Int($0.start) < end && Int($0.end) > position && encodedImages[$0.digest] != nil
          }.sorted { $0.start < $1.start }
          if images.count > 1 { end = Int(images[1].start) }
          let length = end - position
          // Every id of the chunk, placeholders included, which the n-gram hash reads.
          let ids = tokens.reshaped(
            format: .NHWC, shape: [length], offset: [chunkStart], strides: [1]
          ).copied()
          var leading: [DynamicGraph.AnyTensor] = [ids, emptyInjected, emptyTokens]
          var image: (span: EmbedSpan, grid: (t: Int, h: Int, w: Int))?
          if let span = images.first, let encoded = encodedImages[span.digest] {
            let textEnd = max(position, Int(span.start))
            let postStart = min(end, Int(span.end))
            leading = [
              textEnd > position
                ? tokens.reshaped(
                  format: .NHWC, shape: [textEnd - position], offset: [chunkStart], strides: [1]
                ).copied() : emptyTokens,
              encoded.embeddings.reshaped(
                .WC(postStart - textEnd, configuration.hiddenSize),
                offset: [textEnd - Int(span.start), 0], strides: [configuration.hiddenSize, 1]
              ).copied(),
              postStart < end
                ? tokens.reshaped(
                  format: .NHWC, shape: [end - postStart], offset: [postStart - tokenOffset],
                  strides: [1]
                ).copied() : emptyTokens,
            ]
            image = (span, encoded.grid)
          }
          if embedSpans.contains(where: {
            Int($0.start) < end && Int($0.end) > position && unavailableImages.contains($0.digest)
          }) {
            kvCache.hasPaddedImages = true
          }
          if images.isEmpty && shouldCompilePrefill {
            graph.joined()
            tensorsToGPU = []
            compilePrefill(isEager: true)
            shouldCompilePrefill = false
          }
          if isStreaming { GenerationBackgroundPause.pauseWhenBackground(graph: graph) }
          let flags = DynamicGraph.flags
          // Partial chunks would otherwise specialize every GEMM on a new M.
          if length != min(chunkedPrefillMaxLength, capacity - 1) {
            DynamicGraph.flags.insert(.disableMFAGEMMSpecializingM)
          }
          let chunkRotary = rotary(position..<end, image: image)
          let outputs = model(
            (cached: position, count: length), inputs: leading[0],
            Array(leading.dropFirst()) + [
              upload(chunkRotary.rows), chunkRotary.pools.map { upload($0) } ?? emptyPoolRotary,
              unitHeadWeights(length), ngramContext(before: position), ids,
            ] + ngramInputs + Self.cacheInputs(kvCache, cached: position, count: length))
          DynamicGraph.flags = flags
          if !images.isEmpty {
            shouldCompilePrefill = true
          }
          Self.keepStates(&kvCache)
          kvCache.tokenLength = position + length
          chunkStart += length
          if chunkStart == tokenLength {
            pendingToken = forcingThinkingEnd(select(outputs[0].as(of: Float16.self)))
            if shouldCompilePrefill {
              graph.joined()
              tensorsToGPU = []
              compilePrefill(isEager: true)
              shouldCompilePrefill = false
            }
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
          } else if chunkStart == tokenLength {
            graph.joined()
          }
          recentInteractionStatistics[statisticsIndex].prefillDurationSoFar =
            Float(CACurrentMediaTime() - prefillStartTime - checkpointDuration)
            + initialPrefillDuration
          recentInteractionStatistics[statisticsIndex].prefillTokensSoFar += length
        }
        switch continuationHandler(chunkStart, tokenLength, [], statistics) {
        case .continue:
          break
        case .pause:
          let pending = pendingToken.map { [$0.toCPU()[0]] } ?? []
          graph.joined()
          return pending
        case .abort:
          graph.joined()
          return []
        }
      }
    }
    // The final chunk has finished, including its uploads.
    tensorsToGPU = []
    // A pause can return a pending stop token. After replaying it into the cache, the turn is done.
    if let last = contextTokens.last, Self.stopTokens.contains(last) { return [] }
    guard var pendingToken else { return [] }

    let queueWatermark = DynamicGraph.queueWatermark
    DynamicGraph.queueWatermark = queueWatermark * 16
    defer { DynamicGraph.queueWatermark = queueWatermark }
    var generated = [Int32]()
    let decodeStartTime = CACurrentMediaTime()
    let initialDecodeDuration =
      recentInteractionStatistics[statisticsIndex].tokenGenerationDurationSoFar
    // Decode steps copy their rotary rows on the GPU, from tables that reach the cache's capacity,
    // so no step waits on an upload. The copy matters: bound as an offset view, the table changes
    // the output.
    var decodeRotaryStart = kvCache.tokenLength
    func decodeRotary() -> (rows: DynamicGraph.Tensor<Float16>, pools: DynamicGraph.Tensor<Float16>)
    {
      decodeRotaryStart = kvCache.tokenLength
      // Its group positions are the cache's as the steps reach them, so the cache keeps its own.
      let (ropeDelta, openGroupPosition) = (kvCache.ropeDelta, kvCache.openGroupPosition)
      let tables = rotary(decodeRotaryStart..<capacity)
      (kvCache.ropeDelta, kvCache.openGroupPosition) = (ropeDelta, openGroupPosition)
      return (
        graph.variable(tables.rows.toGPU(0)),
        tables.pools.map { graph.variable($0.toGPU(0)) } ?? emptyPoolRotary
      )
    }
    var decodeTables = decodeRotary()
    compile(cached: capacity - 1, count: 1, isEager: true)
    // Pipelined: the token sampled last step feeds this one while the CPU reads it back, so
    // building the next step overlaps the GPU running the current one.
    if isStreaming { GenerationBackgroundPause.begin() }
    defer { if isStreaming { GenerationBackgroundPause.end(graph: graph) } }
    // The pending snapshot shares the KV buffers. Clear it every 4,096 tokens so it cannot
    // keep the old buffers alive when the cache grows on the next step.
    var pendingCheckpoint: KVCache?
    defer {
      recentInteractionStatistics[statisticsIndex].tokenGenerationDurationSoFar =
        Float(CACurrentMediaTime() - decodeStartTime) + initialDecodeDuration
      if let pendingCheckpoint, shouldSaveCheckpoint() {
        autoreleasepool { saveCheckpoint(pendingCheckpoint) }
      }
    }
    while kvCache.tokenLength < Self.maximumContextLength {
      var result: [Int32]?
      // Each step drains what it autoreleases, Metal command buffers among them: a long reply would
      // otherwise hold all of them until the call returns.
      autoreleasepool {
        if GenerationMemoryWarning.take() { graph.garbageCollect() }
        let position = kvCache.tokenLength
        if position + 1 > capacity {
          graph.joined()
          tensorsToGPU = []
          capacity = Self.cacheCapacity(for: position + 1)
          Self.resizeCaches(
            graph: graph, kvCache: &kvCache, capacity: capacity, configuration: configuration)
          decodeTables = decodeRotary()
          compile(cached: capacity - 1, count: 1, isEager: true)
        }
        let pending = pendingToken.toCPU()
        let earlierUploads = tensorsToGPU.count
        let row = position - decodeRotaryStart
        let group = position / pool - decodeRotaryStart / pool
        if isStreaming { GenerationBackgroundPause.pauseWhenBackground(graph: graph) }
        let outputs = model(
          (cached: position, count: 1), inputs: pendingToken,
          [
            emptyInjected, emptyTokens,
            decodeTables.rows.reshaped(
              .NHWC(1, 1, 1, headDim), offset: [0, row, 0, 0],
              strides: [headDim, headDim, headDim, 1]
            ).copied(),
            (position + 1).isMultiple(of: pool)
              ? decodeTables.pools.reshaped(
                .NHWC(1, 1, 1, indexerDim), offset: [0, group, 0, 0],
                strides: [indexerDim, indexerDim, indexerDim, 1]
              ).copied() : emptyPoolRotary,
            unitHeadWeights(1), ngramContext(before: position), pendingToken,
          ] + ngramInputs + Self.cacheInputs(kvCache, cached: position, count: 1))
        Self.keepStates(&kvCache)
        kvCache.tokenLength = position + 1
        if kvCache.tokenLength.isMultiple(of: pool) {
          kvCache.openGroupPosition = nil
        } else if position.isMultiple(of: pool) {
          let textPosition = position + kvCache.ropeDelta
          kvCache.openGroupPosition = (textPosition, textPosition, textPosition)
        }
        let token = pending[0]
        // The step before has finished, and with it the uploads it read.
        tensorsToGPU.removeFirst(earlierUploads)
        if token == Self.thinkEndToken || token == Self.toolCallStartToken {
          thinkingEnded = true
        } else if !thinkingEnded {
          thinkingTokenCount += 1
        }
        pendingToken = forcingThinkingEnd(select(outputs[0].as(of: Float16.self)))
        generated.append(token)
        runningContextTokens.append(token)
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
        recentInteractionStatistics[statisticsIndex].tokenGeneratedSoFar += 1
        recentInteractionStatistics[statisticsIndex].tokenGenerationDurationSoFar =
          Float(CACurrentMediaTime() - decodeStartTime) + initialDecodeDuration
        if Self.stopTokens.contains(token) {
          graph.joined()
          result = generated
          return
        }
        switch continuationHandler(kvCache.tokenLength, kvCache.tokenLength, generated, statistics)
        {
        case .continue:
          break
        case .pause:
          result = generated + [pendingToken.toCPU()[0]]
          graph.joined()
        case .abort:
          graph.joined()
          result = generated
        }
      }
      if let result { return result }
    }
    // The context is full: the last prediction stays pending.
    let pending = pendingToken.toCPU()[0]
    graph.joined()
    return generated + [pending]
  }

  /// Cache capacity grows in 4,096-row pages.
  private static func cacheCapacity(for tokenLength: Int) -> Int {
    min(maximumContextLength, (tokenLength + 4_095) / 4_096 * 4_096)
  }

  /// Each layer's inputs in order: the PLE rows and where the next ones go, then the Gated DeltaNet
  /// states and where their next values go, or exactly the visible key/value and indexer rows and
  /// the pooled rows.
  static func cacheInputs(_ kvCache: KVCache, cached: Int, count: Int)
    -> [DynamicGraph.AnyTensor]
  {
    kvCache.layers.flatMap { layer -> [DynamicGraph.AnyTensor] in
      if let keyValues = layer.keyValues, let indexer = layer.indexer, let pooled = layer.pooled {
        return [
          keyValues.reshaped(.NHWC(1, cached + count, keyValues.shape[2], keyValues.shape[3])),
          indexer.reshaped(.NHWC(1, cached + count, 1, indexer.shape[3])), pooled,
        ]
      }
      return layer.pleStates + [
        layer.convStates[0], layer.recurrentStates[0], layer.convStates[1],
        layer.recurrentStates[1],
      ]
    }
  }

  /// After a call, the states it wrote are the current ones.
  private static func keepStates(_ kvCache: inout KVCache) {
    for index in kvCache.layers.indices where !kvCache.layers[index].convStates.isEmpty {
      kvCache.layers[index].convStates.swapAt(0, 1)
      kvCache.layers[index].recurrentStates.swapAt(0, 1)
      if !kvCache.layers[index].pleStates.isEmpty {
        kvCache.layers[index].pleStates.swapAt(0, 1)
      }
    }
  }

  /// Allocates empty caches, or grows the QSA caches to `capacity`, keeping their rows.
  static func resizeCaches(
    graph: DynamicGraph, kvCache: inout KVCache, capacity: Int,
    configuration: Qwen4ModelConfiguration
  ) {
    let heads = configuration.keyValueHeads
    let width = 2 * configuration.headDim
    let indexerWidth = configuration.indexerHeadDim
    let pools = max(1, capacity / configuration.indexerPool)
    if kvCache.isEmpty {
      graph.garbageCollect()
      func states<Element: TensorNumeric>(_ format: TensorShapeFormat, of: Element.Type)
        -> [DynamicGraph.Tensor<Element>]
      {
        (0..<2).map { _ in
          let state = graph.variable(.GPU(0), format, of: Element.self)
          state.full(0)
          return state
        }
      }
      kvCache.layers = (0..<configuration.layers).map { layerIndex in
        var layer = KVCache.Layer()
        if configuration.isLinearAttentionLayer(layerIndex) {
          layer.convStates = states(
            .NHWC(1, configuration.linearConvKernel - 1, 1, configuration.linearConvDim),
            of: Float16.self)
          layer.recurrentStates = states(
            .NHWC(
              1, configuration.linearValueHeads, configuration.linearHeadDim,
              configuration.linearHeadDim), of: Float.self)
          if layerIndex == configuration.pleLayer {
            layer.pleStates = states(
              .NHWC(1, configuration.pleConvTaps - 1, 1, configuration.hcHiddenSize),
              of: Float16.self)
          }
        } else {
          layer.keyValues = graph.variable(
            .GPU(0), .NHWC(1, capacity, heads, width), of: Float16.self)
          layer.indexer = graph.variable(
            .GPU(0), .NHWC(1, capacity, 1, indexerWidth), of: Float16.self)
          layer.pooled = graph.variable(.GPU(0), .WC(pools, indexerWidth), of: Float16.self)
        }
        return layer
      }
      kvCache.tokenLength = 0
      return
    }
    let existingCapacity = kvCache.capacity
    guard existingCapacity < capacity else { return }
    let existingPools = max(1, existingCapacity / configuration.indexerPool)
    for index in kvCache.layers.indices {
      guard let keyValues = kvCache.layers[index].keyValues,
        let indexer = kvCache.layers[index].indexer, let pooled = kvCache.layers[index].pooled
      else { continue }
      var newKeyValues = graph.variable(
        .GPU(0), .NHWC(1, capacity, heads, width), of: Float16.self)
      newKeyValues[0..<1, 0..<existingCapacity, 0..<heads, 0..<width] = keyValues
      var newIndexer = graph.variable(
        .GPU(0), .NHWC(1, capacity, 1, indexerWidth), of: Float16.self)
      newIndexer[0..<1, 0..<existingCapacity, 0..<1, 0..<indexerWidth] = indexer
      var newPooled = graph.variable(.GPU(0), .WC(pools, indexerWidth), of: Float16.self)
      newPooled[0..<existingPools, 0..<indexerWidth] = pooled
      kvCache.layers[index].keyValues = newKeyValues
      kvCache.layers[index].indexer = newIndexer
      kvCache.layers[index].pooled = newPooled
    }
    graph.garbageCollect()
  }
}
