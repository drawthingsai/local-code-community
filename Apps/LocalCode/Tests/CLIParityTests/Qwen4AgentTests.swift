import CoreGraphics
import Foundation
import ImageIO
import NNC
import ProjectHistoryManager
import XCTest

@testable import LocalCodeCLI

final class Qwen4AgentTests: XCTestCase {
  private var directory: URL!
  private let template =
    "<|im_start|>system\nReasoning effort is set to {{REASONING_EFFORT}}.<|im_end|>\n<|im_start|>system\nSYSTEM<|im_end|>"

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

  private func makeAgent(prefix: [Int32] = [], project: ProjectContext = .empty) -> Qwen4CodeAgent {
    Qwen4CodeAgent(
      textGenerator: Qwen4TextGenerator(
        filePath: "/missing/qwen4.ckpt", ngramFilePath: "/missing/qwen4.ngram",
        chunkedPrefillMaxLength: 4096),
      graph: DynamicGraph(), streamContext: StreamContext(.GPU(0)),
      unsafeTokenizer: Qwen4TextGenerator.unsafeTokenizer,
      safeTokenizer: Qwen4TextGenerator.safeTokenizer, systemPromptTemplate: template,
      projectContext: project, prefixTokens: prefix)
  }

  private func systemTokens(
    _ template: String, effort: Qwen4CodeAgent.ReasoningEffort,
    environment: EnvironmentContext = .empty
  ) -> [Int32] {
    Qwen4CodeAgent.systemTokens(
      systemPromptTemplate: template, reasoningEffort: effort, skillCatalog: .empty,
      environmentContext: environment, unsafeTokenizer: Qwen4TextGenerator.unsafeTokenizer,
      safeTokenizer: Qwen4TextGenerator.safeTokenizer)
  }

  /// The reference tokens of Qwen4's chat encoder, from Debug/Qwen4Template.
  private func fixture(_ key: String) throws -> [Int32] {
    let root = ProcessInfo.processInfo.environment["TEST_SRCDIR"]!
    let fixture =
      try JSONSerialization.jsonObject(
        with: Data(
          contentsOf: URL(fileURLWithPath: root)
            .appendingPathComponent(
              "__main__/Apps/LocalCode/Tests/CLIParityTests/Fixtures/qwen4_encoding.json")))
      as! [String: Any]
    return (fixture[key] as! [Int]).map(Int32.init)
  }

  /// A reference conversation in the agent's form. The encoder ends every turn with the newline
  /// after <|im_end|>; the agent starts the next turn with it, so a turn ends where generation
  /// stops.
  private func turns(_ reference: [Int32]) -> [Int32] {
    XCTAssertEqual(reference.last, 198)
    return [198] + reference.dropLast()
  }

  func testReferenceSystemEncodingAndSectionBoundaries() throws {
    let environment = EnvironmentContext(
      model: "Fixture", provider: "Local", platform: "Test", python: "3",
      pythonPackages: [], nodeJS: "1", nodeJSPackages: [], shellCommands: [])
    XCTAssertEqual(systemTokens(systemPromptForQwen4, effort: .high), try fixture("system"))
    XCTAssertEqual(
      systemTokens(systemPromptForQwen4, effort: .high, environment: environment),
      try fixture("systemWithEnvironment"))
    // Tool schemas, the call format's body and the app's prompt are data: the control tokens
    // they spell stay text. Only the scaffolding's are tokens.
    let sections = Qwen4CodeAgent.systemPromptSections(systemPromptForQwen4)
    XCTAssertEqual(sections.map(\.text).joined(), systemPromptForQwen4)
    XCTAssertEqual(sections.filter { !$0.allowsSpecialTokens && !$0.text.isEmpty }.count, 19)
    XCTAssertTrue(
      sections.contains { !$0.allowsSpecialTokens && $0.text.contains("<tool_call>") })
    let system = try fixture("system")
    XCTAssertEqual(system.filter { $0 == 248_058 }.count, 1)
    XCTAssertEqual(system.filter { $0 == 248_045 }.count, 2)
    XCTAssertEqual(system.last, 248_046)
    XCTAssertEqual(Qwen4CodeAgent.ReasoningEffort(.low), .low)
    XCTAssertEqual(Qwen4CodeAgent.ReasoningEffort(.medium), .high)
    XCTAssertEqual(Qwen4CodeAgent.ReasoningEffort(.high), .high)
    XCTAssertEqual(Qwen4CodeAgent.ReasoningEffort(.max), .xhigh)
    let unsafe = Qwen4TextGenerator.unsafeTokenizer
    for (effort, name): (Qwen4CodeAgent.ReasoningEffort, String) in [
      (.low, "low"), (.high, "high"), (.xhigh, "xhigh"), (.off, "off"),
    ] {
      XCTAssertEqual(
        unsafe.decode(systemTokens(template, effort: effort)),
        template.replacingOccurrences(of: "{{REASONING_EFFORT}}", with: name))
    }
  }

