import BinaryResources
import Darwin
import DataModels
import Dispatch
import Foundation
import LLM
import NNC
import ProjectHistoryManager
import QuartzCore
import SQLite3
import Tokenizer
import os.lock

extension DeviceCapability.WeightsStreaming {
  // Each release has different per-layer expert sizes and routing frequencies.
  // See Debug/DeepSeek4_1ResidentSlots.md for the i2x calibrations.
  func expertResidentSlotsForDeepSeek4_1(minor: LLMVersion.Minor?) -> [Int] {
    if minor == ._1214 {
      return expertResidentSlotsForDeepSeek4_1Flash1214
    }
    // Older releases and checkpoints without a known minor keep the 1017 allocation.
    switch self {
    case .minimal, ._8GiB, ._16GiB:
      return [
        12, 12, 20, 16, 16, 20, 16, 16, 16, 20,
        16, 16, 16, 20, 20, 16, 16, 20, 20, 20,
        20, 16, 20, 16, 20, 16, 16, 20, 20, 20,
        16, 16, 20, 16, 16, 20, 16, 16, 20, 16,
      ]
    case ._24GiB:
      return [
        64, 32, 44, 36, 36, 36, 32, 32, 32, 36,
        36, 32, 44, 44, 44, 44, 36, 44, 44, 52,
        36, 32, 36, 32, 36, 28, 32, 32, 36, 36,
        28, 32, 40, 36, 36, 40, 32, 44, 52, 44,
      ]
    case ._32GiB:
      return [
        104, 84, 72, 52, 64, 52, 44, 52, 44, 52,
        56, 52, 64, 72, 64, 64, 52, 64, 60, 84,
        52, 44, 52, 52, 56, 44, 44, 52, 52, 56,
        44, 52, 60, 52, 56, 56, 52, 72, 72, 72,
      ]
    case ._40GiB:
      return [
        144, 112, 92, 72, 84, 72, 56, 64, 60, 72,
        76, 72, 80, 92, 84, 92, 72, 84, 76, 112,
        68, 64, 72, 84, 72, 56, 64, 76, 72, 72,
        64, 72, 84, 76, 72, 76, 76, 92, 92, 92,
      ]
    case ._48GiB:
      return [
        172, 152, 116, 84, 104, 96, 72, 84, 76, 88,
        92, 92, 100, 112, 96, 116, 84, 104, 92, 132,
        84, 76, 92, 104, 92, 72, 84, 104, 92, 92,
        84, 92, 104, 96, 96, 104, 104, 116, 116, 112,
      ]
    case ._56GiB:
      return [
        208, 192, 140, 104, 124, 112, 88, 104, 92, 104,
        108, 108, 116, 132, 116, 144, 96, 124, 108, 160,
        100, 92, 108, 132, 112, 88, 104, 124, 112, 112,
        104, 112, 124, 116, 116, 120, 124, 144, 140, 136,
      ]
    case ._64GiB:
      return [
        240, 220, 164, 124, 148, 136, 104, 120, 104, 120,
        124, 124, 136, 160, 136, 168, 112, 148, 128, 180,
        120, 108, 128, 156, 128, 104, 120, 152, 132, 136,
        116, 132, 144, 136, 140, 144, 144, 168, 164, 156,
      ]
    case ._72GiB:
      return [
        260, 248, 180, 140, 172, 160, 116, 140, 120, 140,
        140, 140, 156, 180, 152, 192, 124, 168, 144, 200,
        136, 124, 148, 180, 148, 124, 140, 180, 152, 160,
        144, 156, 168, 160, 160, 164, 164, 188, 188, 180,
      ]
    case .disabled:
      return Array(repeating: 384, count: 40)
    }
  }

  private var expertResidentSlotsForDeepSeek4_1Flash1214: [Int] {
    switch self {
    case .minimal, ._8GiB, ._16GiB:
      return [
        12, 16, 20, 20, 16, 20, 16, 20, 20, 20,
        20, 20, 20, 20, 20, 20, 24, 20, 24, 16,
        20, 16, 20, 16, 20, 20, 20, 20, 16, 20,
        20, 16, 20, 20, 24, 24, 20, 20, 20, 16,
      ]
    case ._24GiB:
      return [
        72, 44, 44, 44, 44, 36, 32, 32, 44, 36,
        44, 44, 48, 52, 44, 52, 44, 44, 44, 44,
        32, 32, 32, 32, 36, 32, 36, 32, 28, 32,
        36, 28, 40, 36, 40, 40, 36, 44, 52, 44,
      ]
    case ._32GiB:
      return [
        112, 92, 72, 64, 64, 56, 44, 52, 60, 56,
        64, 64, 72, 72, 68, 84, 64, 64, 64, 76,
        52, 44, 52, 52, 52, 44, 52, 44, 40, 48,
        56, 44, 56, 52, 60, 56, 64, 64, 72, 72,
      ]
    case ._40GiB:
      return [
        156, 124, 92, 76, 92, 76, 64, 72, 76, 76,
        84, 88, 92, 96, 88, 112, 76, 88, 80, 104,
        64, 60, 68, 72, 68, 64, 72, 64, 52, 64,
        76, 64, 76, 72, 76, 76, 84, 92, 96, 96,
      ]
    case ._48GiB:
      return [
        192, 164, 116, 96, 112, 104, 76, 92, 92, 92,
        100, 104, 112, 120, 108, 140, 92, 112, 96, 128,
        84, 76, 84, 96, 88, 76, 92, 84, 68, 84,
        96, 80, 96, 92, 100, 96, 112, 112, 116, 120,
      ]
    case ._56GiB:
      return [
        228, 200, 144, 116, 136, 124, 92, 112, 108, 108,
        120, 124, 132, 144, 124, 164, 104, 132, 116, 148,
        100, 92, 104, 120, 104, 92, 112, 112, 84, 104,
        116, 100, 116, 112, 120, 116, 132, 136, 140, 140,
      ]
    case ._64GiB:
      return [
        256, 236, 164, 136, 160, 144, 104, 132, 124, 124,
        136, 140, 148, 168, 144, 188, 124, 152, 136, 176,
        120, 108, 120, 144, 124, 112, 132, 132, 100, 124,
        136, 120, 144, 132, 140, 136, 156, 160, 160, 160,
      ]
    case ._72GiB:
      return [
        280, 260, 188, 160, 180, 168, 124, 152, 144, 144,
        156, 160, 168, 188, 160, 220, 136, 176, 152, 196,
        136, 128, 140, 168, 144, 132, 152, 156, 116, 144,
        160, 140, 164, 148, 164, 160, 176, 180, 180, 180,
      ]
    case .disabled:
      return Array(repeating: 384, count: 40)
    }
  }

  // What the weights hold at this tier, with the DSpark drafter when it loads.
  func residentSizeForDeepSeek4_1(minor: LLMVersion.Minor?, draft: Bool) -> UInt64 {
    // Minimal and 8 GiB share the 16 GiB allocation.
    // TODO: The full-residency estimates use each release's 2-bit checkpoint even for 3-bit.
    let weightsSize: UInt64
    if self == .disabled {
      weightsSize = minor == ._1214 ? 170_364_559_360 : 172_970_156_032
    } else {
      weightsSize = UInt64(max(16, rawValue)) * 1_024 * 1_024 * 1_024
    }
    // Reserve the full 1017 DSpark i4x size for both releases. The 1214 i4x drafter is
    // smaller (7,122,960,384 bytes), so this leaves about 236 MiB of headroom on 1214.
    let drafterSize: UInt64 = draft ? 7_370_686_464 : 0
    return weightsSize + drafterSize
  }

  // Treat this tier as a ceiling: pick the largest tier at or below it whose resident weights,
  // with the DSpark drafter when it loads, fit in 75% of available memory, falling back to the
  // smallest tier when none fits.
  func residentTierForDeepSeek4_1(availableMemory: UInt64, minor: LLMVersion.Minor?, draft: Bool)
    -> Self
  {
    let budget = availableMemory / 4 * 3
    return residentTiers.last {
      $0.residentSizeForDeepSeek4_1(minor: minor, draft: draft) <= budget
    } ?? ._8GiB
  }

  // An explicit .disabled always loads every weight. Otherwise the requested tier, or the automatic
  // one when nil, is a ceiling for what fits in the memory available now.
  static func residentTierForDeepSeek4_1(requested: Self?, minor: LLMVersion.Minor?, draft: Bool)
    -> Self
  {
    guard requested != .disabled else { return .disabled }
    return (requested ?? DeviceCapability.weightsStreaming).residentTierForDeepSeek4_1(
      availableMemory: DeviceCapability.availableMemory, minor: minor, draft: draft)
  }
}

/// Loaded model storage is shared by copies. KV, Engram and drafter state belong to the
/// caller's session; use the same graph and generator while continuing a session.
public struct DeepSeek4_1TextGenerator: DeepSeekTextGenerator {
  public static let version: LLMVersion = .deepseek_4_1_flash

  public static let estimatedKVCacheSize: UInt64 = 4 * 1_024 * 1_024 * 1_024

  public struct KVCache: DeepSeekKVCache {
    struct Layer {
      var rawKeyValue: DynamicGraph.Tensor<Float16>
      var rawTokenLength = 0
      var compressedKeyValue: DynamicGraph.Tensor<Float16>?
      var compressorInputCache: DynamicGraph.Tensor<Float16>?
      var indexerKeyValue: DynamicGraph.Tensor<Float16>?
    }

    public internal(set) var tokenLength = 0
    var layers = [Layer]()
    var history = [Int32]()
    // Do not persist padded KV under the original images' identities.
    var hasPaddedImages = false
    // Layer-major: six column shards for layer 1, then six for layer 14.
    fileprivate var rowCaches = [DeepSeek4_1EngramCache]()
    // The DSpark drafter's state: each stage's keys, position p at row p - draftCacheOrigin, and
    // the target rows of positions [first, first + rows), whose keys the next draft writes.
    var draftCache = [DynamicGraph.Tensor<Float16>]()
    var draftCacheOrigin = 0
    var draftData: (targets: DynamicGraph.Tensor<Float>, rows: Int, first: Int)?

    public var capacity: Int {
      DeepSeek4_1TextGenerator.cacheCapacity(self, configuration: .deepSeekV4_1Flash)
    }

    public var rawCacheCapacity: Int { layers.first?.rawKeyValue.shape[0] ?? 0 }

    public init() {}

    // Raw windows, compressor inputs and draft keys are overwritten; global KV only appends rows.
    public func snapshot() -> KVCache {
      var snapshot = self
      for index in layers.indices {
        snapshot.layers[index].rawKeyValue = layers[index].rawKeyValue.copied()
        snapshot.layers[index].compressorInputCache = layers[index].compressorInputCache?.copied()
      }
      snapshot.draftCache = draftCache.map { $0.copied() }
      return snapshot
    }
  }

  static let maximumContextLength = 1_024 * 1_024
  private static let cachePageSize = 512
  // Positions of RoPE a decode table covers. On the CPU, 64K positions of the three tables take
  // about 0.1s.
  private static let decodeRotaryLength = 512
  private static let recentStatisticsLimit = 3

