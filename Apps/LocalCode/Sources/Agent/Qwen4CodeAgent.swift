import Atomics
import BashToolContext
import DataModels
import Dispatch
import Foundation
import NNC
import ProjectHistoryManager
import Tokenizer
import os.lock

extension Qwen4CodeAgent {
  public enum ReasoningEffort: Int {
    case high
    case xhigh
    case low
    /// No thinking, which is what a turn without a thinking budget runs at.
    case off

    init(_ reasoningEffort: CodeAgentReasoningEffort) {
      switch reasoningEffort {
      case .low: self = .low
      case .medium, .high: self = .high
      case .max: self = .xhigh
      }
    }

    func emitSections(_ sections: [SystemPromptSection]) -> [SystemPromptSection] {
      let effort: String
      switch self {
      case .low: effort = "low"
      case .high: effort = "high"
      case .xhigh: effort = "xhigh"
      case .off: effort = "off"
      }
      return sections.map {
        (
          $0.text.replacingOccurrences(of: "{{REASONING_EFFORT}}", with: effort),
          $0.allowsSpecialTokens
        )
      }
    }
  }

  public func isCapReachedForStopping(
    from resultAtStop: CodeAgentResult, to result: CodeAgentResult
  ) -> Bool {
    let thinkAtStop = resultAtStop.think
    let outputAtStop = resultAtStop.output
    let additionalThink =
      result.think.hasPrefix(thinkAtStop)
      ? result.think.dropFirst(thinkAtStop.count) : result.think[...]
    let additionalOutput =
      result.output.hasPrefix(outputAtStop)
      ? result.output.dropFirst(outputAtStop.count) : result.output[...]
    let tokenCountAtStop = resultAtStop.thinkTokens.count + resultAtStop.outputTokens.count
    let tokenCount = result.thinkTokens.count + result.outputTokens.count
    let additionalTokenCount =
      tokenCount >= tokenCountAtStop ? tokenCount - tokenCountAtStop : tokenCount
    return additionalTokenCount >= 60 || additionalThink.contains("\n")
      || additionalOutput.contains("\n")
  }

  public func canStopImmediately(with result: CodeAgentResult) -> Bool {
    guard let lastToken = result.outputTokens.last ?? result.thinkTokens.last else { return false }
    return safeTokenizer.decode([lastToken]).contains("\n")
  }
}

public final class Qwen4CodeAgent: CodeAgent {
  public typealias KVCache = Qwen4TextGenerator.KVCache
  public typealias ContextCache = Qwen4ContextCache
  private static let stopTokens = Qwen4TextGenerator.stopTokens
  private static var messageEndToken: Int32 { Qwen4TextGenerator.messageEndToken }
  private static var toolCallStartToken: Int32 { Qwen4TextGenerator.toolCallStartToken }
  private static var thinkEndToken: Int32 { Qwen4TextGenerator.thinkEndToken }
  // The system prompt and every turn end in <|im_end|>, where a generation stops and the cache
  // with it. The newline the chat encoder puts after it starts the next turn here.
  /// "\n<|im_start|>user\n"
  static let userTurnStartTokens: [Int32] = [198, 248_045, 846, 198]
  /// "\n<|im_start|>tool\n"
  static let toolTurnStartTokens: [Int32] = [198, 248_045, 13_766, 198]
  /// "\n<|im_start|>assistant\n<think>", with no newline after the tag.
  static let assistantTurnStartTokens: [Int32] = [198, 248_045, 74_455, 198, 248_068]

  private let thinkingBudgetStorage = ManagedAtomic<Int32>(131_072)
  private let deterministicStorage = ManagedAtomic<Bool>(false)
  private let reasoningEffortStorage: ManagedAtomic<Int>
  private var systemTokens: [Int32]
  private var prefixTokens: [Int32]
  private var prefixEmbedSpans: [EmbedSpan]
  public var bashUserInteraction: BashUserInteraction { bashToolContext.bashUserInteraction }

  private var bashToolContext: BashToolContext
  /// Where the current or paused turn runs its tools and keeps its caches.
  private var environment: any CodeAgentEnvironment = ProjectEnvironment()
  private var textGenerator: Qwen4TextGenerator
  private let unsafeTokenizer: TiktokenTokenizer  // Supports the full control-token vocabulary.
  public let safeTokenizer: TiktokenTokenizer  // Prevents user text from injecting control tokens.
  private let skillCatalog: SkillCatalog
  private let projectContext: ProjectContext
  private let environmentContext: EnvironmentContext
  private let systemPromptTemplate: String
  // Keep the frozen prompt snapshot for cache reconstruction. Latest memory belongs to history
  // and the active turn's SuspensionState.
  private var systemSeenMemoryContext: MemoryContext
  // Record a freshly supplied snapshot on the next retained turn.
  private var shouldInjectSystemSeenMemoryContext: Bool

  private var systemReminderTokens: [Int32]
  private let systemReminderDelimiters: (start: [Int32], end: [Int32])
  private var shouldInjectSystemReminder: Bool
  private let graph: DynamicGraph
  private let streamContext: StreamContext
  private var kvCache: KVCache
  private var cachedTokenLength = 0
  public private(set) var restoredTokenLength = 0
  private var suspensionState: SuspensionState?
  private var temporaryState: TemporaryState?

  public var thinkingBudget: Int32 {
    get { thinkingBudgetStorage.load(ordering: .acquiring) }
    set { thinkingBudgetStorage.store(newValue, ordering: .releasing) }
  }

  public var deterministic: Bool {
    get { deterministicStorage.load(ordering: .acquiring) }
    set { deterministicStorage.store(newValue, ordering: .releasing) }
  }

  // Track the settings used to tokenize the system prompt and populate the KV cache.
  private var systemPromptReasoningEffort: ReasoningEffort
  var reasoningEffort: ReasoningEffort {
    get {
      ReasoningEffort(rawValue: reasoningEffortStorage.load(ordering: .acquiring)) ?? .high
    }
    set { reasoningEffortStorage.store(newValue.rawValue, ordering: .releasing) }
  }

  public var statistics: CodeAgentStatistics {
    let statistics = textGenerator.statistics
    return CodeAgentStatistics(
      prefillDurationSoFar: statistics.prefillDurationSoFar,
      prefillTokensSoFar: statistics.prefillTokensSoFar,
      tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
      tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
      contextUsedTokens: systemTokens.count + prefixTokens.count,
      contextWindowTokens: Self.maximumContextLength)
  }

  public var suspendedResult: CodeAgentResult? {
    guard let state = suspensionState else { return nil }
    if !state.compactionState.isOn, let generation = state.thisGeneration {
      return parseSuspendedGeneration(
        generation.outputTokens, thinkingBudget: generation.thinkingBudget
      ).result(toolCallHistory: state.toolCallHistory)
    }
    return CodeAgentResult(
      thinkTokens: state.thinkTokens, outputTokens: state.outputTokens,
      think: safeTokenizer.decode(state.thinkTokens),
      output: safeTokenizer.decode(
        state.outputTokens, specialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens),
      logTokens: state.didCompact ? prefixTokens : state.logTokens,
      embedSpans: state.didCompact ? prefixEmbedSpans : (state.logEmbedSpans ?? []),
      compacted: state.didCompact,
      toolCalls: state.toolExecution?.toolCalls ?? [], toolCallHistory: state.toolCallHistory,
      incompleteToolCall: nil, hasIncompleteToolCall: false, memoryContext: nil,
      systemSeenMemoryContext: nil)
  }

  public var toolCallStart: String { Qwen3_5ToolCallParser.toolCallStart }
  public var toolCallEnd: String { Qwen3_5ToolCallParser.toolCallEnd }

  public var toolCallSpecialTokens: [Int32: String] {
    Qwen3_5ToolCallParser.toolCallSpecialTokens
  }

