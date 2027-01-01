import Foundation
import LLM
import NNC
import ProjectHistoryManager
import Tokenizer

/// What serving needs from a model family: the chat template going in, the tool-call format coming
/// out, and the family's own decode and caches. Everything else lives in `ResponsesAgent`.
protocol ResponsesModelAdapter: AnyObject {
  var filePath: String { get }
  var maximumContextLength: Int { get }
  var minimumGenerationReserve: Int { get }
  /// Whether the model can read the images a request holds.
  var isImageSupported: Bool { get }
  /// How many tokens the latest decode brought back from the context cache.
  var restoredTokenLength: Int? { get }
  /// How many tokens the KV cache holds after the latest decode.
  var kvCacheTokenLength: Int { get }
  /// Whether decode reads from the context how much of the thinking budget the turn has used,
  /// rather than counting it from the start of each decode.
  var countsThinkingFromContext: Bool { get }
  /// The whole conversation up to and including the assistant's opening tokens, with the effort
  /// where the model's chat template has it. The request's images go to the project's embeds,
  /// where the decode finds them. One the model can't read is left out.
  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt
  /// The assistant's opening tokens that end every prompt, before the model writes a token.
  func replyOpening(isThinking: Bool) -> [Int32]
  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser
  func isTerminal(_ token: Int32) -> Bool
  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32]
  func resetCaches()
}

/// Finds tool calls in the text a model writes.
protocol ResponsesToolCallScanner {
  var toolCalls: [ToolCall] { get }
  /// The model's turn has nothing left to say, whether or not it stops by itself.
  var didCompleteToolCalls: Bool { get }
  mutating func append(_ text: String)
  mutating func append(_ token: Int32, streamer: inout TiktokenTokenizer.TokenStreamer)
  /// `output` with its tool calls, and any start of one still being written, taken out.
  func visibleText(in output: String) -> String
  /// The output is over: what was held back as the possible start of a call is settled.
  mutating func finish()
}

extension ResponsesToolCallScanner {
  mutating func append(_ token: Int32, streamer: inout TiktokenTokenizer.TokenStreamer) {
    append(streamer.append([token]))
  }

  mutating func finish() {}
}

/// Splits generated tokens into thinking, text and tool calls as they arrive, holding back bytes
/// that don't yet form a whole character.
struct ResponsesOutputParser {
  private let thinkEndToken: Int32
  private let toolCallStartToken: Int32?
  private let isTerminal: (Int32) -> Bool
  private var scanner: any ResponsesToolCallScanner
  private var thinkStreamer: TiktokenTokenizer.TokenStreamer
  private var outputStreamer: TiktokenTokenizer.TokenStreamer
  private var toolCallStreamer: TiktokenTokenizer.TokenStreamer
  private(set) var isThinkingOpen: Bool
  private(set) var think = ""
  private var output = ""
  private(set) var thinkTokenCount = 0

  /// - Parameter toolCallStartToken: For a model that can start a tool call without closing its
  ///   thinking first, as GLM can; the call then ends the thinking.
  init(
    isThinking: Bool, thinkEndToken: Int32, toolCallStartToken: Int32? = nil,
    isTerminal: @escaping (Int32) -> Bool, safeTokenizer: TiktokenTokenizer,
    toolCallTokenizer: TiktokenTokenizer, toolCallSpecialTokens: [Int32: String],
    scanner: any ResponsesToolCallScanner
  ) {
    self.thinkEndToken = thinkEndToken
    self.toolCallStartToken = toolCallStartToken
    self.isTerminal = isTerminal
    self.scanner = scanner
    isThinkingOpen = isThinking
    thinkStreamer = safeTokenizer.makeTokenStreamer()
    outputStreamer = safeTokenizer.makeTokenStreamer(specialTokens: toolCallSpecialTokens)
    toolCallStreamer = toolCallTokenizer.makeTokenStreamer()
  }

  var toolCalls: [ToolCall] { scanner.toolCalls }
  var didCompleteToolCalls: Bool { scanner.didCompleteToolCalls }

  /// The text so far, without the model's whitespace around it. Trimming the end holds back the
  /// newline between text and a tool call, which belongs to neither.
  var visibleText: String {
    scanner.visibleText(in: output).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  mutating func append(_ tokens: [Int32]) {
    for token in tokens where !isTerminal(token) {
      if isThinkingOpen, token == thinkEndToken || token == toolCallStartToken {
        isThinkingOpen = false
        think += thinkStreamer.finish()
        if token == thinkEndToken { continue }
      }
      if isThinkingOpen {
        thinkTokenCount += 1
        think += thinkStreamer.append([token])
      } else {
        output += outputStreamer.append([token])
        scanner.append(token, streamer: &toolCallStreamer)
      }
    }
  }

  mutating func finish() {
    think += thinkStreamer.finish()
    output += outputStreamer.finish()
    scanner.append(toolCallStreamer.finish())
    scanner.finish()
  }
}

func responsesModelAdapter(for textGenerator: any TextGenerator, projectPath: String)
  -> (any ResponsesModelAdapter)?
{
  switch textGenerator {
  case let textGenerator as Qwen3_5TextGenerator:
    return Qwen3_5ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as Qwen4TextGenerator:
    return Qwen4ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as Mistral5TextGenerator:
    return Mistral5ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as DeepSeek4TextGenerator:
    return DeepSeekResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as DeepSeek4_1TextGenerator:
    return DeepSeekResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as GLM5_3TextGenerator:
    return GLM5_3ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as Inkling2SmallTextGenerator:
    return Inkling2ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  case let textGenerator as Inkling2MiniTextGenerator:
    return Inkling2ResponsesModelAdapter(textGenerator: textGenerator, projectPath: projectPath)
  default:
    return nil
  }
}

final class Qwen3_5ResponsesModelAdapter: ResponsesModelAdapter {
  private struct Scanner: ResponsesToolCallScanner {
    var parser = Qwen3_5ToolCallParser()
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The model ends its turn after the calls it wants.
    var didCompleteToolCalls: Bool { false }
    mutating func append(_ text: String) { parser.append(text) }
    func visibleText(in output: String) -> String {
      Qwen3_5ToolCallParser.removeToolCalls(output)
    }
  }

