import BashToolContext
import CoreGraphics
import Foundation
import ImageIO
import LLM
import NNC
import ProjectHistoryManager
import Tokenizer
import XCTest

import struct LocalCodeCLI.ToolCall

@testable import LocalCodeCLI

/// Prefills one token per chunk and then generates `generatedTokens`, or the recorder's next reply
/// when it has any, recording each decode. As the real generators do, pause keeps one pending
/// prediction, abort returns only evaluated tokens, and a context that ends in end of sentence
/// generates nothing.
private struct ScriptedDeepSeekGenerator: DeepSeekTextGenerator {
  struct KVCache: DeepSeekKVCache {
    var tokenLength = 0
    func snapshot() -> Self { self }
  }

  struct ContextCache: DeepSeekContextCache {
    init(projectPath: String?, checkpointStride: Int) {}
    init(
      storePath: String, checkpointStride: Int, isReadOnly: Bool, maximumRestoredTokenLength: Int
    ) {}
    var restoredTokenLength: Int? { nil }
  }

  final class Recorder {
    var decodes = [(tokenOffset: Int, contextTokens: [Int32])]()
    var checkpointDecisions = [Bool]()
    /// One reply for each decode that generates, in place of `generatedTokens`.
    var replies = [[Int32]]()
    /// Tokens a step hands back, as a drafted verify hands back several.
    var stepTokenCount = 1
    /// How long the context of each decode that generated got.
    var reachedContextLengths = [Int]()
  }

  static var version: LLMVersion { DeepSeek4TextGenerator.version }
  static var unsafeTokenizer: TiktokenTokenizer { DeepSeek4TextGenerator.unsafeTokenizer }
  static var safeTokenizer: TiktokenTokenizer { DeepSeek4TextGenerator.safeTokenizer }
  static var estimatedKVCacheSize: UInt64 { 0 }
  var residentWeightsSize: UInt64 { 0 }
  var filePath: String { "/missing/scripted.ckpt" }
  var chunkedPrefillMaxLength: Int { 4_096 }
  var statistics: DeepSeekGenerationStatistics { DeepSeekGenerationStatistics() }
  var lastInteractionStatistics: DeepSeekGenerationStatistics { DeepSeekGenerationStatistics() }
  static let endOfSentenceToken: Int32 = 1
  let recorder: Recorder
  let generatedTokens: [Int32]

  func unload() {}

  mutating func decode(
    graph: DynamicGraph, tokens: DynamicGraph.Tensor<Int32>, tokenOffset: Int,
    thinkingBudget: Int, deterministic: Bool, kvCache: inout KVCache,
    contextTokens: [Int32], contextCache: ContextCache,
    embedSpans: [EmbedSpan], projectPath: String?, shouldSaveCheckpoint: () -> Bool,
    continuationHandler: (Int, Int, [Int32], DeepSeekGenerationStatistics) ->
      DeepSeekGenerationContinuationState
  ) -> [Int32] {
    recorder.decodes.append((tokenOffset, contextTokens))
    let tokenLength = tokens.shape[0]
    guard continuationHandler(0, tokenLength, [], statistics) == .continue else { return [] }
    guard tokenLength > 0, kvCache.tokenLength == tokenOffset,
      contextTokens.count == tokenOffset + tokenLength
    else { return [] }
    for prefilled in 1...tokenLength {
      kvCache.tokenLength = tokenOffset + prefilled
      switch continuationHandler(prefilled, tokenLength, [], statistics) {
      case .continue: break
      case .pause: return prefilled == tokenLength ? Array(generatedTokens.prefix(1)) : []
      case .abort: return []
      }
    }
    guard contextTokens.last != Self.endOfSentenceToken else { return [] }
    let reply = recorder.replies.isEmpty ? generatedTokens : recorder.replies.removeFirst()
    var generated = [Int32]()
    for token in reply {
      generated.append(token)
      kvCache.tokenLength += 1
      guard generated.count.isMultiple(of: recorder.stepTokenCount) else { continue }
      switch continuationHandler(kvCache.tokenLength, kvCache.tokenLength, generated, statistics) {
      case .continue: continue
      case .pause: return Array(reply.prefix(generated.count + 1))
      case .abort: break
      }
      break
    }
    recorder.reachedContextLengths.append(kvCache.tokenLength)
    recorder.checkpointDecisions.append(shouldSaveCheckpoint())
    return generated
  }
}

private typealias DeepSeekAgent = DeepSeek4CodeAgent<ScriptedDeepSeekGenerator>