  public init(
    textGenerator: Qwen4TextGenerator,
    graph: DynamicGraph,
    streamContext: StreamContext,
    unsafeTokenizer: TiktokenTokenizer,
    safeTokenizer: TiktokenTokenizer,
    systemPromptTemplate: String,
    reasoningEffort: ReasoningEffort = .high,
    skillCatalog: SkillCatalog = .empty,
    projectContext: ProjectContext = .empty,
    environmentContext: EnvironmentContext = .empty,
    memoryContext: MemoryContext = .empty,
    prefixTokens: [Int32] = [],
    prefixEmbedSpans: [EmbedSpan] = [],
    bashToolContext: BashToolContext = .init(),
    shouldInjectSystemSeenMemoryContext: Bool = false
  ) {
    self.bashToolContext = bashToolContext.with(unloadTextGenerator: textGenerator.unload)
    self.textGenerator = textGenerator
    self.unsafeTokenizer = unsafeTokenizer
    self.safeTokenizer = safeTokenizer
    self.skillCatalog = skillCatalog
    self.projectContext = projectContext
    self.environmentContext = environmentContext
    self.systemPromptTemplate = systemPromptTemplate
    self.systemSeenMemoryContext = memoryContext
    systemReminderTokens = Self.systemReminderTokens(
      projectContext: projectContext, memoryContext: memoryContext,
      safeTokenizer: safeTokenizer)
    let delimiters = (
      start: safeTokenizer.tokenize(
        text: "<system-reminder>\n", addSpecialTokens: false
      ).0,
      end: safeTokenizer.tokenize(
        text: "</system-reminder>\n", addSpecialTokens: false
      ).0
    )
    systemReminderDelimiters = delimiters
    shouldInjectSystemReminder =
      Self.replaceSystemReminder(
        in: prefixTokens, with: [],
        startTokens: delimiters.start,
        endTokens: delimiters.end) == nil
      && !systemReminderTokens.isEmpty
    reasoningEffortStorage = ManagedAtomic(reasoningEffort.rawValue)
    systemPromptReasoningEffort = reasoningEffort
    self.graph = graph
    self.streamContext = streamContext
    systemTokens = Self.systemTokens(
      systemPromptTemplate: systemPromptTemplate, reasoningEffort: reasoningEffort,
      skillCatalog: skillCatalog,
      environmentContext: environmentContext,
      unsafeTokenizer: unsafeTokenizer, safeTokenizer: safeTokenizer)
    let prefix = Self.replaceSystemReminder(
      in: prefixTokens, embedSpans: prefixEmbedSpans, with: systemReminderTokens,
      startTokens: delimiters.start, endTokens: delimiters.end)
    self.prefixTokens = prefix?.tokens ?? prefixTokens
    self.prefixEmbedSpans = prefix?.embedSpans ?? prefixEmbedSpans
    self.shouldInjectSystemSeenMemoryContext = shouldInjectSystemSeenMemoryContext
    kvCache = KVCache()
  }

  static func systemTokens(
    systemPromptTemplate: String, reasoningEffort: ReasoningEffort,
    skillCatalog: SkillCatalog,
    environmentContext: EnvironmentContext,
    unsafeTokenizer: TiktokenTokenizer, safeTokenizer: TiktokenTokenizer
  ) -> [Int32] {
    var sections = systemPromptSections(systemPromptTemplate)
    sections = reasoningEffort.emitSections(sections)
    sections = skillCatalog.emitSections(sections)
    sections = environmentContext.emitSections(sections)
    // A run of scaffolding or of data tokenizes on its own, as in Qwen4's chat encoder: no token
    // spans where they meet.
    var tokens = [Int32]()
    var text = ""
    for (index, section) in sections.enumerated() {
      text += section.text
      guard
        index + 1 == sections.count
          || sections[index + 1].allowsSpecialTokens != section.allowsSpecialTokens
      else { continue }
      tokens +=
        (section.allowsSpecialTokens ? unsafeTokenizer : safeTokenizer).tokenize(
          text: text, addSpecialTokens: false
        ).0
      text = ""
    }
    return tokens
  }

  /// The template cut where Qwen4's chat encoder tokenizes separately. Its scaffolding reads
  /// control tokens. What a caller supplies is data: the effort line, each tool, the body of the
  /// call format, and a system message without tools.
  static func systemPromptSections(_ template: String) -> [SystemPromptSection] {
    var sections = [SystemPromptSection]()
    var rest = template[...]
    while let start = rest.range(of: "<|im_start|>system\n"),
      let end = rest[start.upperBound...].range(of: "<|im_end|>")
    {
      sections.append((String(rest[..<start.upperBound]), true))
      let content = rest[start.upperBound..<end.lowerBound]
      if let header = content.range(of: "# Tools\n"),
        let list = content[header.upperBound...].range(of: "<tools>\n"),
        let listEnd = content[list.upperBound...].range(of: "</tools>"),
        let format = content[listEnd.upperBound...].range(of: "<tool_call>\n"),
        let formatEnd = content[format.upperBound...].range(of: "</tool_call>")
      {
        // The blank line after the message belongs to the tools' scaffolding.
        let message = content[..<header.lowerBound].reversed().drop { $0 == "\n" }.count
        let messageEnd = content.index(content.startIndex, offsetBy: message)
        sections.append((String(content[..<messageEnd]), false))
        sections.append((String(content[messageEnd..<list.upperBound]), true))
        let tools = content[list.upperBound..<listEnd.lowerBound].split(
          separator: "\n", omittingEmptySubsequences: false)
        for (index, tool) in tools.enumerated() {
          sections.append((String(tool), false))
          if index + 1 < tools.count {
            sections.append(("\n", true))
          }
        }
        sections.append((String(content[listEnd.lowerBound..<format.upperBound]), true))
        sections.append((String(content[format.upperBound..<formatEnd.lowerBound]), false))
        sections.append((String(content[formatEnd.lowerBound...]), true))
      } else {
        sections.append((String(content), false))
      }
      sections.append((String(rest[end]), true))
      rest = rest[end.upperBound...]
    }
    sections.append((String(rest), true))
    return sections
  }

  private static func systemReminderTokens(
    projectContext: ProjectContext, memoryContext: MemoryContext, safeTokenizer: TiktokenTokenizer
  ) -> [Int32] {
    let memorySections = memoryContext.emitSections([(MemoryContext.instructionsPlaceholder, true)])
    let systemReminder = projectContext.emitAsSystemReminder(
      suffix: memorySections.map(\.text).joined())
    guard !systemReminder.isEmpty else { return [] }
    return safeTokenizer.tokenize(text: systemReminder + "\n", addSpecialTokens: false).0
  }

  private enum CompactionState: String, Codable {
    case none
    case handoffSummary
    case bridge

    var isOn: Bool { self != .none }
  }

  private struct SuspendedResult: Codable {
    var thinkTokens: [Int32]
    var outputTokens: [Int32]
    var think: String
    var output: String

    init(_ result: CodeAgentResult) {
      thinkTokens = result.thinkTokens
      outputTokens = result.outputTokens
      think = result.think
      output = result.output
    }

    var result: CodeAgentResult {
      CodeAgentResult(
        thinkTokens: thinkTokens, outputTokens: outputTokens, think: think, output: output,
        logTokens: [], compacted: false, toolCalls: [], toolCallHistory: [],
        incompleteToolCall: nil, hasIncompleteToolCall: false, memoryContext: nil,
        systemSeenMemoryContext: nil)
    }
  }

  private struct SuspendedGeneration: Codable {
    var userTurnTokens: [Int32]
    var baseContextTokens: [Int32]
    var userTurnEmbedSpans: [EmbedSpan]?
    var baseContextEmbedSpans: [EmbedSpan]?
    var thinkingBudget: Int
    var systemReminderTokens: [Int32]
    var outputTokens: [Int32]
    var stoppedByUser = false
    var shouldTriggerCompaction = false
    var resultAtCompactionTrigger: SuspendedResult?

    init(
      userTurnTokens: [Int32], baseContextTokens: [Int32], thinkingBudget: Int,
      systemReminderTokens: [Int32]
    ) {
      self.userTurnTokens = userTurnTokens
      self.baseContextTokens = baseContextTokens
      self.thinkingBudget = thinkingBudget
      self.systemReminderTokens = systemReminderTokens
      outputTokens = []
    }
  }

  private final class PendingToolInvocations {
    let group = DispatchGroup()
    private var lock = os_unfair_lock()
    private var responses = [Int32: ToolResponse]()

    init(
      _ requests: [(id: Int32, request: ToolCall.Request)],
      environment: any CodeAgentEnvironment, context: BashToolContext
    ) {
      for (id, request) in requests {
        group.enter()
        environment.invoke(
          request, context: context, isImageSupported: true
        ) { [weak self] response in
          guard let self else { return }
          os_unfair_lock_lock(&lock)
          responses[id] = response
          os_unfair_lock_unlock(&lock)
          group.leave()
        }
      }
    }

    func completedResponses() -> [Int32: ToolResponse] {
      group.wait()
      os_unfair_lock_lock(&lock)
      defer { os_unfair_lock_unlock(&lock) }
      return responses
    }
  }

  private struct SuspendedToolExecution: Codable {
    var toolCalls: [ToolCall]
    var responses: [Int32: ToolResponse]
    var pending: PendingToolInvocations? = nil

    private enum CodingKeys: String, CodingKey {
      case toolCalls
      case responses
    }