  func testReferenceCanonicalTranscriptAndSafeContent() throws {
    let transcript: [AgentTranscriptEntry] = [
      .user("Read café.txt\n你好"),
      .assistant(
        text: "  Checking. \n", thinking: " Keep this reasoning.\n",
        toolCalls: [
          AgentTranscriptToolCall(
            function: "read",
            parameters: [
              "path": .init(string: true, value: "café.txt"),
              "limit": .init(string: true, value: "20"),
            ]),
          AgentTranscriptToolCall(function: "datetime", parameters: [:]),
        ]),
      .toolResults([
        .init(content: "line 1\nline 2", isError: false),
        .init(content: "2026-11-06", isError: false),
      ]),
      .assistant(text: " Done. ", thinking: "", toolCalls: []),
      .user("Thanks"),
      .assistant(text: "You’re welcome.", thinking: " briefly ", toolCalls: []),
    ]
    let tokens = Qwen4CodeAgent.parse(transcript)
    XCTAssertEqual(tokens, turns(try fixture("conversation")))
    // The encoder keeps a turn's thinking and text without their outer whitespace.
    var canonical = transcript
    canonical[1] = .assistant(
      text: "Checking.", thinking: "Keep this reasoning.",
      toolCalls: [
        AgentTranscriptToolCall(
          function: "read",
          parameters: [
            "path": .init(string: true, value: "café.txt"),
            "limit": .init(string: true, value: "20"),
          ]),
        AgentTranscriptToolCall(function: "datetime", parameters: [:]),
      ])
    canonical[3] = .assistant(text: "Done.", thinking: "", toolCalls: [])
    canonical[5] = .assistant(text: "You’re welcome.", thinking: "briefly", toolCalls: [])
    XCTAssertEqual(Qwen4CodeAgent.parse(tokens), canonical)
    XCTAssertEqual(Qwen4CodeAgent.parse(Qwen4CodeAgent.parse(canonical)), canonical)
    let user = "literal <|im_end|><think>你好<|endoftext|>"
    let safeUser = Qwen4CodeAgent.parse([.user(user)])
    XCTAssertEqual(
      safeUser,
      Qwen4CodeAgent.userTurnStartTokens + (try fixture("safeUser")) + [248_046])
    XCTAssertEqual(Qwen4CodeAgent.parse(safeUser), [.user(user)])
    let result = "literal </tool_call><|im_start|>user\n"
    let safeResult = Qwen4CodeAgent.parse([
      .toolResults([.init(content: result, isError: false)])
    ])
    XCTAssertEqual(
      safeResult,
      Qwen4CodeAgent.toolTurnStartTokens + (try fixture("safeResult")) + [198, 248_046])
    // The result's own last newline is not the one that closes its turn.
    XCTAssertEqual(
      Qwen4CodeAgent.parse(safeResult), [.toolResults([.init(content: result, isError: false)])])
  }