  private static let thinkEndToken: Int32 = 248_069
  private static let imEndToken: Int32 = 248_046
  private static let endOfTextToken: Int32 = 248_044

  private var textGenerator: Qwen3_5TextGenerator
  private let projectPath: String
  private var kvCache = [DynamicGraph.AnyTensor]()
  var kvCacheTokenLength: Int { textGenerator.kvCacheTokenLength }
  private var draftCache = [DynamicGraph.AnyTensor]()
  private(set) var restoredTokenLength: Int?

  init(textGenerator: Qwen3_5TextGenerator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { Qwen3_5CodeAgent.maximumContextLength }
  var minimumGenerationReserve: Int { Qwen3_5CodeAgent.minimumGenerationReserve }
  var isImageSupported: Bool { true }
  var countsThinkingFromContext: Bool { false }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    let systemTokens = tokenizeSystemPromptSections(
      Self.systemSections(
        instructions: request.instructions, tools: request.tools,
        // As the agent does, which leaves the effort out when the model doesn't think.
        reasoningEffort: isThinking ? Qwen3_5CodeAgent.ReasoningEffort(reasoningEffort) : .medium),
      unsafeTokenizer: Qwen3_5TextGenerator.unsafeTokenizer,
      safeTokenizer: Qwen3_5TextGenerator.safeTokenizer)
    let store = EmbedsFileStore(projectPath: projectPath)
    let visionConfiguration = textGenerator.visionConfiguration
    var tokens = systemTokens
    var embedSpans = [EmbedSpan]()
    for entry in request.transcript {
      guard case .assistant(let text, let thinking, let toolCalls) = entry else {
        let entryOffset = tokens.count
        tokens += Qwen3_5CodeAgent.parse([entry]) { image, tokenOffset in
          guard let digest = try? store.insert(data: image.data),
            let grid = Qwen3_5Image.grid(
              filePath: store.filePath(for: digest), configuration: visionConfiguration)
          else { return [] }
          let count = Qwen3_5VisionTokenCount(gridThw: grid, configuration: visionConfiguration)
          embedSpans.append(
            EmbedSpan(
              start: Int64(entryOffset + tokenOffset + 1), length: Int64(count),
              digest: Array(digest), kind: .image))
          return [248_053] + Array(repeating: 248_056, count: count) + [248_054]
        }
        continue
      }
      tokens += Self.assistantTokens(text: text, thinking: thinking, toolCalls: toolCalls)
    }
    return ResponsesPrompt(
      tokens: tokens + replyOpening(isThinking: isThinking), embedSpans: embedSpans)
  }

  func replyOpening(isThinking: Bool) -> [Int32] {
    Qwen3_5TextGenerator.unsafeTokenizer.tokenize(
      text: isThinking
        ? "<|im_start|>assistant\n<think>\n" : "<|im_start|>assistant\n<think>\n\n</think>\n\n",
      truncation: false, maxLength: 0, paddingToken: nil, addSpecialTokens: false
    ).1
  }

  /// Assistant turns come out the way the model writes them, unlike the agent's transcript
  /// renderer, so that a client replaying a turn continues the KV cache instead of dropping it.
  private static func assistantTokens(
    text: String, thinking: String, toolCalls: [AgentTranscriptToolCall]
  ) -> [Int32] {
    func unsafeTokens(_ text: String) -> [Int32] {
      Qwen3_5TextGenerator.unsafeTokenizer.tokenize(
        text: text, truncation: false, maxLength: 0, paddingToken: nil, addSpecialTokens: false
      ).1
    }
    func safeTokens(_ text: String) -> [Int32] {
      Qwen3_5TextGenerator.safeTokenizer.tokenize(
        text: text, truncation: false, maxLength: 0, paddingToken: nil, addSpecialTokens: false
      ).1
    }
    // Without thinking, the same opening as the one `prompt` asked the model to continue.
    var tokens =
      thinking.isEmpty
      ? unsafeTokens("<|im_start|>assistant\n<think>\n\n</think>\n\n")
      : unsafeTokens("<|im_start|>assistant\n<think>\n") + safeTokens(thinking)
        + unsafeTokens("\n</think>\n\n")
    tokens += safeTokens(text + (text.isEmpty || toolCalls.isEmpty ? "" : "\n\n"))
    for (index, toolCall) in toolCalls.enumerated() {
      if index > 0 {
        tokens += safeTokens("\n")
      }
      // One piece of text, so it splits into the tokens a model writing it would use.
      var body = "\n<function=\(toolCall.function)>\n"
      for (name, parameter) in toolCall.parameters.sorted(by: { $0.key < $1.key }) {
        body += "<parameter=\(name)>\n\(parameter.value)\n</parameter>\n"
      }
      body += "</function>\n"
      tokens += unsafeTokens("<tool_call>")
      tokens += safeTokens(body)
      tokens += unsafeTokens("</tool_call>")
    }
    return tokens + unsafeTokens("<|im_end|>\n")
  }