    init(toolCalls: [ToolCall]) {
      self.toolCalls = toolCalls
      responses = [:]
    }
  }

  private struct TemporaryState {
    var systemTokens: [Int32]
    var reasoningEffort: ReasoningEffort
    var prefixTokens: [Int32]
    var prefixEmbedSpans: [EmbedSpan]
    var cachedTokenLength: Int
    var shouldInjectSystemReminder: Bool
    var kvCache: KVCache
  }

  private struct SuspensionState: Codable {
    var systemSeenMemoryContext: MemoryContext?
    var memoryContext: MemoryContext?
    var allowedTools: [String]?
    var thinkingBudget: Int
    var reasoningEffort: Int?
    var deterministic: Bool
    var seed: UInt32
    var shouldSetSeed = true
    var userTokens: [Int32]
    var isToolResultTurn = false
    var compactionPromptTokens: [Int32]
    var continuationTokens: [Int32]
    var thinkTokens: [Int32] = []
    var outputTokens: [Int32] = []
    var logTokens: [Int32] = []
    var logEmbedSpans: [EmbedSpan]?
    var userEmbedSpans: [EmbedSpan]?
    var prefixEmbedSpans: [EmbedSpan]?
    var prefixEmbedSpansBeforeContextCheckpointCompaction: [EmbedSpan]?
    var embedSpansToContinueAfterContextCheckpointCompaction: [EmbedSpan]?
    var toolCallHistory: [ToolCall] = []
    var compactionState = CompactionState.none
    var prefixTokensBeforeContextCheckpointCompaction: [Int32]?
    var tokensToContinueAfterContextCheckpointCompaction: [Int32]?
    var shouldReinsertSystemReminderAfterCompaction = false
    var didCompact = false
    var shouldCheckInitialCompaction = true
    var thisGeneration: SuspendedGeneration?
    var toolExecution: SuspendedToolExecution?
    var stopAfterTools = false
    var prefixTokens: [Int32]
    var shouldInjectSystemReminder: Bool
    var file: String
    var threadId: Int64

    init(
      thinkingBudget: Int, deterministic: Bool, seed: UInt32, userTokens: [Int32],
      compactionPromptTokens: [Int32], continuationTokens: [Int32],
      prefixTokens: [Int32], shouldInjectSystemReminder: Bool, file: String, threadId: Int64
    ) {
      self.thinkingBudget = thinkingBudget
      self.deterministic = deterministic
      self.seed = seed
      self.userTokens = userTokens
      self.compactionPromptTokens = compactionPromptTokens
      self.continuationTokens = continuationTokens
      self.prefixTokens = prefixTokens
      self.shouldInjectSystemReminder = shouldInjectSystemReminder
      self.file = file
      self.threadId = threadId
    }
  }

  private struct ParsedSuspendedGeneration {
    var thinkTokens: [Int32]
    var outputTokens: [Int32]
    var think: String
    var output: String
    var parser: Qwen3_5ToolCallParser

    func result(toolCallHistory: [ToolCall]) -> CodeAgentResult {
      CodeAgentResult(
        thinkTokens: thinkTokens, outputTokens: outputTokens, think: think, output: output,
        logTokens: [], compacted: false, toolCalls: parser.toolCalls,
        toolCallHistory: toolCallHistory, incompleteToolCall: parser.incompleteToolCall,
        hasIncompleteToolCall: parser.hasIncompleteToolCall, memoryContext: nil,
        systemSeenMemoryContext: nil)
    }
  }

  public func ask(
    _ prompt: String, imagePaths: [String] = [], isMemoryEnabled: Bool, temporary: Bool = false,
    allowedTools: Set<ToolsRegistry.Tool>? = nil,
    threadId: Int64,
    environment: any CodeAgentEnvironment = ProjectEnvironment(),
    progress: (CodeAgentProgress, CodeAgentStatistics) -> ContinuationState
  ) -> CodeAgentResult {
    precondition(suspensionState == nil && temporaryState == nil)
    self.environment = environment
    var imageTokens = [Int32]()
    var imageSpans = [EmbedSpan]()
    for path in imagePaths {
      guard let cachePath = environment.cachePath else { continue }
      let store = EmbedsFileStore(projectPath: cachePath)
      let filePath =
        (path as NSString).isAbsolutePath
        ? path : (cachePath as NSString).appendingPathComponent(path)
      guard let digest = try? store.insert(filePath: filePath),
        let count = Qwen4TextGenerator.imageTokenCount(filePath: store.filePath(for: digest))
      else { continue }
      // Label each image with its path as given. The chat encoder joins content parts without
      // separators, so each label starts its own line.
      let (_, labelTokens, _, _, _) = safeTokenizer.tokenize(
        text: (imageTokens.isEmpty ? "" : "\n") + "Image from \(path):", truncation: false,
        maxLength: 0, paddingToken: nil, addSpecialTokens: false)
      imageTokens += labelTokens
      imageTokens.append(Qwen4TextGenerator.visionStartToken)
      imageSpans.append(
        EmbedSpan(
          start: Int64(imageTokens.count), length: Int64(count), digest: Array(digest),
          kind: .image))
      imageTokens += Array(repeating: Qwen4TextGenerator.imageToken, count: count)
      imageTokens.append(Qwen4TextGenerator.visionEndToken)
    }
    bashToolContext = bashToolContext.with(bashUserInteraction: BashUserInteraction())
    if isMemoryEnabled != !systemSeenMemoryContext.isEmpty {
      setSystemReminderTokensAndMemoryContext(
        isMemoryEnabled ? environment.loadMemoryContext() : .empty)
    }
    if temporary {
      let cache = graph.withStream(streamContext) {
        graph.withNoGrad { kvCache.snapshot() }
      }
      graph.joined()
      temporaryState = TemporaryState(
        systemTokens: systemTokens, reasoningEffort: systemPromptReasoningEffort,
        prefixTokens: prefixTokens, prefixEmbedSpans: prefixEmbedSpans,
        cachedTokenLength: cachedTokenLength,
        shouldInjectSystemReminder: shouldInjectSystemReminder, kvCache: cache)
    }
    let thinkingBudget = Int(self.thinkingBudget)
    let deterministic = self.deterministic
    let (_, textTokens, _, _, _) = safeTokenizer.tokenize(
      text: imageTokens.isEmpty || prompt.isEmpty ? prompt : "\n" + prompt, truncation: false,
      maxLength: 0, paddingToken: nil, addSpecialTokens: false)
    let userTokens = imageTokens + textTokens
    let seedHash = ContextCachePrefixHasher.hash(tokens: userTokens, embeddingSpans: imageSpans)
    let seed = seedHash.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    let (_, compactionPromptTokens, _, _, _) = safeTokenizer.tokenize(
      text: Self.contextCheckpointCompactionPrompt, truncation: false, maxLength: 0,
      paddingToken: nil, addSpecialTokens: false)
    let (_, continuationTokens, _, _, _) = safeTokenizer.tokenize(
      text: Self.continueAfterCompactionPrompt, truncation: false, maxLength: 0,
      paddingToken: nil, addSpecialTokens: false)
    var state = SuspensionState(
      thinkingBudget: thinkingBudget, deterministic: deterministic, seed: seed,
      userTokens: userTokens,
      compactionPromptTokens: compactionPromptTokens, continuationTokens: continuationTokens,
      prefixTokens: prefixTokens, shouldInjectSystemReminder: shouldInjectSystemReminder,
      file: URL(fileURLWithPath: textGenerator.filePath).lastPathComponent, threadId: threadId)
    if !temporary, shouldInjectSystemSeenMemoryContext {
      state.systemSeenMemoryContext = systemSeenMemoryContext
      state.memoryContext = systemSeenMemoryContext
    }
    state.prefixEmbedSpans = prefixEmbedSpans
    state.userEmbedSpans = imageSpans
    state.allowedTools = allowedTools?.map(\.rawValue).sorted()
    state.reasoningEffort = reasoningEffort.rawValue
    return runSuspended(state, progress: progress)
  }

  public func resume(
    progress: (CodeAgentProgress, CodeAgentStatistics) -> ContinuationState
  ) -> CodeAgentResult {
    guard let state = suspensionState else {
      preconditionFailure("Qwen4CodeAgent.resume requires a suspended turn")
    }
    suspensionState = nil
    return runSuspended(state, progress: progress)
  }