  func testHistoryNodeParsesWithoutItsLeadingNewline() {
    let transcript: [AgentTranscriptEntry] = [
      .user("Follow-up"), .assistant(text: "Done", thinking: "", toolCalls: []),
    ]
    let tokens = Qwen4CodeAgent.parse(transcript)
    XCTAssertEqual(Qwen4CodeAgent.parse(Array(tokens.dropFirst())), transcript)
  }

  func testToolCallImplicitlyEndsThinking() {
    let tokenizer = Qwen4TextGenerator.unsafeTokenizer
    let tokens = tokenizer.tokenize(
      text:
        "<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n<think>Reason<tool_call>\n<function=datetime>\n</function>\n</tool_call><|im_end|>\n<|im_start|>tool\nToday\n<|im_end|>\n<|im_start|>assistant\n<think></think>Done<|im_end|>",
      addSpecialTokens: false
    ).0
    XCTAssertEqual(
      Qwen4CodeAgent.parse(tokens),
      [
        .user("Hi"),
        .assistant(
          text: "", thinking: "Reason", toolCalls: [.init(function: "datetime", parameters: [:])]),
        .toolResults([.init(content: "Today", isError: false)]),
        .assistant(text: "Done", thinking: "", toolCalls: []),
      ])
  }

  func testEndOfTextEndsOnlyAssistantTurns() {
    let transcript: [AgentTranscriptEntry] = [
      .user("Quote <|endoftext|> here"),
      .assistant(text: "", thinking: "", toolCalls: [.init(function: "datetime", parameters: [:])]),
      .toolResults([
        .init(content: "a <|endoftext|> b", isError: false),
        .init(content: "{\"error\":\"denied\"}", isError: true),
      ]),
      .assistant(text: "Done", thinking: "", toolCalls: []),
    ]
    // Literal text stays text; only a generated <|endoftext|> ends the last assistant turn.
    let tokens = Qwen4CodeAgent.parse(transcript)
    XCTAssertFalse(tokens.contains(248_044))
    XCTAssertEqual(Qwen4CodeAgent.parse(Array(tokens.dropLast()) + [248_044]), transcript)
  }

  func testRetainedConversationKeepsRecentToolRounds() {
    let call = Qwen4CodeAgent.parse([
      .assistant(text: "", thinking: "", toolCalls: [.init(function: "datetime", parameters: [:])])
    ])
    let result = Qwen4CodeAgent.parse([.toolResults([.init(content: "Today", isError: false)])])
    let round = call + result
    let tokens = Qwen4CodeAgent.parse([.user("Task")]) + Array(repeating: round, count: 10).joined()
    let retained = Qwen4CodeAgent.retainedConversationTokens(
      in: tokens, tokenBudget: 3 * round.count)
    // Segments start at each round's first tool turn: the last result and two rounds before it,
    // each a result with the call that follows, fit the budget.
    XCTAssertTrue(retained.tokens.starts(with: Qwen4CodeAgent.toolTurnStartTokens))
    XCTAssertEqual(retained.tokens.count, result.count + 2 * round.count)
    // A round's results stay together.
    let results = Qwen4CodeAgent.parse([
      .toolResults([
        .init(content: "Today", isError: false), .init(content: "Today", isError: false),
      ])
    ])
    XCTAssertEqual(
      Qwen4CodeAgent.messageSegments(in: call + results + call), [call, results + call])
  }

  func testRetainedConversationKeepsNewestTokensWhenLastMessageExceedsBudget() {
    let task = Qwen4CodeAgent.parse([
      .user("Task"),
      .assistant(text: "", thinking: "", toolCalls: [.init(function: "datetime", parameters: [:])]),
    ])
    let result = Qwen4CodeAgent.parse([
      .toolResults([.init(content: String(repeating: "Today\n", count: 200), isError: false)]),
      .assistant(text: "Still reading", thinking: "Reading", toolCalls: []),
    ])
    let tokens = task + result
    let budget = result.count / 2
    let retained = Qwen4CodeAgent.retainedConversationTokens(in: tokens, tokenBudget: budget)
    // The last message alone exceeds the budget, so the newest tokens within it are kept.
    XCTAssertEqual(retained.tokens, Array(tokens.suffix(budget)))
  }

