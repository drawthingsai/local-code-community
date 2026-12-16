import BashToolContext
import Foundation
import ProjectHistoryManager
import RemoteAPI
import SQLiteDflat
import UIKit
import WebSearch

final class RemoteChatProvider {
  var bashToolContext = BashToolContext()

  struct StatusRequest {
    var identifier: UUID
    var request: RemoteRequestCancellable
  }

  private struct Environment: Equatable {
    var profile: RemoteProviderProfile
    var workspacePath: String
    var webSearchProvider: WebSearchProvider
    var isMemoryEnabled: Bool
    var systemPromptContext: RemoteSystemPromptContext
  }

  private struct ProviderKey: Equatable {
    let endpoint: RemoteProviderEndpoint
    let authenticationKind: RemoteAuthenticationKind
    let credentialIdentifier: String
    let fallbackLimits: RemoteModelLimits

    init(_ profile: RemoteProviderProfile) {
      endpoint = profile.endpoint
      authenticationKind = profile.authorization.kind
      credentialIdentifier = profile.credentialIdentifier
      fallbackLimits = profile.fallbackLimits
    }
  }

  private final class Conversation {
    var bashUserInteraction = BashUserInteraction()
    var agent: RemoteAgent?
    var makeMemoryReview: ((RemoteAgent) throws -> RemoteMemoryReview)?
    var memoryReview: RemoteMemoryReview? {
      didSet { activity.update(isActive: isActive, progress: latestProgress) }
    }
    var supportsImageInput = false
    var environment: Environment?
    var forceHistoryCheckpoint = false
    var preparationIdentifier: UUID?
    var preparationCompletion: ((Result<Void, Error>) -> Void)?
    var isSending = false {
      didSet { activity.update(isActive: isActive, progress: latestProgress) }
    }
    var didRequestCancellation = false
    var latestProgress: RemoteAgentProgress? {
      didSet { activity.update(isActive: isActive, progress: latestProgress) }
    }
    private let activity = RemoteAgentActivity()
    var metrics: RemoteAgentMetrics?
    var cachedStatus: RemoteAgentStatus?
    var statusRequestIdentifier = 0

    var isActive: Bool {
      isSending || agent?.isRunning == true || latestProgress != nil || memoryReview != nil
    }
  }

  private final class LimitsLoad {
    let key: ProviderKey
    var request: RemoteRequestCancellable?
    var completions = [(Result<RemoteModelLimits, RemoteModelMetadataError>) -> Void]()

    init(key: ProviderKey) {
      self.key = key
    }
  }

  private static let transcriptQueue = DispatchQueue(
    label: "com.liuliu.local-code.remote-chat-transcript", qos: .utility)

  let provider: RemoteProvider
  lazy var openRouterKeyStatusClient = OpenRouterKeyStatusClient(
    baseURL: RemoteProvider.openRouter.defaultBaseURL!)
  var statusRequest: StatusRequest?
  var statusDidChange: ((ProjectThreadIdentifier, RemoteAgentStatus?) -> Void)?

  private let workspace: SQLiteWorkspace
  private let metadataClient = RemoteModelMetadataClient()
  private var conversations = [ProjectThreadIdentifier: Conversation]()
  private var limitsLoad: LimitsLoad?
  private var cachedLimits: (key: ProviderKey, limits: RemoteModelLimits)?
  // A lowered context window is not shared: it stays with the conversation whose server stated it.
  private var calibration: (key: ProviderKey, tokenPerByte: Double?)?

  var profile: RemoteProviderProfile? {
    provider.profile(in: workspace)
  }

  var modelLabel: (name: String, image: UIImage) {
    // Sign-out keeps the model preference, but the button represents the provider alone.
    guard let profile else { return (provider.title, provider.icon) }
    return (profile.title, provider.modelImage(for: profile.model))
  }

  init(provider: RemoteProvider, workspace: SQLiteWorkspace) {
    self.provider = provider
    self.workspace = workspace
  }

  deinit {
    statusRequest?.request.cancel()
    unload()
  }