  public func hibernate(threadId: Int64) throws {
    guard var state = suspensionState else {
      preconditionFailure("Qwen4CodeAgent.hibernate requires a suspended turn")
    }
    if var toolExecution = state.toolExecution, let pending = toolExecution.pending {
      for (id, response) in pending.completedResponses() {
        toolExecution.responses[id] = response
      }
      toolExecution.pending = nil
      state.toolExecution = toolExecution
    }
    if let temporaryState {
      restoreTemporaryState(temporaryState)
      suspensionState = nil
      return
    }
    state.prefixTokens = prefixTokens
    state.prefixEmbedSpans = prefixEmbedSpans
    state.shouldInjectSystemReminder = shouldInjectSystemReminder
    state.threadId = threadId
    suspensionState = state
    graph.joined()
    try saveSuspension(state, threadId: threadId)
    kvCache = KVCache()
    cachedTokenLength = 0
  }

  public func unloadCaches() {
    precondition(temporaryState == nil)
    streamContext.joined()
    kvCache = KVCache()
    cachedTokenLength = 0
  }

  private func saveSuspension(_ state: SuspensionState, threadId: Int64) throws {
    guard temporaryState == nil else { return }
    let data = try JSONEncoder().encode(state)
    Qwen4ContextCache(
      projectPath: environment.cachePath, checkpointStride: textGenerator.checkpointStride
    ).saveSuspension(data, threadId: threadId)
  }

  @discardableResult
  public func restoreSuspension(
    threadId: Int64, environment: any CodeAgentEnvironment
  ) throws -> Bool {
    precondition(temporaryState == nil)
    guard
      let data = Qwen4ContextCache(
        projectPath: environment.cachePath, checkpointStride: textGenerator.checkpointStride
      ).loadSuspension(threadId: threadId)
    else { return false }
    var state = try JSONDecoder().decode(SuspensionState.self, from: data)
    guard state.file == URL(fileURLWithPath: textGenerator.filePath).lastPathComponent else {
      return false
    }
    self.environment = environment
    state.threadId = threadId
    if let context = state.systemSeenMemoryContext {
      setSystemReminderTokensAndMemoryContext(context)
    }
    shouldInjectSystemSeenMemoryContext = state.systemSeenMemoryContext != nil
    prefixTokens = state.prefixTokens
    prefixEmbedSpans = state.prefixEmbedSpans ?? []
    shouldInjectSystemReminder = state.shouldInjectSystemReminder
    kvCache = KVCache()
    cachedTokenLength = 0
    suspensionState = state
    return true
  }

  private func setSystemReminderTokensAndMemoryContext(_ context: MemoryContext) {
    guard context != systemSeenMemoryContext else { return }
    systemSeenMemoryContext = context
    shouldInjectSystemSeenMemoryContext = true
    systemReminderTokens = Self.systemReminderTokens(
      projectContext: projectContext, memoryContext: systemSeenMemoryContext,
      safeTokenizer: safeTokenizer)
    if let updatedPrefix = Self.replaceSystemReminder(
      in: prefixTokens, embedSpans: prefixEmbedSpans, with: systemReminderTokens,
      startTokens: systemReminderDelimiters.start, endTokens: systemReminderDelimiters.end)
    {
      prefixTokens = updatedPrefix.tokens
      prefixEmbedSpans = updatedPrefix.embedSpans
      shouldInjectSystemReminder = false
    } else if !systemReminderTokens.isEmpty,
      let userStart = prefixTokens.indices.first(where: {
        prefixTokens[$0...].starts(with: Self.userTurnStartTokens)
      })
    {
      // The reminder precedes the first user text, including when enabled mid-conversation.
      let reminderStart = userStart + Self.userTurnStartTokens.count
      prefixEmbedSpans = EmbedSpan.replacingTokens(
        prefixEmbedSpans, range: reminderStart..<reminderStart,
        replacementCount: systemReminderTokens.count)
      prefixTokens.insert(contentsOf: systemReminderTokens, at: reminderStart)
      shouldInjectSystemReminder = false
    } else {
      shouldInjectSystemReminder = !systemReminderTokens.isEmpty
    }
    kvCache = KVCache()
    cachedTokenLength = 0
  }

  private func restoreTemporaryState(_ state: TemporaryState) {
    graph.joined()
    systemTokens = state.systemTokens
    systemPromptReasoningEffort = state.reasoningEffort
    prefixTokens = state.prefixTokens
    prefixEmbedSpans = state.prefixEmbedSpans
    cachedTokenLength = state.cachedTokenLength
    shouldInjectSystemReminder = state.shouldInjectSystemReminder
    kvCache = state.kvCache
    temporaryState = nil
  }