  /// The tools part follows the agent's prompt, without the instructions meant for its own tools.
  /// The effort opens it, as it opens the agent's.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool],
    reasoningEffort: Qwen3_5CodeAgent.ReasoningEffort
  ) -> [SystemPromptSection] {
    // Only the opening has the placeholder, so that the client's text can't be taken for it.
    var sections = reasoningEffort.emitSections([("<|im_start|>system\n{{REASONING_EFFORT}}", true)]
    )
    if !tools.isEmpty {
      sections.append(("# Tools\n\nYou have access to the following functions:\n\n<tools>\n", true))
      sections.append((tools.map(\.schemaLine).joined(separator: "\n") + "\n", false))
      sections.append(
        (
          """
          </tools>

          If you choose to call a function ONLY reply in the following format with NO suffix:

          <tool_call>
          <function=example_function_name>
          <parameter=example_parameter_1>
          value_1
          </parameter>
          <parameter=example_parameter_2>
          This is the value for the second parameter
          that can span
          multiple lines
          </parameter>
          </function>
          </tool_call>

          <IMPORTANT>
          Reminder:
          - Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags
          - Required parameters MUST be specified
          - You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after
          - If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls
          </IMPORTANT>\(instructions.isEmpty ? "" : "\n\n")
          """, true
        ))
    }
    if !instructions.isEmpty {
      sections.append((instructions, false))
    }
    sections.append(("<|im_end|>\n", true))
    // A system message with nothing in it is left out.
    guard sections.map(\.text).joined() != "<|im_start|>system\n<|im_end|>\n" else { return [] }
    return sections
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: Self.thinkEndToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: Qwen3_5TextGenerator.safeTokenizer,
      toolCallTokenizer: Qwen3_5TextGenerator.unsafeTokenizer,
      toolCallSpecialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens, scanner: Scanner())
  }

  func isTerminal(_ token: Int32) -> Bool {
    token == Self.imEndToken || token == Self.endOfTextToken
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = Qwen3_5ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.chunkedPrefillMaxLength)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    return textGenerator.decode(
      graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
      deterministic: deterministic, kvCache: &kvCache, draftCache: &draftCache,
      contextTokens: contextTokens, contextCache: contextCache, embedSpans: embedSpans,
      projectPath: projectPath
    ) { prefillStart, prefillLength, generatedTokens, statistics in
      Qwen3_5TextGenerator.ContinuationState(
        handler(
          prefillStart, prefillLength, generatedTokens,
          CodeAgentStatistics(
            prefillDurationSoFar: statistics.prefillDurationSoFar,
            prefillTokensSoFar: statistics.prefillTokensSoFar,
            tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
            tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
            contextUsedTokens: contextTokens.count + generatedTokens.count,
            contextWindowTokens: Qwen3_5CodeAgent.maximumContextLength)))
    }
  }

  func resetCaches() {
    textGenerator.ropeDelta = 0
    textGenerator.hasPaddedImages = false
    kvCache.removeAll(keepingCapacity: false)
    draftCache.removeAll(keepingCapacity: false)
  }
}

final class Qwen4ResponsesModelAdapter: ResponsesModelAdapter {
  private struct Scanner: ResponsesToolCallScanner {
    var parser = Qwen3_5ToolCallParser()
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The model ends its turn after the calls it wants.
    var didCompleteToolCalls: Bool { false }
    mutating func append(_ text: String) { parser.append(text) }
    func visibleText(in output: String) -> String {
      Qwen3_5ToolCallParser.removeToolCalls(output)
    }
  }

  private var textGenerator: Qwen4TextGenerator
  private let projectPath: String
  private var kvCache = Qwen4TextGenerator.KVCache()
  var kvCacheTokenLength: Int { kvCache.tokenLength }
  private(set) var restoredTokenLength: Int?

  init(textGenerator: Qwen4TextGenerator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { Qwen4CodeAgent.maximumContextLength }
  var minimumGenerationReserve: Int { Qwen4CodeAgent.minimumGenerationReserve }
  var isImageSupported: Bool { true }
  // The generator reads the open thinking and its length from the assistant turn.
  var countsThinkingFromContext: Bool { true }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    // Each section tokenizes on its own, as in the model's chat encoder, so no token spans where
    // two of them meet.
    let systemTokens = Self.systemSections(
      instructions: request.instructions, tools: request.tools,
      // As the agent does: a turn that doesn't think runs with its effort off.
      reasoningEffort: isThinking ? Qwen4CodeAgent.ReasoningEffort(reasoningEffort) : .off
    ).flatMap { section in
      (section.allowsSpecialTokens
        ? Qwen4TextGenerator.unsafeTokenizer : Qwen4TextGenerator.safeTokenizer).tokenize(
          text: section.text, addSpecialTokens: false
        ).0
    }
    let store = EmbedsFileStore(projectPath: projectPath)
    var embedSpans = [EmbedSpan]()
    // The agent's renderer keeps each turn's thinking and writes calls the way the model does.
    let transcriptTokens = Qwen4CodeAgent.parse(request.transcript) { image, tokenOffset in
      guard let digest = try? store.insert(data: image.data),
        let count = Qwen4TextGenerator.imageTokenCount(filePath: store.filePath(for: digest))
      else { return [] }
      embedSpans.append(
        EmbedSpan(
          start: Int64(systemTokens.count + tokenOffset + 1), length: Int64(count),
          digest: Array(digest), kind: .image))
      return [Qwen4TextGenerator.visionStartToken]
        + Array(repeating: Qwen4TextGenerator.imageToken, count: count)
        + [Qwen4TextGenerator.visionEndToken]
    }
    return ResponsesPrompt(
      tokens: systemTokens + transcriptTokens + replyOpening(isThinking: isThinking),
      embedSpans: embedSpans)
  }