  func prepare(
    _ id: ProjectThreadIdentifier, profile: RemoteProviderProfile, workspacePath: String,
    webSearchProvider: WebSearchProvider, state: RemoteAgentState,
    forceHistoryCheckpoint: Bool, forSending: Bool = false,
    completion: @escaping (Result<Void, Error>) -> Void = { _ in }
  ) {
    let projectURL = URL(fileURLWithPath: id.projectPath, isDirectory: true)
    let isMemoryEnabled = workspace.dictionary["is_memory_enabled", Bool.self] ?? true
    let environment = Environment(
      profile: profile,
      workspacePath: URL(fileURLWithPath: workspacePath).standardizedFileURL.path,
      webSearchProvider: webSearchProvider, isMemoryEnabled: isMemoryEnabled,
      systemPromptContext: RemoteSystemPromptContext(
        skillCatalog: SkillCatalog.find(
          roots: SkillCatalog.roots(
            builtInSkillsURL: Resources.resourceURL?.appendingPathComponent("Skills"),
            projectURL: projectURL, workspaceURL: URL(fileURLWithPath: workspacePath))),
        projectContext: ProjectContext.load(projectURL: projectURL),
        environmentContext: EnvironmentContext(
          model: profile.model, provider: provider.rawValue,
          pythonLibraryURL: Bundle.main.resourceURL?.appendingPathComponent(
            "Library", isDirectory: true))))
    let conversation = conversations[id] ?? Conversation()
    conversations[id] = conversation
    guard conversation.memoryReview == nil else {
      completion(.failure(RemoteChatError.alreadyRunning))
      return
    }
    if let agent = conversation.agent, conversation.environment == environment,
      agent.isRunning || conversation.latestProgress != nil
        || agent.state.transcript == state.transcript
    {
      conversation.forceHistoryCheckpoint =
        conversation.forceHistoryCheckpoint || forceHistoryCheckpoint
      conversation.isSending = conversation.isSending || forSending
      refreshStatus(for: id, conversation: conversation)
      completion(.success(()))
      return
    }
    guard conversation.agent?.isRunning != true && conversation.latestProgress == nil else {
      completion(.failure(RemoteChatError.alreadyRunning))
      return
    }
    cancelPreparation(conversation)
    if let agent = conversation.agent, let previousEnvironment = conversation.environment {
      captureCalibration(from: agent, profile: previousEnvironment.profile)
    }
    discardAgent(for: id, conversation: conversation)

    let identifier = UUID()
    conversation.preparationIdentifier = identifier
    conversation.preparationCompletion = completion
    conversation.isSending = forSending
    loadLimits(profile: profile) { [weak self, weak conversation] result in
      guard let self, let conversation,
        self.conversations[id] === conversation,
        conversation.preparationIdentifier == identifier
      else { return }
      conversation.preparationIdentifier = nil
      conversation.preparationCompletion = nil
      switch result {
      case .success(let limits):
        do {
          try self.createAgent(
            for: id, conversation: conversation, environment: environment, state: state,
            limits: limits, forceHistoryCheckpoint: forceHistoryCheckpoint)
          completion(.success(()))
        } catch {
          conversation.isSending = false
          completion(.failure(error))
        }
      case .failure(let error):
        conversation.isSending = false
        self.refreshStatus(for: id, conversation: conversation)
        completion(.failure(error))
      }
    }
  }

