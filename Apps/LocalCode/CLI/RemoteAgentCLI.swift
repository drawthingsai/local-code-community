import ArgumentParser
import BashToolContext
import Foundation
import RemoteAPI
import WebSearch

extension RemoteProvider: @retroactive ExpressibleByArgument {}
extension RemoteAPIFormat: @retroactive ExpressibleByArgument {}
extension RemoteReasoningEffort: @retroactive ExpressibleByArgument {}

struct RemoteAgentCLI: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "remote-agent",
    abstract: "Run the Cloud agent with Local Code tools and context compaction.")

  @Option(help: "Remote provider: localcode, openai, openai-compatible, openrouter, or anthropic.")
  var provider: RemoteProvider

  @Option(help: "Remote model identifier.")
  var model: String

  @Option(help: "API base URL. Defaults to the selected provider's public endpoint.")
  var baseURL: String?

  @Option(
    help: "API an openai-compatible server supports: chat-completions, responses, or messages.")
  var apiFormat: RemoteAPIFormat = .chatCompletions

  @Option(help: "Environment variable containing the API key.")
  var apiKeyEnvironment: String?

  @Flag(help: "Connect to an OpenAI-compatible server without sending an API key.")
  var noAuth = false

  @Option(
    help:
      "Image file to attach (PNG, JPEG, WebP, GIF). Repeat for multiple images."
  )
  var image: [String] = []

  @OptionGroup var options: AgentCLIOptions

  @Flag(help: "Inject the project's memory into the turn.")
  var memory = false

  @Flag(
    help: "Run a separate memory review after the turn. This uses additional provider requests.")
  var memoryReview = false

  @Option(help: "Reasoning effort: low, medium, high, or max.")
  var reasoningEffort: RemoteReasoningEffort = .high

  @Option(help: "Override the context-window size reported by the provider.")
  var contextWindowTokens: Int?

  @Option(help: "Override the maximum output tokens reported by the provider.")
  var maximumOutputTokens: Int?

  @Option(
    help:
      "Fraction of the input room (the context window less the reserved output) that triggers compaction."
  )
  var compactionThreshold = RemoteAgentConfiguration.defaultCompactionThreshold

  @Option(help: "Target fraction of the remote model context used after compaction.")
  var compactionTarget = RemoteAgentConfiguration.defaultCompactionTarget

  mutating func validate() throws {
    if let contextWindowTokens, contextWindowTokens < 4_096 {
      throw ValidationError("--context-window-tokens must be at least 4096.")
    }
    if let maximumOutputTokens, maximumOutputTokens <= 0 {
      throw ValidationError("--maximum-output-tokens must be greater than zero.")
    }
    guard
      (RemoteAgentConfiguration
        .minimumCompactionThreshold...RemoteAgentConfiguration.maximumCompactionThreshold).contains(
          compactionThreshold)
    else {
      throw ValidationError("--compaction-threshold must be between 0.35 and 0.9.")
    }
    guard compactionTarget >= RemoteAgentConfiguration.minimumCompactionTarget,
      compactionTarget
        <= compactionThreshold - RemoteAgentConfiguration.compactionTargetMargin
    else {
      throw ValidationError(
        "--compaction-target must be at least 0.15 and at least 0.05 below the threshold.")
    }
  }

  mutating func run() async throws {
    try await run(sessionConfiguration: .ephemeral)
  }

  mutating func run(sessionConfiguration: URLSessionConfiguration) async throws {
    let userMessage = try options.readPrompt()
    let images = try image.map {
      try RemoteImage(attachmentContentsOf: AgentCLIOptions.fileURL($0))
    }
    let directories = try options.directories()
    let projectURL = directories.project
    let configuredWebSearchProvider = try options.configuredWebSearchProvider()

    let endpointBaseURL: URL?
    if let baseURL {
      guard let url = URL(string: baseURL) else {
        throw ValidationError("Invalid API base URL: \(baseURL)")
      }
      endpointBaseURL = url
    } else {
      endpointBaseURL = nil
    }
    guard apiFormat == .chatCompletions || provider == .openAICompatible else {
      throw ValidationError("--api-format requires openai-compatible.")
    }
    let endpoint = try RemoteProviderEndpoint(
      provider: provider, baseURL: endpointBaseURL, model: model, apiFormat: apiFormat)
    let authorization = try authorization(endpoint: endpoint)
    let restored = try options.resume.map {
      try JSONDecoder().decode(
        RemoteAgentResumeRecord.self, from: Data(contentsOf: AgentCLIOptions.fileURL($0)))
    }
    if let restored {
      guard restored.provider == provider.rawValue, restored.model == endpoint.model,
        restored.baseURL == endpoint.baseURL.absoluteString,
        AgentCLIOptions.fileURL(restored.project) == projectURL
      else {
        throw ValidationError(
          "The saved conversation uses a different provider, model, endpoint, or project.")
      }
    }
    let discoveredLimits: RemoteModelLimits?
    if contextWindowTokens == nil || maximumOutputTokens == nil {
      discoveredLimits = try await modelLimits(
        endpoint: endpoint, authorization: authorization, sessionConfiguration: sessionConfiguration
      )
    } else {
      discoveredLimits = nil
    }
    guard
      let contextTokens = contextWindowTokens ?? discoveredLimits?.contextWindowTokens,
      let requestedOutputTokens = maximumOutputTokens ?? discoveredLimits?.maximumOutputTokens
    else {
      throw RemoteModelMetadataError.limitsUnavailable
    }
    if let maximumOutputTokens, maximumOutputTokens > contextTokens / 3 {
      throw ValidationError(
        "--maximum-output-tokens must be no more than one third of the context window.")
    }
    let configuration = RemoteAgentConfiguration(
      contextWindowTokens: contextTokens, reservedOutputTokens: requestedOutputTokens,
      compactionThreshold: compactionThreshold, compactionTarget: compactionTarget)
    // The target is a share of the context window and the threshold a share of the input room,
    // so the model's limits decide how high the target can go.
    guard configuration.compactionTarget == compactionTarget else {
      throw ValidationError(
        "--compaction-target must be at most "
          + String(format: "%.3f", (configuration.compactionTarget * 1_000).rounded(.down) / 1_000)
          + " for this model's limits and --compaction-threshold.")
    }
    let underlyingProvider = try endpoint.makeChatProvider(
      authorization: authorization, maximumOutputTokens: configuration.reservedOutputTokens,
      reasoningEffort: reasoningEffort, sessionConfiguration: sessionConfiguration)

    guard images.isEmpty || underlyingProvider.supportsImageInput else {
      throw RemoteChatError.imageInputUnsupported
    }
    let pythonHome = try configureEmbeddedCommandEnvironment()
    let catalog = SkillCatalog.find(
      roots: SkillCatalog.roots(
        builtInSkillsURL: Resources.resourceURL?.appendingPathComponent("Skills"),
        projectURL: projectURL, workspaceURL: directories.workspace))
    let template = SystemPromptTemplate.load(
      projectURL: projectURL, model: endpoint.model, template: remoteSystemPromptTemplate)
    let context = EnvironmentContext(
      model: endpoint.model, provider: provider.rawValue,
      pythonLibraryURL: pythonHome)
    let measuredProvider = MeasuredRemoteProvider(underlyingProvider)
    let bashUserInteraction = BashUserInteraction()
    let bridge = RemoteToolsBridge(
      projectPath: projectURL.path, workspacePath: directories.workspace.path,
      webSearchProvider: configuredWebSearchProvider,
      supportsImageInput: underlyingProvider.supportsImageInput)
    let promptContext = RemoteSystemPromptContext(
      skillCatalog: catalog, projectContext: ProjectContext.load(projectURL: projectURL),
      environmentContext: context)
    let renderPrompt = { [memory] in
      promptContext.render(
        template, memoryContext: memory ? .load(projectPath: projectURL.path) : .empty)
    }
    let agent = RemoteAgent(
      provider: measuredProvider, systemPrompt: renderPrompt(),
      tools: bridge.tools, configuration: configuration,
      state: restored?.state.agentState ?? RemoteAgentState(),
      systemPromptAfterCompaction: renderPrompt
    ) { call, progress, completion in
      bridge.execute(
        call, bashUserInteraction: bashUserInteraction, progress: progress, completion: completion)
    }

    let trace = options.trace
    // Keep signals covered while saving the turn and handing off to the review.
    let interrupt = AgentCLIInterrupt()
    func send(
      _ prompt: String, images: [RemoteImage], to agent: RemoteAgent, cancel: @escaping () -> Void
    ) async -> Result<RemoteAgentCompletion, RemoteChatError> {
      interrupt.setHandler(cancel)
      guard interrupt.signalNumber == nil else { return .failure(.cancelled) }
      let tracer = trace ? RemoteAgentTrace() : nil
      let result = await withCheckedContinuation {
        (continuation: CheckedContinuation<Result<RemoteAgentCompletion, RemoteChatError>, Never>)
        in
        agent.send(
          prompt, images: images, progress: { tracer?.consume($0) },
          completion: { continuation.resume(returning: $0) })
        // Recheck in case the signal arrived before send made the generation active.
        if interrupt.signalNumber != nil { cancel() }
      }
      tracer?.finish()
      return result
    }
    let startedAt = Date()
    let result = await send(
      catalog.prompt(for: userMessage), images: images, to: agent, cancel: agent.cancel)
    let finalText: String
    let runError: RemoteChatError?
    switch result {
    case .success(let completion):
      finalText = completion.text
      runError = nil
    case .failure(let error):
      finalText = ""
      runError = error
    }
    let requests = measuredProvider.records
    let state = agent.state
    try options.writeResult(
      RemoteAgentRunOutput(
        provider: provider.rawValue, model: endpoint.model,
        baseURL: endpoint.baseURL.absoluteString,
        project: projectURL.path, startedAt: startedAt,
        durationMilliseconds: Date().timeIntervalSince(startedAt) * 1_000,
        finalText: finalText, error: runError?.localizedDescription,
        requests: requests, state: state))
    if let signal = interrupt.signalNumber { throw ExitCode(128 + signal) }
    if let runError {
      throw runError
    }
    print(finalText)
    guard memoryReview else { return }
    FileHandle.standardError.write(Data("\n[memory review]\n".utf8))
    let reviewProvider = MeasuredRemoteProvider(
      try endpoint.makeChatProvider(
        authorization: authorization, maximumOutputTokens: configuration.reservedOutputTokens,
        reasoningEffort: reasoningEffort, sessionConfiguration: sessionConfiguration))
    let review = RemoteMemoryReview(
      provider: reviewProvider,
      systemPrompt: memory
        ? agent.systemPrompt
        : promptContext.render(template, memoryContext: .load(projectPath: projectURL.path)),
      configuration: configuration, state: state, bridge: bridge)
    let reviewResult = await send(
      ProjectMemory.reviewPrompt, images: [], to: review.agent, cancel: review.cancel)
    if let signal = interrupt.signalNumber { throw ExitCode(128 + signal) }
    let report = try reviewResult.get()
    if let resultJSON = options.resultJSON {
      var reviewOptions = options
      reviewOptions.resultJSON =
        (resultJSON.hasSuffix(".json") ? String(resultJSON.dropLast(5)) : resultJSON)
        + ".review.json"
      let suffix = review.agent.state.transcript.dropFirst(state.transcript.count)
      try reviewOptions.writeResult(
        RemoteAgentReviewOutput(
          finalText: report.text, toolCalls: suffix.flatMap(\.toolCalls),
          toolResults: suffix.flatMap(\.toolResults), requests: reviewProvider.records))
    }
    if let signal = interrupt.signalNumber { throw ExitCode(128 + signal) }
    print("\n[memory review]\n" + report.text)
  }

  func authorization(
    endpoint: RemoteProviderEndpoint,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    readCredential: (String, RemoteProvider) throws -> RemoteStoredCredential? =
      RemoteCredentialStore.readCredential
  ) throws -> any RemoteAuthorizationProviding {
    if noAuth {
      guard provider == .openAICompatible, apiKeyEnvironment == nil else {
        throw ValidationError(
          "--no-auth requires openai-compatible and cannot be combined with --api-key-environment.")
      }
      return RemoteUnauthenticatedAuthorization()
    }
    let environmentName = apiKeyEnvironment ?? provider.defaultAPIKeyEnvironment
    if provider != .openAI,
      // Do not send an ambient OpenAI credential to a user-configured third-party server.
      provider != .openAICompatible || RemoteProvider.isOpenAIAPIHost(endpoint.baseURL)
        || apiKeyEnvironment != nil,
      let apiKey = environment[environmentName]?
        .trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty
    {
      return RemoteAPIKeyAuthorization(apiKey: apiKey)
    }
    // An explicitly selected key variable must not silently switch accounts.
    if apiKeyEnvironment == nil,
      let credential = try readCredential(endpoint.baseURL.absoluteString, provider)
    {
      return RemoteCredentialAuthorizer(
        provider: provider, account: endpoint.baseURL.absoluteString, credential: credential)
    }
    if provider == .openAI {
      throw ValidationError("Run LocalCodeCLI auth login --provider openai to sign in.")
    }
    if provider == .openAICompatible {
      throw ValidationError(
        "Select the API key with --api-key-environment \(environmentName), run LocalCodeCLI auth login --provider openai-compatible, or use --no-auth for a server without authentication."
      )
    }
    throw ValidationError(
      "Set \(environmentName) to the remote provider API key or run LocalCodeCLI auth login --provider \(provider.rawValue)."
    )
  }

  private func modelLimits(
    endpoint: RemoteProviderEndpoint, authorization: any RemoteAuthorizationProviding,
    sessionConfiguration: URLSessionConfiguration
  ) async throws -> RemoteModelLimits {
    let client = RemoteModelMetadataClient(sessionConfiguration: sessionConfiguration)
    return try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<RemoteModelLimits, Error>) in
      _ = client.fetch(
        endpoint: endpoint, authorization: authorization
      ) { result in
        switch result {
        case .success(let limits):
          continuation.resume(returning: limits)
        case .failure(let error):
          continuation.resume(throwing: error)
        }
      }
    }
  }

}