  // No newline follows <think>, and a turn that doesn't think closes it right away.
  func replyOpening(isThinking: Bool) -> [Int32] {
    isThinking
      ? Qwen4CodeAgent.assistantTurnStartTokens
      : Qwen4CodeAgent.assistantTurnStartTokens + [Qwen4TextGenerator.thinkEndToken]
  }

  /// One section for each piece the model's chat encoder tokenizes on its own. The effort and the
  /// tools make the first system turn, and the client's instructions the next. Scaffolding reads
  /// control tokens. The effort line, each tool, the body of the call format and the instructions
  /// are data. As in the agent, the newline after a turn's <|im_end|> starts the next turn.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool],
    reasoningEffort: Qwen4CodeAgent.ReasoningEffort
  ) -> [SystemPromptSection] {
    var sections: [SystemPromptSection] = [("<|im_start|>system\n", true)]
    // Only this line has the placeholder, so that the client's text can't be taken for it.
    sections += reasoningEffort.emitSections([
      ("Reasoning effort is set to {{REASONING_EFFORT}}.", false)
    ])
    if !tools.isEmpty {
      sections.append(("\n\n", true))
      sections.append(
        (
          """
          # Tools

          You may call one or more functions to assist with the user query.

          You are provided with function signatures within <tools></tools> XML tags:
          <tools>

          """, true
        ))
      for tool in tools {
        sections.append((tool.schemaLine, false))
        sections.append(("\n", true))
      }
      sections.append(
        ("</tools>\n\nIf you choose to call a function, use exactly this format:\n", true))
      sections.append(("<tool_call>\n", true))
      sections.append(
        (
          """
          <function={function-name}>
          <parameter={parameter-name}>
          {parameter-value}
          </parameter>
          </function>

          """, false
        ))
      sections.append(("</tool_call>", true))
    }
    sections.append(("<|im_end|>", true))
    if !instructions.isEmpty {
      sections.append(("\n<|im_start|>system\n", true))
      sections.append((instructions, false))
      sections.append(("<|im_end|>", true))
    }
    return sections
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: Qwen4TextGenerator.thinkEndToken,
      toolCallStartToken: Qwen4TextGenerator.toolCallStartToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: Qwen4TextGenerator.safeTokenizer,
      toolCallTokenizer: Qwen4TextGenerator.unsafeTokenizer,
      toolCallSpecialTokens: Qwen3_5ToolCallParser.toolCallSpecialTokens, scanner: Scanner())
  }

  func isTerminal(_ token: Int32) -> Bool {
    Qwen4TextGenerator.stopTokens.contains(token)
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = Qwen4ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.checkpointStride)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    return textGenerator.decode(
      graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
      deterministic: deterministic, kvCache: &kvCache, contextTokens: contextTokens,
      contextCache: contextCache, embedSpans: embedSpans, projectPath: projectPath
    ) { prefillStart, prefillLength, generatedTokens, statistics in
      Qwen4TextGenerator.ContinuationState(
        handler(
          prefillStart, prefillLength, generatedTokens,
          CodeAgentStatistics(
            prefillDurationSoFar: statistics.prefillDurationSoFar,
            prefillTokensSoFar: statistics.prefillTokensSoFar,
            tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
            tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
            contextUsedTokens: contextTokens.count + generatedTokens.count,
            contextWindowTokens: Qwen4CodeAgent.maximumContextLength)))
    }
  }

  func resetCaches() {
    kvCache = Qwen4TextGenerator.KVCache()
  }
}

final class Mistral5ResponsesModelAdapter: ResponsesModelAdapter {
  private struct Scanner: ResponsesToolCallScanner {
    var parser = Mistral5ToolCallParser()
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The model ends its turn after the calls it wants.
    var didCompleteToolCalls: Bool { false }
    mutating func append(_ text: String) { parser.append(text) }
    mutating func append(_ token: Int32, streamer: inout TiktokenTokenizer.TokenStreamer) {
      parser.append(token, streamer: &streamer)
    }
    func visibleText(in output: String) -> String { parser.text }
    mutating func finish() { parser.finish() }
  }

  private var textGenerator: Mistral5TextGenerator
  private let projectPath: String
  private var kvCache: Mistral5TextGenerator.KVCache
  var kvCacheTokenLength: Int { kvCache.tokenLength }
  private(set) var restoredTokenLength: Int?

  init(textGenerator: Mistral5TextGenerator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
    kvCache = Mistral5TextGenerator.KVCache(configuration: textGenerator.configuration)
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { Mistral5CodeAgent.maximumContextLength }
  var minimumGenerationReserve: Int { Mistral5CodeAgent.minimumGenerationReserve }
  var isImageSupported: Bool { true }
  // The generator reads the open thinking and its length from the assistant turn.
  var countsThinkingFromContext: Bool { true }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    // Each section tokenizes on its own, as in the model's chat encoder, so no token spans where
    // two of them meet.
    let systemTokens = Self.systemSections(
      instructions: request.instructions, tools: request.tools,
      reasoningEffort: isThinking ? Mistral5CodeAgent.ReasoningEffort(reasoningEffort) : .low
    ).flatMap { section in
      (section.allowsSpecialTokens
        ? Mistral5TextGenerator.unsafeTokenizer : Mistral5TextGenerator.safeTokenizer).tokenize(
          text: section.text, addSpecialTokens: false
        ).0
    }
    let store = EmbedsFileStore(projectPath: projectPath)
    var embedSpans = [EmbedSpan]()
    // The agent's renderer keeps each turn's thinking and writes calls the way the model does.
    let transcriptTokens = Mistral5CodeAgent.parse(request.transcript) { image, tokenOffset in
      guard let digest = try? store.insert(data: image.data),
        let grid = Mistral5Image.grid(filePath: store.filePath(for: digest))
      else { return [] }
      let tokens = Mistral5Image.tokens(grid: grid)
      embedSpans.append(
        EmbedSpan(
          start: Int64(systemTokens.count + tokenOffset), length: Int64(tokens.count),
          digest: Array(digest), kind: .image))
      return tokens
    }
    return ResponsesPrompt(
      tokens: systemTokens + transcriptTokens + replyOpening(isThinking: isThinking),
      embedSpans: embedSpans)
  }