  /// Images go to providers that accept them; the prompt still links them for the others.
  /// `changedFilesScanner` finishes before the conversation stops being active, so the reply that
  /// lists its files is saved before anything else sees the conversation idle.
  func send(
    _ prompt: String, images: [RemoteImage] = [], in id: ProjectThreadIdentifier,
    bashUserInteraction: BashUserInteraction, changedFilesScanner: ChangedFilesScanner,
    progress: @escaping (RemoteAgentProgress) -> Void,
    completion: @escaping (
      Result<RemoteAgentCompletion, RemoteChatError>,
      Result<(plaintext: String, compacted: Bool), Error>,
      _ wasCancelled: Bool
    ) -> Void
  ) {
    guard let conversation = conversations[id], let agent = conversation.agent,
      let environment = conversation.environment
    else {
      conversations[id]?.isSending = false
      completion(.failure(.sessionUnavailable), .failure(RemoteChatError.sessionUnavailable), false)
      return
    }
    guard conversation.memoryReview == nil else {
      completion(.failure(.alreadyRunning), .failure(RemoteChatError.alreadyRunning), false)
      return
    }
    conversation.bashUserInteraction = bashUserInteraction
    let transcript = agent.state.transcript
    let forceHistoryCheckpoint = conversation.forceHistoryCheckpoint
    conversation.isSending = true
    conversation.didRequestCancellation = false
    conversation.metrics = nil
    conversation.latestProgress = RemoteAgentProgress(
      text: "", streamingToolCalls: [], tools: [])
    agent.send(
      environment.systemPromptContext.skillCatalog.prompt(for: prompt),
      images: conversation.supportsImageInput ? images : [],
      progress: { [weak self, weak conversation, weak agent] value in
        DispatchQueue.main.async {
          guard let self, let conversation, let agent,
            self.conversations[id] === conversation, conversation.agent === agent
          else { return }
          conversation.latestProgress = value
          conversation.metrics = value.metrics
          progress(value)
        }
      },
      completion: { [weak self, weak conversation, weak agent] result in
        guard let agent else { return }
        Self.transcriptQueue.async {
          let transcriptLog = Result {
            let remainsIncremental =
              !forceHistoryCheckpoint && agent.state.transcript.starts(with: transcript)
            let entries =
              remainsIncremental
              ? Array(agent.state.transcript.dropFirst(transcript.count))
              : agent.state.transcript
            return (
              plaintext: try RemoteTranscriptCodec.encode(entries),
              compacted: !remainsIncremental
            )
          }
          // Each scan runs on its own, so a slow project holds up no other conversation's reply.
          DispatchQueue.global(qos: .userInitiated).async {
            changedFilesScanner.finish()
            DispatchQueue.main.async {
              guard let self, let conversation,
                self.conversations[id] === conversation, conversation.agent === agent
              else { return }
              conversation.latestProgress = nil
              conversation.isSending = false
              if case .success(let value) = result {
                conversation.metrics = value.metrics
              }
              if case .success = transcriptLog {
                conversation.forceHistoryCheckpoint = false
              }
              self.captureCalibration(from: agent, profile: conversation.environment?.profile)
              self.refreshStatus(for: id, conversation: conversation)
              // Stop may arrive after generation finishes while transcript encoding is still
              // running.
              completion(result, transcriptLog, conversation.didRequestCancellation)
            }
          }
        }
      })
  }

  func isReviewingMemory(_ id: ProjectThreadIdentifier) -> Bool {
    conversations[id]?.memoryReview != nil
  }

  func reviewMemory(
    in id: ProjectThreadIdentifier, progress: @escaping (RemoteAgentProgress) -> Void,
    completion: @escaping (_ finished: Bool, _ stopped: Bool) -> Void
  ) -> Bool {
    guard let conversation = conversations[id], !conversation.isActive,
      let agent = conversation.agent, let makeReview = conversation.makeMemoryReview,
      let review = try? makeReview(agent)
    else { return false }
    conversation.memoryReview = review
    conversation.didRequestCancellation = false
    review.agent.send(
      ProjectMemory.reviewPrompt,
      progress: { [weak self, weak conversation, weak review] value in
        DispatchQueue.main.async {
          guard let self, let conversation, let review, self.conversations[id] === conversation,
            conversation.memoryReview === review
          else { return }
          conversation.latestProgress = value
          progress(value)
        }
      },
      completion: { [weak self, weak conversation, weak review] result in
        DispatchQueue.main.async {
          guard let self, let conversation, let review, self.conversations[id] === conversation,
            conversation.memoryReview === review
          else { return }
          conversation.memoryReview = nil
          conversation.latestProgress = nil
          completion((try? result.get()) != nil, conversation.didRequestCancellation)
        }
      })
    return true
  }

  func isActive(_ id: ProjectThreadIdentifier) -> Bool {
    conversations[id]?.isActive == true
  }

  func latestProgress(for id: ProjectThreadIdentifier) -> RemoteAgentProgress? {
    conversations[id]?.latestProgress
  }

  func bashUserInteraction(for id: ProjectThreadIdentifier) -> BashUserInteraction? {
    conversations[id]?.bashUserInteraction
  }