  public static let unsafeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_deepseek4_json,
    merges: BinaryResources.merges_deepseek4_txt,
    specialTokens: DeepSeek4_1ModelConfiguration.specialTokens,
    unknownToken: "<｜▁pad▁｜>", startToken: "<｜begin▁of▁sentence｜>",
    endToken: "<｜end▁of▁sentence｜>", pretokenizer: .joyAI)
  public static let safeTokenizer = TiktokenTokenizer(
    vocabulary: BinaryResources.vocab_deepseek4_json,
    merges: BinaryResources.merges_deepseek4_txt,
    specialTokens: ["<｜begin▁of▁sentence｜>": 0, "<｜end▁of▁sentence｜>": 1, "<｜▁pad▁｜>": 2],
    unknownToken: "<｜▁pad▁｜>", startToken: "<｜begin▁of▁sentence｜>",
    endToken: "<｜end▁of▁sentence｜>", pretokenizer: .joyAI, splitSpecialTokens: true)

  private static let tokenMap: [Int32] = {
    let vocabularyMap = try! JSONDecoder().decode(
      [String: Int32].self, from: BinaryResources.vocab_deepseek4_json)
    let map = DeepSeek4_1EngramTokenMap(
      vocabularyMap: vocabularyMap,
      specialTokens: DeepSeek4_1ModelConfiguration.specialTokens)
    precondition(
      Set(map).count
        == DeepSeek4_1EngramConfiguration.deepSeekV4_1Flash.compressedVocabularySize)
    return map
  }()
  /// The layer whose expert banks `name` belongs to, or nil if it isn't one of them.
  private static func expertLayer(of name: String) -> Int? {
    guard name.contains(".ffn.experts") else { return nil }
    return name.components(separatedBy: "layers.").last?.components(separatedBy: ".").first
      .flatMap(Int.init)
  }

  /// Experts kept per layer by a pruned checkpoint, read from the first dimension of each layer's
  /// `ffn.gate.bias` in the checkpoint itself: pruning keeps gate rows, bias and expert banks
  /// under one compact index. Empty when every layer keeps `maximum` or the file can't be read.
  static func prunedExpertCounts(
    checkpoint filePath: String, layers: Int, routedExperts: Int, maximum: Int
  ) -> [Int] {
    let counts =
      (try? DynamicGraph().openStore(filePath, flags: .readOnly) { store in
        (0..<layers).compactMap {
          store.read(like: "__text_model__[t-layers.\($0).ffn.gate.bias-0-0]")?.shape.first
        }
      }.get()) ?? []
    // A checkpoint without every gate bias (a probe, a partial store) is not pruned.
    guard counts.count == layers else { return [] }
    precondition(
      counts.allSatisfy { (routedExperts...maximum).contains($0) },
      "\(filePath): expert counts \(counts) do not fit top-\(routedExperts) of \(maximum)")
    return counts.allSatisfy { $0 == maximum } ? [] : counts
  }

  /// How much of the checkpoint to map: up to the end of the last tensor loaded whole, which is
  /// everything but the expert banks that stream. A tensor past this gets a mapping of its own, and
  /// generation is then far slower, so the end comes from the file: every quantization lays its
  /// tensors out differently. 0 maps the whole checkpoint.
  static func residentMappingSize(
    filePath: String, expertResidentSlots: [Int], expertCounts: [Int]
  ) -> Int {
    precondition(expertResidentSlots.count == expertCounts.count)
    guard
      zip(expertResidentSlots, expertCounts).contains(where: { $0 < $1 })
    else { return 0 }
    let end = endOfExternalTensors(inCheckpoint: filePath) { name in
      guard name.hasPrefix("__text_model__[") else { return false }
      return expertLayer(of: name).map { expertResidentSlots[$0] == expertCounts[$0] } ?? true
    }
    guard let end else {
      print("Warning: Cannot read where the tensors of \(filePath) end.")
      // Too small to hold any tensor, so each gets a mapping of its own. Slow, but it works.
      return 1
    }
    // A tensor's buffer takes up whole pages, however short its stored bytes are, and has to fit.
    let pageSize = Int(vm_page_size)
    return (end + pageSize - 1) & -pageSize
  }

  /// Where the last of the tensors `isIncluded` picks ends in the file, or nil if that can't be told.
  /// A tensor kept outside SQLite records its position past the trailer, and s4nnc keeps where the
  /// trailer starts in the header's user version.
  /// TODO: This is not ideal. In s4nnc, ideally, there should be a way to poke this information.
  static func endOfExternalTensors(
    inCheckpoint filePath: String, where isIncluded: (String) -> Bool
  ) -> Int? {
    var database: OpaquePointer?
    defer { sqlite3_close(database) }
    guard sqlite3_open_v2(filePath, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
      return nil
    }
    var trailerStatement: OpaquePointer?
    defer { sqlite3_finalize(trailerStatement) }
    guard
      sqlite3_prepare_v2(database, "PRAGMA user_version", -1, &trailerStatement, nil) == SQLITE_OK,
      sqlite3_step(trailerStatement) == SQLITE_ROW
    else { return nil }
    let trailerOffset = Int(UInt32(truncatingIfNeeded: sqlite3_column_int64(trailerStatement, 0)))
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard
      sqlite3_prepare_v2(database, "SELECT name, type, data FROM tensors", -1, &statement, nil)
        == SQLITE_OK
    else { return nil }
    var end: Int?
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let name = sqlite3_column_text(statement, 0).map({ String(cString: $0) }),
        isIncluded(name), (sqlite3_column_int64(statement, 1) >> 32) & 0x1000_0000 != 0
      else { continue }
      guard let data = sqlite3_column_blob(statement, 2) else { return nil }
      // Codecs with a block size lead with it, in a word of its own.
      let tensorOffset: UInt64
      let tensorLength: UInt64
      switch sqlite3_column_bytes(statement, 2) {
      case 16:
        tensorOffset = data.loadUnaligned(as: UInt64.self)
        tensorLength = data.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
      case 24:
        tensorOffset = data.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        tensorLength = data.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
      default:
        return nil
      }
      end = max(end ?? 0, trailerOffset + Int(tensorOffset) + Int(tensorLength))
    }
    return end
  }
  // A shard owns four disjoint hash columns and 2,730 decoded rows. Keep the
  // aggregate budget near 8 MiB of FP16 row data per table, independent of sharding.
  public static let engramReadersPerTable = 6
  public static let engramCacheRowsPerTable = 16_384 / engramReadersPerTable * engramReadersPerTable

  private final class Storage {
    var lock = os_unfair_lock()
    let minor: LLMVersion.Minor?
    let requestedWeightsStreaming: DeviceCapability.WeightsStreaming?
    // Expert residency and the checkpoint's expert counts are resolved whenever the decoder is
    // built, so each weights load sees the memory available at that moment, and a checkpoint
    // that finished downloading after the generator was made.
    private(set) var configuration: DeepSeek4_1ModelConfiguration
    private(set) var weightsStreaming: DeviceCapability.WeightsStreaming
    var decoderIsLoaded = false
    var engramReader: DeepSeek4_1EngramReader<Float16>?
    var vitIsLoaded = false
    var imageMarkers = [DynamicGraph.Tensor<Float16>]()
    var routingBiases = [(key: String, bias: Model.Parameters)]()
    var textRoutingBiases = [Tensor<Float>]()
    var visualRoutingBiases = [Tensor<Float>]()
    var usesVisualRouting = false
    private var cachedVit: ModelBuilder<(height: Int, width: Int)>?
    private var cachedDrafter:
      ModelBuilder<(mainRows: Int, temperature: Float, sequenceLength: Int, historyOffset: Int)>?
    let drafterFile: String?
    // Whether this load drafts, decided with its tier: the drafter's file has to be there, and the
    // tier left beside it has to be above 16 GiB.
    private(set) var usesDrafter = false
    let filePath: String
    private var cachedDecoder:
      ModelBuilder<
        (
          cachedTokenLength: Int, cachedRawTokenLengths: [Int], tokenLength: Int,
          boundedReplayTokens: Int?, logitTokenLength: Int
        )
      >?

    var decoder:
      ModelBuilder<
        (
          cachedTokenLength: Int, cachedRawTokenLengths: [Int], tokenLength: Int,
          boundedReplayTokens: Int?, logitTokenLength: Int
        )
      >
    {
      if let cachedDecoder { return cachedDecoder }
      configuration.layerExpertCounts = DeepSeek4_1TextGenerator.prunedExpertCounts(
        checkpoint: filePath, layers: configuration.layers,
        routedExperts: configuration.routedExperts, maximum: configuration.expertCount)
      usesDrafter = drafterFile.map { FileManager.default.fileExists(atPath: $0) } ?? false
      weightsStreaming = DeviceCapability.WeightsStreaming.residentTierForDeepSeek4_1(
        requested: requestedWeightsStreaming, minor: minor, draft: usesDrafter)
      if usesDrafter, weightsStreaming != .disabled, weightsStreaming.rawValue <= 16 {
        usesDrafter = false
        weightsStreaming = DeviceCapability.WeightsStreaming.residentTierForDeepSeek4_1(
          requested: requestedWeightsStreaming, minor: minor, draft: false)
      }
      // A pruned layer holding no more experts than the tier's slots stays fully resident.
      let slots = weightsStreaming.expertResidentSlotsForDeepSeek4_1(minor: minor)
      precondition(slots.count == configuration.layers)
      configuration.expertResidentSlots = slots.enumerated().map {
        min($0.element, configuration.expertCount(layer: $0.offset))
      }
      let config = configuration
      let decoder = ModelBuilder<
        (
          cachedTokenLength: Int, cachedRawTokenLengths: [Int], tokenLength: Int,
          boundedReplayTokens: Int?, logitTokenLength: Int
        )
      > { [unowned self] lengths, _ in
        let (model, biases) = DeepSeek4_1CausalLM(
          Float16.self, tokenLength: lengths.tokenLength,
          cachedTokenLength: lengths.cachedTokenLength,
          cachedRawTokenLengths: lengths.cachedRawTokenLengths,
          boundedReplayTokens: lengths.boundedReplayTokens,
          logitTokenLength: lengths.logitTokenLength,
          dsparkTargetLayers: self.usesDrafter
            ? DeepSeek4_1DSparkConfiguration.deepSeekV4_1Flash.targetLayers : [],
          configuration: config)
        // Absorption preserves the original parameters and frees later model constructions.
        if self.routingBiases.isEmpty { self.routingBiases = biases }
        return model
      }
      decoder.maxConcurrency = .limit(4)
      cachedDecoder = decoder
      return decoder
    }

    /// The DSpark drafter, keyed by its main-row count, its sampling temperature, the longest
    /// step it serves, and the row its view starts at in each stage's key cache; temperature 0
    /// drafts greedily.
    var drafter:
      ModelBuilder<(mainRows: Int, temperature: Float, sequenceLength: Int, historyOffset: Int)>
    {
      if let cachedDrafter { return cachedDrafter }
      let config = configuration
      let drafter = ModelBuilder<
        (mainRows: Int, temperature: Float, sequenceLength: Int, historyOffset: Int)
      > {
        key, _ in
        DeepSeek4_1DSpark(
          Float16.self, mainRows: key.mainRows, temperature: key.temperature,
          sequenceLength: key.sequenceLength, historyOffset: key.historyOffset,
          configuration: config)
      }
      drafter.maxConcurrency = .limit(4)
      cachedDrafter = drafter
      return drafter
    }

    var vit: ModelBuilder<(height: Int, width: Int)> {
      if let cachedVit { return cachedVit }
      let vit = ModelBuilder<(height: Int, width: Int)> { grid, _ in
        DeepSeek4_1VisionTransformer(grid: grid)
      }
      vit.maxConcurrency = .limit(4)
      cachedVit = vit
      return vit
    }

    init(
      configuration: DeepSeek4_1ModelConfiguration, filePath: String, minor: LLMVersion.Minor?,
      weightsStreaming: DeviceCapability.WeightsStreaming?, drafterFile: String?
    ) {
      self.configuration = configuration
      self.filePath = filePath
      self.minor = minor
      self.drafterFile = drafterFile
      requestedWeightsStreaming = weightsStreaming
      self.weightsStreaming = weightsStreaming ?? DeviceCapability.weightsStreaming
    }

    func reset() {
      os_unfair_lock_lock(&lock)
      defer { os_unfair_lock_unlock(&lock) }
      cachedDecoder = nil
      decoderIsLoaded = false
      cachedDrafter = nil
      engramReader = nil
      cachedVit = nil
      vitIsLoaded = false
      imageMarkers.removeAll()
      routingBiases.removeAll()
      textRoutingBiases.removeAll()
      visualRoutingBiases.removeAll()
      usesVisualRouting = false
    }
  }

  public let filePath: String
  public let engramFilePath: String
  public let minor: LLMVersion.Minor?
  public let chunkedPrefillMaxLength: Int
  public var checkpointStride: Int { 4_096 }
  public let compilePrefillHeadroom: Int
  /// The requested tier, or nil for automatic. An explicit `.disabled` disables streaming; otherwise
  /// each weights load resolves the tier it uses from this ceiling and available memory.
  public let weightsStreaming: DeviceCapability.WeightsStreaming?
  // "SWA Bounded Replay" in the paper. The final 128 positions may cross modality boundaries.
  public let boundedReplay: Bool
  /// The DSpark drafter's store. With it, each decode step drafts a block and verifies a prefix
  /// of it, greedy or sampled. A load drafts only when the file exists and the weights tier it
  /// leaves is above 16 GiB; otherwise it decodes without it.
  public let drafterFile: String?
  /// Verify this many rows every step (1 + drafts). When nil, steps choose their rows, at most 4
  /// under weights streaming.
  public let dsparkRows: Int?

  public var statistics: DeepSeekGenerationStatistics {
    guard !recentInteractionStatistics.isEmpty else { return DeepSeekGenerationStatistics() }
    var prefillDurationSoFar: Float = 0
    var prefillTokensSoFar = 0
    var tokenGenerationDurationSoFar: Float = 0
    var tokenGeneratedSoFar = 0
    for statistics in recentInteractionStatistics {
      prefillDurationSoFar += statistics.prefillDurationSoFar
      prefillTokensSoFar += statistics.prefillTokensSoFar
      tokenGenerationDurationSoFar += statistics.tokenGenerationDurationSoFar
      tokenGeneratedSoFar += statistics.tokenGeneratedSoFar
    }
    let count = Float(recentInteractionStatistics.count)
    return DeepSeekGenerationStatistics(
      prefillDurationSoFar: prefillDurationSoFar / count,
      prefillTokensSoFar: Int((Float(prefillTokensSoFar) / count).rounded()),
      tokenGenerationDurationSoFar: tokenGenerationDurationSoFar / count,
      tokenGeneratedSoFar: Int((Float(tokenGeneratedSoFar) / count).rounded()))
  }
  public var lastInteractionStatistics: DeepSeekGenerationStatistics {
    recentInteractionStatistics.last ?? DeepSeekGenerationStatistics()
  }
  private var recentInteractionStatistics = [DeepSeekGenerationStatistics]()
  private let configuration: DeepSeek4_1ModelConfiguration
  private let storage: Storage

  public init(
    filePath: String, engramFilePath: String, minor: LLMVersion.Minor? = nil,
    chunkedPrefillMaxLength: Int = 4096,
    compilePrefillHeadroom: Int = 64 * 1_024,
    weightsStreaming: DeviceCapability.WeightsStreaming? = nil,
    boundedReplay: Bool = true, drafterFile: String? = nil, dsparkRows: Int? = nil
  ) {
    precondition(chunkedPrefillMaxLength >= 2)
    precondition(drafterFile == nil || boundedReplay)
    precondition(dsparkRows.map { (1...6).contains($0) } ?? true)
    precondition(compilePrefillHeadroom >= Self.cachePageSize)
    precondition(compilePrefillHeadroom.isMultiple(of: Self.cachePageSize))
    precondition(compilePrefillHeadroom <= Self.maximumContextLength)
    let configuration = DeepSeek4_1ModelConfiguration.deepSeekV4_1Flash
    precondition(configuration.expertCount == 384)
    self.configuration = configuration
    self.filePath = filePath
    self.engramFilePath = engramFilePath
    self.minor = minor
    self.chunkedPrefillMaxLength = chunkedPrefillMaxLength
    self.compilePrefillHeadroom = compilePrefillHeadroom
    self.weightsStreaming = weightsStreaming
    self.boundedReplay = boundedReplay
    self.drafterFile = drafterFile
    self.dsparkRows = dsparkRows
    self.storage = Storage(
      configuration: configuration, filePath: filePath, minor: minor,
      weightsStreaming: weightsStreaming,
      drafterFile: drafterFile)
  }
}