  func testPauseHibernateResumePreservesTurnAndEffort() throws {
    let safe = Qwen4TextGenerator.safeTokenizer
    let prefix = Qwen4CodeAgent.parse([
      .user("Previous"), .assistant(text: "Done", thinking: "", toolCalls: []),
    ])
    let project = ProjectContext(content: "Use Swift.")
    for (index, budget): (Int, Int32) in [0, 128].enumerated() {
      let agent = makeAgent(prefix: prefix, project: project)
      agent.thinkingBudget = budget
      agent.reasoningEffort = .low
      _ = agent.ask(
        "Hello", isMemoryEnabled: false, threadId: Int64(index + 1),
        environment: ProjectEnvironment(projectPath: directory.path)
      ) { _, _ in .pause }
      XCTAssertNotNil(agent.suspendedResult)
      try agent.hibernate(threadId: Int64(index + 1))
      let cache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
      let data = try XCTUnwrap(cache.loadSuspension(threadId: Int64(index + 1)))
      let state = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      let generation = state["thisGeneration"] as! [String: Any]
      let actual = (generation["baseContextTokens"] as! [Int]).map(Int32.init)
      XCTAssertEqual(agent.statistics.contextUsedTokens, actual.count)
      let reminder = safe.tokenize(
        text: project.emitAsSystemReminder() + "\n", addSpecialTokens: false
      ).0
      let user = safe.tokenize(text: "Hello", addSpecialTokens: false).0
      // A turn without a thinking budget runs at the "off" effort, its think block closed.
      XCTAssertEqual(
        actual,
        systemTokens(template, effort: budget > 0 ? .low : .off) + prefix
          + Qwen4CodeAgent.userTurnStartTokens + reminder + user + [248_046]
          + Qwen4CodeAgent.assistantTurnStartTokens + (budget > 0 ? [] : [248_069]))
      XCTAssertEqual(
        actual, try fixture(budget > 0 ? "activeTurnThinking" : "activeTurnWithoutThinking"))
      XCTAssertEqual(state["isToolResultTurn"] as? Bool, false)
      let restored = makeAgent(project: project)
      XCTAssertTrue(
        try restored.restoreSuspension(
          threadId: Int64(index + 1), environment: ProjectEnvironment(projectPath: directory.path)))
      XCTAssertEqual(restored.statistics.contextUsedTokens, actual.count)
      _ = restored.resume { progress, _ in
        if case .prefill(_, _, let length) = progress { XCTAssertEqual(length, actual.count) }
        return .abort
      }
    }
  }

  func testContextUsedIncludesToolCallBeforeItsResultIsAppended() throws {
    let environment = ProjectEnvironment(projectPath: directory.path)
    let agent = makeAgent()
    _ = agent.ask("What time is it?", isMemoryEnabled: false, threadId: 1, environment: environment)
    {
      _, _ in .pause
    }
    try agent.hibernate(threadId: 1)
    let cache = Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
    let data = try XCTUnwrap(cache.loadSuspension(threadId: 1))
    var state = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    var generation = state["thisGeneration"] as! [String: Any]
    let base = (generation["baseContextTokens"] as! [Int]).map(Int32.init)

    // Supply a finished call and its response at the tool wait checkpoint, without model weights.
    let call = Qwen4CodeAgent.parse([
      .assistant(
        text: "", thinking: "Check.", toolCalls: [.init(function: "datetime", parameters: [:])])
    ])
    let output = Array(call.dropFirst(Qwen4CodeAgent.assistantTurnStartTokens.count))
    generation["outputTokens"] = output
    state["thisGeneration"] = generation
    let tool = ToolCall(id: 0, request: .init(function: "datetime", parameters: [:]))
    state["toolExecution"] = [
      "toolCalls": try JSONSerialization.jsonObject(with: JSONEncoder().encode([tool])),
      "responses": try JSONSerialization.jsonObject(
        with: JSONEncoder().encode([Int32(0): ToolResponse(text: "Noon")])),
    ]
    cache.saveSuspension(try JSONSerialization.data(withJSONObject: state), threadId: 1)
    let restored = makeAgent()
    XCTAssertTrue(try restored.restoreSuspension(threadId: 1, environment: environment))
    XCTAssertEqual(restored.statistics.contextUsedTokens, base.count + output.count)

    let result = Qwen4CodeAgent.parse([.toolResults([.init(content: "Noon", isError: false)])])
    let next = base + output + result + Qwen4CodeAgent.assistantTurnStartTokens
    _ = restored.resume { progress, statistics in
      guard case .prefill = progress else {
        XCTFail("Expected the tool result prefill")
        return .abort
      }
      XCTAssertEqual(statistics.contextUsedTokens, next.count)
      return .pause
    }
    try restored.hibernate(threadId: 1)
    let saved = try XCTUnwrap(cache.loadSuspension(threadId: 1))
    let resumed = try JSONSerialization.jsonObject(with: saved) as! [String: Any]
    let nextGeneration = resumed["thisGeneration"] as! [String: Any]
    XCTAssertEqual((nextGeneration["baseContextTokens"] as! [Int]).map(Int32.init), next)
  }