  private func runSuspended(
    _ initialState: SuspensionState,
    progress: (CodeAgentProgress, CodeAgentStatistics) -> ContinuationState
  ) -> CodeAgentResult {
    var state = initialState
    // Without a thinking budget the turn prefills an empty think block, which the model was
    // trained on with its effort off.
    let reasoningEffort =
      state.thinkingBudget > 0
      ? state.reasoningEffort.flatMap(ReasoningEffort.init(rawValue:)) ?? self.reasoningEffort
      : .off
    let shouldUpdateSystemPrompt = reasoningEffort != systemPromptReasoningEffort
    if shouldUpdateSystemPrompt {
      systemTokens = Self.systemTokens(
        systemPromptTemplate: systemPromptTemplate, reasoningEffort: reasoningEffort,
        skillCatalog: skillCatalog,
        environmentContext: environmentContext, unsafeTokenizer: unsafeTokenizer,
        safeTokenizer: safeTokenizer)
      systemPromptReasoningEffort = reasoningEffort
      kvCache = KVCache()
      cachedTokenLength = 0
    }
    defer {
      if suspensionState == nil, let temporaryState {
        restoreTemporaryState(temporaryState)
      }
    }
    let oldFlags = DynamicGraph.flags
    let isMFAEnabled = DeviceCapability.isMFAEnabled.load(ordering: .acquiring) > 0
    if !isMFAEnabled {
      DynamicGraph.flags.insert(.disableMFA)
    } else {
      DynamicGraph.flags.remove(.disableMFA)
      if !DeviceCapability.isMFAGEMMFaster {
        DynamicGraph.flags.insert(.disableMFAGEMM)
      }
      if !DeviceCapability.isMFAAttentionFaster {
        DynamicGraph.flags.insert(.disableMFAAttention)
      }
      switch DeviceCapability.appleNeuralEngineState.load(ordering: .acquiring) {
      case .disabled:
        DynamicGraph.flags.insert(.disableMFAAppleNeuralEngine)
      case .appleNeuralEngineOnly:
        DynamicGraph.flags.remove(.disableMFAAppleNeuralEngine)
        DynamicGraph.flags.insert(.disableMFAAppleNeuralEngineAndGpu)
      case .appleNeuralEngineAndGPU:
        DynamicGraph.flags.remove(.disableMFAAppleNeuralEngine)
        DynamicGraph.flags.remove(.disableMFAAppleNeuralEngineAndGpu)
      }
    }
    defer { DynamicGraph.flags = oldFlags }
    let isCompactionDisabled = temporaryState != nil

    return graph.withStream(streamContext) {
      graph.withNoGrad {
        let contextCache = ContextCache(
          projectPath: environment.cachePath, checkpointStride: textGenerator.checkpointStride)
        // Checkpoints save from inside the mutating `textGenerator.decode` callback, so they must
        // not read `textGenerator` again.
        let suspensionCache = Qwen4ContextCache(
          projectPath: environment.cachePath, checkpointStride: textGenerator.checkpointStride)
        let thinkingSuffixTokens = Self.assistantTurnStartTokens
        let noThinkingSuffixTokens = Self.assistantTurnStartTokens + [Self.thinkEndToken]
        let thinkingBudget = state.thinkingBudget
        let deterministic = state.deterministic
        var userTokens = state.userTokens
        var isToolResultTurn = state.isToolResultTurn
        var thinkTokens = state.thinkTokens
        var outputTokens = state.outputTokens
        var logTokens = state.logTokens
        var logEmbedSpans = state.logEmbedSpans ?? []
        var userEmbedSpans = state.userEmbedSpans ?? []
        var toolCallHistory = state.toolCallHistory
        var compactionState = state.compactionState
        var prefixTokensBeforeContextCheckpointCompaction =
          state.prefixTokensBeforeContextCheckpointCompaction
        var tokensToContinueAfterContextCheckpointCompaction =
          state.tokensToContinueAfterContextCheckpointCompaction
        var shouldReinsertSystemReminderAfterCompaction =
          state.shouldReinsertSystemReminderAfterCompaction
        var didCompact = state.didCompact

        func updateSuspensionState() {
          state.userTokens = userTokens
          state.isToolResultTurn = isToolResultTurn
          state.thinkTokens = thinkTokens
          state.outputTokens = outputTokens
          state.logTokens = logTokens
          state.logEmbedSpans = logEmbedSpans
          state.userEmbedSpans = userEmbedSpans
          state.toolCallHistory = toolCallHistory
          state.compactionState = compactionState
          state.prefixTokensBeforeContextCheckpointCompaction =
            prefixTokensBeforeContextCheckpointCompaction
          state.tokensToContinueAfterContextCheckpointCompaction =
            tokensToContinueAfterContextCheckpointCompaction
          state.shouldReinsertSystemReminderAfterCompaction =
            shouldReinsertSystemReminderAfterCompaction
          state.didCompact = didCompact
        }

        func saveCheckpoint(_ generation: SuspendedGeneration) {
          guard temporaryState == nil, state.toolExecution?.pending == nil else { return }
          updateSuspensionState()
          state.prefixTokens = prefixTokens
          state.prefixEmbedSpans = prefixEmbedSpans
          state.shouldInjectSystemReminder = shouldInjectSystemReminder
          var checkpointState = state
          checkpointState.thisGeneration = generation
          guard let data = try? JSONEncoder().encode(checkpointState) else { return }
          suspensionCache.saveSuspension(data, threadId: state.threadId)
        }

        // The previous round's calls ran, so their results, which are whole tool turns, stay
        // even when the user stops before the next assistant round.
        func keepToolResults() {
          logEmbedSpans += userEmbedSpans.map { $0.offset(by: logTokens.count) }
          prefixEmbedSpans += userEmbedSpans.map { $0.offset(by: prefixTokens.count) }
          logTokens += userTokens
          prefixTokens += userTokens
        }

        func beginContextCheckpointCompaction(
          continueWith tokens: [Int32]?, embedSpans: [EmbedSpan] = []
        ) {
          compactionState = .handoffSummary
          prefixTokensBeforeContextCheckpointCompaction = prefixTokens
          state.prefixEmbedSpansBeforeContextCheckpointCompaction = prefixEmbedSpans
          shouldReinsertSystemReminderAfterCompaction = !systemReminderTokens.isEmpty
          tokensToContinueAfterContextCheckpointCompaction = tokens
          state.embedSpansToContinueAfterContextCheckpointCompaction = embedSpans
          userEmbedSpans = []
          userTokens = state.compactionPromptTokens
          isToolResultTurn = false
        }

        if !isCompactionDisabled, state.shouldCheckInitialCompaction {
          state.shouldCheckInitialCompaction = false
          if systemTokens.count + prefixTokens.count
            > Self.contextCheckpointCompactionTokenThreshold
          {
            beginContextCheckpointCompaction(continueWith: userTokens, embedSpans: userEmbedSpans)
          }
        }
        if state.shouldSetSeed {
          DynamicGraph.setSeed(state.seed)
          state.shouldSetSeed = false
        }
        while true {
          var generation: SuspendedGeneration
          if let thisGeneration = state.thisGeneration {
            generation = thisGeneration
          } else {
            let suffixTokens =
              compactionState == .bridge || thinkingBudget <= 0
              ? noThinkingSuffixTokens : thinkingSuffixTokens
            let systemReminderTokensForThisTurn: [Int32]
            if compactionState == .bridge && shouldReinsertSystemReminderAfterCompaction {
              systemReminderTokensForThisTurn = systemReminderTokens
            } else if compactionState == .none && shouldInjectSystemReminder && !isToolResultTurn {
              systemReminderTokensForThisTurn = systemReminderTokens
            } else {
              systemReminderTokensForThisTurn = []
            }
            // Tool results are whole tool turns already. A user's text gets its turn here.
            let roleTokens = isToolResultTurn ? [] : Self.userTurnStartTokens
            let userTurnTokens =
              roleTokens + systemReminderTokensForThisTurn + userTokens
              + (isToolResultTurn ? [] : [Self.messageEndToken]) + suffixTokens
            let expectedTokenOffset = systemTokens.count + prefixTokens.count
            if cachedTokenLength != expectedTokenOffset {
              kvCache = KVCache()
              cachedTokenLength = 0
            }
            let contextTokens = systemTokens + prefixTokens + userTurnTokens
            let thisThinkingBudget =
              thinkingBudget > 0 && compactionState != .bridge
              ? min(
                thinkingBudget,
                max(
                  1,
                  Self.maximumContextLength - contextTokens.count
                    - Self.minimumGenerationReserve))
              : 0
            var thisGeneration = SuspendedGeneration(
              userTurnTokens: userTurnTokens, baseContextTokens: contextTokens,
              thinkingBudget: thisThinkingBudget,
              systemReminderTokens: systemReminderTokensForThisTurn)
            thisGeneration.userTurnEmbedSpans = userEmbedSpans.map {
              $0.offset(by: roleTokens.count + systemReminderTokensForThisTurn.count)
            }
            thisGeneration.baseContextEmbedSpans =
              prefixEmbedSpans.map { $0.offset(by: systemTokens.count) }
              + (thisGeneration.userTurnEmbedSpans ?? []).map { $0.offset(by: expectedTokenOffset) }
            state.thisGeneration = thisGeneration
            generation = thisGeneration
          }
          let thisThinkingBudget = generation.thinkingBudget
          if var toolExecution = state.toolExecution {
            let latestParsed = parseSuspendedGeneration(
              generation.outputTokens, thinkingBudget: thisThinkingBudget)
            let partialResult = latestParsed.result(toolCallHistory: toolCallHistory)
            if let pending = toolExecution.pending {
              switch waitForToolResponses(
                pending, partialResult: partialResult, progress: progress)
              {
              case .continue, .checkpoint:
                break
              case .pause:
                state.toolExecution = toolExecution
                updateSuspensionState()
                suspensionState = state
                return partialResult
              case .abort:
                state.stopAfterTools = true
              }
              for (id, response) in pending.completedResponses() {
                toolExecution.responses[id] = response
              }
              toolExecution.pending = nil
            }
            state.toolExecution = toolExecution
            saveCheckpoint(generation)
            var toolCalls = toolExecution.toolCalls
            let reason = Qwen3_5ToolCallParser.removeToolCalls(latestParsed.output)
              .trimmingCharacters(in: .whitespacesAndNewlines)
            for index in toolCalls.indices {
              toolCalls[index].response = toolExecution.responses[toolCalls[index].id]
              toolCalls[index].reason = reason
            }
            let turnTokens = generation.userTurnTokens + generation.outputTokens
            logEmbedSpans += (generation.userTurnEmbedSpans ?? []).map {
              $0.offset(by: logTokens.count)
            }
            prefixEmbedSpans += (generation.userTurnEmbedSpans ?? []).map {
              $0.offset(by: prefixTokens.count)
            }
            logTokens += turnTokens
            prefixTokens += turnTokens
            if !generation.systemReminderTokens.isEmpty {
              shouldInjectSystemReminder = false
              shouldReinsertSystemReminderAfterCompaction = false
            }
            toolCallHistory += toolCalls
            thinkTokens += latestParsed.thinkTokens
            // Retained tool results record only the targets observed during this turn.
            if temporaryState == nil, !systemSeenMemoryContext.isEmpty {
              for case let memory? in toolCalls.map({ $0.response?.memory }) {
                state.memoryContext = (state.memoryContext ?? MemoryContext()).replacing(memory)
              }
            }
            // The results fit before the hard stop, so the summary after it keeps its room.
            (userTokens, userEmbedSpans) = Self.toolResultTokens(
              for: toolCalls, responses: toolExecution.responses,
              tokenBudget: Self.maximumTokenLengthToStop - systemTokens.count
                - prefixTokens.count,
              tokenizer: safeTokenizer, environment: environment)
            isToolResultTurn = true
            state.toolExecution = nil
            state.thisGeneration = nil
            if state.stopAfterTools {
              keepToolResults()
              break
            }
            continue
          }
          let existingOutputTokens = generation.outputTokens
          let outputTokensBeforeDecode: [Int32]
          let inputTokens: [Int32]
          let tokenOffset: Int
          let contextTokens: [Int32]
          if cachedTokenLength < generation.baseContextTokens.count {
            // Replay all but the last output token, which decoding predicts again. An interrupted
            // replay can leave the cache partway through the base context, so replay from there.
            outputTokensBeforeDecode = Array(existingOutputTokens.dropLast())
            let replayContextTokens = generation.baseContextTokens + outputTokensBeforeDecode
            tokenOffset = cachedTokenLength
            inputTokens = Array(replayContextTokens.dropFirst(cachedTokenLength))
            contextTokens = replayContextTokens
          } else {
            let evaluatedOutputCount = cachedTokenLength - generation.baseContextTokens.count
            guard evaluatedOutputCount <= existingOutputTokens.count else {
              kvCache = KVCache()
              cachedTokenLength = 0
              continue
            }
            tokenOffset = cachedTokenLength
            inputTokens = Array(existingOutputTokens.dropFirst(evaluatedOutputCount))
            contextTokens = generation.baseContextTokens + existingOutputTokens
            outputTokensBeforeDecode = existingOutputTokens
          }
          guard !inputTokens.isEmpty else {
            kvCache = KVCache()
            cachedTokenLength = 0
            continue
          }
          let isEvaluatingPendingGeneratedTokens =
            !existingOutputTokens.isEmpty
            && tokenOffset >= generation.baseContextTokens.count

          var incrementalThinkTokens = [Int32]()
          var incrementalOutputTokens = [Int32]()
          var incrementalThinkText = ""
          var incrementalOutputText = ""
          var toolCallParser = Qwen3_5ToolCallParser()
          var toolCallStreamer = unsafeTokenizer.makeTokenStreamer()
          var thinkStreamer = safeTokenizer.makeTokenStreamer()
          var outputStreamer = safeTokenizer.makeTokenStreamer(
            specialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens)
          var thinkEnded = thisThinkingBudget <= 0
          var stoppedByUser = generation.stoppedByUser
          var resultAtCompactionTrigger = generation.resultAtCompactionTrigger?.result
          var shouldTriggerCompaction = generation.shouldTriggerCompaction
          func appendGeneratedTokens(_ tokens: [Int32]) {
            for token in tokens where !Self.stopTokens.contains(token) {
              if !thinkEnded && (token == Self.thinkEndToken || token == Self.toolCallStartToken) {
                incrementalThinkText += thinkStreamer.finish()
                thinkEnded = true
              }
              if token == Self.thinkEndToken { continue }
              if thinkEnded {
                incrementalOutputTokens.append(token)
                incrementalOutputText += outputStreamer.append([token])
                toolCallParser.append(toolCallStreamer.append([token]))
              } else {
                incrementalThinkTokens.append(token)
                incrementalThinkText += thinkStreamer.append([token])
              }
            }
          }
          appendGeneratedTokens(outputTokensBeforeDecode)
          var generated = [Int32]()
          var didPause = false
          var didFillContext = false
          let shouldRestoreFromCache = kvCache.isEmpty
          restoredTokenLength = 0
          let tokenGPU = graph.variable(Tensor<Int32>(inputTokens).toGPU(0))
          let thisOutputTokens = textGenerator.decode(
            graph: graph, tokens: tokenGPU, tokenOffset: tokenOffset,
            thinkingBudget: thisThinkingBudget, deterministic: deterministic,
            kvCache: &kvCache, contextTokens: contextTokens, contextCache: contextCache,
            embedSpans: generation.baseContextEmbedSpans ?? [], projectPath: environment.cachePath
          ) { prefillStart, prefillLength, tokens, generatorStatistics in
            let statistics = CodeAgentStatistics(
              prefillDurationSoFar: generatorStatistics.prefillDurationSoFar,
              prefillTokensSoFar: generatorStatistics.prefillTokensSoFar,
              tokenGenerationDurationSoFar: generatorStatistics.tokenGenerationDurationSoFar,
              tokenGeneratedSoFar: generatorStatistics.tokenGeneratedSoFar,
              contextUsedTokens: contextTokens.count + tokens.count,
              contextWindowTokens: Self.maximumContextLength)
            if shouldRestoreFromCache, prefillStart > 0 {
              restoredTokenLength = contextCache.restoredTokenLength ?? 0
            }
            guard !tokens.isEmpty else {
              cachedTokenLength = tokenOffset + prefillStart
              if isEvaluatingPendingGeneratedTokens { return .continue }
              let decision = progress(
                compactionState.isOn
                  ? .compact(toolCallHistory, prefillStart, prefillLength)
                  : .prefill(toolCallHistory, prefillStart, prefillLength),
                statistics)
              if decision == .pause {
                didPause = true
              }
              if decision == .abort {
                stoppedByUser = true
              }
              return Qwen4TextGenerator.ContinuationState(decision)
            }
            cachedTokenLength = prefillStart
            let newTokens: [Int32]
            if tokens.count > generated.count {
              newTokens = Array(tokens[generated.count..<tokens.count])
            } else {
              newTokens = []
            }
            generated = tokens
            appendGeneratedTokens(newTokens)
            if compactionState.isOn {
              let decision = progress(
                .compact(toolCallHistory, tokens.count, 0), statistics)
              if decision == .pause {
                didPause = true
              }
              if decision == .abort {
                stoppedByUser = true
              }
              // A summary that fills the context has run away.
              if compactionState == .handoffSummary, !didPause, !stoppedByUser,
                contextTokens.count + tokens.count >= Qwen4TextGenerator.maximumContextLength
              {
                didFillContext = true
                return .abort
              }
              // The bridge turn's tool calls don't run, and past the hard stop it would leave the
              // next summary no room. The message queued behind it counts, as it follows the turn.
              if compactionState == .bridge, !didPause, !stoppedByUser,
                contextTokens.count + tokens.count
                  + (tokensToContinueAfterContextCheckpointCompaction?.count ?? 0)
                  >= Self.maximumTokenLengthToStop
              {
                return .abort
              }
              return Qwen4TextGenerator.ContinuationState(decision)
            }
            let partialResult = CodeAgentResult(
              thinkTokens: incrementalThinkTokens, outputTokens: incrementalOutputTokens,
              think: incrementalThinkText, output: incrementalOutputText,
              logTokens: [], compacted: false, toolCalls: toolCallParser.toolCalls,
              toolCallHistory: toolCallHistory,
              incompleteToolCall: toolCallParser.incompleteToolCall,
              hasIncompleteToolCall: toolCallParser.hasIncompleteToolCall, memoryContext: nil,
              systemSeenMemoryContext: nil)
            let decision = progress(.generate(partialResult), statistics)
            if decision == .checkpoint, toolCallParser.toolCalls.isEmpty,
              !toolCallParser.hasIncompleteToolCall
            {
              var checkpointGeneration = generation
              checkpointGeneration.outputTokens = outputTokensBeforeDecode + tokens
              checkpointGeneration.stoppedByUser = stoppedByUser
              checkpointGeneration.resultAtCompactionTrigger =
                resultAtCompactionTrigger.map(SuspendedResult.init)
              checkpointGeneration.shouldTriggerCompaction = shouldTriggerCompaction
              saveCheckpoint(checkpointGeneration)
            }
            if decision == .pause {
              didPause = true
              return .pause
            }
            if decision == .abort {
              stoppedByUser = true
              return .abort
            }
            // Compaction waits for a tool call to finish, but one that writes a long file can run
            // to the end of the context. Past the hard stop the turn compacts mid-call, and the
            // continuation says the call did not run.
            if !isCompactionDisabled,
              contextTokens.count + generated.count >= Self.maximumTokenLengthToStop
            {
              shouldTriggerCompaction = true
              return .abort
            }
            guard !isCompactionDisabled,
              contextTokens.count + generated.count
                > Self.contextCheckpointCompactionTokenThreshold,
              toolCallParser.toolCalls.isEmpty, !toolCallParser.hasIncompleteToolCall
            else { return .continue }
            if let resultAtCompactionTrigger {
              if isCapReachedForStopping(from: resultAtCompactionTrigger, to: partialResult) {
                shouldTriggerCompaction = true
                return .abort
              }
            } else if canStopImmediately(with: partialResult) {
              shouldTriggerCompaction = true
              return .abort
            } else {
              resultAtCompactionTrigger = partialResult
            }
            return .continue
          }
          let decodedOutputTokens = outputTokensBeforeDecode + thisOutputTokens
          // A replay stopped before it predicts the dropped token again keeps the saved output.
          generation.outputTokens =
            decodedOutputTokens.count < existingOutputTokens.count
            ? existingOutputTokens : decodedOutputTokens
          generation.stoppedByUser = stoppedByUser
          generation.resultAtCompactionTrigger = resultAtCompactionTrigger.map(SuspendedResult.init)
          generation.shouldTriggerCompaction = shouldTriggerCompaction
          var latestParsed = parseSuspendedGeneration(
            generation.outputTokens, thinkingBudget: thisThinkingBudget)

          if didPause {
            state.thisGeneration = generation
            updateSuspensionState()
            suspensionState = state
            return latestParsed.result(toolCallHistory: toolCallHistory)
          }
          if compactionState.isOn && stoppedByUser {
            if let prefixTokensBeforeContextCheckpointCompaction {
              prefixTokens = prefixTokensBeforeContextCheckpointCompaction
              prefixEmbedSpans = state.prefixEmbedSpansBeforeContextCheckpointCompaction ?? []
            }
            compactionState = .none
            shouldReinsertSystemReminderAfterCompaction = false
            kvCache = KVCache()
            cachedTokenLength = 0
            break
          }
          guard !generation.outputTokens.isEmpty else {
            // A stop during a tool-result prefill still keeps those results.
            if isToolResultTurn {
              keepToolResults()
            }
            // Finalize earlier completed rounds even if this generation produced no output.
            kvCache = KVCache()
            cachedTokenLength = 0
            break
          }
          // Every returned token, including a first-token stop, has been evaluated (apart
          // from a pending token at the context limit). Gated DeltaNet state cannot be rolled
          // back.
          cachedTokenLength = kvCache.tokenLength
          // A turn ends in <|im_end|>, so a generated <|endoftext|> becomes one.
          if generation.outputTokens.last == Qwen4TextGenerator.endOfTextToken {
            generation.outputTokens[generation.outputTokens.count - 1] = Self.messageEndToken
            kvCache = KVCache()
            cachedTokenLength = 0
          }
          // A generation that was stopped, or that filled the context, has yet to end its turn.
          var forcedTerminalTokens = [Int32]()
          if generation.outputTokens.last != Self.messageEndToken {
            if thisThinkingBudget > 0,
              !generation.outputTokens.contains(Self.thinkEndToken),
              !generation.outputTokens.contains(Self.toolCallStartToken)
            {
              forcedTerminalTokens.append(Self.thinkEndToken)
            }
            forcedTerminalTokens.append(Self.messageEndToken)
          }
          // Evaluate the terminal tokens rather than resetting, so a compaction summary extends
          // the cache.
          if !forcedTerminalTokens.isEmpty, cachedTokenLength > 0,
            cachedTokenLength == generation.baseContextTokens.count + generation.outputTokens.count
          {
            let forcedTokenGPU = graph.variable(Tensor<Int32>(forcedTerminalTokens).toGPU(0))
            let forcedTokenOffset = cachedTokenLength
            _ = textGenerator.decode(
              graph: graph, tokens: forcedTokenGPU, tokenOffset: forcedTokenOffset,
              thinkingBudget: 0, deterministic: deterministic, kvCache: &kvCache,
              contextTokens: generation.baseContextTokens + generation.outputTokens
                + forcedTerminalTokens,
              contextCache: contextCache,
              embedSpans: generation.baseContextEmbedSpans ?? [], projectPath: environment.cachePath
            ) { prefillStart, prefillLength, _, _ in
              return prefillStart < prefillLength ? .continue : .abort
            }
            cachedTokenLength = kvCache.tokenLength
          }
          generation.outputTokens += forcedTerminalTokens
          latestParsed = parseSuspendedGeneration(
            generation.outputTokens, thinkingBudget: thisThinkingBudget)

          if compactionState == .handoffSummary {
            // A call in the summary goes on with the task, and never runs.
            let handoffSummary =
              (latestParsed.parser.toolCalls.isEmpty
              ? latestParsed.output
              : Qwen3_5ToolCallParser.removeToolCalls(latestParsed.output))
              .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !handoffSummary.isEmpty, !didFillContext else {
              kvCache = KVCache()
              cachedTokenLength = 0
              // Run it again with another seed, unless that can't help: a greedy summary without
              // thinking repeats itself, and a full context has no room for one.
              if thinkingBudget > 0 || !deterministic,
                Qwen4TextGenerator.maximumContextLength - generation.baseContextTokens.count
                  >= Self.minimumGenerationReserve / 2
              {
                state.seed &+= 1
                DynamicGraph.setSeed(state.seed)
                state.thisGeneration = nil
                continue
              }
              if let prefixTokensBeforeContextCheckpointCompaction {
                prefixTokens = prefixTokensBeforeContextCheckpointCompaction
                prefixEmbedSpans = state.prefixEmbedSpansBeforeContextCheckpointCompaction ?? []
              }
              shouldReinsertSystemReminderAfterCompaction = false
              break
            }
            let (_, safeHandoffTokens, _, _, _) = safeTokenizer.tokenize(
              text: handoffSummary, truncation: false, maxLength: 0, paddingToken: nil,
              addSpecialTokens: false)
            // Strip the reminder only after the summary, so the summary turn extended the cache.
            // The bridge turn reinserts it.
            let withoutSystemReminder =
              Self.replaceSystemReminder(
                in: prefixTokens, embedSpans: prefixEmbedSpans, with: [],
                startTokens: systemReminderDelimiters.start,
                endTokens: systemReminderDelimiters.end)
              ?? (tokens: prefixTokens, embedSpans: prefixEmbedSpans)
            let retained = Self.retainedConversationTokens(
              in: withoutSystemReminder.tokens, embedSpans: withoutSystemReminder.embedSpans,
              tokenBudget: Self.contextCheckpointCompactionHistoryTokenBudget)
            prefixTokens = retained.tokens
            prefixEmbedSpans = retained.embedSpans
            userEmbedSpans = []
            let (_, summaryPrefixTokens, _, _, _) = safeTokenizer.tokenize(
              text: Self.contextCheckpointCompactionSummaryPrefix + "\n", truncation: false,
              maxLength: 0, paddingToken: nil, addSpecialTokens: false)
            userTokens = summaryPrefixTokens + safeHandoffTokens
            isToolResultTurn = false
            kvCache = KVCache()
            cachedTokenLength = 0
            didCompact = true
            compactionState = .bridge
            state.thisGeneration = nil
            continue
          }

          let toolCalls =
            !compactionState.isOn && !stoppedByUser && !shouldTriggerCompaction
            ? latestParsed.parser.toolCalls : []
          if !toolCalls.isEmpty {
            state.thisGeneration = generation
            var toolExecution = SuspendedToolExecution(toolCalls: toolCalls)
            var requests = [(id: Int32, request: ToolCall.Request)]()
            for toolCall in toolCalls {
              if let allowedTools = state.allowedTools,
                !allowedTools.contains(toolCall.request.function)
              {
                toolExecution.responses[toolCall.id] =
                  ToolResponse(
                    text: "Error: This ask only permits: \(allowedTools.joined(separator: ", ")).")
                continue
              }
              requests.append((toolCall.id, toolCall.request))
            }
            if !requests.isEmpty {
              toolExecution.pending = PendingToolInvocations(
                requests, environment: environment,
                context: bashToolContext.with(threadId: state.threadId))
            }
            state.toolExecution = toolExecution
            continue
          }

          let turnTokens = generation.userTurnTokens + generation.outputTokens
          logEmbedSpans += (generation.userTurnEmbedSpans ?? []).map {
            $0.offset(by: logTokens.count)
          }
          prefixEmbedSpans += (generation.userTurnEmbedSpans ?? []).map {
            $0.offset(by: prefixTokens.count)
          }
          logTokens += turnTokens
          prefixTokens += turnTokens
          if !generation.systemReminderTokens.isEmpty {
            shouldInjectSystemReminder = false
            shouldReinsertSystemReminderAfterCompaction = false
          }

          if compactionState == .bridge {
            compactionState = .none
            if !systemSeenMemoryContext.isEmpty {
              let context = environment.loadMemoryContext()
              if context != systemSeenMemoryContext {
                setSystemReminderTokensAndMemoryContext(context)
                state.systemSeenMemoryContext = context
                state.memoryContext = context
              }
            }
            prefixTokensBeforeContextCheckpointCompaction = nil
            state.prefixEmbedSpansBeforeContextCheckpointCompaction = nil
            guard let queuedTokens = tokensToContinueAfterContextCheckpointCompaction else {
              break
            }
            tokensToContinueAfterContextCheckpointCompaction = nil
            userTokens = queuedTokens
            isToolResultTurn = false
            userEmbedSpans = state.embedSpansToContinueAfterContextCheckpointCompaction ?? []
            state.embedSpansToContinueAfterContextCheckpointCompaction = nil
            state.thisGeneration = nil
            continue
          }

          if shouldTriggerCompaction {
            thinkTokens += latestParsed.thinkTokens
            outputTokens = latestParsed.outputTokens
            beginContextCheckpointCompaction(continueWith: state.continuationTokens)
            state.thisGeneration = nil
            continue
          }

          thinkTokens += latestParsed.thinkTokens
          outputTokens = latestParsed.outputTokens
          guard !stoppedByUser && !state.stopAfterTools else { break }
          if !isCompactionDisabled,
            systemTokens.count + prefixTokens.count
              > Self.contextCheckpointCompactionTokenThreshold
          {
            beginContextCheckpointCompaction(continueWith: nil)
            state.thisGeneration = nil
            continue
          }
          break
        }

        let result = CodeAgentResult(
          thinkTokens: thinkTokens, outputTokens: outputTokens,
          think: safeTokenizer.decode(thinkTokens),
          output: safeTokenizer.decode(
            outputTokens, specialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens),
          logTokens: didCompact ? prefixTokens : logTokens,
          embedSpans: didCompact ? prefixEmbedSpans : logEmbedSpans,
          compacted: didCompact, toolCalls: [], toolCallHistory: toolCallHistory,
          incompleteToolCall: nil, hasIncompleteToolCall: false,
          memoryContext: state.memoryContext,
          systemSeenMemoryContext: state.systemSeenMemoryContext)
        if temporaryState == nil, !result.isEmpty, state.systemSeenMemoryContext != nil {
          shouldInjectSystemSeenMemoryContext = false
        }
        if temporaryState == nil {
          Qwen4ContextCache(
            projectPath: environment.cachePath, checkpointStride: textGenerator.checkpointStride
          ).removeSuspension(threadId: state.threadId)
        }
        suspensionState = nil
        return result
      }
    }
  }