extension DeepSeek4_1TextGenerator {
  public func unload() { storage.reset() }

  public var filePaths: [String] { [filePath, engramFilePath] + [drafterFile].compactMap { $0 } }

  /// At the requested or automatic tier, with the drafter when that tier drafts. A load settles on
  /// that tier or a smaller one.
  public var residentWeightsSize: UInt64 {
    let tier = weightsStreaming ?? DeviceCapability.weightsStreaming
    // As when the decoder is built: a tier at or below 16 GiB decodes without the drafter.
    // TODO: A drafter still downloading counts as absent, though chat can generate meanwhile. The
    // next weights load drafts, but the scheduler keeps the limit it set without the drafter: 12
    // hot agents instead of 10 at the 72 GiB tier on 128 GiB. Reserve space for a configured
    // drafter, or update the limit when residency changes.
    let draft =
      (drafterFile.map { FileManager.default.fileExists(atPath: $0) } ?? false)
      && (tier == .disabled || tier.rawValue > 16)
    return tier.residentSizeForDeepSeek4_1(minor: minor, draft: draft)
  }

  /// The tier the loaded weights use, or nil before they load.
  public var residentWeightsStreaming: DeviceCapability.WeightsStreaming? {
    os_unfair_lock_lock(&storage.lock)
    defer { os_unfair_lock_unlock(&storage.lock) }
    return storage.decoderIsLoaded ? storage.weightsStreaming : nil
  }

  public static var isImageSupported: Bool { true }

  public static func imageTokenCount(filePath: String) -> Int? {
    DeepSeek4_1Image(filePath: filePath)?.tokenCount
  }

  @discardableResult
  private func switchRoutingBiases(graph: DynamicGraph, visual: Bool) -> Bool {
    guard storage.usesVisualRouting != visual else { return true }
    graph.joined()
    if visual && storage.visualRoutingBiases.isEmpty {
      let result = graph.openStore(filePath, flags: .readOnly) {
        store
          -> [Tensor<Float>]? in
        var biases = [Tensor<Float>]()
        for (key, _) in storage.routingBiases {
          guard let bias = store.read(key, kind: .CPU, codec: .externalData) else { return nil }
          biases.append(Tensor<Float>(bias).toGPU(0))
        }
        return biases
      }
      guard let biases = try? result.get() else { return false }
      storage.textRoutingBiases = storage.routingBiases.map { $0.bias.copied(Float.self) }
      storage.visualRoutingBiases = biases
    }
    let bank = visual ? storage.visualRoutingBiases : storage.textRoutingBiases
    for (routing, bias) in zip(storage.routingBiases, bank) { routing.bias.copy(from: bias) }
    graph.joined()
    storage.usesVisualRouting = visual
    return true
  }

  private func encodeImage(graph: DynamicGraph, image: DeepSeek4_1Image)
    -> DynamicGraph.Tensor<Float16>?
  {
    let patches = image.patches()
    let inputs: [DynamicGraph.AnyTensor] = [
      graph.variable(patches.tensor.toGPU(0)),
      graph.variable(
        DeepSeek4_1VisionRotaryEmbedding(grid: patches.grid, of: Float16.self).toGPU(0)),
    ]
    let vit = storage.vit
    if !storage.vitIsLoaded {
      vit.compile(patches.grid, inputs: inputs)
      if storage.imageMarkers.isEmpty {
        storage.imageMarkers = [
          graph.variable(.CPU, .WC(1, configuration.hiddenSize), of: Float16.self),
          graph.variable(.CPU, .WC(1, configuration.hiddenSize), of: Float16.self),
          graph.variable(.CPU, .WC(1, configuration.hiddenSize), of: Float16.self),
        ]
      }
      let markers = storage.imageMarkers
      do {
        let result = try graph.openStore(filePath, flags: .readOnly) { store in
          guard store.read("image_start", variable: markers[0], codec: .externalData),
            store.read("image_newline", variable: markers[1], codec: .externalData),
            store.read("image_end", variable: markers[2], codec: .externalData)
          else { return false }
          try store.read("vision_model", model: vit, strict: true, codec: .externalData)
          return true
        }
        guard try result.get() else { return nil }
      } catch { return nil }
      storage.vitIsLoaded = true
    }
    let features = vit(patches.grid, inputs: inputs[0], Array(inputs.dropFirst()))[0].as(
      of: Float16.self
    ).toCPU()
    graph.joined()
    let merge = DeepSeek4_1VisionConfiguration.deepSeekV4_1Flash.spatialMergeSize
    let height = (patches.grid.height + merge - 1) / merge
    let width = (patches.grid.width + merge - 1) / merge
    let hidden = configuration.hiddenSize
    // Tensor range copies only assert their bounds, so release builds would read past features.
    guard features.shape == [height * width, hidden],
      image.tokenCount == DeepSeek4_1VisionTokenCount(grid: patches.grid)
    else {
      print(
        "Warning: DeepSeek 4.1 vision features \(features.shape) do not match grid \(patches.grid)."
      )
      return nil
    }
    var embeddings = Tensor<Float16>(.CPU, .WC(image.tokenCount, hidden))
    embeddings[0..<1, 0..<hidden] = storage.imageMarkers[0].rawValue
    for row in 0..<height {
      let offset = 1 + row * (width + 1)
      embeddings[offset..<(offset + width), 0..<hidden] =
        features.rawValue[(row * width)..<((row + 1) * width), 0..<hidden]
      embeddings[(offset + width)..<(offset + width + 1), 0..<hidden] =
        storage.imageMarkers[1].rawValue
    }
    embeddings[(image.tokenCount - 1)..<image.tokenCount, 0..<hidden] =
      storage.imageMarkers[2].rawValue
    return graph.variable(embeddings.toGPU(0))
  }