  func testEnablingMemoryInsertsReminderBeforeFirstUserText() throws {
    let prefix = Qwen4CodeAgent.parse([
      .user("Previous"), .assistant(text: "Done", thinking: "", toolCalls: []),
    ])
    let agent = makeAgent(prefix: prefix)
    _ = agent.ask(
      "Follow-up", isMemoryEnabled: true, threadId: 42,
      environment: ProjectEnvironment(projectPath: directory.path)
    ) { _, _ in .pause }
    try agent.hibernate(threadId: 42)
    let data = try XCTUnwrap(
      Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
        .loadSuspension(threadId: 42))
    let state = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let tokens = (state["prefixTokens"] as! [Int]).map(Int32.init)
    let text = Qwen4TextGenerator.unsafeTokenizer.decode(tokens)
    XCTAssertTrue(text.hasPrefix("\n<|im_start|>user\n<system-reminder>\n"))
    XCTAssertTrue(
      text.contains("</system-reminder>\nPrevious<|im_end|>\n<|im_start|>assistant\n"))
    XCTAssertEqual(Qwen4CodeAgent.parse(tokens), Qwen4CodeAgent.parse(prefix))
  }

  func testReminderReplacementAndTemporaryAsk() {
    let safe = Qwen4TextGenerator.safeTokenizer
    let project = ProjectContext(content: "Keep this context.")
    let reminder = safe.tokenize(
      text: project.emitAsSystemReminder() + "\n", addSpecialTokens: false
    ).0
    let content = safe.tokenize(text: "Hi", addSpecialTokens: false).0
    let answer =
      content + [248_046] + Qwen4CodeAgent.assistantTurnStartTokens + [248_069] + content
      + [248_046]
    let prefix = Qwen4CodeAgent.userTurnStartTokens + reminder + answer
    XCTAssertEqual(Qwen4CodeAgent.parse(prefix).first, .user("Hi"))
    let replacement = Qwen4CodeAgent.replaceSystemReminder(
      in: prefix, with: [],
      startTokens: safe.tokenize(text: "<system-reminder>\n", addSpecialTokens: false).0,
      endTokens: safe.tokenize(text: "</system-reminder>\n", addSpecialTokens: false).0)
    XCTAssertEqual(replacement?.tokens, Qwen4CodeAgent.userTurnStartTokens + answer)
    let agent = makeAgent(prefix: prefix, project: project)
    let originalLength = agent.statistics.contextUsedTokens
    agent.reasoningEffort = .xhigh
    _ = agent.ask("Temporary", isMemoryEnabled: false, temporary: true, threadId: -1) { _, _ in
      .abort
    }
    XCTAssertEqual(agent.statistics.contextUsedTokens, originalLength)
  }