  func replyOpening(isThinking: Bool) -> [Int32] {
    isThinking
      ? Mistral5CodeAgent.assistantTurnStartTokens
      : Mistral5CodeAgent.assistantTurnStartTokens + [Mistral5TextGenerator.thinkEndToken]
  }

  /// Only the chat template can introduce control tokens. Instructions and schemas are data.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool],
    reasoningEffort: Mistral5CodeAgent.ReasoningEffort
  ) -> [SystemPromptSection] {
    var sections: [SystemPromptSection] = [("<s>", true)]
    if !instructions.isEmpty {
      sections.append(("[SYSTEM_PROMPT]", true))
      sections.append((instructions, false))
      sections.append(("[/SYSTEM_PROMPT]", true))
    }
    if !tools.isEmpty {
      sections.append(("[AVAILABLE_TOOLS]", true))
      sections.append(("[" + tools.map(\.schemaLine).joined(separator: ", ") + "]", false))
      sections.append(("[/AVAILABLE_TOOLS]", true))
    }
    sections += reasoningEffort.emitSections([
      (#"[MODEL_SETTINGS]{"reasoning_effort": "{{REASONING_EFFORT}}"}[/MODEL_SETTINGS]"#, true)
    ])
    return sections
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: Mistral5TextGenerator.thinkEndToken,
      toolCallStartToken: Mistral5TextGenerator.toolCallStartToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: Mistral5TextGenerator.safeTokenizer,
      toolCallTokenizer: Mistral5TextGenerator.safeTokenizer,
      toolCallSpecialTokens: [:], scanner: Scanner())
  }

  func isTerminal(_ token: Int32) -> Bool {
    token == Mistral5TextGenerator.messageEndToken
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = Mistral5ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.checkpointStride)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    return
      (try? textGenerator.decode(
        graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
        deterministic: deterministic, kvCache: &kvCache, contextTokens: contextTokens,
        contextCache: contextCache, embedSpans: embedSpans, projectPath: projectPath
      ) { prefillStart, prefillLength, generatedTokens, statistics in
        Mistral5TextGenerator.ContinuationState(
          handler(
            prefillStart, prefillLength, generatedTokens,
            CodeAgentStatistics(
              prefillDurationSoFar: statistics.prefillDurationSoFar,
              prefillTokensSoFar: statistics.prefillTokensSoFar,
              tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
              tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
              contextUsedTokens: contextTokens.count + generatedTokens.count,
              contextWindowTokens: Mistral5CodeAgent.maximumContextLength)))
      }) ?? []
  }

  func resetCaches() {
    kvCache = Mistral5TextGenerator.KVCache(configuration: textGenerator.configuration)
  }
}

final class DeepSeekResponsesModelAdapter<Generator: DeepSeekTextGenerator>: ResponsesModelAdapter {
  private struct Scanner: ResponsesToolCallScanner {
    let format: DeepSeek4ToolCallParser.Format
    var parser: DeepSeek4ToolCallParser
    init(format: DeepSeek4ToolCallParser.Format) {
      self.format = format
      parser = DeepSeek4ToolCallParser(format: format)
    }
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The agent stops here too, since the model can keep writing after its calls.
    var didCompleteToolCalls: Bool { parser.didCompleteToolCallBlock }
    mutating func append(_ text: String) { parser.append(text) }
    func visibleText(in output: String) -> String {
      ToolCallParser.removeToolCalls(output, format: format)
    }
  }

  private static var endOfSentenceToken: Int32 { 1 }
  private static var assistantToken: Int32 { 128_804 }
  private static var thinkStartToken: Int32 { 128_821 }
  private static var thinkEndToken: Int32 { 128_822 }

  private var textGenerator: Generator
  private let projectPath: String
  private var kvCache = Generator.KVCache()
  var kvCacheTokenLength: Int { kvCache.tokenLength }
  private(set) var restoredTokenLength: Int?

  init(textGenerator: Generator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { DeepSeek4CodeAgent<Generator>.maximumContextLength }
  var minimumGenerationReserve: Int { DeepSeek4CodeAgent<Generator>.minimumGenerationReserve }
  var isImageSupported: Bool { Generator.isImageSupported }
  var countsThinkingFromContext: Bool { false }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    let systemTokens = tokenizeSystemPromptSections(
      Self.systemSections(
        instructions: request.instructions, tools: request.tools, version: Generator.version,
        // As the agent does, which states an effort only for the thinking.
        reasoningEffort: isThinking
          ? DeepSeek4CodeAgent<Generator>.ReasoningEffort(reasoningEffort) : .high,
        isThinking: isThinking),
      unsafeTokenizer: Generator.unsafeTokenizer, safeTokenizer: Generator.safeTokenizer)
    let store = EmbedsFileStore(projectPath: projectPath)
    var embedSpans = [EmbedSpan]()
    // When thinking, the model opens its thinking even if it closes it right away, which is what
    // its KV cache holds. Turns without thinking are written that way too, or the client's replay
    // of one would drop the KV cache.
    let transcriptTokens = DeepSeek4CodeAgent<Generator>.parse(
      request.transcript, isThinking: isThinking
    ) { image, tokenOffset in
      guard let digest = try? store.insert(data: image.data),
        let count = Generator.imageTokenCount(filePath: store.filePath(for: digest))
      else { return [] }
      embedSpans.append(
        EmbedSpan(
          start: Int64(systemTokens.count + tokenOffset), length: Int64(count),
          digest: Array(digest), kind: .image))
      return Array(repeating: 129_264, count: count)
    }
    return ResponsesPrompt(
      tokens: systemTokens + transcriptTokens + replyOpening(isThinking: isThinking),
      embedSpans: embedSpans)
  }