  private func parseSuspendedGeneration(
    _ tokens: [Int32], thinkingBudget: Int
  ) -> ParsedSuspendedGeneration {
    let visibleTokens = tokens.filter { !Self.stopTokens.contains($0) }
    let thinkTokens: [Int32]
    let outputTokens: [Int32]
    if thinkingBudget > 0 {
      // Whichever of </think> and <tool_call> comes first ends thinking, as when streaming.
      let thinkEnd = visibleTokens.firstIndex(of: Self.thinkEndToken)
      let toolStart = visibleTokens.firstIndex(of: Self.toolCallStartToken)
      if let boundary = [thinkEnd, toolStart].compactMap({ $0 }).min() {
        thinkTokens = Array(visibleTokens[..<boundary])
        outputTokens = visibleTokens[boundary...].filter { $0 != Self.thinkEndToken }
      } else {
        thinkTokens = visibleTokens
        outputTokens = []
      }
    } else {
      thinkTokens = []
      outputTokens = visibleTokens.filter { $0 != Self.thinkEndToken }
    }
    var parser = Qwen3_5ToolCallParser()
    var streamer = unsafeTokenizer.makeTokenStreamer()
    parser.append(streamer.append(outputTokens))
    parser.append(streamer.finish())
    return ParsedSuspendedGeneration(
      thinkTokens: thinkTokens, outputTokens: outputTokens,
      think: safeTokenizer.decode(thinkTokens),
      output: safeTokenizer.decode(
        outputTokens, specialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens),
      parser: parser)
  }