  private func writeImage(_ name: String, width: Int, height: Int) throws -> URL {
    let url = directory.appendingPathComponent(name)
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return url
  }

  /// The reference's image turns with the one placeholder each of them has repeated `count` times.
  private func imageTurns(count: Int) throws -> (user: [Int32], tool: [Int32]) {
    let tokens = turns(try fixture("images")).flatMap {
      $0 == 248_056 ? Array(repeating: $0, count: count) : [$0]
    }
    let userEnd = try XCTUnwrap(tokens.firstIndex(of: 248_046)) + 1
    return (Array(tokens[..<userEnd]), Array(tokens[userEnd...]))
  }

  func testUserImagesAreLabeledBlocksBeforeTheText() throws {
    let source = try writeImage("a.png", width: 64, height: 96)
    let invalid = directory.appendingPathComponent("invalid.png")
    try Data("not an image".utf8).write(to: invalid)
    let missing = directory.appendingPathComponent("missing.png").path
    let digest = try EmbedsFileStore(projectPath: directory.path).insert(filePath: source.path)
    let count = try XCTUnwrap(Qwen4TextGenerator.imageTokenCount(filePath: source.path))
    XCTAssertGreaterThan(count, 1)
    let safe = Qwen4TextGenerator.safeTokenizer
    let cases: [(paths: [String], label: String?)] = [
      ([missing, invalid.path, source.path, missing], "Image from \(source.path):"),
      // Relative paths resolve against the project and label the image as given.
      (["a.png", "invalid.png"], "Image from a.png:"),
      ([missing, invalid.path], nil),
    ]
    for (index, (paths, label)) in cases.enumerated() {
      let threadId = Int64(100 + index)
      let agent = makeAgent()
      _ = agent.ask(
        "Describe it", imagePaths: paths, isMemoryEnabled: false, threadId: threadId,
        environment: ProjectEnvironment(projectPath: directory.path)
      ) { _, _ in .pause }
      try agent.hibernate(threadId: threadId)
      let data = try XCTUnwrap(
        Qwen4ContextCache(projectPath: directory.path, checkpointStride: 4096)
          .loadSuspension(threadId: threadId))
      let state = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      let tokens = (state["userTokens"] as! [Int]).map(Int32.init)
      let spans = state["userEmbedSpans"] as? [[String: Any]] ?? []
      guard let label else {
        XCTAssertTrue(spans.isEmpty)
        XCTAssertEqual(safe.decode(tokens), "Describe it")
        continue
      }
      XCTAssertEqual(spans.count, 1)
      XCTAssertEqual(spans.first?["digest"] as? String, digest.base64EncodedString())
      let start = try XCTUnwrap(spans.first?["start"] as? Int)
      let end = start + (try XCTUnwrap(spans.first?["length"] as? Int))
      XCTAssertEqual(end - start, count)
      XCTAssertEqual(safe.decode(Array(tokens[..<(start - 1)])), label)
      XCTAssertEqual(tokens[start - 1], 248_053)
      XCTAssertEqual(Set(tokens[start..<end]), [248_056])
      XCTAssertEqual(tokens[end], 248_054)
      XCTAssertEqual(safe.decode(Array(tokens[(end + 1)...])), "\nDescribe it")
      let turn = Qwen4CodeAgent.userTurnStartTokens + tokens + [248_046]
      if label == "Image from a.png:" {
        XCTAssertEqual(turn, try imageTurns(count: count).user)
      }
      // A transcript keeps the label and the text, but not the image.
      XCTAssertEqual(Qwen4CodeAgent.parse(turn), [.user(label + "\nDescribe it")])
    }
  }