  func replyOpening(isThinking: Bool) -> [Int32] {
    [Self.assistantToken, isThinking ? Self.thinkStartToken : Self.thinkEndToken]
  }

  /// The tools part follows the agent's prompt, without the instructions meant for its own tools.
  /// The effort comes right after the start, as in the agent's prompt and the model's template.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool], version: LLMVersion,
    reasoningEffort: DeepSeek4CodeAgent<Generator>.ReasoningEffort, isThinking: Bool
  ) -> [SystemPromptSection] {
    let format = DeepSeek4ToolCallParser.Format(version: version)
    // Only the opening has the placeholder, so that the client's text can't be taken for it.
    var sections = reasoningEffort.emitSections(
      [
        (
          version == .deepseek_4_1_flash
            ? "<｜begin▁of▁sentence｜><｜System｜>{{REASONING_EFFORT}}"
            : "<｜begin▁of▁sentence｜>{{REASONING_EFFORT}}", true
        )
      ], thinkingEnabled: isThinking)
    if !instructions.isEmpty {
      sections.append((instructions, false))
    }
    if !tools.isEmpty {
      // Both DeepSeek encoders put two newlines before the tools, even with no system text.
      sections.append(
        (
          """


          ## Tools

          You have access to a set of tools to help answer the user's question. You can invoke tools by writing a "\(format.toolCallStart)" block like the following:

          \(format.toolCallStart)
          \(format.invokeStart) name="$TOOL_NAME">
          \(format.parameterStart) name="$PARAMETER_NAME" string="true|false">$PARAMETER_VALUE\(format.parameterEnd)
          ...
          \(format.invokeEnd)
          \(format.invokeStart) name="$TOOL_NAME2">
          ...
          \(format.invokeEnd)
          \(format.toolCallEnd)

          String parameters should be specified as is and set `string="true"`. For all other types (numbers, booleans, arrays, objects), pass the value in JSON format and set `string="false"`.

          If thinking_mode is enabled (triggered by <think>), you MUST output your complete reasoning inside <think>...</think> BEFORE any tool calls or final response.

          Otherwise, output directly after </think> with tool calls or final response.

          ### Available Tool Schemas


          """, true
        ))
      sections.append((tools.map(\.functionSchemaLine).joined(separator: "\n"), false))
      sections.append(
        (
          "\n\nYou MUST strictly follow the above defined tool name and parameter schemas to invoke tool calls.\n",
          true
        ))
    }
    return sections
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: Self.thinkEndToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: Generator.safeTokenizer, toolCallTokenizer: Generator.unsafeTokenizer,
      toolCallSpecialTokens: DeepSeek4ToolCallParser.toolCallSpecialTokens,
      scanner: Scanner(format: DeepSeek4ToolCallParser.Format(version: Generator.version)))
  }

  func isTerminal(_ token: Int32) -> Bool {
    token == Self.endOfSentenceToken
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = Generator.ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.checkpointStride)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    return textGenerator.decode(
      graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
      deterministic: deterministic, kvCache: &kvCache, contextTokens: contextTokens,
      contextCache: contextCache, embedSpans: embedSpans, projectPath: projectPath,
      shouldSaveCheckpoint: { true }
    ) { prefillStart, prefillLength, generatedTokens, statistics in
      DeepSeekGenerationContinuationState(
        handler(
          prefillStart, prefillLength, generatedTokens,
          CodeAgentStatistics(
            prefillDurationSoFar: statistics.prefillDurationSoFar,
            prefillTokensSoFar: statistics.prefillTokensSoFar,
            tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
            tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
            contextUsedTokens: contextTokens.count + generatedTokens.count,
            contextWindowTokens: DeepSeek4CodeAgent<Generator>.maximumContextLength)))
    }
  }

  func resetCaches() {
    kvCache = Generator.KVCache()
  }
}

final class GLM5_3ResponsesModelAdapter: ResponsesModelAdapter {
  private struct Scanner: ResponsesToolCallScanner {
    var parser = GLM5_3ToolCallParser()
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The model ends its turn after the calls it wants.
    var didCompleteToolCalls: Bool { false }
    mutating func append(_ text: String) { parser.append(text) }
    func visibleText(in output: String) -> String {
      GLM5_3ToolCallParser.removeToolCalls(output)
    }
  }

  private var textGenerator: GLM5_3TextGenerator
  private let projectPath: String
  private var kvCache = GLM5_3TextGenerator.KVCache()
  var kvCacheTokenLength: Int { kvCache.tokenLength }
  private(set) var restoredTokenLength: Int?

