import Foundation
import Tokenizer

extension Mistral5ToolCallParser {
  /// Control IDs delimit byte runs even when their last UTF-8 character was cut short.
  mutating func append(_ token: Int32, streamer: inout TiktokenTokenizer.TokenStreamer) {
    switch token {
    case Mistral5TextGenerator.toolCallStartToken:
      append(streamer.finish())
      startToolCall()
    case Mistral5TextGenerator.argumentsToken:
      append(streamer.finish())
      startArguments()
    default:
      append(streamer.append([token]))
    }
  }
}

extension Mistral5CodeAgent {
  static func parse(_ tokens: [Int32]) -> [AgentTranscriptEntry] {
    var transcript = [AgentTranscriptEntry]()
    var cursor = tokens.startIndex
    while cursor < tokens.endIndex {
      let marker = tokens[cursor]
      cursor += 1
      switch marker {
      case Mistral5TextGenerator.instructionStartToken:
        let body = tokens[cursor...].prefix { $0 != Mistral5TextGenerator.instructionEndToken }
        cursor = body.endIndex + 1
        var text = Mistral5TextGenerator.safeTokenizer.decode(Array(body))
        if text.hasPrefix("<system-reminder>\n"),
          let reminderEnd = text.range(of: "</system-reminder>\n")
        {
          text = String(text[reminderEnd.upperBound...])
        }
        transcript.append(.user(text))
      case Mistral5TextGenerator.thinkStartToken:
        let body = tokens[cursor...].prefix {
          $0 != Mistral5TextGenerator.messageEndToken
            && $0 != Mistral5TextGenerator.instructionStartToken
            && $0 != Mistral5TextGenerator.toolResultsStartToken
        }
        cursor = body.endIndex
        let thinking = body.prefix {
          $0 != Mistral5TextGenerator.thinkEndToken
            && $0 != Mistral5TextGenerator.toolCallStartToken
        }
        var parser = Mistral5ToolCallParser()
        var streamer = Mistral5TextGenerator.safeTokenizer.makeTokenStreamer()
        for token in body.dropFirst(thinking.count)
        where token != Mistral5TextGenerator.thinkEndToken {
          parser.append(token, streamer: &streamer)
        }
        parser.append(streamer.finish())
        parser.finish()
        let calls = parser.toolCalls.map { call in
          AgentTranscriptToolCall(
            function: call.request.function,
            parameters: call.request.parameters.mapValues {
              AgentTranscriptToolCall.Parameter(string: $0.string, value: $0.value)
            })
        }
        transcript.append(
          .assistant(
            text: parser.text.trimmingCharacters(in: .whitespacesAndNewlines),
            thinking: Mistral5TextGenerator.safeTokenizer.decode(Array(thinking)), toolCalls: calls)
        )
      case Mistral5TextGenerator.toolResultsStartToken:
        let body = tokens[cursor...].prefix { $0 != Mistral5TextGenerator.toolResultsEndToken }
        cursor = body.endIndex + 1
        let content = Mistral5TextGenerator.safeTokenizer.decode(Array(body))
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

  /// Canonical rendering for imported history, as Mistral5's chat encoder lays a conversation out.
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
        tokens.append(Mistral5TextGenerator.instructionEndToken)
      case .assistant(let text, let thinking, let calls):
        tokens += assistantTurnStartTokens
        tokens += safeTokens(thinking)
        tokens.append(Mistral5TextGenerator.thinkEndToken)
        tokens += safeTokens(text)
        for call in calls {
          var arguments = [String: Any]()
          for (key, parameter) in call.parameters {
            if parameter.string {
              arguments[key] = parameter.value
            } else {
              arguments[key] =
                parameter.value.data(using: .utf8).flatMap {
                  try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed)
                } ?? parameter.value
            }
          }
          tokens.append(Mistral5TextGenerator.toolCallStartToken)
          tokens += safeTokens(call.function)
          tokens.append(Mistral5TextGenerator.argumentsToken)
          tokens += safeTokens(ToolJSON.spaced.encode(arguments))
        }
        // One end-of-message token for the entire group of calls.
        tokens.append(Mistral5TextGenerator.messageEndToken)
      case .toolResults(let results):
        for result in results {
          tokens += toolTurnStartTokens
          appendContent(result.content, result.images)
          tokens.append(Mistral5TextGenerator.toolResultsEndToken)
        }
      }
    }
    return tokens
  }

  private static func safeTokens(_ text: String) -> [Int32] {
    Mistral5TextGenerator.safeTokenizer.tokenize(text: text, addSpecialTokens: false).0
  }
}
