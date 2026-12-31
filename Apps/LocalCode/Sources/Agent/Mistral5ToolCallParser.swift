import Foundation

/// Tekken v15 writes [TOOL_CALLS]name[ARGS]{...} once per call. The next call or
/// the end of the assistant message closes the JSON. Results follow in the same order.
public struct Mistral5ToolCallParser {
  private var name: String?
  private var arguments: String?
  public private(set) var text = ""
  public private(set) var toolCalls = [ToolCall]()
  public var hasIncompleteToolCall: Bool { name != nil }

  public init() {}

  mutating func startToolCall() {
    finish()
    name = ""
  }

  mutating func startArguments() {
    guard name != nil, arguments == nil else { return }
    arguments = ""
  }

  /// Ordinary text can spell out a marker, including inside a JSON string.
  public mutating func append(_ piece: String) {
    if name == nil {
      text += piece
    } else if arguments != nil {
      arguments?.append(piece)
    } else {
      name?.append(piece)
    }
  }

  public var incompleteToolCall: ToolCall? {
    guard let name, !name.isEmpty else { return nil }
    return ToolCall(
      id: Int32(toolCalls.count),
      raw: "[TOOL_CALLS]" + name + (arguments.map { "[ARGS]" + $0 } ?? ""),
      request: ToolCall.Request(
        function: name,
        parameters: Self.parameters(arguments.flatMap(Self.partialJSONObject) ?? [:])))
  }

  public mutating func finish() {
    defer {
      name = nil
      arguments = nil
    }
    guard let name, !name.isEmpty, let arguments, let object = Self.jsonObject(arguments)
    else { return }
    toolCalls.append(
      ToolCall(
        id: Int32(toolCalls.count), raw: "[TOOL_CALLS]\(name)[ARGS]\(arguments)",
        request: ToolCall.Request(function: name, parameters: Self.parameters(object))))
  }

  private static func parameters(_ object: [String: Any]) -> [String: ToolCall.Request.Parameter] {
    var parameters = [String: ToolCall.Request.Parameter]()
    for (key, value) in object {
      if let string = value as? String {
        parameters[key] = .init(string: true, value: string)
      } else {
        parameters[key] = .init(string: false, value: ToolJSON.compact.encode(value))
      }
    }
    return parameters
  }

  private static func jsonObject(_ text: String) -> [String: Any]? {
    guard let data = text.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  /// Preview streaming arguments without accepting a partial object for execution.
  private static func partialJSONObject(_ text: String) -> [String: Any]? {
    enum Expectation {
      case value
      case key
      case colon
      case separator
    }
    let scalars = text.unicodeScalars
    let whitespace = " \t\n\r".unicodeScalars
    var expectation = Expectation.value
    // The closing bracket of each open object and array, innermost last.
    var closers = ""
    // Where the body last could close, and the brackets open there.
    var closable = (end: scalars.startIndex, closers: closers)
    var index = scalars.startIndex
    scan: while index < scalars.endIndex {
      let scalar = scalars[index]
      let next = scalars.index(after: index)
      guard !whitespace.contains(scalar) else {
        index = next
        continue
      }
      switch (expectation, scalar) {
      case (.value, "{"), (.value, "["):
        closers.append(scalar == "{" ? "}" : "]")
        expectation = scalar == "{" ? .key : .value
        index = next
        closable = (index, closers)
      case (.separator, "}"), (.separator, "]"), (.key, "}"), (.value, "]"):
        guard closers.last == Character(scalar) else { break scan }
        closers.removeLast()
        index = next
        guard !closers.isEmpty else { return jsonObject(String(scalars[..<index])) }
        expectation = .separator
        closable = (index, closers)
      case (.separator, ","):
        expectation = closers.last == "}" ? .key : .value
        index = next
      case (.colon, ":"):
        expectation = .value
        index = next
      case (.value, "\""), (.key, "\""):
        // The end of the string's last whole character or escape sequence.
        var contentEnd = next
        var isClosed = false
        var cursor = next
        while cursor < scalars.endIndex, !isClosed {
          if scalars[cursor] == "\"" {
            isClosed = true
            continue
          }
          var end = scalars.index(after: cursor)
          if scalars[cursor] == "\\" {
            // An escape sequence cut short cannot be read, and neither can a high surrogate
            // before its low surrogate arrives.
            guard end < scalars.endIndex else { break }
            if scalars[end] == "u" {
              guard let codeEnd = scalars.index(end, offsetBy: 5, limitedBy: scalars.endIndex)
              else { break }
              let code = UInt32(String(scalars[scalars.index(after: end)..<codeEnd]), radix: 16)
              if let code, (0xD800...0xDBFF).contains(code),
                scalars.index(codeEnd, offsetBy: 6, limitedBy: scalars.endIndex) == nil,
                "\\u".unicodeScalars.starts(with: scalars[codeEnd...].prefix(2))
              {
                break
              }
              end = codeEnd
            } else {
              end = scalars.index(after: end)
            }
          }
          cursor = end
          contentEnd = end
        }
        guard isClosed else {
          guard expectation == .value, !closers.isEmpty, contentEnd > next else { break scan }
          return jsonObject(String(scalars[..<contentEnd]) + "\"" + String(closers.reversed()))
        }
        index = scalars.index(after: cursor)
        if expectation == .key {
          expectation = .colon
        } else {
          expectation = .separator
          closable = (index, closers)
        }
      case (.value, _):
        // A number, true, false or null.
        var end = index
        while end < scalars.endIndex, !",}]".unicodeScalars.contains(scalars[end]),
          !whitespace.contains(scalars[end])
        {
          end = scalars.index(after: end)
        }
        if end == scalars.endIndex, !["true", "false", "null"].contains(String(scalars[index...])) {
          // A number cut off reads up to its last digit. Other text is not a value yet.
          while end > index, !("0"..."9").contains(scalars[scalars.index(before: end)]) {
            end = scalars.index(before: end)
          }
          guard end > index else { break scan }
        }
        index = end
        expectation = .separator
        closable = (index, closers)
      default:
        break scan
      }
    }
    return jsonObject(String(scalars[..<closable.end]) + String(closable.closers.reversed()))
  }
}