  private func waitForToolResponses(
    _ pending: PendingToolInvocations, partialResult: CodeAgentResult,
    progress: (CodeAgentProgress, CodeAgentStatistics) -> ContinuationState
  ) -> ContinuationState {
    guard pending.group.wait(timeout: .now()) == .timedOut else { return .continue }
    let continuation = progress(.toolsWait(partialResult), statistics)
    if continuation != .pause {
      pending.group.wait()
    }
    return continuation
  }
}

extension Qwen4TextGenerator.ContinuationState {
  init(_ state: ContinuationState) {
    switch state {
    case .continue:
      self = .continue
    case .checkpoint:
      self = .continue
    case .pause:
      self = .pause
    case .abort:
      self = .abort
    }
  }
}

extension Qwen4CodeAgent {
  /// Each call's result as its own tool turn, in the order of the calls.
  ///
  /// The results fit in `tokenBudget` tokens, the room before the hard stop: one that doesn't fit
  /// goes in as a preview, or as a note when that doesn't fit either. Every call keeps a turn, and
  /// a result leaves the calls after it room for their notes, so the results pass the budget only
  /// when it has no room for a note per call. No result gets longer.
  static func toolResultTokens(
    for toolCalls: [ToolCall], responses: [Int32: ToolResponse], tokenBudget: Int,
    tokenizer: TiktokenTokenizer, environment: any CodeAgentEnvironment
  ) -> (tokens: [Int32], embedSpans: [EmbedSpan]) {
    // "\n<|im_end|>"
    let turnEndTokens: [Int32] = [198, Qwen4TextGenerator.messageEndToken]
    // The call ran, and running it again could repeat what it did, such as an append.
    let note = "The call ran, but its result doesn't fit in the context."
    let noteTurn =
      toolTurnStartTokens + tokenizer.tokenize(text: note, addSpecialTokens: false).0
      + turnEndTokens
    var result = [Int32]()
    var embedSpans = [EmbedSpan]()
    for (index, toolCall) in toolCalls.enumerated() {
      // Each call after this one keeps room for its note.
      let callTokenBudget = tokenBudget - (toolCalls.count - index - 1) * noteTurn.count
      let response = responses[toolCall.id] ?? ToolResponse(text: "")
      let resultStart = result.count
      let embedSpanStart = embedSpans.count
      result += toolTurnStartTokens
      // The chat encoder joins a result's text and image parts without separators.
      for part in response.content {
        switch part {
        case .text(let text):
          var responseTokens = tokenizer.tokenize(text: text, addSpecialTokens: false).0
          if toolCall.request.function == ToolsRegistry.Tool.read.rawValue {
            if responseTokens.count > readResponsePreviewTokenThreshold {
              responseTokens = previewedReadResponseTokens(
                responseTokens, request: toolCall.request, tokenizer: tokenizer)
            }
          } else if responseTokens.count > toolResponseExternalizationTokenThreshold,
            let compactedTokens = compactedToolResponseTokens(
              responseTokens, tokenizer: tokenizer,
              saveToolResponse: environment.saveToolResponse)
          {
            responseTokens = compactedTokens
          }
          result += responseTokens
        case .imageDigest(let digest):
          guard let cachePath = environment.cachePath,
            let count = Qwen4TextGenerator.imageTokenCount(
              filePath: EmbedsFileStore(projectPath: cachePath).filePath(for: digest))
          else { continue }
          result.append(Qwen4TextGenerator.visionStartToken)
          embedSpans.append(
            EmbedSpan(
              start: Int64(result.count), length: Int64(count), digest: Array(digest),
              kind: .image))
          result += Array(repeating: Qwen4TextGenerator.imageToken, count: count)
          result.append(Qwen4TextGenerator.visionEndToken)
        }
      }
      result += turnEndTokens
      if result.count > callTokenBudget {
        let original = Array(result[resultStart...])
        let hasImages = embedSpans.count > embedSpanStart
        result.removeSubrange(resultStart...)
        embedSpans.removeSubrange(embedSpanStart...)
        if !hasImages, original.count <= noteTurn.count {
          // A result no longer than the note, such as an empty one, stays as it is.
          result += original
        } else {
          let text = response.content.compactMap {
            if case .text(let text) = $0 { return text } else { return nil }
          }.joined()
          // A read's preview says how to read less instead; anything else keeps its text in a
          // file, for the preview and for the note.
          let isRead = toolCall.request.function == ToolsRegistry.Tool.read.rawValue
          let savedPath = text.isEmpty || isRead ? nil : environment.saveToolResponse(text)
          // A preview holds text alone, and says the whole result is saved, so one with images
          // gets the note. Without room for an empty turn, no preview fits.
          let emptyTurnTokenCount = toolTurnStartTokens.count + turnEndTokens.count
          var previewTokens: [Int32]? = nil
          if !hasImages, !text.isEmpty, result.count + emptyTurnTokenCount < callTokenBudget {
            let bodyTokens = tokenizer.tokenize(text: text, addSpecialTokens: false).0
            previewTokens =
              isRead
              ? previewedReadResponseTokens(
                bodyTokens, request: toolCall.request, tokenizer: tokenizer)
              : compactedToolResponseTokens(
                bodyTokens, tokenizer: tokenizer, saveToolResponse: { _ in savedPath })
          }
          // The note says where the text is saved when that fits too.
          let savedNoteTurn = savedPath.map {
            toolTurnStartTokens
              + tokenizer.tokenize(
                text: note + " Its text is saved at \($0).", addSpecialTokens: false
              ).0 + turnEndTokens
          }
          if let previewTokens,
            result.count + emptyTurnTokenCount + previewTokens.count <= callTokenBudget
          {
            result += toolTurnStartTokens + previewTokens + turnEndTokens
          } else if let savedNoteTurn, result.count + savedNoteTurn.count <= callTokenBudget {
            result += savedNoteTurn
          } else {
            result += noteTurn
          }
        }
      }
    }
    return (result, embedSpans)
  }
}