private struct RemoteAgentReviewOutput: Encodable {
  var finalText: String
  var toolCalls: [RemoteToolCall]
  var toolResults: [RemoteToolResult]
  var requests: [MeasuredRemoteProvider.Record]
}

private struct RemoteAgentRunOutput: Encodable {
  var provider: String
  var model: String
  var baseURL: String
  var project: String
  var startedAt: Date
  var durationMilliseconds: Double
  var finalText: String
  var error: String?
  var requests: [MeasuredRemoteProvider.Record]
  var state: RemoteAgentState
}

private final class MeasuredRemoteProvider: RemoteChatProviding {
  struct Record: Encodable {
    var index: Int
    var durationMilliseconds: Double
    var usage: RemoteUsage?
    var error: String?
  }

  private let provider: RemoteChatProviding
  private let lock = NSLock()
  private var nextIndex = 0
  private var storedRecords = [Record]()

  init(_ provider: RemoteChatProviding) {
    self.provider = provider
  }

  var modelIdentity: RemoteModelIdentity { provider.modelIdentity }
  var supportsImageInput: Bool { provider.supportsImageInput }

  var records: [Record] {
    lock.lock()
    defer { lock.unlock() }
    return storedRecords.sorted { $0.index < $1.index }
  }

  func streamChat(
    messages: [RemoteTranscriptEntry], tools: [RemoteFunctionTool],
    progress: @escaping (RemoteStreamProgress) -> Void,
    completion: @escaping (Result<RemoteCompletion, RemoteChatError>) -> Void
  ) -> RemoteRequestCancellable {
    lock.lock()
    let index = nextIndex
    nextIndex += 1
    lock.unlock()
    let startedAt = Date()
    return provider.streamChat(
      messages: messages, tools: tools, progress: progress
    ) { result in
      let record: Record
      switch result {
      case .success(let response):
        record = Record(
          index: index, durationMilliseconds: Date().timeIntervalSince(startedAt) * 1_000,
          usage: response.usage, error: nil)
      case .failure(let error):
        record = Record(
          index: index, durationMilliseconds: Date().timeIntervalSince(startedAt) * 1_000,
          usage: nil, error: error.localizedDescription)
      }
      self.lock.lock()
      self.storedRecords.append(record)
      self.lock.unlock()
      completion(result)
    }
  }
}