final class DeepSeek4AgentTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

  private func makeAgent(
    generating generatedTokens: [Int32], recorder: ScriptedDeepSeekGenerator.Recorder,
    prefix: [Int32] = []
  ) -> DeepSeekAgent {
    let agent = DeepSeekAgent(
      textGenerator: ScriptedDeepSeekGenerator(
        recorder: recorder, generatedTokens: generatedTokens),
      graph: DynamicGraph(), streamContext: StreamContext(.GPU(0)),
      unsafeTokenizer: ScriptedDeepSeekGenerator.unsafeTokenizer,
      safeTokenizer: ScriptedDeepSeekGenerator.safeTokenizer,
      systemPromptTemplate: "You are a helpful assistant.", prefixTokens: prefix)
    agent.thinkingBudget = 0
    return agent
  }

  private func textTokens(_ text: String) -> [Int32] {
    ScriptedDeepSeekGenerator.safeTokenizer.tokenize(text: text, addSpecialTokens: false).0
  }

  func testInterruptedColdReplayKeepsSavedOutput() throws {
    let saved = textTokens("One two three four")
    XCTAssertGreaterThan(saved.count, 2)
    let recorder = ScriptedDeepSeekGenerator.Recorder()
    let agent = makeAgent(generating: saved, recorder: recorder)
    // Pause with the last saved token still pending.
    _ = agent.ask(
      "Hello", isMemoryEnabled: false, threadId: 60,
      environment: ProjectEnvironment(projectPath: directory.path)
    ) { progress, _ in
      guard case .generate(let result) = progress else { return .continue }
      return result.outputTokens.count == saved.count - 1 ? .pause : .continue
    }
    XCTAssertEqual(agent.suspendedResult?.outputTokens, saved)
    let base = try XCTUnwrap(recorder.decodes.last?.contextTokens)
    XCTAssertEqual(agent.statistics.contextUsedTokens, base.count + saved.count)

    // A cold resume replays all but the pending token. Pausing partway through that prefill
    // keeps every saved token.
    agent.unloadCaches()
    var prefillCallbacks = 0
    _ = agent.resume { progress, statistics in
      guard case .prefill = progress else { return .continue }
      XCTAssertEqual(statistics.contextUsedTokens, base.count + saved.count)
      prefillCallbacks += 1
      return prefillCallbacks == 2 ? .pause : .continue
    }
    XCTAssertEqual(recorder.decodes.last?.contextTokens, base + saved.dropLast())
    XCTAssertEqual(agent.suspendedResult?.outputTokens, saved)

    // The cache now ends inside the base context. The next resume still replays the saved
    // output, and an abort there keeps it as the answer.
    let replayIndex = recorder.decodes.count
    let result = agent.resume { _, _ in .abort }
    XCTAssertEqual(recorder.decodes[replayIndex].contextTokens, base + saved.dropLast())
    XCTAssertEqual(result.outputTokens, saved)
    XCTAssertNil(agent.suspendedResult)
  }

  func testContextUsedWhileWaitingForTools() throws {
    final class Environment: CodeAgentEnvironment {
      var cachePath: String? { nil }
      var respond: ((ToolResponse) -> Void)?
      func loadMemoryContext() -> MemoryContext { .empty }
      func saveToolResponse(_ text: String) -> String? { nil }
      func invoke(
        _ request: ToolCall.Request, context: BashToolContext, isImageSupported: Bool,
        completion: @escaping (ToolResponse) -> Void
      ) {
        respond = completion
      }
    }
    let environment = Environment()
    let recorder = ScriptedDeepSeekGenerator.Recorder()
    // Leave off the assistant header and final token. The agent closes the call itself.
    let call = DeepSeekAgent.parse([
      .assistant(text: "", thinking: "", toolCalls: [.init(function: "datetime", parameters: [:])])
    ])
    recorder.replies = [
      Array(call.dropFirst(2).dropLast()),
      textTokens("Noon.") + [ScriptedDeepSeekGenerator.endOfSentenceToken],
    ]
    let agent = makeAgent(generating: [], recorder: recorder)
    var waitingCount: Int?
    _ = agent.ask("What time is it?", isMemoryEnabled: false, threadId: 1, environment: environment)
    {
      progress, statistics in
      guard case .toolsWait = progress else { return .continue }
      waitingCount = statistics.contextUsedTokens
      return .pause
    }
    let respond = try XCTUnwrap(environment.respond)
    let prompt = try XCTUnwrap(recorder.decodes.first?.contextTokens)
    let beforeResult = prompt + call.dropFirst(2)
    XCTAssertEqual(waitingCount, beforeResult.count)
    XCTAssertEqual(agent.statistics.contextUsedTokens, beforeResult.count)
    respond(ToolResponse(text: "Noon"))
    _ = agent.resume { _, _ in .continue }
    XCTAssertEqual(recorder.checkpointDecisions, [false, true])
    let next = try XCTUnwrap(recorder.decodes.last?.contextTokens)
    XCTAssertTrue(next.starts(with: beforeResult))
    XCTAssertGreaterThan(next.count, beforeResult.count)
  }

  func testResumingPendingEndOfSentenceEndsTurn() throws {
    let text = textTokens("One two three")
    let saved = text + [ScriptedDeepSeekGenerator.endOfSentenceToken]
    let recorder = ScriptedDeepSeekGenerator.Recorder()
    let agent = makeAgent(generating: saved, recorder: recorder)
    // Pause with the end of sentence still pending.
    _ = agent.ask(
      "Hello", isMemoryEnabled: false, threadId: 61,
      environment: ProjectEnvironment(projectPath: directory.path)
    ) { progress, _ in
      guard case .generate(let result) = progress else { return .continue }
      return result.outputTokens.count == text.count ? .pause : .continue
    }
    XCTAssertEqual(agent.suspendedResult?.outputTokens, text)
    let base = try XCTUnwrap(recorder.decodes.last?.contextTokens)

    // Resuming evaluates the end of sentence and generates nothing after it.
    let resumeIndex = recorder.decodes.count
    let result = agent.resume { _, _ in .continue }
    XCTAssertEqual(recorder.decodes[resumeIndex].contextTokens, base + saved)
    XCTAssertEqual(result.outputTokens, text)
    XCTAssertNil(agent.suspendedResult)

    // The next turn continues from the cache, which includes the end of sentence.
    let nextIndex = recorder.decodes.count
    _ = agent.ask(
      "Thanks", isMemoryEnabled: false, threadId: 61,
      environment: ProjectEnvironment(projectPath: directory.path)
    ) { _, _ in .abort }
    XCTAssertEqual(recorder.decodes[nextIndex].tokenOffset, base.count + saved.count)
  }

  func testLongToolCallStopsShortOfTheWindowAndCompacts() throws {
    let unsafe = ScriptedDeepSeekGenerator.unsafeTokenizer
    func tokens(_ text: String) -> [Int32] {
      unsafe.tokenize(text: text, addSpecialTokens: false).0
    }
    func reply(_ text: String) -> [Int32] {
      tokens(text) + [ScriptedDeepSeekGenerator.endOfSentenceToken]
    }
    // A conversation that ends just below where compaction starts: a user turn and a long answer.
    let answerTokenCount = DeepSeekAgent.contextCheckpointCompactionTokenThreshold - 4_096
    let prefix =
      [DeepSeekAgent.userToken] + textTokens("Hello") + [128_804]
      + Array(repeating: try XCTUnwrap(textTokens(" page").first), count: answerTokenCount)
      + [ScriptedDeepSeekGenerator.endOfSentenceToken]
    // A write whose content runs past the end of the window, as one that writes a whole page can.
    var write = tokens(
      """
      <｜DSML｜tool_calls>
      <｜DSML｜invoke name="write">
      <｜DSML｜parameter name="path" string="true">index.html</｜DSML｜parameter>
      <｜DSML｜parameter name="content" string="true">
      """)
    let filler = tokens(#"<div class="page">"#)
    while write.count < 120_000 { write += filler }
    let recorder = ScriptedDeepSeekGenerator.Recorder()
    recorder.replies = [write, reply("Summary."), reply("Continuing."), reply("Done.")]
    recorder.stepTokenCount = 512
    let agent = makeAgent(generating: [], recorder: recorder, prefix: prefix)
    let result = agent.ask(
      "Make the landing page.", isMemoryEnabled: false, threadId: 62,
      environment: ProjectEnvironment(projectPath: directory.path)
    ) { _, _ in .continue }

    XCTAssertEqual(DeepSeekAgent.maximumTokenLengthToStop, 512 * 1_024 - 8_192)
    // The write, the summary, the bridge turn, and the turn that continues.
    XCTAssertEqual(recorder.reachedContextLengths.count, 4)
    let stop = recorder.reachedContextLengths.first ?? 0
    XCTAssertGreaterThanOrEqual(stop, DeepSeekAgent.maximumTokenLengthToStop)
    XCTAssertLessThan(stop, DeepSeekAgent.maximumTokenLengthToStop + recorder.stepTokenCount)
    XCTAssertLessThanOrEqual(
      recorder.reachedContextLengths.max() ?? 0, DeepSeekAgent.maximumContextLength)
    XCTAssertTrue(result.compacted)
    XCTAssertTrue(result.toolCallHistory.isEmpty)
    XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "Done.")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.html").path))
  }

  func testToolCallThatCompletesAtTheStopDoesNotRun() throws {
    let unsafe = ScriptedDeepSeekGenerator.unsafeTokenizer
    func tokens(_ text: String) -> [Int32] {
      unsafe.tokenize(text: text, addSpecialTokens: false).0
    }
    func reply(_ text: String) -> [Int32] {
      tokens(text) + [ScriptedDeepSeekGenerator.endOfSentenceToken]
    }
    let page = try XCTUnwrap(textTokens(" page").first)
    let prefix =
      [DeepSeekAgent.userToken] + textTokens("Hello") + [128_804]
      + Array(
        repeating: page, count: DeepSeekAgent.contextCheckpointCompactionTokenThreshold - 4_096)
      + [ScriptedDeepSeekGenerator.endOfSentenceToken]
    let environment = ProjectEnvironment(projectPath: directory.path)
    // Where the turn's reply starts, from a short reply to the same ask.
    let probe = ScriptedDeepSeekGenerator.Recorder()
    probe.replies = [reply("Hi.")]
    _ = makeAgent(generating: [], recorder: probe, prefix: prefix).ask(
      "Make the landing page.", isMemoryEnabled: false, threadId: 63, environment: environment
    ) { _, _ in .continue }
    let replyStart = try XCTUnwrap(probe.reachedContextLengths.first) - reply("Hi.").count
    // A write that closes on the very step that reaches the stop.
    let recorder = ScriptedDeepSeekGenerator.Recorder()
    recorder.stepTokenCount = 512
    let head = tokens(
      """
      <｜DSML｜tool_calls>
      <｜DSML｜invoke name="write">
      <｜DSML｜parameter name="path" string="true">index.html</｜DSML｜parameter>
      <｜DSML｜parameter name="content" string="true">
      """)
    let tail = tokens(
      """
      </｜DSML｜parameter>
      </｜DSML｜invoke>
      </｜DSML｜tool_calls>
      """)
    let stepCount = (DeepSeekAgent.maximumTokenLengthToStop - replyStart + 511) / 512
    let write =
      head + Array(repeating: page, count: stepCount * 512 - head.count - tail.count) + tail
    recorder.replies = [write, reply("Summary."), reply("Continuing."), reply("Done.")]
    let result = makeAgent(generating: [], recorder: recorder, prefix: prefix).ask(
      "Make the landing page.", isMemoryEnabled: false, threadId: 64, environment: environment
    ) { _, _ in .continue }

    // The whole call came out, and the turn compacts without running it.
    XCTAssertEqual(recorder.reachedContextLengths.first, replyStart + write.count)
    XCTAssertGreaterThanOrEqual(replyStart + write.count, DeepSeekAgent.maximumTokenLengthToStop)
    XCTAssertEqual(recorder.reachedContextLengths.count, 4)
    XCTAssertTrue(result.compacted)
    XCTAssertTrue(result.toolCallHistory.isEmpty)
    XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "Done.")
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("index.html").path))
  }

  func testToolResultsPastTheBudgetBecomePreviewsThenNotes() throws {
    typealias Agent = DeepSeek4CodeAgent<DeepSeek4_1TextGenerator>
    let tokenizer = DeepSeek4_1TextGenerator.safeTokenizer
    let output = (1...500).map {
      "line \($0): a paper laptop unfolds from an open book beside a folder and a printout"
    }.joined(separator: "\n")
    let environment = ProjectEnvironment(projectPath: directory.path)
    // Room for one preview, which takes about 1,100 tokens, and not for a second.
    let (tokens, spans) = Agent.toolResultTokens(
      for: [
        ToolCall(id: 0, request: .init(function: "bash", parameters: [:])),
        ToolCall(id: 1, request: .init(function: "bash", parameters: [:])),
      ],
      responses: [0: ToolResponse(text: output), 1: ToolResponse(text: output)],
      tokenBudget: 1_500, tokenizer: tokenizer, environment: environment)
    XCTAssertTrue(spans.isEmpty)
    XCTAssertLessThanOrEqual(tokens.count, 1_500)
    let text = tokenizer.decode(tokens)
    XCTAssertEqual(text.components(separatedBy: "<tool_result>").count, 3)
    XCTAssertEqual(text.components(separatedBy: "Full tool response saved at").count, 2)
    // The note keeps where the result is, and doesn't ask for a call that already ran.
    let path = try XCTUnwrap(environment.saveToolResponse(output))
    XCTAssertTrue(
      text.hasSuffix(
        "</tool_result>\n\n<tool_result>The call ran, but its result doesn't fit in the context. Its text is saved at \(path).</tool_result>"
      ))

    // A read's preview says how to read less, and saves nothing.
    let read = Agent.toolResultTokens(
      for: [
        ToolCall(
          id: 0,
          request: .init(
            function: "read", parameters: ["path": .init(string: true, value: "notes.txt")]))
      ],
      responses: [0: ToolResponse(text: output)], tokenBudget: 1_500, tokenizer: tokenizer,
      environment: environment)
    XCTAssertLessThanOrEqual(read.tokens.count, 1_500)
    let readText = tokenizer.decode(read.tokens)
    XCTAssertEqual(readText.components(separatedBy: "<tool_result>").count, 2)
    XCTAssertTrue(
      readText.contains(
        "Re-read \"notes.txt\" with whole=false, a smaller max_lines, and start_line=1."))
    XCTAssertFalse(readText.contains("saved at"))
  }

  func testToolResultsPastTheBudgetKeepShortOnesAndDropImages() throws {
    typealias Agent = DeepSeek4CodeAgent<DeepSeek4_1TextGenerator>
    let tokenizer = DeepSeek4_1TextGenerator.safeTokenizer
    let environment = ProjectEnvironment(projectPath: directory.path)
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let png = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    let digest = try EmbedsFileStore(projectPath: directory.path).insert(data: png as Data)
    let calls = [
      ToolCall(id: 0, request: .init(function: "bash", parameters: [:])),
      ToolCall(id: 1, request: .init(function: "view", parameters: [:])),
    ]
    let responses: [Int32: ToolResponse] = [
      0: ToolResponse(text: "OK"),
      1: ToolResponse([.text("Image from a.png:"), .imageDigest(digest)]),
    ]
    // With room, the image is in its result.
    let whole = Agent.toolResultTokens(
      for: calls, responses: responses, tokenBudget: .max, tokenizer: tokenizer,
      environment: environment)
    XCTAssertEqual(whole.embedSpans.count, 1)
    // A token short of room for the image, its result is the note: a preview would drop the image
    // and say the whole result is saved.
    let (tokens, spans) = Agent.toolResultTokens(
      for: calls, responses: responses, tokenBudget: whole.tokens.count - 1, tokenizer: tokenizer,
      environment: environment)
    XCTAssertTrue(spans.isEmpty)
    let path = try XCTUnwrap(environment.saveToolResponse("Image from a.png:"))
    XCTAssertEqual(
      tokenizer.decode(tokens),
      "<tool_result>OK</tool_result>\n\n<tool_result>The call ran, but its result doesn't fit in the context. Its text is saved at \(path).</tool_result>"
    )
    // With no room left, a result shorter than the note keeps its output, and the note doesn't
    // take the room to say where the text is.
    XCTAssertEqual(
      tokenizer.decode(
        Agent.toolResultTokens(
          for: calls, responses: responses, tokenBudget: 0, tokenizer: tokenizer,
          environment: environment
        ).tokens),
      "<tool_result>OK</tool_result>\n\n<tool_result>The call ran, but its result doesn't fit in the context.</tool_result>"
    )
  }

  func testManyToolResultsStayWithinTheBudget() throws {
    typealias Agent = DeepSeek4CodeAgent<DeepSeek4_1TextGenerator>
    let tokenizer = DeepSeek4_1TextGenerator.safeTokenizer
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
      Agent.toolResultTokens(
        for: Array(calls[first...]), responses: responses, tokenBudget: tokenBudget,
        tokenizer: tokenizer,
        environment: environment
      ).tokens
    }
    // Room for a note per call and little more: every call keeps a block, and they all fit.
    let tokens = results(from: 0, tokenBudget: 3_000)
    XCTAssertLessThanOrEqual(tokens.count, 3_000)
    let text = tokenizer.decode(tokens)
    XCTAssertEqual(text.components(separatedBy: "<tool_result>").count, 122)
    XCTAssertTrue(
      text.contains(
        "<tool_result>commit 1: 3 files changed, 41 insertions(+), 7 deletions(-), and the tests pass</tool_result>"
      ))
    XCTAssertTrue(
      text.hasSuffix(
        "<tool_result>The call ran, but its result doesn't fit in the context.</tool_result>"))
    // With no room at all, the short results are notes, and take less than they did.
    XCTAssertLessThan(
      results(from: 1, tokenBudget: 0).count, results(from: 1, tokenBudget: .max).count)
  }
}