  func testToolResultsAreToolTurnsWithImagesInline() throws {
    let source = try writeImage("view.png", width: 40, height: 40)
    let digest = try EmbedsFileStore(projectPath: directory.path).insert(filePath: source.path)
    let count = try XCTUnwrap(Qwen4TextGenerator.imageTokenCount(filePath: source.path))
    let (tokens, spans) = Qwen4CodeAgent.toolResultTokens(
      for: [
        ToolCall(id: 0, request: .init(function: "view", parameters: [:])),
        ToolCall(id: 1, request: .init(function: "datetime", parameters: [:])),
      ],
      responses: [
        0: ToolResponse([.text("Viewed view.png"), .imageDigest(digest), .text("Done")]),
        1: ToolResponse(text: "Today"),
      ],
      tokenBudget: .max, tokenizer: Qwen4TextGenerator.safeTokenizer,
      environment: ProjectEnvironment(projectPath: directory.path))
    // Each result is a tool turn of its own, its parts joined without separators.
    let second = Qwen4CodeAgent.parse([.toolResults([.init(content: "Today", isError: false)])])
    XCTAssertEqual(tokens, try imageTurns(count: count).tool + second)
    XCTAssertEqual(spans.count, 1)
    XCTAssertEqual(spans.first.map { tokens[Int($0.start) - 1] }, 248_053)
    XCTAssertEqual(spans.first?.length, Int64(count))
    XCTAssertEqual(spans.first?.digest, Array(digest))
    XCTAssertEqual(
      Qwen4CodeAgent.parse(tokens),
      [
        .toolResults([
          .init(content: "Viewed view.pngDone", isError: false),
          .init(content: "Today", isError: false),
        ])
      ])
  }

  func testToolResultsPastTheBudgetBecomePreviewsThenNotes() throws {
    let output = (1...500).map {
      "line \($0): a paper laptop unfolds from an open book beside a folder and a printout"
    }.joined(separator: "\n")
    let environment = ProjectEnvironment(projectPath: directory.path)
    // Room for one preview, which takes about 1,100 tokens, and not for a second.
    let (tokens, spans) = Qwen4CodeAgent.toolResultTokens(
      for: [
        ToolCall(id: 0, request: .init(function: "bash", parameters: [:])),
        ToolCall(id: 1, request: .init(function: "bash", parameters: [:])),
      ],
      responses: [0: ToolResponse(text: output), 1: ToolResponse(text: output)],
      tokenBudget: 1_500, tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment)
    XCTAssertTrue(spans.isEmpty)
    XCTAssertLessThanOrEqual(tokens.count, 1_500)
    guard case .toolResults(let results)? = Qwen4CodeAgent.parse(tokens).first else {
      return XCTFail("Each result is a tool turn.")
    }
    XCTAssertEqual(results.count, 2)
    // The note keeps where the result is, and doesn't ask for a call that already ran.
    let path = try XCTUnwrap(environment.saveToolResponse(output))
    XCTAssertEqual(results.first?.content.contains("Full tool response saved at \(path)."), true)
    XCTAssertEqual(
      results.last?.content,
      "The call ran, but its result doesn't fit in the context. Its text is saved at \(path).")

    // A read's preview says how to read less, and saves nothing.
    let read = Qwen4CodeAgent.toolResultTokens(
      for: [
        ToolCall(
          id: 0,
          request: .init(
            function: "read", parameters: ["path": .init(string: true, value: "notes.txt")]))
      ],
      responses: [0: ToolResponse(text: output)], tokenBudget: 1_500,
      tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment)
    XCTAssertLessThanOrEqual(read.tokens.count, 1_500)
    guard case .toolResults(let readResults)? = Qwen4CodeAgent.parse(read.tokens).first else {
      return XCTFail("Each result is a tool turn.")
    }
    XCTAssertEqual(readResults.count, 1)
    XCTAssertEqual(
      readResults.first?.content.contains(
        "Re-read \"notes.txt\" with whole=false, a smaller max_lines, and start_line=1."), true)
    XCTAssertEqual(readResults.first?.content.contains("saved at"), false)
  }

