import XCTest

final class Mistral5ToolCallParserTests: XCTestCase {
  func testMultipleCallsCloseAtNextMarkerAndEndOfTurn() throws {
    var parser = Mistral5ToolCallParser()
    parser.append("Read")
    parser.append(" both.")
    parser.startToolCall()
    parser.append("re")
    parser.append("ad")
    parser.startArguments()
    parser.append(#"{"path":"a"#)
    XCTAssertTrue(parser.hasIncompleteToolCall)
    XCTAssertEqual(parser.incompleteToolCall?.request.function, "read")
    XCTAssertEqual(parser.incompleteToolCall?.request.parameters["path"]?.value, "a")
    XCTAssertTrue(parser.toolCalls.isEmpty)
    parser.append(#".swift","whole":false,"start_line":7}"#)
    XCTAssertTrue(parser.toolCalls.isEmpty)
    parser.startToolCall()
    XCTAssertEqual(parser.toolCalls.count, 1)
    parser.append("datetime")
    parser.startArguments()
    parser.append("{}")
    parser.finish()
    XCTAssertFalse(parser.hasIncompleteToolCall)
    XCTAssertEqual(parser.text, "Read both.")
    XCTAssertEqual(parser.toolCalls.map(\.id), [0, 1])
    XCTAssertEqual(parser.toolCalls.map(\.request.function), ["read", "datetime"])
    let parameters = try XCTUnwrap(parser.toolCalls.first?.request.parameters)
    XCTAssertEqual(parameters["path"]?.value, "a.swift")
    XCTAssertEqual(parameters["path"]?.string, true)
    XCTAssertEqual(parameters["whole"]?.value, "false")
    XCTAssertEqual(parameters["whole"]?.string, false)
    XCTAssertEqual(parameters["start_line"]?.value, "7")
    XCTAssertEqual(parameters["start_line"]?.string, false)
    XCTAssertEqual(parser.toolCalls.last?.request.parameters.count, 0)
  }

  func testLiteralMarkersAndEscapedArguments() {
    var parser = Mistral5ToolCallParser()
    parser.append("[TOOL_CALLS]")
    parser.startToolCall()
    parser.append("write")
    parser.startArguments()
    parser.append(#"{"content":"\"quoted\"\n[TOOL"#)
    parser.append("_CALLS]")
    parser.append("[ARGS]")
    parser.append(#"","items":[1,true]}"#)
    parser.finish()
    XCTAssertEqual(parser.text, "[TOOL_CALLS]")
    XCTAssertEqual(parser.toolCalls.count, 1)
    let parameters = parser.toolCalls.first?.request.parameters
    XCTAssertEqual(parameters?["content"]?.value, "\"quoted\"\n[TOOL_CALLS][ARGS]")
    XCTAssertEqual(parameters?["items"]?.value, "[1,true]")
  }

  func testPartialArgumentsAreOnlyForDisplay() {
    var parser = Mistral5ToolCallParser()
    parser.startToolCall()
    parser.append("edit")
    parser.startArguments()
    parser.append(#"{"path":"file.swift","line":12,"new":"abc\uD83D"#)
    let partial = parser.incompleteToolCall?.request.parameters
    XCTAssertEqual(partial?["path"]?.value, "file.swift")
    XCTAssertEqual(partial?["line"]?.value, "12")
    XCTAssertEqual(partial?["new"]?.value, "abc")
    parser.append(#"\uDE00"#)
    XCTAssertEqual(parser.incompleteToolCall?.request.parameters["new"]?.value, "abc😀")
    XCTAssertTrue(parser.toolCalls.isEmpty)
    parser.finish()
    XCTAssertTrue(parser.toolCalls.isEmpty)
  }

  func testIncompleteAndMalformedCallsDoNotRun() {
    for (name, arguments) in [("edit", nil), ("edit", #"{"path":"a"#), ("edit", "[]"), ("", "{}")] {
      var parser = Mistral5ToolCallParser()
      parser.startToolCall()
      parser.append(name)
      if let arguments {
        parser.startArguments()
        parser.append(arguments)
      }
      parser.finish()
      XCTAssertTrue(parser.toolCalls.isEmpty)
      XCTAssertTrue(parser.text.isEmpty)
    }
  }
}