private final class RemoteAgentTrace {
  private let lock = NSLock()
  private var text = ""
  private var thinking = ""
  private var toolState = [String: Bool]()

  func consume(_ progress: RemoteAgentProgress) {
    lock.lock()
    defer { lock.unlock() }
    if progress.thinking != thinking {
      let addition: String
      if progress.thinking.isEmpty {
        addition = "\n"
      } else if !thinking.isEmpty, progress.thinking.hasPrefix(thinking) {
        addition = String(progress.thinking.dropFirst(thinking.count))
      } else {
        addition = "\n[thinking] \(progress.thinking)"
      }
      FileHandle.standardError.write(Data(addition.utf8))
      thinking = progress.thinking
    }
    if progress.text != text {
      let addition =
        progress.text.hasPrefix(text)
        ? String(progress.text.dropFirst(text.count))
        : "\n\(progress.text)"
      FileHandle.standardError.write(Data(addition.utf8))
      text = progress.text
    }
    for tool in progress.tools where toolState[tool.id] != tool.isCompleted {
      let marker = tool.isCompleted ? "completed" : "running"
      FileHandle.standardError.write(Data("\n[\(marker)] \(tool.subtitle)\n".utf8))
      toolState[tool.id] = tool.isCompleted
    }
  }

  func finish() {
    lock.lock()
    defer { lock.unlock() }
    if !text.isEmpty {
      FileHandle.standardError.write(Data("\n".utf8))
    }
  }
}

struct RemoteAgentResumeRecord: Decodable {
  struct State: Decodable {
    var transcript: [RemoteTranscriptEntry]
    var tokenPerByte: Double?
    var effectiveContextWindowTokens: Int?

    var agentState: RemoteAgentState {
      RemoteAgentState(
        transcript: transcript, tokenPerByte: tokenPerByte,
        effectiveContextWindowTokens: effectiveContextWindowTokens)
    }
  }
  var provider: String
  var model: String
  var baseURL: String
  var project: String
  var state: State
}