  /// Decode with the same sampling and pause/abort contract as DeepSeek4TextGenerator.
  /// A pause retains the next prediction; abort retains only evaluated tokens.
  public mutating func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    thinkingBudget: Int, deterministic: Bool = true, kvCache: inout KVCache,
    contextTokens: [Int32], contextCache: DeepSeek4_1ContextCache,
    embedSpans: [EmbedSpan] = [], projectPath: String? = nil,
    shouldSaveCheckpoint: () -> Bool = { true },
    continuationHandler: (Int, Int, [Int32], DeepSeekGenerationStatistics) ->
      DeepSeekGenerationContinuationState
  ) -> [Int32] {
    os_unfair_lock_lock(&storage.lock)
    defer { os_unfair_lock_unlock(&storage.lock) }
    let tokenLength = tokens.shape[0]
    recentInteractionStatistics.append(DeepSeekGenerationStatistics())
    if recentInteractionStatistics.count > Self.recentStatisticsLimit {
      recentInteractionStatistics.removeFirst()
    }
    let interactionStatisticsIndex = recentInteractionStatistics.count - 1
    guard continuationHandler(0, tokenLength, [], statistics) == .continue else { return [] }
    guard tokenLength > 0, tokenOffset >= 0, tokenOffset == kvCache.tokenLength,
      tokenLength <= Self.maximumContextLength - tokenOffset,
      contextTokens.count == tokenOffset + tokenLength
    else { return [] }
    precondition(contextTokens.allSatisfy { $0 >= 0 && $0 < configuration.vocabularySize })
    defer { graph.joined() }
    let config = configuration
    // Resolve the companion lazily so models can be selected before their downloads finish.
    let engramReader =
      storage.engramReader
      ?? DeepSeek4_1EngramReader<Float16>(filePath: engramFilePath)
    storage.engramReader = engramReader
    let prefillChunk = chunkedPrefillMaxLength
    let boundedReplay = self.boundedReplay
    let cacheWasEmpty = kvCache.layers.isEmpty
    let promptEnd = tokenOffset + tokenLength
    let initialCacheTokenLength = min(promptEnd + 1, Self.maximumContextLength)
    var capacity = max(
      Self.cacheCapacity(kvCache, configuration: config),
      min(
        Self.maximumContextLength,
        ((initialCacheTokenLength + self.compilePrefillHeadroom - 1)
          / self.compilePrefillHeadroom) * self.compilePrefillHeadroom))
    let maximumPrefillLength = prefillChunk + (boundedReplay ? config.rawWindow : 1)
    let workingCacheCapacity = max(
      Self.cachePageSize + config.rawWindow, maximumPrefillLength + config.rawWindow)
    Self.resizeCaches(
      graph: graph, kvCache: &kvCache, cacheCapacity: capacity,
      workingCacheCapacity: workingCacheCapacity, configuration: config)
    let draft = DeepSeek4_1DSparkConfiguration.deepSeekV4_1Flash
    // A step verifies the pending token and at most the whole drafted block.
    let maxDraftLength = draft.blockSize + 1
    // Each stage's key cache, which the drafter binds whole.
    let draftCacheRows = 4 * config.rawWindow
    // Building the decoder picks this load's tier, and with it whether the load drafts.
    let decoder = storage.decoder
    let drafting = storage.usesDrafter
    // Under weights streaming a step verifies at most 4 rows: every row adds its pool misses, so
    // rows past that gain little. The drafter picks only the positions a step can verify.
    let draftSequenceLength = max(
      2, dsparkRows ?? (storage.weightsStreaming == .disabled ? maxDraftLength : 4))
    if !drafting {
      // A session continued from a load that drafted keeps no drafter state into this one.
      kvCache.draftCache = []
      kvCache.draftData = nil
    } else if kvCache.draftCache.isEmpty {
      // Once a draft's view would run past the end, its window moves to the front; four windows
      // keep that copy clear of itself. Zeros keep the keys the masks close finite.
      kvCache.draftCache = (0..<draft.stages).map { _ in
        let keys = graph.variable(
          .GPU(0), .WC(draftCacheRows, config.attentionHeadDim), of: Float16.self)
        keys.full(0)
        return keys
      }
    }
    var contextCacheHasher = ContextCachePrefixHasher(modelFilePath: filePath)
    let prefillStart =
      cacheWasEmpty && tokenOffset == 0
      ? contextCache.restore(
        graph: graph, tokens: contextTokens, configuration: config,
        boundedReplay: boundedReplay, kvCache: &kvCache, hasher: &contextCacheHasher,
        embeddingSpans: embedSpans)
      : 0
    let startPosition = kvCache.tokenLength
    let oldFlags = DynamicGraph.flags
    DynamicGraph.flags.insert(.disableMFAAttentionSpecializingC)
    defer { DynamicGraph.flags = oldFlags }
    let emptyTokens = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Int32.self)
    let emptyEmbeddings = graph.variable(.GPU(0), format: .NHWC, shape: [0], of: Float16.self)
    var encodedImages = [[UInt8]: DynamicGraph.Tensor<Float16>]()
    let ratios = config.compressionRatios.prefix(config.layers)
    let compressorRatios = Set(ratios.filter { $0 > 0 }).sorted()
    let rotaryAlignment = compressorRatios.max() ?? 1
    func rotaryEmbeddings(cachedTokenLength: Int, tokenLength: Int) -> [DynamicGraph.Tensor<
      Float16
    >] {
      [
        (config.attentionHeadDim, false), (config.attentionHeadDim, true),
        (config.indexerHeadDim, true),
      ]
      .map { headDim, compressed in
        graph.variable(
          DeepSeek4_1RotaryEmbedding(
            sequenceLength: tokenLength, cachedTokenLength: cachedTokenLength,
            compressed: compressed, headDim: headDim, configuration: config, of: Float16.self
          ).toGPU(0)
        ).reshaped(.WC(tokenLength, headDim))
      }
    }
    let prefillRotaryStart = startPosition / rotaryAlignment * rotaryAlignment
    let prefillRotary = rotaryEmbeddings(
      cachedTokenLength: prefillRotaryStart, tokenLength: promptEnd - prefillRotaryStart)
    var initialPre = [Float](repeating: 0, count: maximumPrefillLength * config.hcCount)
    for row in 0..<maximumPrefillLength { initialPre[row * config.hcCount] = 1 }
    let pre = graph.variable(
      Tensor(initialPre, .CPU, .WC(maximumPrefillLength, config.hcCount)).toGPU(0))
    func modelInputs(
      tokenLength count: Int, cachedTokenLength: Int,
      cachedRawTokenLengths: [Int], boundedReplayTokens: Int?,
      engram: [DynamicGraph.Tensor<Float16>], rotary: [DynamicGraph.Tensor<Float16>],
      rotaryStart: Int
    ) -> [DynamicGraph.AnyTensor] {
      let position = cachedTokenLength
      let layerLengths = DeepSeek4_1CausalLMTokenLengths(
        tokenLength: count, boundedReplayTokens: boundedReplayTokens, configuration: config)
      // Append inputs in the same order as DeepSeek4_1Prefix.
      var args: [DynamicGraph.AnyTensor] = [pre.reshaped(.WC(count, config.hcCount)).copied()]
      if ratios.contains(0) {
        args.append(
          rotary[0][
            (position - rotaryStart)..<(position - rotaryStart + count), 0..<config.attentionHeadDim
          ]
          .reshaped(.NHWC(1, count, 1, config.attentionHeadDim)).copied())
      }
      if !compressorRatios.isEmpty {
        for rotary in rotary.dropFirst() {
          let headDim = rotary.shape[1]
          args.append(
            rotary[(position - rotaryStart)..<(position - rotaryStart + count), 0..<headDim]
              .reshaped(.NHWC(1, count, 1, headDim)).copied())
        }
      }
      for ratio in compressorRatios {
        let previousRows = position / ratio
        let emittedRows = (position + count) / ratio - previousRows
        for rotary in rotary.dropFirst() {
          let headDim = rotary.shape[1]
          // As in V4, a chunk that emits no rows gets a zero-sized tensor; a strided slice would
          // run past a table that only covers this chunk.
          args.append(
            emittedRows > 0
              ? rotary.reshaped(
                .WC(emittedRows, headDim), offset: [previousRows - rotaryStart / ratio, 0],
                strides: [ratio * headDim, 1]
              ).copied().reshaped(.NHWC(1, emittedRows, 1, headDim))
              : rotary.reshaped(format: .NHWC, shape: [0]))
        }
      }
      for layer in 0..<config.layers {
        if let index = config.engram.layers.firstIndex(of: layer) {
          args.append(engram[index])
        }
        let rawRows = max(1, cachedRawTokenLengths[layer] + layerLengths[layer])
        // Bind from the backing buffer's base. Sliding-window attention masks
        // older rows while writes append after this layer's cached prefix.
        let cache = kvCache.layers[layer]
        args.append(cache.rawKeyValue.reshaped(.NHWC(1, rawRows, 1, config.attentionHeadDim)))
        if config.kvSourceLayers.contains(layer) {
          let ratio = config.compressionRatios[layer]
          // Keep a valid backing view when no compressed rows are visible yet.
          // The model derives the logical row count from position and count.
          let rows = max(1, (position + count) / ratio)
          args.append(cache.compressedKeyValue![0..<rows, 0..<config.attentionHeadDim])
          args.append(cache.indexerKeyValue![0..<rows, 0..<config.indexerHeadDim])
          let remainder = position % ratio
          args.append(
            cache.compressorInputCache!.reshaped(.WC(remainder + count, config.hiddenSize)))
        }
      }
      return args
    }

    // Compile maximum query/workspace and full cache visibility together. The
    // largest executed chunk is one row smaller, reserving space for a pending
    // compressor group. For 4096-token chunks, bounded replay compiles 4224 rows.
    func compilePrefillHeadroom(cacheCapacity: Int, isEager: Bool = true) {
      let maximumCompressorStateLength = (compressorRatios.max() ?? 1) - 1
      let compileTokenLength = min(
        maximumPrefillLength, cacheCapacity - maximumCompressorStateLength)
      let compileCachedTokenLength = cacheCapacity - compileTokenLength
      let compileReplayTokens = boundedReplay ? min(config.rawWindow, compileTokenLength) : nil
      let compileRawTokenLengths = DeepSeek4_1CausalLMTokenLengths(
        tokenLength: compileTokenLength, boundedReplayTokens: compileReplayTokens,
        configuration: config
      ).prefix(config.layers).map { workingCacheCapacity - $0 }
      precondition(compileTokenLength > 0)
      let compileTokens = graph.variable(
        Tensor<Int32>(
          Array(repeating: 0, count: compileTokenLength), kind: .CPU, format: .NHWC,
          shape: [compileTokenLength]
        ).toGPU(0))
      let compileRotaryStart = compileCachedTokenLength / rotaryAlignment * rotaryAlignment
      let compileRotary = rotaryEmbeddings(
        cachedTokenLength: compileRotaryStart, tokenLength: cacheCapacity - compileRotaryStart)
      let inputs = modelInputs(
        tokenLength: compileTokenLength, cachedTokenLength: compileCachedTokenLength,
        cachedRawTokenLengths: compileRawTokenLengths, boundedReplayTokens: compileReplayTokens,
        engram: config.engram.layers.map { _ in
          graph.variable(
            .GPU(0), .WC(compileTokenLength, config.engram.embeddingSize), of: Float16.self)
        }, rotary: compileRotary, rotaryStart: compileRotaryStart)
      decoder.compile(
        (
          cachedTokenLength: compileCachedTokenLength,
          cachedRawTokenLengths: compileRawTokenLengths, tokenLength: compileTokenLength,
          boundedReplayTokens: compileReplayTokens,
          // Reserve logits for a DSpark verify, which would otherwise outgrow the compiled graph.
          logitTokenLength: drafting ? maxDraftLength : 1
        ),
        inputs: [compileTokens, emptyEmbeddings] + inputs, isEager: isEager)
    }
    var generated = [Int32]()
    graph.withNoGrad {
      defer { switchRoutingBiases(graph: graph, visual: false) }
      autoreleasepool {
        // Expose every compressor parameter before the first weight read.
        // Execution binds real Engram rows after headroom compilation.
        if !storage.decoderIsLoaded {
          compilePrefillHeadroom(cacheCapacity: capacity, isEager: false)
          let expertResidentSlots = storage.configuration.expertResidentSlots
          // The counts the decoder was built with, read from the checkpoint at that point.
          let expertCounts = (0..<config.layers).map {
            storage.configuration.expertCount(layer: $0)
          }
          // Use V4's shared mapping and pinning, bounded to this checkpoint's resident prefix.
          DynamicGraph.setWholeFileMappingSizeLimit(
            Self.residentMappingSize(
              filePath: filePath, expertResidentSlots: expertResidentSlots,
              expertCounts: expertCounts))
          defer { DynamicGraph.setWholeFileMappingSizeLimit(0) }
          do {
            try graph.openStore(filePath, flags: .readOnly) { store in
              try store.read(
                "text_model", model: decoder, strict: true,
                codec: [.jit, .externalData(.wholeFile), .i8x]
              ) {
                name, _, _, shape in
                let name =
                  name
                  .replacingOccurrences(
                    of: ".ffn.experts.streaming_gate-0-0]", with: ".ffn.experts-0-0]"
                  )
                  .replacingOccurrences(
                    of: ".ffn.experts.streaming_up-0-0]", with: ".ffn.experts-0-1]"
                  )
                  // The resident layers fuse the shared expert into the routed SwiGLU.
                  .replacingOccurrences(of: ".ffn.experts-0-2]", with: ".ffn.shared_experts-0-0]")
                  .replacingOccurrences(of: ".ffn.experts-0-3]", with: ".ffn.shared_experts-0-1]")
                if shape.count == 3, let layer = Self.expertLayer(of: name),
                  expertResidentSlots[layer] < expertCounts[layer]
                {
                  return .continue(name, codec: [.jit, .externalOnDemand, .i8x])
                }
                return .continue(name)
              }
            }
          } catch {
            preconditionFailure("Cannot load DeepSeek 4.1 weights: \(error)")
          }
          if drafting, let drafterFile = storage.drafterFile {
            let drafter = storage.drafter
            // Build at a step's longest shape, so the read below sees every parameter.
            let viewRows = config.rawWindow + maxDraftLength + draft.blockSize
            drafter.compile(
              (
                mainRows: maxDraftLength, temperature: 0, sequenceLength: draftSequenceLength,
                historyOffset: 0
              ),
              inputs: [
                graph.variable(
                  .GPU(0), .WC(maxDraftLength, draft.targetLayers.count * config.hiddenSize),
                  of: Float.self),
                graph.variable(
                  .GPU(0), .WC(maxDraftLength, config.attentionHeadDim), of: Float16.self),
                graph.variable(.GPU(0), format: .NHWC, shape: [draft.blockSize], of: Int32.self),
                graph.variable(
                  .GPU(0), .WC(draft.blockSize, config.attentionHeadDim), of: Float16.self),
                pre.reshaped(.WC(draft.blockSize, config.hcCount)),
                graph.variable(
                  .GPU(0), .NHWC(1, 1, draft.blockSize, viewRows), of: Float16.self),
                graph.variable(.GPU(0), .WC(1, 1), of: Float.self),
              ]
                + (0..<draft.stages).map { _ in
                  graph.variable(
                    .GPU(0), .WC(draftCacheRows, config.attentionHeadDim), of: Float16.self)
                }, isEager: false)
            do {
              try graph.openStore(drafterFile, flags: .readOnly) { store in
                try store.read(
                  "text_model", model: drafter, codec: [.jit, .externalData(.wholeFile), .i8x]
                ) { name, _, _, _ in
                  // The stages read the trunk's embedding and head, shared below.
                  if name.hasSuffix("[t-embed-0-0]") || name.hasSuffix("[t-head-0-0]") {
                    return .fail
                  }
                  // The stages fuse the shared expert into the routed SwiGLU.
                  return .continue(
                    name
                      .replacingOccurrences(
                        of: ".ffn.experts-0-2]", with: ".ffn.shared_experts-0-0]"
                      )
                      .replacingOccurrences(
                        of: ".ffn.experts-0-3]", with: ".ffn.shared_experts-0-1]"))
                }
              }
            } catch {
              preconditionFailure("Cannot load DeepSeek 4.1 DSpark weights: \(error)")
            }
            drafter.parameters.share(from: decoder.parameters) { name, _ in .continue(name) }
            drafter.pinMemory = true
          }
          decoder.pinMemory = true
          graph.joined()
          storage.decoderIsLoaded = true
        }
        compilePrefillHeadroom(cacheCapacity: capacity)
        graph.joined()
      }
      guard continuationHandler(prefillStart, tokenLength, [], statistics) == .continue else {
        return
      }
      // Give the next draft the target rows of positions [first, first + rows). Rows that cover the
      // stages' window, all of it or every position from 0, replace the draft data; rows that
      // follow it extend it to at most a window. Rows that cover the window read no keys before
      // them, so the cache starts over.
      func extendDraftData(_ targets: DynamicGraph.Tensor<Float>, rows: Int, first: Int) {
        if rows == min(config.rawWindow, first + rows) {
          kvCache.draftData = (targets, rows, first)
        } else if let draftData = kvCache.draftData, draftData.first + draftData.rows == first {
          let kept = min(draftData.rows, config.rawWindow - rows)
          let width = targets.shape[1]
          kvCache.draftData = (
            Functional.concat(
              axis: 0,
              draftData.targets.reshaped(
                .WC(kept, width), offset: [draftData.rows - kept, 0], strides: [width, 1]),
              targets),
            kept + rows, first - kept
          )
        } else {
          kvCache.draftData = nil
        }
        if let draftData = kvCache.draftData,
          draftData.rows == min(config.rawWindow, draftData.first + draftData.rows)
        {
          kvCache.draftCacheOrigin = draftData.first - config.rawWindow
        }
      }

      let checkpointStride = contextCache.checkpointStride
      let sliceStride = DeepSeek4_1ContextCache.checkpointStorageStride
      let prefillStride = max(checkpointStride, prefillChunk / checkpointStride * checkpointStride)
      let prefillCheckpoint = promptEnd / sliceStride * sliceStride
      var thisContextTokens = contextTokens
      func saveCheckpoint(_ cache: KVCache, at length: Int) {
        contextCache.save(
          graph: graph, tokens: thisContextTokens, checkpointLength: length,
          configuration: config, boundedReplay: boundedReplay, kvCache: cache,
          hasher: &contextCacheHasher, embeddingSpans: embedSpans)
      }
      var prefillChunkStart = prefillStart
      let prefillStartTime = CACurrentMediaTime()
      var checkpointDuration: CFTimeInterval = 0
      while prefillChunkStart < tokenLength {
        let remaining = tokenLength - prefillChunkStart
        // Unaligned starts fill straight to the next checkpoint; compaction makes room on overflow.
        let alignmentLength = min(prefillChunk, prefillStride - kvCache.tokenLength % prefillStride)
        let position = kvCache.tokenLength
        let imageIndex = embedSpans.firstIndex { $0.start <= position && position < $0.end }
        let count: Int
        if let imageIndex {
          // Images fit within 1024 positions. Cross page/checkpoint boundaries intact.
          count = min(remaining, Int(embedSpans[imageIndex].end) - position)
        } else {
          let nextImage =
            embedSpans.first { $0.start > position }.map { Int($0.start) } ?? promptEnd
          let ordinary: Int
          if boundedReplay && remaining < maximumPrefillLength {
            // Keep checkpoints before the replay window. Absorb the rest of the
            // tail so replay stays together; strict < reserves the compressor-state row.
            let nextCheckpoint = (position / prefillStride + 1) * prefillStride
            ordinary =
              promptEnd - nextCheckpoint >= config.rawWindow
              ? min(remaining, nextCheckpoint - position) : remaining
          } else {
            ordinary = min(alignmentLength, remaining)
          }
          count = min(ordinary, nextImage - position)
        }
        let end = prefillChunkStart + count
        let replayTokens =
          boundedReplay
          ? max(0, position + count - max(position, promptEnd - config.rawWindow)) : nil
        let inputTokens: DynamicGraph.Tensor<Int32>
        let injected: DynamicGraph.Tensor<Float16>
        var visual = false
        if let imageIndex {
          let span = embedSpans[imageIndex]
          if encodedImages[span.digest] == nil {
            if span.kind == .image, span.digest.count == 32, let projectPath {
              let path = EmbedsFileStore(projectPath: projectPath).filePath(for: Data(span.digest))
              if let image = DeepSeek4_1Image(filePath: path) {
                if Array(image.digest) != span.digest {
                  print("Warning: DeepSeek 4.1 image digest mismatch at \(path).")
                }
                if image.tokenCount == span.length {
                  encodedImages[span.digest] = encodeImage(graph: graph, image: image)
                } else {
                  print(
                    "Warning: DeepSeek 4.1 image token count changed from \(span.length) to \(image.tokenCount) at \(path)."
                  )
                }
              }
            }
          }
          if let embeddings = encodedImages[span.digest] {
            visual = true
            inputTokens = emptyTokens
            injected = embeddings.reshaped(
              .WC(count, config.hiddenSize),
              offset: [position - Int(span.start), 0], strides: [config.hiddenSize, 1]
            ).copied()
          } else {
            print(
              "Warning: DeepSeek 4.1 image at token \(span.start) is unavailable; using image placeholder tokens."
            )
            inputTokens = tokens.reshaped(
              format: .NHWC, shape: [count], offset: [prefillChunkStart], strides: [1]
            ).copied()
            injected = emptyEmbeddings
            kvCache.hasPaddedImages = true
          }
        } else {
          inputTokens = tokens.reshaped(
            format: .NHWC, shape: [count], offset: [prefillChunkStart], strides: [1]
          ).copied()
          injected = emptyEmbeddings
        }
        guard switchRoutingBiases(graph: graph, visual: visual) else { return }
        autoreleasepool {
          let flags = DynamicGraph.flags
          if count != prefillChunk {
            DynamicGraph.flags.insert(.disableMFAGEMMSpecializingM)
          }
          defer { DynamicGraph.flags = flags }
          let position = kvCache.tokenLength
          let engram: (embeddings: [Tensor<Float16>], history: [Int32])
          if visual {
            engram = (
              config.engram.layers.map { _ in
                Tensor<Float16>(
                  Array(repeating: 0, count: count * config.engram.embeddingSize),
                  .CPU, .WC(count, config.engram.embeddingSize))
              }, []
            )
          } else {
            let ids = Array(contextTokens[(tokenOffset + prefillChunkStart)..<(tokenOffset + end)])
            engram = Self.readEngram(
              tokens: ids, history: kvCache.history,
              rowCaches: &kvCache.rowCaches, reader: engramReader, configuration: config.engram)
          }
          let layerLengths = DeepSeek4_1CausalLMTokenLengths(
            tokenLength: count, boundedReplayTokens: replayTokens, configuration: config)
          // Skipped prompt rows break continuity of the decoder's local KV.
          // Start replay with an empty local window while retaining global KV.
          if let replayTokens, count > replayTokens {
            for layer in config.candidateSourceLayer..<config.layers {
              kvCache.layers[layer].rawTokenLength = 0
            }
          }
          Self.compactCachesIfNeeded(
            &kvCache, tokenLength: count, boundedReplayTokens: replayTokens,
            configuration: config)
          let rawCacheLengths = kvCache.layers.map(\.rawTokenLength)
          let lengths = (
            cachedTokenLength: position, cachedRawTokenLengths: rawCacheLengths,
            tokenLength: count, boundedReplayTokens: replayTokens, logitTokenLength: 1
          )
          let inputs = modelInputs(
            tokenLength: count, cachedTokenLength: position,
            cachedRawTokenLengths: rawCacheLengths, boundedReplayTokens: replayTokens,
            engram: engram.embeddings.map { graph.variable($0.toGPU(0)) },
            rotary: prefillRotary, rotaryStart: prefillRotaryStart)
          let outputs = decoder(lengths, inputs: inputTokens, [injected] + inputs)
          let logits = outputs[0].as(of: Float16.self)
          if end == tokenLength, drafting {
            // The final chunk's replay covers the last rawWindow prompt positions.
            let rows = layerLengths[draft.targetLayers[0]]
            extendDraftData(
              outputs[1].as(of: Float.self), rows: rows, first: position + count - rows)
          }
          var token: Int32?
          if end == tokenLength {
            let selected: DynamicGraph.Tensor<Int32>
            if deterministic && thinkingBudget == 0 {
              selected = Functional.argmax(logits, axis: 1).reshaped(format: .NHWC, shape: [1])
            } else {
              let scale: Float = thinkingBudget > 0 ? 1 : 0.7
              let minPLogitRange: Float = thinkingBudget > 0 ? 4.605_170_2 : 2.097_012_5
              let zmax = logits.reduced(.max, axis: [1])
              logits.fill(-Float.infinity, if: logits < (zmax - minPLogitRange))
              selected = Functional.gumbelArgmax(logits, axis: 1, scale: scale)
                .reshaped(format: .NHWC, shape: [1])
            }
            token = selected.toCPU()[0]
          }
          for layer in 0..<config.layers {
            kvCache.layers[layer].rawTokenLength += layerLengths[layer]
          }
          for layer in config.kvSourceLayers {
            let ratio = config.compressionRatios[layer]
            let rows = position % ratio + count
            let remainder = (position + count) % ratio
            if remainder > 0 {
              var compressor = kvCache.layers[layer].compressorInputCache!
              compressor[0..<remainder, 0..<config.hiddenSize] =
                compressor[(rows - remainder)..<rows, 0..<config.hiddenSize].copied()
            }
          }
          graph.joined()
          kvCache.tokenLength = position + count
          kvCache.history = engram.history
          // The raw buffers still contain the window ending at the last whole slice.
          // Save it without splitting the chunk or the final bounded replay.
          if contextCache.canSave, !kvCache.hasPaddedImages,
            kvCache.tokenLength.isMultiple(of: prefillStride)
              || (position < prefillCheckpoint && kvCache.tokenLength >= prefillCheckpoint)
          {
            let saveStart = CACurrentMediaTime()
            saveCheckpoint(kvCache, at: min(kvCache.tokenLength, prefillCheckpoint))
            checkpointDuration += CACurrentMediaTime() - saveStart
          }
          recentInteractionStatistics[interactionStatisticsIndex].prefillDurationSoFar =
            Float(CACurrentMediaTime() - prefillStartTime - checkpointDuration)
          recentInteractionStatistics[interactionStatisticsIndex].prefillTokensSoFar += count
          if end == tokenLength {
            precondition(token! >= 0 && token! < config.vocabularySize)
            generated.append(token!)
          }
        }
        prefillChunkStart = end
        switch continuationHandler(end, tokenLength, [], statistics) {
        case .continue: break
        case .pause: return
        case .abort:
          generated.removeAll()
          return
        }
      }
      // A pause can return a pending end of sentence. After evaluating it, the turn is done.
      if contextTokens.last == 1 {
        generated.removeAll()
        return
      }
      guard let firstToken = generated.first, firstToken != 1 else { return }
      recentInteractionStatistics[interactionStatisticsIndex].tokenGeneratedSoFar += 1
      guard kvCache.tokenLength < Self.maximumContextLength else { return }
      let queueWatermark = DynamicGraph.queueWatermark
      DynamicGraph.queueWatermark = queueWatermark * 16
      defer { DynamicGraph.queueWatermark = queueWatermark }
      let decodeEnd = Self.maximumContextLength
      var nextToken = firstToken
      var thinkingEnded = firstToken == 128_822
      var decodeIndex = 0
      var shouldAppendPendingToken = true
      var shouldStopAfterSampling = false
      switchRoutingBiases(graph: graph, visual: false)
      if !encodedImages.isEmpty {
        // Image injection changes the embedding input shapes and can replace the
        // arena reserved by the initial text headroom compile. Restore that
        // reservation once before decode so growing candidate pools reuse it.
        compilePrefillHeadroom(cacheCapacity: capacity)
        graph.joined()
      }
      // Built at the first step and whenever a step would run past them. A request that yields
      // decodes again every slice, so a table out to the cache's capacity, at least 64K rows,
      // would be built again every slice too.
      var decodeRotaryStart = 0
      var decodeRotary = [DynamicGraph.Tensor<Float16>]()
      // Inputs built ahead for a step, by the step before it or by its draft, with where its Engram
      // rows sit.
      var nextInputs:
        (
          tokenLength: Int, cachedRawTokenLengths: [Int], engramIndices: [Int],
          inputs: [DynamicGraph.AnyTensor]
        )? = nil
      // With draft data, a step drafts a block after the pending token, then verifies the pending
      // token and a prefix of the block in one forward and keeps the drafts the trunk's own picks
      // reproduce. A draft is one token, so sampling each row and keeping a matching draft is exact
      // speculative sampling.
      // Wall milliseconds of a verify by sequence length, from a linear prior, of a draft, and of
      // compiling a verify, which a draft overlaps only at the length it prepares.
      var verifyMilliseconds = (0...maxDraftLength).map { 16 + 6 * Double(max(0, $0 - 1)) }
      var draftMilliseconds = 4.0
      var compileMilliseconds = 3.0
      // Only a new main-row count changes the drafter's input shapes, so a new temperature or a
      // view moved along the key caches compiles it explicitly.
      var drafterLastInputs:
        (mainRows: Int, temperature: Float, sequenceLength: Int, historyOffset: Int)?
      // The drafter's min-p windows while thinking and for answers; a greedy draft takes either.
      let minPWindows = (kvCache.draftData == nil ? [] : [4.605_170_2, 2.097_012_5]).map {
        graph.variable(Tensor<Float>([$0], kind: .CPU, format: .NHWC, shape: [1, 1]).toGPU(0))
      }
      // Attention masks by [main rows, first open view row, committed rows].
      var draftMasks = [[Int]: DynamicGraph.Tensor<Float16>]()
      // Stand-ins for a verify's tokens and Engram rows, for a draft to compile it ahead with.
      let verifyStandIns = kvCache.draftData.map { _ in
        (
          tokens: graph.variable(.GPU(0), format: .NHWC, shape: [maxDraftLength], of: Int32.self),
          engram: config.engram.layers.map { _ in
            graph.variable(
              .GPU(0), .WC(maxDraftLength, config.engram.embeddingSize), of: Float16.self)
          }
        )
      }
      let tokenGenerationStartTime = CACurrentMediaTime()
      // Compaction keeps the preceding raw window at the front of each 512-token page.
      // Only the drafter overwrites its keys before the next boundary.
      var pendingCheckpoint = KVCache()
      defer {
        recentInteractionStatistics[interactionStatisticsIndex].tokenGenerationDurationSoFar =
          Float(CACurrentMediaTime() - tokenGenerationStartTime)
        let end = kvCache.tokenLength / sliceStride * sliceStride
        if contextCache.canSave, !kvCache.hasPaddedImages, end > promptEnd,
          !end.isMultiple(of: checkpointStride), shouldSaveCheckpoint()
        {
          autoreleasepool {
            pendingCheckpoint.layers = kvCache.layers
            pendingCheckpoint.tokenLength = kvCache.tokenLength
            saveCheckpoint(pendingCheckpoint, at: end)
          }
        }
      }
      while kvCache.tokenLength < decodeEnd {
        if thinkingBudget > 0 && !thinkingEnded && decodeIndex == thinkingBudget {
          nextToken = 128_822
          thinkingEnded = true
        }
        var commitCount = 0
        autoreleasepool {
          let position = kvCache.tokenLength
          // A step reads RoPE rows from its draft's first, which is the last verify's or the
          // prefill's replay rows, up to the end of its verify or of its drafted block.
          let rotaryFirst = min(position, kvCache.draftData?.first ?? position)
          if decodeRotary.isEmpty || rotaryFirst < decodeRotaryStart
            || position + maxDraftLength > decodeRotaryStart + decodeRotary[0].shape[0]
          {
            decodeRotaryStart = rotaryFirst / rotaryAlignment * rotaryAlignment
            decodeRotary = rotaryEmbeddings(
              cachedTokenLength: decodeRotaryStart,
              tokenLength: max(
                Self.decodeRotaryLength, position + maxDraftLength - decodeRotaryStart))
          }
          // The fed token decides the sampling mode: greedy answers take none, thinking and sampled
          // answers its temperature and min-p.
          let samplingThinkingEnded = thinkingEnded || nextToken == 128_822
          let thinking = thinkingBudget > 0 && !samplingThinkingEnded
          let sampling: (temperature: Float, window: Float)? =
            deterministic && (thinkingBudget == 0 || samplingThinkingEnded)
            ? nil : thinking ? (1, 4.605_170_2) : (0.7, 2.097_012_5)
          // Start a new step at each slice so the raw window is compacted there.
          let stepStride = contextCache.canSave ? sliceStride : checkpointStride
          let nextCheckpoint = (position / stepStride + 1) * stepStride
          var sequenceLength = 1
          // The drafts the step verifies, and the logits each was drawn from.
          var draftTokens = [Int32]()
          var draftLogits: DynamicGraph.Tensor<Float>?
          // The end of sequence is fed alone, with nothing drafted after it.
          if let draftData = kvCache.draftData, nextToken != 1 {
            let draftStart = CACurrentMediaTime()
            // The rows of the last verify, or of the prefill: the committed ones first.
            let mainRows = draftData.targets.shape[0]
            let viewRows = config.rawWindow + mainRows + draft.blockSize
            var base = draftData.first - config.rawWindow - kvCache.draftCacheOrigin
            if base + viewRows > kvCache.draftCache[0].shape[0] {
              for var keys in kvCache.draftCache {
                keys[0..<config.rawWindow, 0..<config.attentionHeadDim] =
                  keys[base..<(base + config.rawWindow), 0..<config.attentionHeadDim]
              }
              kvCache.draftCacheOrigin += base
              base = 0
            }
            // View row r holds position first - rawWindow + r. The block attends to itself and to the
            // rawWindow positions ending at the last committed row, none before position 0.
            let open = max(draftData.rows, config.rawWindow - draftData.first)
            let maskKey = [mainRows, open, draftData.rows]
            if draftMasks[maskKey] == nil {
              var mask = [Float16](repeating: 0, count: draft.blockSize * viewRows)
              for row in 0..<draft.blockSize {
                for column in Array(0..<open)
                  + Array((config.rawWindow + draftData.rows)..<(config.rawWindow + mainRows))
                {
                  mask[row * viewRows + column] = -Float16.greatestFiniteMagnitude
                }
              }
              draftMasks[maskKey] = graph.variable(
                Tensor(mask, kind: .CPU, format: .NHWC, shape: [1, 1, draft.blockSize, viewRows])
                  .toGPU(0))
            }
            let blockTokens = Tensor<Int32>(
              [nextToken] + Array(repeating: draft.noiseTokenID, count: draft.blockSize - 1),
              kind: .CPU, format: .NHWC, shape: [draft.blockSize])
            let mainRotaryStart = draftData.first - decodeRotaryStart
            let draftInputs: [DynamicGraph.AnyTensor] =
              [
                draftData.targets,
                decodeRotary[0][
                  mainRotaryStart..<(mainRotaryStart + mainRows), 0..<config.attentionHeadDim
                ].copied(),
                graph.variable(blockTokens).toGPU(0),
                decodeRotary[0][
                  (position - decodeRotaryStart)..<(position - decodeRotaryStart + draft.blockSize),
                  0..<config.attentionHeadDim
                ].copied(),
                pre.reshaped(.WC(draft.blockSize, config.hcCount)).copied(),
                draftMasks[maskKey]!, minPWindows[thinking ? 0 : 1],
              ]
              + kvCache.draftCache
            let key = (
              mainRows: mainRows, temperature: sampling?.temperature ?? 0,
              sequenceLength: draftSequenceLength, historyOffset: base
            )
            if drafterLastInputs.map({ $0 != key }) ?? true {
              drafterLastInputs = key
              storage.drafter.compile(key, inputs: draftInputs, isEager: false)
            }
            let draftOutputs = storage.drafter(
              key, inputs: draftInputs[0], Array(draftInputs.dropFirst()))
            if let verifyStandIns, decodeIndex > 0, position + maxDraftLength <= capacity {
              // Prepare this step's verify at the length the last step verified while the draft
              // runs, compacting for the longest step so whichever length the policy picks keeps
              // these cache lengths.
              let tokenLength = max(
                1, min(mainRows, maxDraftLength, nextCheckpoint - position, decodeEnd - position))
              let longestStep = min(maxDraftLength, nextCheckpoint - position)
              Self.compactCachesIfNeeded(
                &kvCache, tokenLength: longestStep, boundedReplayTokens: longestStep,
                configuration: config)
              let rawCacheLengths = kvCache.layers.map(\.rawTokenLength)
              let engram = verifyStandIns.engram.map {
                $0.reshaped(.WC(tokenLength, config.engram.embeddingSize))
              }
              let preparedInputs = modelInputs(
                tokenLength: tokenLength, cachedTokenLength: position,
                cachedRawTokenLengths: rawCacheLengths, boundedReplayTokens: tokenLength,
                engram: engram, rotary: decodeRotary, rotaryStart: decodeRotaryStart)
              decoder.compile(
                (
                  cachedTokenLength: position, cachedRawTokenLengths: rawCacheLengths,
                  tokenLength: tokenLength, boundedReplayTokens: tokenLength,
                  logitTokenLength: tokenLength
                ),
                inputs: [
                  verifyStandIns.tokens.reshaped(format: .NHWC, shape: [tokenLength]),
                  emptyEmbeddings,
                ] + preparedInputs)
              nextInputs = (
                tokenLength, rawCacheLengths,
                engram.map { engram in preparedInputs.firstIndex { $0 === engram }! },
                preparedInputs
              )
            }
            let draftTokenCPU = draftOutputs[0].as(of: Int32.self).toCPU()
            let confidence = draftOutputs[1].as(of: Float.self).toCPU()
            withExtendedLifetime(blockTokens) { confidence.joined() }
            draftTokens = (0..<(draftSequenceLength - 1)).map { draftTokenCPU[$0] }
            draftLogits = draftOutputs[2].as(of: Float.self)
            let draftSeconds = CACurrentMediaTime() - draftStart
            draftMilliseconds =
              0.8 * draftMilliseconds + 0.2 * min(1000 * draftSeconds, 2 * draftMilliseconds)
            if let dsparkRows {
              sequenceLength = dsparkRows
            } else {
              // Maximize expected tokens per millisecond; a draft is kept only if every one before
              // it is, so E(R) = 1 + sum of the running products of their probabilities. Rows are
              // added one draft at a time, each on its own probability, which reads only the drafts
              // before it: whether a draft is verified never depends on its value, as exact sampling
              // needs. Later drafts are taken to be as likely as the one being added.
              var expected = 1.0
              var prefix = 1.0
              func milliseconds(_ sequenceLength: Int) -> Double {
                verifyMilliseconds[sequenceLength] + draftMilliseconds
                  + (nextInputs?.tokenLength == sequenceLength ? 0 : compileMilliseconds)
              }
              var rate = expected / milliseconds(1)
              for candidate in 2...draftSequenceLength {
                let probability = 1 / (1 + exp(-Double(confidence[candidate - 2, 0])))
                var projectedExpected = expected
                var projectedPrefix = prefix
                var projectedRate = 0.0
                for length in candidate...draftSequenceLength {
                  projectedPrefix *= probability
                  projectedExpected += projectedPrefix
                  projectedRate = max(projectedRate, projectedExpected / milliseconds(length))
                }
                guard projectedRate > rate else { break }
                prefix *= probability
                expected += prefix
                sequenceLength = candidate
                rate = expected / milliseconds(candidate)
              }
            }
            sequenceLength = max(
              1, min(sequenceLength, nextCheckpoint - position, decodeEnd - position))
            // The step stops where the thinking budget forces an end of thinking.
            if thinking { sequenceLength = min(sequenceLength, thinkingBudget - decodeIndex) }
            draftTokens = Array(draftTokens.prefix(sequenceLength - 1))
            if thinking, let end = draftTokens.firstIndex(of: 128_822) {
              // One sampling mode per step: its last row verifies a drafted end of thinking like any
              // draft, and the next step feeds it.
              sequenceLength = end + 1
              draftTokens = Array(draftTokens.prefix(end + 1))
            }
          }
          if position + sequenceLength > capacity {
            capacity = min(capacity + self.compilePrefillHeadroom, Self.maximumContextLength)
            Self.resizeCaches(
              graph: graph, kvCache: &kvCache, cacheCapacity: capacity,
              workingCacheCapacity: workingCacheCapacity, configuration: config)
            compilePrefillHeadroom(cacheCapacity: capacity)
          }
          let ids = [nextToken] + draftTokens.prefix(sequenceLength - 1)
          let verifyStart = CACurrentMediaTime()
          // Only verifies a draft prepared count toward the estimates: none compiles, and each runs a
          // length that ran the step before, never cold.
          let isPrepared = nextInputs?.tokenLength == sequenceLength
          let engram = Self.readEngram(
            tokens: ids, history: kvCache.history,
            rowCaches: &kvCache.rowCaches, reader: engramReader, configuration: config.engram)
          // Copy inside the stream: a standalone toGPU commits pending work and waits for its blit.
          // The CPU sources must outlive the copies, so they stay alive until this step's join.
          let tokenSource = Tensor<Int32>(ids, kind: .CPU, format: .NHWC, shape: [sequenceLength])
          let inputTokens = graph.variable(tokenSource).toGPU(0)
          let engramInputs = engram.embeddings.map { graph.variable($0).toGPU(0) }
          let replayTokens = boundedReplay ? sequenceLength : nil
          Self.compactCachesIfNeeded(
            &kvCache, tokenLength: sequenceLength, boundedReplayTokens: replayTokens,
            configuration: config)
          let rawCacheLengths = kvCache.layers.map(\.rawTokenLength)
          let lengths = (
            cachedTokenLength: position, cachedRawTokenLengths: rawCacheLengths,
            tokenLength: sequenceLength, boundedReplayTokens: replayTokens,
            logitTokenLength: sequenceLength
          )
          var inputs: [DynamicGraph.AnyTensor]
          if let modelInputs = nextInputs, modelInputs.tokenLength == sequenceLength,
            modelInputs.cachedRawTokenLengths == rawCacheLengths
          {
            // Prepared by the previous step or this step's draft; swap in this step's Engram rows.
            inputs = modelInputs.inputs
            for (index, engram) in zip(modelInputs.engramIndices, engramInputs) {
              inputs[index] = engram
            }
          } else {
            inputs = modelInputs(
              tokenLength: sequenceLength, cachedTokenLength: position,
              cachedRawTokenLengths: rawCacheLengths, boundedReplayTokens: replayTokens,
              engram: engramInputs, rotary: decodeRotary, rotaryStart: decodeRotaryStart)
            if kvCache.draftData != nil {
              // Time the rebuild a draft did not overlap, which is what the policy charges for.
              let compileStart = CACurrentMediaTime()
              decoder.compile(lengths, inputs: [inputTokens, emptyEmbeddings] + inputs)
              compileMilliseconds =
                0.8 * compileMilliseconds
                + 0.2 * min(1000 * (CACurrentMediaTime() - compileStart), 2 * compileMilliseconds)
            }
          }
          nextInputs = nil
          let decodeOutputs = decoder(lengths, inputs: inputTokens, [emptyEmbeddings] + inputs)
          let targets = kvCache.draftData.map { _ in decodeOutputs[1].as(of: Float.self) }
          let logits = decodeOutputs[0].as(of: Float16.self)
          let vocabularySize = logits.shape[1]
          // Sample in the same submission as this step, so one join covers both. Greedy rows pick
          // the argmax. Sampled rows keep their min-p window, and drafted rows run speculative
          // sampling against the distribution q each draft was drawn from: draft i stays with
          // probability min(1, p(d) / q(d)), and the first rejected row samples max(0, p - q)
          // instead. The last row samples p, unless it verifies a drafted end of thinking.
          var draftAcceptance:
            (
              target: DynamicGraph.Tensor<Float>, draft: DynamicGraph.Tensor<Float>,
              uniform: DynamicGraph.Tensor<Float>, correction: DynamicGraph.Tensor<Int32>
            )?
          var indexSource: Tensor<Int32>?
          let selected: DynamicGraph.Tensor<Int32>
          if let sampling {
            let zmax = logits.reduced(.max, axis: [1])
            logits.fill(-Float.infinity, if: logits < (zmax - sampling.window))
            if let draftLogits, !draftTokens.isEmpty {
              let drafts = draftTokens.count
              let p = Functional.softmax(
                DynamicGraph.Tensor<Float>(from: logits).reshaped(
                  .WC(drafts, vocabularySize), offset: [0, 0], strides: [vocabularySize, 1])
                  * (1 / sampling.temperature))
              let maskedLogits = draftLogits.reshaped(
                .WC(drafts, vocabularySize), offset: [0, 0], strides: [vocabularySize, 1]
              ).copied()
              let maximumLogit = maskedLogits.reduced(.max, axis: [1])
              maskedLogits.fill(
                -Float.infinity, if: maskedLogits < (maximumLogit - sampling.window))
              let q = Functional.softmax(maskedLogits * (1 / sampling.temperature))
              let index = Tensor<Int32>(
                (0..<drafts).map { Int32($0 * vocabularySize) + draftTokens[$0] }, kind: .CPU,
                format: .NHWC, shape: [drafts])
              indexSource = index
              let flatIndex = graph.variable(index).toGPU(0)
              let uniform = graph.variable(
                .GPU(0), format: .NHWC, shape: [drafts], of: Float.self)
              uniform.rand(0...1)
              let residual: DynamicGraph.Tensor<Float> = Functional.log(Functional.ReLU(p - q))
              draftAcceptance = (
                Functional.indexSelect(
                  input: p.reshaped(.WC(drafts * vocabularySize, 1)), index: flatIndex
                ).toCPU(),
                Functional.indexSelect(
                  input: q.reshaped(.WC(drafts * vocabularySize, 1)), index: flatIndex
                ).toCPU(),
                uniform.toCPU(),
                Functional.gumbelArgmax(residual, axis: 1).toCPU()
              )
            }
            selected = Functional.gumbelArgmax(
              logits.reshaped(
                .WC(1, vocabularySize), offset: [sequenceLength - 1, 0],
                strides: [vocabularySize, 1]),
              axis: 1, scale: sampling.temperature
            ).reshaped(format: .NHWC, shape: [1])
          } else {
            selected = Functional.argmax(logits, axis: 1).reshaped(
              format: .NHWC, shape: [sequenceLength])
          }
          let cpu = selected.toCPU()
          // The fed token is kept whatever happens to the drafts after it. For one row, the
          // compressor input's open group is already at the front.
          for layer in 0..<config.layers {
            kvCache.layers[layer].rawTokenLength += 1
          }
          for layer in config.kvSourceLayers {
            let ratio = config.compressionRatios[layer]
            let rows = position % ratio + 1
            let remainder = (position + 1) % ratio
            if remainder > 0 {
              var compressor = kvCache.layers[layer].compressorInputCache!
              compressor[0..<remainder, 0..<config.hiddenSize] =
                compressor[(rows - remainder)..<rows, 0..<config.hiddenSize].copied()
            }
          }
          // Build and compile the next step's inputs while this step runs on the GPU; its command
          // buffers already hold their buffers. Skip with draft data, whose drafts overlap the
          // compile instead, when the next step stops at the end-of-sequence token or the context
          // end, or when resizing or compaction would change its shapes.
          if kvCache.draftData == nil, nextToken != 1, position + 2 <= min(capacity, decodeEnd),
            !(position + 1).isMultiple(of: Self.cachePageSize),
            kvCache.layers.allSatisfy({ $0.rawTokenLength + 1 <= $0.rawKeyValue.shape[0] })
          {
            let nextRawLengths = kvCache.layers.map(\.rawTokenLength)
            let preparedInputs = modelInputs(
              tokenLength: 1, cachedTokenLength: position + 1,
              cachedRawTokenLengths: nextRawLengths, boundedReplayTokens: replayTokens,
              engram: engramInputs, rotary: decodeRotary, rotaryStart: decodeRotaryStart)
            decoder.compile(
              (
                cachedTokenLength: position + 1, cachedRawTokenLengths: nextRawLengths,
                tokenLength: 1, boundedReplayTokens: replayTokens, logitTokenLength: 1
              ),
              inputs: [inputTokens, emptyEmbeddings] + preparedInputs)
            nextInputs = (
              1, nextRawLengths,
              engramInputs.map { engram in preparedInputs.firstIndex { $0 === engram }! },
              preparedInputs
            )
          }
          // The sampled token's fast fence signals after every op that reads this step's uploads,
          // so waiting on it releases them without waiting for the whole command buffer.
          withExtendedLifetime((tokenSource, engram.embeddings, indexSource)) {
            cpu.joined()
          }
          var picks = [Int32]()
          if let draftAcceptance {
            // Picks reproduce the kept drafts, then the corrected or bonus token after them.
            for index in draftTokens.indices {
              let correction = draftAcceptance.correction[index, 0]
              // A residual sample of the draft itself means p(d) > q(d), so the draft stays;
              // only rounding can reject it then. An out-of-range sample keeps it as well.
              if draftAcceptance.uniform[index] * draftAcceptance.draft[index, 0]
                < draftAcceptance.target[index, 0] || correction == draftTokens[index]
                || !(0..<Int32(vocabularySize)).contains(correction)
              {
                picks.append(draftTokens[index])
              } else {
                picks.append(correction)
                break
              }
            }
            if picks.count == sequenceLength - 1 { picks.append(cpu[0]) }
          } else if sampling != nil {
            picks = [cpu[0]]
          } else {
            picks = (0..<sequenceLength).map { cpu[$0] }
          }
          var advanceCount = 1
          while advanceCount < sequenceLength
            && draftTokens[advanceCount - 1] == picks[advanceCount - 1]
          {
            advanceCount += 1
          }
          // Keep the advanced tokens one at a time, through the end of sequence or the one the
          // caller stops at.
          for token in ids.prefix(advanceCount) {
            if commitCount > 0 {
              for layer in 0..<config.layers {
                kvCache.layers[layer].rawTokenLength += 1
              }
            }
            commitCount += 1
            kvCache.tokenLength = position + commitCount
            kvCache.history = Array(
              (kvCache.history + [token]).suffix(config.engram.maxNgramSize - 1))
            thisContextTokens.append(token)
            if let targets {
              if draftLogits == nil {
                // No draft wrote the pending rows' keys, so the end of sequence follows them.
                extendDraftData(targets, rows: 1, first: position)
              } else {
                kvCache.draftData = (targets, commitCount, position)
              }
            }
            if contextCache.canSave, !kvCache.hasPaddedImages,
              kvCache.tokenLength.isMultiple(of: sliceStride)
            {
              if kvCache.tokenLength.isMultiple(of: checkpointStride) {
                saveCheckpoint(kvCache, at: kvCache.tokenLength)
              } else if let draftData = kvCache.draftData {
                pendingCheckpoint.draftData = draftData
                pendingCheckpoint.draftCacheOrigin = kvCache.draftCacheOrigin
                pendingCheckpoint.draftCache = kvCache.draftCache.map { $0.copied() }
              }
            }
            recentInteractionStatistics[interactionStatisticsIndex].tokenGenerationDurationSoFar =
              Float(CACurrentMediaTime() - tokenGenerationStartTime)
            // The first pending token is in generated already.
            guard decodeIndex + commitCount > 1 else { continue }
            generated.append(token)
            recentInteractionStatistics[interactionStatisticsIndex].tokenGeneratedSoFar += 1
            if token == 128_822 { thinkingEnded = true }
            if token == 1 {
              shouldAppendPendingToken = false
              break
            }
            switch continuationHandler(
              kvCache.tokenLength, kvCache.tokenLength, generated, statistics)
            {
            case .continue: break
            case .pause: shouldStopAfterSampling = true
            case .abort: shouldAppendPendingToken = false
            }
            if !shouldAppendPendingToken || shouldStopAfterSampling { break }
          }
          if commitCount > 1 {
            // The compressor input holds every fed row; keep the open group of the kept ones.
            for layer in config.kvSourceLayers {
              let ratio = config.compressionRatios[layer]
              let rows = position % ratio + commitCount
              let remainder = (position + commitCount) % ratio
              if remainder > 0 {
                var compressor = kvCache.layers[layer].compressorInputCache!
                compressor[0..<remainder, 0..<config.hiddenSize] =
                  compressor[(rows - remainder)..<rows, 0..<config.hiddenSize].copied()
              }
            }
          }
          if draftLogits != nil, isPrepared {
            // Samples are capped so a spike cannot price a length out for good.
            verifyMilliseconds[sequenceLength] =
              0.8 * verifyMilliseconds[sequenceLength]
              + 0.2
              * min(
                1000 * (CACurrentMediaTime() - verifyStart),
                2 * verifyMilliseconds[sequenceLength])
          }
          guard shouldAppendPendingToken else { return }
          nextToken = picks[commitCount - 1]
          precondition(nextToken >= 0 && nextToken < config.vocabularySize)
        }
        decodeIndex += commitCount
        if !shouldAppendPendingToken || shouldStopAfterSampling { break }
      }
      if shouldAppendPendingToken {
        generated.append(nextToken)
        recentInteractionStatistics[interactionStatisticsIndex].tokenGeneratedSoFar += 1
      }
    }
    return generated
  }

  private static func readEngram(
    tokens: [Int32], history: [Int32], rowCaches: inout [DeepSeek4_1EngramCache],
    reader: DeepSeek4_1EngramReader<Float16>, configuration: DeepSeek4_1EngramConfiguration
  ) -> (embeddings: [Tensor<Float16>], history: [Int32]) {
    let hashes = DeepSeek4_1EngramHash(
      tokens: tokens, previousTokens: history, tokenMap: tokenMap, configuration: configuration)
    let count = tokens.count
    let columns = (configuration.maxNgramSize - 1) * configuration.heads
    let columnsPerReader = columns / engramReadersPerTable
    let savedCaches = rowCaches
    var results = [(Tensor<Float16>, DeepSeek4_1EngramCache)?](
      repeating: nil, count: savedCaches.count)
    let resultLock = NSLock()
    // Each worker owns four hash columns and a row cache. Positional reads share
    // one file handle; concurrentPerform completes all reads before assembly.
    DispatchQueue.concurrentPerform(iterations: savedCaches.count) { shard in
      let hashLayer = shard / engramReadersPerTable
      let firstColumn = (shard % engramReadersPerTable) * columnsPerReader
      var rows = [Int32]()
      rows.reserveCapacity(count * columnsPerReader)
      for token in 0..<count {
        for column in firstColumn..<(firstColumn + columnsPerReader) {
          rows.append(hashes.hashes[token, hashLayer, column])
        }
      }
      var cache = savedCaches[shard]
      let embeddings = cache.read(
        reader: reader, layerIndex: configuration.layers[hashLayer], rows: rows)
      resultLock.lock()
      results[shard] = (embeddings, cache)
      resultLock.unlock()
    }
    let embeddings = configuration.layers.indices.map { hashLayer in
      var embedding = Tensor<Float16>(.CPU, .WC(count * columns, configuration.headDim))
      embedding.withUnsafeMutableBytes { destination in
        let rowBytes = configuration.headDim * MemoryLayout<Float16>.stride
        for shard in 0..<engramReadersPerTable {
          let index = hashLayer * engramReadersPerTable + shard
          let (chunk, cache) = results[index]!
          rowCaches[index] = cache
          chunk.withUnsafeBytes { source in
            for token in 0..<count {
              destination.baseAddress!.advanced(
                by: (token * columns + shard * columnsPerReader) * rowBytes
              ).copyMemory(
                from: source.baseAddress!.advanced(by: token * columnsPerReader * rowBytes),
                byteCount: columnsPerReader * rowBytes)
            }
          }
        }
      }
      return embedding.reshaped(.WC(count, configuration.embeddingSize))
    }
    return (embeddings, hashes.history)
  }

  private static func makeCaches(
    graph: DynamicGraph, cacheCapacity: Int, workingCacheCapacity: Int,
    configuration: DeepSeek4_1ModelConfiguration
  ) -> [KVCache.Layer] {
    graph.garbageCollect()
    precondition(cacheCapacity > 0 && workingCacheCapacity > 0)
    return (0..<configuration.layers).map { layerIndex in
      // Copies and graph writes fill every visible row before attention.
      let rawKeyValue = graph.variable(
        .GPU(0), .WC(workingCacheCapacity, configuration.attentionHeadDim), of: Float16.self)
      guard configuration.kvSourceLayers.contains(layerIndex) else {
        return KVCache.Layer(rawKeyValue: rawKeyValue)
      }
      let compressedCapacity = max(cacheCapacity / configuration.compressionRatios[layerIndex], 1)
      return KVCache.Layer(
        rawKeyValue: rawKeyValue,
        compressedKeyValue: graph.variable(
          .GPU(0), .WC(compressedCapacity, configuration.attentionHeadDim), of: Float16.self),
        compressorInputCache: graph.variable(
          .GPU(0), .WC(workingCacheCapacity, configuration.hiddenSize), of: Float16.self),
        indexerKeyValue: graph.variable(
          .GPU(0), .WC(compressedCapacity, configuration.indexerHeadDim), of: Float16.self))
    }
  }

  private static func cacheCapacity(
    _ kvCache: KVCache, configuration: DeepSeek4_1ModelConfiguration
  ) -> Int {
    for (index, layer) in kvCache.layers.enumerated() {
      if let compressed = layer.compressedKeyValue {
        return compressed.shape[0] * configuration.compressionRatios[index]
      }
    }
    return 0
  }

  private static func resizeCaches(
    graph: DynamicGraph, kvCache: inout KVCache, cacheCapacity: Int,
    workingCacheCapacity: Int, configuration: DeepSeek4_1ModelConfiguration
  ) {
    if kvCache.layers.isEmpty {
      kvCache.layers = makeCaches(
        graph: graph, cacheCapacity: cacheCapacity, workingCacheCapacity: workingCacheCapacity,
        configuration: configuration)
      kvCache.rowCaches = Array(
        repeating: DeepSeek4_1EngramCache(
          capacity: engramCacheRowsPerTable / engramReadersPerTable),
        count: configuration.engram.layers.count * engramReadersPerTable)
      return
    }
    let existingCacheCapacity = Self.cacheCapacity(kvCache, configuration: configuration)
    guard existingCacheCapacity < cacheCapacity else { return }
    graph.joined()
    for layerIndex in kvCache.layers.indices {
      var layer = kvCache.layers[layerIndex]
      if let oldCompressed = layer.compressedKeyValue {
        let ratio = configuration.compressionRatios[layerIndex]
        let compressedCapacity = max(cacheCapacity / ratio, 1)
        let retained = kvCache.tokenLength / ratio
        var compressedKeyValue = graph.variable(
          .GPU(0), .WC(compressedCapacity, configuration.attentionHeadDim), of: Float16.self)
        var indexerKeyValue = graph.variable(
          .GPU(0), .WC(compressedCapacity, configuration.indexerHeadDim), of: Float16.self)
        if retained > 0 {
          compressedKeyValue[0..<retained, 0..<configuration.attentionHeadDim] =
            oldCompressed[0..<retained, 0..<configuration.attentionHeadDim]
          indexerKeyValue[0..<retained, 0..<configuration.indexerHeadDim] =
            layer.indexerKeyValue![0..<retained, 0..<configuration.indexerHeadDim]
        }
        layer.compressedKeyValue = compressedKeyValue
        layer.indexerKeyValue = indexerKeyValue
      }
      kvCache.layers[layerIndex] = layer
    }
    graph.garbageCollect()
  }

  private static func compactCachesIfNeeded(
    _ kvCache: inout KVCache, tokenLength: Int, boundedReplayTokens: Int?,
    configuration: DeepSeek4_1ModelConfiguration
  ) {
    let layerTokenLengths = DeepSeek4_1CausalLMTokenLengths(
      tokenLength: tokenLength, boundedReplayTokens: boundedReplayTokens,
      configuration: configuration)
    for layerIndex in kvCache.layers.indices {
      let length = kvCache.layers[layerIndex].rawTokenLength
      var rawKeyValue = kvCache.layers[layerIndex].rawKeyValue
      guard length > configuration.rawWindow,
        kvCache.tokenLength.isMultiple(of: Self.cachePageSize)
          || length + layerTokenLengths[layerIndex] > rawKeyValue.shape[0]
      else { continue }
      let retained = min(length, configuration.rawWindow)
      rawKeyValue[0..<retained, 0..<configuration.attentionHeadDim] = rawKeyValue[
        (length - retained)..<length, 0..<configuration.attentionHeadDim
      ].copied()
      kvCache.layers[layerIndex].rawTokenLength = retained
    }
  }
}
