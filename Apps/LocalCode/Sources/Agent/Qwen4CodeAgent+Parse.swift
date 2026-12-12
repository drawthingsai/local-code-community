import Foundation

extension Qwen4CodeAgent {
  static func parse(_ tokens: [Int32]) -> [AgentTranscriptEntry] {
    var transcript = [AgentTranscriptEntry]()
    var cursor = tokens.startIndex
    while let start = tokens[cursor...].firstIndex(of: Qwen4TextGenerator.messageStartToken) {
      let end =
        tokens[(start + 1)...].firstIndex(of: Qwen4TextGenerator.messageStartToken)
        ?? tokens.endIndex
      cursor = end
      // "user\n", "assistant\n" and "tool\n" follow <|im_start|>. A system turn is not an entry.
      guard start + 2 < end, tokens[start + 2] == 198 else { continue }
      // A turn ends at its <|im_end|>. Only a generated <|endoftext|> ends one as well: in a
      // user's text or a tool's result it is not a token.
      let turn = tokens[(start + 3)..<end]
      var body = Array(turn.prefix { !Qwen4TextGenerator.stopTokens.contains($0) })
      switch tokens[start + 1] {
      case 846:
        var text = decoded(body)
        if text.hasPrefix("<system-reminder>\n"),
          let reminderEnd = text.range(of: "</system-reminder>\n")
        {
          text = String(text[reminderEnd.upperBound...])
        }
        transcript.append(.user(text))
      case 74_455:
        var thinking = ""
        if body.first == Qwen4TextGenerator.thinkStartToken {
          body.removeFirst()
          // Whichever of </think> and <tool_call> comes first ends thinking, as when streaming.
          let thinkEnd = body.firstIndex(of: Qwen4TextGenerator.thinkEndToken)
          let toolStart = body.firstIndex(of: Qwen4TextGenerator.toolCallStartToken)
          if let boundary = [thinkEnd, toolStart].compactMap({ $0 }).min() {
            thinking = decoded(Array(body[..<boundary]))
            body = body[boundary...].filter { $0 != Qwen4TextGenerator.thinkEndToken }
          } else {
            thinking = decoded(body)
            body = []
          }
        }
        let output = decoded(body)
        var parser = Qwen3_5ToolCallParser()
        parser.append(output)
        let calls = parser.toolCalls.map { call in
          AgentTranscriptToolCall(
            function: call.request.function,
            parameters: call.request.parameters.mapValues {
              AgentTranscriptToolCall.Parameter(string: $0.string, value: $0.value)
            })
        }
        transcript.append(
          .assistant(
            text: Qwen3_5ToolCallParser.removeToolCalls(output).trimmingCharacters(
              in: .whitespacesAndNewlines),
            thinking: thinking, toolCalls: calls))
      case 13_766:
        // The newline before <|im_end|> closes the turn; it is not the result's.
        if body.last == 198 {
          body.removeLast()
        }
        let content = decoded(body)
        let object = content.data(using: .utf8).flatMap {
          (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
        }
        let result = AgentTranscriptToolResult(content: content, isError: object?["error"] != nil)
        // A round's results are tool turns in a row.
        if case .toolResults(let results)? = transcript.last {
          transcript[transcript.count - 1] = .toolResults(results + [result])
        } else {
          transcript.append(.toolResults([result]))
        }
      default:
        break
      }
    }
    return transcript
  }

  /// Canonical rendering for imported history, as Qwen4's chat encoder lays a conversation out.
  /// Active generations retain their raw tokens so that normal continuation never rewrites the
  /// cached prefix.
  ///
  /// `imageTokens` gives the tokens for an image that starts at the given offset in the result.
  /// Without it the images are left out, as the chat's transcripts have none.
  static func parse(
    _ transcript: [AgentTranscriptEntry],
    imageTokens: (AgentTranscriptImage, Int) -> [Int32] = { _, _ in [] }
  ) -> [Int32] {
    var tokens = [Int32]()
    // The chat encoder joins a message's text and image parts without separators.
    func appendContent(_ text: String, _ images: [AgentTranscriptImage]) {
      let segments = AgentTranscriptImage.segments(of: text, images: images)
      for (image, segment) in zip(images, segments) {
        tokens += safeTokens(segment)
        tokens += imageTokens(image, tokens.count)
      }
      tokens += safeTokens(segments[images.count])
    }
    for entry in transcript {
      switch entry {
      case .user(let text, let images):
        tokens += userTurnStartTokens
        appendContent(text, images)
        tokens.append(Qwen4TextGenerator.messageEndToken)
      case .assistant(let text, let thinking, let calls):
        // One tight think block, then the text, then the calls, with nothing between them.
        tokens += assistantTurnStartTokens
        tokens += safeTokens(thinking.trimmingCharacters(in: .whitespacesAndNewlines))
        tokens.append(Qwen4TextGenerator.thinkEndToken)
        tokens += safeTokens(text.trimmingCharacters(in: .whitespacesAndNewlines))
        for call in calls {
          // "<tool_call>\n". What follows is one run of text up to </tool_call>, so its tokens
          // are those of the call as the model writes it.
          tokens += [Qwen4TextGenerator.toolCallStartToken, 198]
          var body = "<function=\(call.function)>\n"
          for (key, parameter) in call.parameters.sorted(by: { $0.key < $1.key }) {
            body += "<parameter=\(key)>\n\(parameter.value)\n</parameter>\n"
          }
          tokens += safeTokens(body + "</function>\n")
          tokens.append(248_059)
        }
        tokens.append(Qwen4TextGenerator.messageEndToken)
      case .toolResults(let results):
        for result in results {
          tokens += toolTurnStartTokens
          appendContent(result.content, result.images)
          tokens += [198, Qwen4TextGenerator.messageEndToken]
        }
      }
    }
    return tokens
  }

  // A transcript cannot carry images, so their tokens stay out of its text; labels remain.
  private static func decoded(_ tokens: [Int32]) -> String {
    let imageTokens: Set<Int32> = [
      Qwen4TextGenerator.visionStartToken, Qwen4TextGenerator.visionEndToken,
      Qwen4TextGenerator.imageToken,
    ]
    return Qwen4TextGenerator.unsafeTokenizer.decode(tokens.filter { !imageTokens.contains($0) })
  }

  private static func safeTokens(_ text: String) -> [Int32] {
    Qwen4TextGenerator.safeTokenizer.tokenize(text: text, addSpecialTokens: false).0
  }
}