  func status(for id: ProjectThreadIdentifier) -> RemoteAgentStatus? {
    conversations[id]?.cachedStatus
  }

  func metrics(for id: ProjectThreadIdentifier) -> RemoteAgentMetrics? {
    conversations[id]?.metrics
  }

  /// The conversations a turn runs in.
  var activeConversations: [ProjectThreadIdentifier] {
    conversations.filter { $0.value.isActive }.map(\.key)
  }

  func hasActiveConversations(projectPath: String? = nil) -> Bool {
    conversations.contains { id, conversation in
      (projectPath == nil || id.projectPath == projectPath)
        && conversation.isActive
    }
  }

  func cancel(_ id: ProjectThreadIdentifier) {
    guard let conversation = conversations[id] else { return }
    conversation.didRequestCancellation = true
    if let review = conversation.memoryReview {
      review.cancel()
    } else if conversation.preparationIdentifier != nil {
      cancelPreparation(conversation)
      refreshStatus(for: id, conversation: conversation)
    } else {
      conversation.agent?.cancel()
    }
  }

  /// Running conversations stay, to finish in the background.
  func removeIdleConversations(projectPath: String) {
    for (id, conversation) in conversations
    where id.projectPath == projectPath && !conversation.isActive {
      remove(id)
    }
  }

  func remove(_ id: ProjectThreadIdentifier) {
    guard let conversation = conversations[id] else { return }
    cancelPreparation(conversation)
    discardAgent(for: id, conversation: conversation)
    conversations[id] = nil
  }

  func unload() {
    cancelLimitsLoad()
    for id in Array(conversations.keys) {
      remove(id)
    }
    cachedLimits = nil
    calibration = nil
  }

  private func createAgent(
    for id: ProjectThreadIdentifier, conversation: Conversation, environment: Environment,
    state: RemoteAgentState, limits: RemoteModelLimits, forceHistoryCheckpoint: Bool
  ) throws {
    var state = state
    let key = ProviderKey(environment.profile)
    if calibration?.key == key {
      state.tokenPerByte = calibration?.tokenPerByte
    }
    let configuration = RemoteAgentConfiguration(
      contextWindowTokens: limits.contextWindowTokens,
      reservedOutputTokens: limits.maximumOutputTokens)
    let provider = try environment.profile.endpoint.makeChatProvider(
      authorization: environment.profile.authorization,
      maximumOutputTokens: configuration.reservedOutputTokens,
      reasoningEffort: environment.profile.reasoningEffort)
    let bridge = RemoteToolsBridge(
      projectPath: id.projectPath, workspacePath: environment.workspacePath,
      webSearchProvider: environment.webSearchProvider,
      isMemoryEnabled: environment.isMemoryEnabled,
      supportsImageInput: provider.supportsImageInput,
      bashToolContext: bashToolContext.with(
        projectURL: URL(fileURLWithPath: id.projectPath, isDirectory: true), threadId: id.threadId))
    let systemPromptTemplate = SystemPromptTemplate.load(
      projectURL: URL(fileURLWithPath: id.projectPath, isDirectory: true),
      model: environment.profile.model, template: remoteSystemPromptTemplate)
    // Keeping disk memory out of Environment equality lets prepare reuse the client's prefix.
    let renderPrompt = {
      environment.systemPromptContext.render(
        systemPromptTemplate,
        memoryContext: environment.isMemoryEnabled
          ? MemoryContext.load(projectPath: id.projectPath) : .empty)
    }
    let agent = RemoteAgent(
      provider: provider,
      systemPrompt: renderPrompt(),
      tools: bridge.tools,
      configuration: configuration, state: state, systemPromptAfterCompaction: renderPrompt,
      stateDidChange: { [weak self, weak conversation] in
        DispatchQueue.main.async {
          guard let self, let conversation,
            self.conversations[id] === conversation,
            let agent = conversation.agent
          else { return }
          self.captureCalibration(from: agent, profile: environment.profile)
          self.refreshStatus(for: id, conversation: conversation)
        }
      }
    ) { [weak conversation] call, progress, completion in
      guard let conversation else { return nil }
      return bridge.execute(
        call, bashUserInteraction: conversation.bashUserInteraction, progress: progress,
        completion: completion)
    }
    conversation.agent = agent
    if environment.isMemoryEnabled {
      let profile = environment.profile
      conversation.makeMemoryReview = { source in
        let client = try profile.endpoint.makeChatProvider(
          authorization: profile.authorization,
          maximumOutputTokens: configuration.reservedOutputTokens,
          reasoningEffort: profile.reasoningEffort)
        return RemoteMemoryReview(
          provider: client, systemPrompt: source.systemPrompt, configuration: configuration,
          state: source.state, bridge: bridge)
      }
    }
    conversation.supportsImageInput = provider.supportsImageInput
    conversation.environment = environment
    conversation.forceHistoryCheckpoint = forceHistoryCheckpoint
    captureCalibration(from: agent, profile: environment.profile)
    refreshStatus(for: id, conversation: conversation)
  }