  init(textGenerator: GLM5_3TextGenerator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { GLM5_3CodeAgent.maximumContextLength }
  var minimumGenerationReserve: Int { GLM5_3CodeAgent.minimumGenerationReserve }
  var isImageSupported: Bool { true }
  // The generator reads the open thinking and its length from the assistant turn.
  var countsThinkingFromContext: Bool { true }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    let systemTokens = tokenizeSystemPromptSections(
      Self.systemSections(
        instructions: request.instructions, tools: request.tools,
        reasoningEffort: GLM5_3CodeAgent.ReasoningEffort(reasoningEffort)),
      unsafeTokenizer: GLM5_3TextGenerator.unsafeTokenizer,
      safeTokenizer: GLM5_3TextGenerator.safeTokenizer)
    let store = EmbedsFileStore(projectPath: projectPath)
    var embedSpans = [EmbedSpan]()
    // The agent's renderer keeps each turn's thinking and writes calls the way the model does.
    let transcriptTokens = GLM5_3CodeAgent.parse(request.transcript) { image, tokenOffset in
      guard let digest = try? store.insert(data: image.data),
        let count = GLM5_3TextGenerator.imageTokenCount(filePath: store.filePath(for: digest))
      else { return [] }
      embedSpans.append(
        EmbedSpan(
          start: Int64(systemTokens.count + tokenOffset + 1), length: Int64(count),
          digest: Array(digest), kind: .image))
      return [GLM5_3TextGenerator.imageStartToken]
        + Array(repeating: GLM5_3TextGenerator.imageToken, count: count)
        + [GLM5_3TextGenerator.imageEndToken]
    }
    return ResponsesPrompt(
      tokens: systemTokens + transcriptTokens + replyOpening(isThinking: isThinking),
      embedSpans: embedSpans)
  }

  func replyOpening(isThinking: Bool) -> [Int32] {
    isThinking
      ? [GLM5_3TextGenerator.assistantToken, GLM5_3TextGenerator.thinkStartToken]
      : [
        GLM5_3TextGenerator.assistantToken, GLM5_3TextGenerator.thinkStartToken,
        GLM5_3TextGenerator.thinkEndToken,
      ]
  }

  /// The tools part follows the agent's prompt, without the instructions meant for its own tools.
  /// The template states the effort whether or not the model thinks, and so does the agent.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool],
    reasoningEffort: GLM5_3CodeAgent.ReasoningEffort
  ) -> [SystemPromptSection] {
    // Only the opening has the placeholder, so that the client's text can't be taken for it.
    var sections = reasoningEffort.emitSections([
      ("[gMASK]<sop><|system|>Reasoning Effort: {{REASONING_EFFORT}}", true)
    ])
    if !tools.isEmpty {
      sections.append(
        (
          """
          <|system|>
          # Tools

          You may call one or more functions to assist with the user query.

          You are provided with function signatures within <tools></tools> XML tags:
          <tools>

          """, true
        ))
      sections.append((tools.map(\.functionSchemaLine).joined(separator: "\n"), false))
      sections.append(
        (
          """

          </tools>

          For each function call, output the function name and arguments within the following XML format:
          <tool_call>{function-name}<arg_key>{arg-key-1}</arg_key><arg_value>{arg-value-1}</arg_value><arg_key>{arg-key-2}</arg_key><arg_value>{arg-value-2}</arg_value>...</tool_call>
          """, true
        ))
    }
    if !instructions.isEmpty {
      sections.append(("<|system|>", true))
      sections.append((instructions, false))
    }
    return sections
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: GLM5_3TextGenerator.thinkEndToken,
      toolCallStartToken: GLM5_3TextGenerator.toolCallStartToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: GLM5_3TextGenerator.safeTokenizer,
      toolCallTokenizer: GLM5_3TextGenerator.unsafeTokenizer,
      toolCallSpecialTokens: GLM5_3ToolCallParser.toolCallSpecialTokens, scanner: Scanner())
  }

  func isTerminal(_ token: Int32) -> Bool {
    GLM5_3TextGenerator.stopTokens.contains(token)
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = GLM5_3ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.checkpointStride)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    // A request at temperature 0 decodes greedily; others sample as the app's deterministic
    // work attitude does.
    return textGenerator.decode(
      graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
      outputSampling: deterministic ? nil : .deterministic, kvCache: &kvCache,
      contextTokens: contextTokens, contextCache: contextCache, embedSpans: embedSpans,
      projectPath: projectPath
    ) { prefillStart, prefillLength, generatedTokens, statistics in
      GLM5_3TextGenerator.ContinuationState(
        handler(
          prefillStart, prefillLength, generatedTokens,
          CodeAgentStatistics(
            prefillDurationSoFar: statistics.prefillDurationSoFar,
            prefillTokensSoFar: statistics.prefillTokensSoFar,
            tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
            tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
            contextUsedTokens: contextTokens.count + generatedTokens.count,
            contextWindowTokens: GLM5_3CodeAgent.maximumContextLength)))
    }
  }

  func resetCaches() {
    kvCache = GLM5_3TextGenerator.KVCache()
  }
}

final class Inkling2ResponsesModelAdapter<Generator: Inkling2TextGenerator>: ResponsesModelAdapter {
  typealias Agent = Inkling2CodeAgent<Generator>

  private struct Scanner: ResponsesToolCallScanner {
    var parser = Inkling2ToolCallParser()
    /// After the opening of a reply without thinking, the model's message is already open.
    init(isMessageOpen: Bool) {
      if isMessageOpen {
        parser.append(Inkling2ToolCallParser.modelMessageStart)
      }
    }
    var toolCalls: [ToolCall] { parser.toolCalls }
    // The model ends its turn after the calls it wants.
    var didCompleteToolCalls: Bool { false }
    mutating func append(_ text: String) { parser.append(text) }
    // The parser reads the same output with its message markers, and keeps the text messages apart
    // from the calls.
    func visibleText(in output: String) -> String { parser.text }
    // Text held back as the possible start of a marker turns out to be text.
    mutating func finish() { parser.finish() }
  }

  private var textGenerator: Generator
  private let projectPath: String
  private var kvCache = Generator.KVCache()
  var kvCacheTokenLength: Int { kvCache.tokenLength }
  private(set) var restoredTokenLength: Int?

  init(textGenerator: Generator, projectPath: String) {
    self.textGenerator = textGenerator
    self.projectPath = projectPath
  }

