import Foundation
import ProjectHistoryManager
import Tokenizer

extension Mistral5CodeAgent {
  // Keep the handoff within the same 256K working window as other turns.
  static var maximumContextLength: Int { Mistral5TextGenerator.contextWindowLength }
  static var maximumTokenLengthToStop: Int { maximumContextLength - minimumGenerationReserve }
  static var contextCheckpointCompactionTokenThreshold: Int { maximumContextLength / 16 * 13 }
  static var contextCheckpointCompactionHistoryTokenBudget: Int { maximumContextLength / 4 }
  static var minimumGenerationReserve: Int { 8_192 }
  static var readResponsePreviewTokenThreshold: Int { maximumContextLength / 4 }
  static var toolResponseExternalizationTokenThreshold: Int { maximumContextLength / 8 }

  static var contextCheckpointCompactionPrompt: String {
    """
    Pause work and write a concise handoff for the next turn. Summarize only what is known. Preserve the current goal, explicit constraints, decisions and reasons, changed paths, verified results, pending requests, and the next concrete step. Distinguish completed actions from actions that failed or never ran. Use plain text. Do not call tools, continue the task or answer the requests in the transcript.
    """
  }
  static var contextCheckpointCompactionSummaryPrefix: String {
    """
    This is a handoff from earlier in the same conversation. Use it as context for the next request. Acknowledge it briefly without acting or calling tools.
    """
  }
  static var continueAfterCompactionPrompt: String {
    "Continue the unfinished request. Any tool call in the interrupted message did not run."
  }

  private static var toolResponsePreviewLineLimit: Int { 40 }
  private static var toolResponsePreviewSideTokenLimit: Int { 512 }

  static func retainedConversationTokens(
    in tokens: [Int32], embedSpans: [EmbedSpan] = [], tokenBudget: Int
  ) -> (tokens: [Int32], embedSpans: [EmbedSpan]) {
    guard tokens.count > tokenBudget else { return (tokens, embedSpans) }
    let segments = messageSegments(in: tokens)
    var retainedSegments = [[Int32]]()
    var retainedTokenCount = 0
    for segment in segments.reversed() {
      let candidateTokenCount = retainedTokenCount + segment.count
      guard candidateTokenCount <= tokenBudget else { break }
      retainedSegments.append(segment)
      retainedTokenCount = candidateTokenCount
    }
    var start = tokens.count - (retainedSegments.isEmpty ? tokenBudget : retainedTokenCount)
    if let span = embedSpans.first(where: { $0.start < start && start < $0.end }) {
      start = Int(span.end)
    }
    return (Array(tokens[start...]), EmbedSpan.slice(embedSpans, range: start..<tokens.count))
  }

  // Keep each group of calls with all its results. In a long tool loop the assistant
  // can start a new round after the last [/TOOL_RESULTS] without another [INST].
  static func messageSegments(in tokens: [Int32]) -> [[Int32]] {
    guard !tokens.isEmpty else { return [] }
    var segments = [[Int32]]()
    var start = 0
    for index in tokens.indices.dropFirst() {
      if tokens[index] == Mistral5TextGenerator.instructionStartToken
        || (tokens[index - 1] == Mistral5TextGenerator.toolResultsEndToken
          && tokens[index] == Mistral5TextGenerator.thinkStartToken)
      {
        segments.append(Array(tokens[start..<index]))
        start = index
      }
    }
    segments.append(Array(tokens[start...]))
    return segments
  }

  static func replaceSystemReminder(
    in tokens: [Int32], embedSpans: [EmbedSpan] = [], with replacement: [Int32],
    startTokens: [Int32], endTokens: [Int32]
  ) -> (tokens: [Int32], embedSpans: [EmbedSpan])? {
    guard !startTokens.isEmpty, !endTokens.isEmpty, startTokens.count <= tokens.count else {
      return nil
    }
    let lastStart = tokens.count - startTokens.count
    guard
      let start = (0...lastStart).first(where: {
        tokens[$0..<$0 + startTokens.count].elementsEqual(startTokens)
      })
    else { return nil }
    let endSearchStart = start + startTokens.count
    guard endTokens.count <= tokens.count - endSearchStart else { return nil }
    let lastEnd = tokens.count - endTokens.count
    guard
      let end = (endSearchStart...lastEnd).first(where: {
        tokens[$0..<$0 + endTokens.count].elementsEqual(endTokens)
      })
    else { return nil }
    var result = Array(tokens[..<start])
    result += replacement
    let remainderStart = end + endTokens.count
    if remainderStart < tokens.count {
      result.append(contentsOf: tokens[remainderStart...])
    }
    return (
      result,
      EmbedSpan.replacingTokens(
        embedSpans, range: start..<remainderStart, replacementCount: replacement.count)
    )
  }