  private func loadLimits(
    profile: RemoteProviderProfile,
    completion: @escaping (Result<RemoteModelLimits, RemoteModelMetadataError>) -> Void
  ) {
    let key = ProviderKey(profile)
    if cachedLimits?.key == key, let limits = cachedLimits?.limits {
      completion(.success(limits))
      return
    }
    if let limitsLoad, limitsLoad.key == key {
      limitsLoad.completions.append(completion)
      return
    }
    cancelLimitsLoad()
    let load = LimitsLoad(key: key)
    load.completions = [completion]
    limitsLoad = load
    load.request = metadataClient.fetch(
      endpoint: profile.endpoint, authorization: profile.authorization,
      fallbackLimits: profile.fallbackLimits
    ) { [weak self, weak load] result in
      DispatchQueue.main.async {
        guard let self, let load, self.limitsLoad === load else { return }
        self.limitsLoad = nil
        if case .success(let limits) = result {
          self.cachedLimits = (key, limits)
        }
        let completions = load.completions
        load.completions.removeAll()
        completions.forEach { $0(result) }
      }
    }
  }

  private func cancelLimitsLoad() {
    guard let load = limitsLoad else { return }
    limitsLoad = nil
    load.request?.cancel()
    let completions = load.completions
    load.completions.removeAll()
    completions.forEach { $0(.failure(.cancelled)) }
  }

  private func cancelPreparation(_ conversation: Conversation) {
    guard conversation.preparationIdentifier != nil else { return }
    conversation.preparationIdentifier = nil
    conversation.isSending = false
    let completion = conversation.preparationCompletion
    conversation.preparationCompletion = nil
    completion?(.failure(RemoteModelMetadataError.cancelled))
  }

  private func discardAgent(for id: ProjectThreadIdentifier, conversation: Conversation) {
    let agent = conversation.agent
    conversation.agent = nil
    conversation.makeMemoryReview = nil
    conversation.memoryReview?.cancel()
    conversation.memoryReview = nil
    conversation.environment = nil
    conversation.forceHistoryCheckpoint = false
    conversation.isSending = false
    conversation.latestProgress = nil
    conversation.metrics = nil
    conversation.statusRequestIdentifier += 1
    conversation.cachedStatus = nil
    statusDidChange?(id, nil)
    agent?.cancel()
  }

  private func captureCalibration(from agent: RemoteAgent, profile: RemoteProviderProfile?) {
    guard let profile else { return }
    calibration = (ProviderKey(profile), agent.state.tokenPerByte)
  }

  private func refreshStatus(for id: ProjectThreadIdentifier, conversation: Conversation) {
    conversation.statusRequestIdentifier += 1
    let identifier = conversation.statusRequestIdentifier
    guard let agent = conversation.agent else {
      conversation.cachedStatus = nil
      statusDidChange?(id, nil)
      return
    }
    agent.status { [weak self, weak conversation, weak agent] status in
      DispatchQueue.main.async {
        guard let self, let conversation, let agent,
          self.conversations[id] === conversation, conversation.agent === agent,
          conversation.statusRequestIdentifier == identifier
        else { return }
        conversation.cachedStatus = status
        self.statusDidChange?(id, status)
      }
    }
  }
}