  var filePath: String { textGenerator.filePath }
  var maximumContextLength: Int { Agent.maximumContextLength }
  var minimumGenerationReserve: Int { Agent.minimumGenerationReserve }
  var isImageSupported: Bool { true }
  // The generator reads the open thinking and its length from the generation.
  var countsThinkingFromContext: Bool { true }

  func prompt(
    for request: ResponsesRequest, reasoningEffort: CodeAgentReasoningEffort, isThinking: Bool
  ) -> ResponsesPrompt {
    let systemTokens = tokenizeSystemPromptSections(
      Self.systemSections(
        instructions: request.instructions, tools: request.tools,
        // As the agent does, which turns thinking off with an effort of 0.
        reasoningEffort: isThinking ? Agent.ReasoningEffort(reasoningEffort) : .none),
      unsafeTokenizer: Inkling2SmallTextGenerator.unsafeTokenizer,
      safeTokenizer: Inkling2SmallTextGenerator.safeTokenizer)
    let store = EmbedsFileStore(projectPath: projectPath)
    var embedSpans = [EmbedSpan]()
    // The agent's renderer keeps each turn's thinking and writes calls the way the model does.
    let transcriptTokens = Agent.parse(request.transcript) { image, tokenOffset in
      guard let digest = try? store.insert(data: image.data),
        let count = Generator.imageTokenCount(
          filePath: store.filePath(for: digest))
      else { return [] }
      embedSpans.append(
        EmbedSpan(
          start: Int64(systemTokens.count + tokenOffset), length: Int64(count),
          digest: Array(digest), kind: .image))
      return Array(repeating: Agent.imageToken, count: count)
    }
    return ResponsesPrompt(
      tokens: systemTokens + transcriptTokens + replyOpening(isThinking: isThinking),
      embedSpans: embedSpans)
  }

  /// The template has no generation prompt, so the reply opens the model's message, as the other
  /// models' openings do: its thinking message, or without thinking one the generator keeps from
  /// thinking. Either way the prompt doesn't end on the end of an assistant turn it was given.
  func replyOpening(isThinking: Bool) -> [Int32] {
    isThinking
      ? [Agent.modelMessageToken, Agent.thinkingContentToken]
      : [Agent.modelMessageToken]
  }

  /// The tools part follows the agent's prompt, without the instructions meant for its own tools.
  /// The template declares the tools, then the system message, then states the effort.
  static func systemSections(
    instructions: String, tools: [ResponsesRequest.Tool],
    reasoningEffort: Agent.ReasoningEffort
  ) -> [SystemPromptSection] {
    var sections = [SystemPromptSection]()
    if !tools.isEmpty {
      // As the template fills in each tool and writes the list with `tojson`.
      let specs = tools.map {
        [
          "description": $0.description ?? "", "name": $0.name,
          "parameters": $0.parameters ?? [:], "type": "function",
        ] as [String: Any]
      }
      sections.append(("<|message_system|>tool_declare<|content_xml|>", true))
      sections.append((Inkling2ToolCallParser.json(specs), false))
      sections.append(("<|end_message|>", true))
    }
    if !instructions.isEmpty {
      sections.append(("<|message_system|><|content_text|>", true))
      sections.append((instructions, false))
      sections.append(("<|end_message|>", true))
    }
    // Only the effort's own section has the placeholder, so that the client's text can't be taken
    // for it.
    return sections
      + reasoningEffort.emitSections([
        (
          "<|message_system|><|content_text|>Thinking effort level: {{REASONING_EFFORT}}<|end_message|>",
          true
        )
      ])
  }

  func makeOutputParser(isThinking: Bool) -> ResponsesOutputParser {
    ResponsesOutputParser(
      isThinking: isThinking, thinkEndToken: Agent.endMessageToken,
      isTerminal: { [self] in
        isTerminal($0)
      }, safeTokenizer: Inkling2SmallTextGenerator.safeTokenizer,
      toolCallTokenizer: Inkling2SmallTextGenerator.unsafeTokenizer, toolCallSpecialTokens: [:],
      scanner: Scanner(isMessageOpen: !isThinking))
  }

  func isTerminal(_ token: Int32) -> Bool {
    Agent.stopTokens.contains(token)
  }

  func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    contextTokens: [Int32], embedSpans: [EmbedSpan], thinkingBudget: Int, deterministic: Bool,
    handler: (Int, Int, [Int32], CodeAgentStatistics) -> ContinuationState
  ) -> [Int32] {
    let contextCache = Generator.ContextCache(
      projectPath: projectPath, checkpointStride: textGenerator.checkpointStride)
    defer { restoredTokenLength = contextCache.restoredTokenLength }
    return textGenerator.decode(
      graph: graph, tokens: tokens, tokenOffset: tokenOffset, thinkingBudget: thinkingBudget,
      deterministic: deterministic, kvCache: &kvCache, contextTokens: contextTokens,
      contextCache: contextCache, embedSpans: embedSpans, projectPath: projectPath
    ) { prefillStart, prefillLength, generatedTokens, statistics in
      DeepSeekGenerationContinuationState(
        handler(
          prefillStart, prefillLength, generatedTokens,
          CodeAgentStatistics(
            prefillDurationSoFar: statistics.prefillDurationSoFar,
            prefillTokensSoFar: statistics.prefillTokensSoFar,
            tokenGenerationDurationSoFar: statistics.tokenGenerationDurationSoFar,
            tokenGeneratedSoFar: statistics.tokenGeneratedSoFar,
            contextUsedTokens: contextTokens.count + generatedTokens.count,
            contextWindowTokens: Agent.maximumContextLength)))
    }
  }

  func resetCaches() {
    kvCache = Generator.KVCache()
  }
}