  static func compactedToolResponseTokens(
    _ bodyTokens: [Int32], tokenizer: TiktokenTokenizer, saveToolResponse: (String) -> String?
  ) -> [Int32]? {
    let responseText = tokenizer.decode(bodyTokens)
    guard let path = saveToolResponse(responseText) else {
      return nil
    }
    let reference =
      "Full tool response saved at \(path). Read it in bounded chunks with start_line and "
      + "max_lines; do not use whole=true."
    return previewTokens(for: responseText, reference: reference, tokenizer: tokenizer)
  }

  static func previewedReadResponseTokens(
    _ bodyTokens: [Int32], request: ToolCall.Request, tokenizer: TiktokenTokenizer
  ) -> [Int32] {
    let responseText = tokenizer.decode(bodyTokens)
    let path = request.parameters["path"]?.value ?? "the same path"
    let startLine = request.parameters["start_line"].flatMap { Int($0.value) } ?? 1
    let reference =
      "This read result was too large for context and was not saved as another tool response. "
      + "Re-read \(String(reflecting: path)) with whole=false, a smaller max_lines, and "
      + "start_line=\(startLine). Do not use whole=true."
    return previewTokens(for: responseText, reference: reference, tokenizer: tokenizer)
  }

  private static func previewTokens(
    for responseText: String, reference: String, tokenizer: TiktokenTokenizer
  ) -> [Int32] {
    let lines = responseText.components(separatedBy: "\n")
    let head = cappedHeadText(from: lines, tokenizer: tokenizer)
    let tail = cappedTailText(from: lines, tokenizer: tokenizer)
    let preview = [head, reference, tail].filter { !$0.isEmpty }.joined(separator: "\n\n...\n\n")
    let (_, previewTokens, _, _, _) = tokenizer.tokenize(
      text: preview, truncation: false, maxLength: 0, paddingToken: nil,
      addSpecialTokens: false)
    return previewTokens
  }

  private static func cappedHeadText(
    from lines: [String], tokenizer: TiktokenTokenizer
  ) -> String {
    var output = ""
    var tokenCount = 0
    for line in lines.prefix(toolResponsePreviewLineLimit) {
      let fragment = output.isEmpty ? line : "\n\(line)"
      let (_, fragmentTokens, _, _, _) = tokenizer.tokenize(
        text: fragment, truncation: false, maxLength: 0, paddingToken: nil,
        addSpecialTokens: false)
      if tokenCount + fragmentTokens.count <= toolResponsePreviewSideTokenLimit {
        output += fragment
        tokenCount += fragmentTokens.count
        continue
      }
      let remainingTokenCount = toolResponsePreviewSideTokenLimit - tokenCount
      if remainingTokenCount > 0 {
        output += tokenizer.decode(Array(fragmentTokens.prefix(remainingTokenCount)))
      }
      break
    }
    return output
  }

  private static func cappedTailText(
    from lines: [String], tokenizer: TiktokenTokenizer
  ) -> String {
    var output = ""
    var tokenCount = 0
    for line in lines.suffix(toolResponsePreviewLineLimit).reversed() {
      let fragment = output.isEmpty ? line : "\(line)\n"
      let (_, fragmentTokens, _, _, _) = tokenizer.tokenize(
        text: fragment, truncation: false, maxLength: 0, paddingToken: nil,
        addSpecialTokens: false)
      if tokenCount + fragmentTokens.count <= toolResponsePreviewSideTokenLimit {
        output = fragment + output
        tokenCount += fragmentTokens.count
        continue
      }
      let remainingTokenCount = toolResponsePreviewSideTokenLimit - tokenCount
      if remainingTokenCount > 0 {
        output = tokenizer.decode(Array(fragmentTokens.suffix(remainingTokenCount))) + output
      }
      break
    }
    return output
  }
}