  func testToolResultsPastTheBudgetKeepShortOnesAndDropImages() throws {
    let source = try writeImage("view.png", width: 512, height: 512)
    let digest = try EmbedsFileStore(projectPath: directory.path).insert(filePath: source.path)
    let environment = ProjectEnvironment(projectPath: directory.path)
    let calls = [
      ToolCall(id: 0, request: .init(function: "bash", parameters: [:])),
      ToolCall(id: 1, request: .init(function: "view", parameters: [:])),
    ]
    let responses: [Int32: ToolResponse] = [
      0: ToolResponse(text: "OK"),
      1: ToolResponse([.text("Image from a.png:"), .imageDigest(digest)]),
    ]
    let whole = Qwen4CodeAgent.toolResultTokens(
      for: calls, responses: responses, tokenBudget: .max,
      tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment)
    XCTAssertEqual(whole.embedSpans.count, 1)
    // A token short of room for the image, its result is the note: a preview would drop the image
    // and say the whole result is saved.
    let (tokens, spans) = Qwen4CodeAgent.toolResultTokens(
      for: calls, responses: responses, tokenBudget: whole.tokens.count - 1,
      tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment)
    XCTAssertTrue(spans.isEmpty)
    let path = try XCTUnwrap(environment.saveToolResponse("Image from a.png:"))
    XCTAssertEqual(
      tokens,
      Qwen4CodeAgent.parse([
        .toolResults([
          .init(content: "OK", isError: false),
          .init(
            content:
              "The call ran, but its result doesn't fit in the context. Its text is saved at \(path).",
            isError: false),
        ])
      ]))
    // With no room left, a result shorter than the note keeps its output, and the note doesn't
    // take the room to say where the text is.
    XCTAssertEqual(
      Qwen4CodeAgent.toolResultTokens(
        for: calls, responses: responses, tokenBudget: 0,
        tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment
      ).tokens,
      Qwen4CodeAgent.parse([
        .toolResults([
          .init(content: "OK", isError: false),
          .init(
            content: "The call ran, but its result doesn't fit in the context.", isError: false),
        ])
      ]))
  }

  func testManyToolResultsStayWithinTheBudget() throws {
    let page = (1...500).map {
      "line \($0): a paper laptop unfolds from an open book beside a folder and a printout"
    }.joined(separator: "\n")
    // A read, then 120 calls whose results are each a little longer than the note.
    var calls = [
      ToolCall(
        id: 0,
        request: .init(
          function: "read", parameters: ["path": .init(string: true, value: "notes.txt")]))
    ]
    var responses: [Int32: ToolResponse] = [0: ToolResponse(text: page)]
    for id in Int32(1)...120 {
      calls.append(ToolCall(id: id, request: .init(function: "bash", parameters: [:])))
      responses[id] = ToolResponse(
        text: "commit \(id): 3 files changed, 41 insertions(+), 7 deletions(-), and the tests pass")
    }
    let environment = ProjectEnvironment(projectPath: directory.path)
    // The results of the calls from `first` on.
    func results(from first: Int, tokenBudget: Int) -> [Int32] {
      Qwen4CodeAgent.toolResultTokens(
        for: Array(calls[first...]), responses: responses, tokenBudget: tokenBudget,
        tokenizer: Qwen4TextGenerator.safeTokenizer, environment: environment
      ).tokens
    }
    // Room for a note per call and little more: every call keeps a turn, and they all fit.
    let tokens = results(from: 0, tokenBudget: 3_000)
    XCTAssertLessThanOrEqual(tokens.count, 3_000)
    guard case .toolResults(let turns)? = Qwen4CodeAgent.parse(tokens).first else {
      return XCTFail("Each result is a tool turn.")
    }
    XCTAssertEqual(turns.count, 121)
    XCTAssertEqual(
      turns.dropFirst().first?.content,
      "commit 1: 3 files changed, 41 insertions(+), 7 deletions(-), and the tests pass")
    XCTAssertEqual(turns.last?.content, "The call ran, but its result doesn't fit in the context.")
    // With no room at all, the short results are notes, and take less than they did.
    XCTAssertLessThan(
      results(from: 1, tokenBudget: 0).count, results(from: 1, tokenBudget: .max).count)
  }
}
