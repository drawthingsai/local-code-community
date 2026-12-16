import BashToolContext
import Dispatch
import Foundation
import SQLiteDflat
import WebSearch
import os.lock

protocol AgentSchedulerDelegate: AnyObject {
  func agentScheduler(
    _ scheduler: AgentScheduler,
    didActiveThreadsChange activeThreads: [(
      projectPath: String, threadId: Int64, state: AgentScheduler.State
    )])
}

final class AgentScheduler {
  enum CompletionReason {
    case finished
    case stopped
  }

  enum State: Equatable {
    case active
    case hibernated
  }

  struct TurnSnapshot {
    let codeAgent: any CodeAgent
    let hasActiveTurn: Bool
    let isStopping: Bool
    let progress: (event: CodeAgentProgress, bashUserInteraction: BashUserInteraction)?
    let statistics: CodeAgentStatistics
  }

  // UI-facing methods are main-queue-only; `hibernateAll` and `isIdle` also support `queue`.
  // Cache cleanup, progress, and completion callbacks run on `queue`.
  private final class ProjectResources {
    let projectPath: String
    let projectWorkspace: SQLiteWorkspace
    var securityScopedProjectURL: URL?
    var shouldShutdownProjectWorkspace = true

    init(projectPath: String, projectWorkspace: SQLiteWorkspace) {
      self.projectPath = projectPath
      self.projectWorkspace = projectWorkspace
    }
  }

  private final class Entry {
    let codeAgent: any CodeAgent
    let identifier: ObjectIdentifier
    let threadId: Int64
    /// Nil for a detached turn, which no project or thread list knows about.
    let projectResources: ProjectResources?

    var projectPath: String? { projectResources?.projectPath }
    var projectWorkspace: SQLiteWorkspace? { projectResources?.projectWorkspace }

    var turn: Turn?
    var isWaitingForTools = false
    var mayBlockForTools = false
    var latestProgress: (event: CodeAgentProgress, bashUserInteraction: BashUserInteraction)?
    var latestStatistics: CodeAgentStatistics
    var hasSuspendedTurn = false
    var isCompleted = false
    var isHot: Bool
    var state = State.active
    var shouldHibernate = false

    init(
      codeAgent: any CodeAgent, threadId: Int64, projectResources: ProjectResources?,
      isHot: Bool
    ) {
      self.codeAgent = codeAgent
      identifier = ObjectIdentifier(codeAgent)
      self.threadId = threadId
      self.projectResources = projectResources
      self.isHot = isHot
      // Capture the initial statistics before the first turn hands the agent to the generation queue.
      latestStatistics = codeAgent.statistics
    }
  }

  private struct Turn {
    var prompt: String?
    var imagePaths: [String]
    let isMemoryEnabled: Bool
    let temporary: Bool
    let allowedTools: Set<ToolsRegistry.Tool>?
    let environment: any CodeAgentEnvironment
    let changedFilesScanner: ChangedFilesScanner?
    let progress: (CodeAgentProgress, CodeAgentStatistics) -> Void
    let completion: (CodeAgentResult, CompletionReason) -> Void
    var resultAtStop: CodeAgentResult?
    var didRequestPause = false
  }

  private struct PendingTurn {
    let identifier: ObjectIdentifier
    let turn: Turn
  }

  private let queue: DispatchQueue
  // Accessed only on the main queue.
  weak var delegate: AgentSchedulerDelegate?
  private(set) var file: String?
  /// Where the model's files are, `file` first. A model folder change can move any of them.
  private(set) var filePaths = [String]()
  // Retain the selected generator when its first turn is scheduled.
  var textGenerator: (any TextGenerator)?

  // Accessed from the main queue and `queue`; protected by `lock`.
  private var lock = os_unfair_lock()
  private var entries = [ObjectIdentifier: Entry]()
  private var projectResources = [ProjectResources]()
  private var pendingTurns = [PendingTurn]()
  private var activeTurnIdentifiers = Set<ObjectIdentifier>()
  private var foregroundIdentifier: ObjectIdentifier?
  private var stopRequests = Set<ObjectIdentifier>()
  private var isHibernateRequested = false
  private var hibernateCompletions = [(Result<Void, Swift.Error>) -> Void]()
  private var maximumHotCodeAgentCount: Int
  private var activity = AgentActivity.idle

  // Accessed only on `queue`.
  private var fifo = [Entry]()
  private var isInvokingAgent = false

  init(
    queue: DispatchQueue, maximumHotCodeAgentCount: Int = Int.max
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    precondition(maximumHotCodeAgentCount > 0)
    self.queue = queue
    self.maximumHotCodeAgentCount = maximumHotCodeAgentCount
  }

  deinit {
    AgentActivity.set(.idle, for: ObjectIdentifier(self))
    let textGenerator = textGenerator
    // Let the current stack unwind before releasing model storage on the generation queue.
    DispatchQueue.main.async { [queue] in
      queue.async {
        withExtendedLifetime(textGenerator) {}
      }
    }
  }

  func set(filePaths: [String], residentWeightsSize: UInt64, estimatedKVCacheSize: UInt64) {
    dispatchPrecondition(condition: .onQueue(.main))
    precondition(estimatedKVCacheSize > 0)
    os_unfair_lock_lock(&lock)
    precondition(entries.isEmpty && pendingTurns.isEmpty && activeTurnIdentifiers.isEmpty)
    self.filePaths = filePaths
    file = filePaths.first.map { URL(fileURLWithPath: $0).lastPathComponent }
    if maximumHotCodeAgentCount == Int.max {
      let physicalMemory = ProcessInfo.processInfo.physicalMemory
      let availableMemory =
        physicalMemory > residentWeightsSize ? physicalMemory - residentWeightsSize : 0
      maximumHotCodeAgentCount = max(
        1, Int(availableMemory / estimatedKVCacheSize) - 2)
    }
    os_unfair_lock_unlock(&lock)
  }

  func ask(
    _ codeAgent: any CodeAgent, threadId: Int64, _ prompt: String,
    imagePaths: [String] = [], isMemoryEnabled: Bool,
    temporary: Bool = false, allowedTools: Set<ToolsRegistry.Tool>? = nil,
    projectPath: String, projectWorkspace: SQLiteWorkspace, workspacePath: String?,
    webSearchProvider: WebSearchProvider, changedFilesScanner: ChangedFilesScanner? = nil,
    progress: @escaping (CodeAgentProgress, CodeAgentStatistics) -> Void,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    submit(
      codeAgent, threadId: threadId, prompt: prompt, imagePaths: imagePaths,
      isMemoryEnabled: isMemoryEnabled,
      temporary: temporary,
      allowedTools: allowedTools, projectPath: projectPath,
      projectWorkspace: projectWorkspace,
      environment: ProjectEnvironment(
        projectPath: projectPath, workspacePath: workspacePath,
        webSearchProvider: webSearchProvider),
      changedFilesScanner: changedFilesScanner, progress: progress, completion: completion)
  }

  func reviewMemory(
    _ codeAgent: any CodeAgent, threadId: Int64, projectPath: String,
    projectWorkspace: SQLiteWorkspace, workspacePath: String?,
    progress: @escaping (CodeAgentProgress, CodeAgentStatistics) -> Void,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    submit(
      codeAgent, threadId: threadId, prompt: ProjectMemory.reviewPrompt,
      isMemoryEnabled: true, temporary: true, allowedTools: ToolsRegistry.memoryReviewTools,
      projectPath: projectPath, projectWorkspace: projectWorkspace,
      environment: ProjectEnvironment(
        projectPath: projectPath, workspacePath: workspacePath, webSearchProvider: .disabled,
        isMemoryReview: true),
      progress: progress, completion: completion)
  }

  /// The agent's suspended turn goes on in the environment it was asked in.
  func resume(
    _ codeAgent: any CodeAgent, threadId: Int64, projectPath: String,
    projectWorkspace: SQLiteWorkspace, changedFilesScanner: ChangedFilesScanner? = nil,
    progress: @escaping (CodeAgentProgress, CodeAgentStatistics) -> Void,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    submit(
      codeAgent, threadId: threadId, prompt: nil, projectPath: projectPath,
      projectWorkspace: projectWorkspace, environment: ProjectEnvironment(projectPath: projectPath),
      changedFilesScanner: changedFilesScanner, progress: progress, completion: completion)
  }

  /// A turn for an agent that belongs to no project and is never the foreground. It shares the
  /// generation queue, hot limit and idle state with the threads, but doesn't appear among them,
  /// and its progress reaches no one, so the agent reports for itself. Hibernation ends with
  /// entries gone and no completion, as for a thread: its owner resumes it in the next scheduler.
  func askDetached(
    _ codeAgent: any CodeAgent, threadId: Int64,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    submit(
      codeAgent, threadId: threadId, prompt: "", projectPath: nil, projectWorkspace: nil,
      environment: ProjectEnvironment(webSearchProvider: .disabled), progress: { _, _ in },
      completion: completion)
  }

  func resumeDetached(
    _ codeAgent: any CodeAgent, threadId: Int64,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    submit(
      codeAgent, threadId: threadId, prompt: nil, projectPath: nil, projectWorkspace: nil,
      environment: ProjectEnvironment(webSearchProvider: .disabled), progress: { _, _ in },
      completion: completion)
  }

  private func submit(
    _ codeAgent: any CodeAgent, threadId: Int64, prompt: String?, imagePaths: [String] = [],
    isMemoryEnabled: Bool = false,
    temporary: Bool = false, allowedTools: Set<ToolsRegistry.Tool>? = nil,
    projectPath: String?, projectWorkspace: SQLiteWorkspace?,
    environment: any CodeAgentEnvironment, changedFilesScanner: ChangedFilesScanner? = nil,
    progress: @escaping (CodeAgentProgress, CodeAgentStatistics) -> Void,
    completion: @escaping (CodeAgentResult, CompletionReason) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    let canonicalProjectPath = projectPath.map(Self.canonicalProjectPath)
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    precondition(!isHibernateRequested, "Cannot submit a turn to a retiring AgentScheduler")
    let entry: Entry
    if let existing = entries[identifier] {
      precondition(existing.codeAgent === codeAgent)
      precondition(existing.threadId == threadId)
      precondition(existing.projectPath == canonicalProjectPath)
      precondition(existing.projectWorkspace === projectWorkspace)
      entry = existing
    } else {
      let projectResources: ProjectResources?
      if let canonicalProjectPath, let projectWorkspace {
        if let existing = self.projectResources.first(where: {
          $0.projectPath == canonicalProjectPath
        }) {
          precondition(existing.projectWorkspace === projectWorkspace)
          projectResources = existing
        } else {
          let resources = ProjectResources(
            projectPath: canonicalProjectPath, projectWorkspace: projectWorkspace)
          self.projectResources.append(resources)
          projectResources = resources
        }
      } else {
        projectResources = nil
      }
      let isHot =
        foregroundIdentifier == identifier
        || entries.values.lazy.filter(\.isHot).count < maximumHotCodeAgentCount
      entry = Entry(
        codeAgent: codeAgent, threadId: threadId, projectResources: projectResources,
        isHot: isHot)
      entries[identifier] = entry
    }
    entry.isCompleted = false
    if prompt != nil {
      entry.latestProgress = nil
    }
    precondition(!activeTurnIdentifiers.contains(identifier))
    activeTurnIdentifiers.insert(identifier)
    pendingTurns.append(
      PendingTurn(
        identifier: identifier,
        turn: Turn(
          prompt: prompt, imagePaths: imagePaths, isMemoryEnabled: isMemoryEnabled,
          temporary: temporary,
          allowedTools: allowedTools, environment: environment,
          changedFilesScanner: changedFilesScanner, progress: progress, completion: completion)))
    notifyActiveThreadsDidChangeWhileLocked()
    publishActivityWhileLocked()
    os_unfair_lock_unlock(&lock)
    queue.async { [self] in
      acceptPendingTurnsAndRun()
    }
  }

  func setForeground(_ codeAgent: (any CodeAgent)?) {
    dispatchPrecondition(condition: .onQueue(.main))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    setForegroundWhileLocked(codeAgent.map(ObjectIdentifier.init))
  }

  // Select the resident and capture the progress it has already reported under the same lock.
  // Hibernation can remove the entry, and subsequent progress must reach the foreground.
  func setForeground(projectPath: String, threadId: Int64) -> TurnSnapshot? {
    dispatchPrecondition(condition: .onQueue(.main))
    let path = Self.canonicalProjectPath(projectPath)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard
      let entry = entries.values.first(where: {
        $0.projectPath == path && $0.threadId == threadId
      })
    else { return nil }
    let identifier = entry.identifier
    setForegroundWhileLocked(identifier)
    return TurnSnapshot(
      codeAgent: entry.codeAgent, hasActiveTurn: activeTurnIdentifiers.contains(identifier),
      isStopping: stopRequests.contains(identifier), progress: entry.latestProgress,
      statistics: entry.latestStatistics)
  }

  private func setForegroundWhileLocked(_ identifier: ObjectIdentifier?) {
    let previousForegroundIdentifier = foregroundIdentifier
    foregroundIdentifier = identifier
    if previousForegroundIdentifier != foregroundIdentifier,
      let previousForegroundIdentifier,
      let previousEntry = entries[previousForegroundIdentifier], previousEntry.isCompleted
    {
      releaseCompletedEntry(previousEntry)
    }
    queue.async { [weak self] in
      self?.acceptPendingTurnsAndRun()
    }
  }

  func markAsCompleted(_ codeAgent: any CodeAgent) {
    dispatchPrecondition(condition: .onQueue(.main))
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    guard let entry = entries[identifier], entry.codeAgent === codeAgent else {
      os_unfair_lock_unlock(&lock)
      return
    }
    precondition(!activeTurnIdentifiers.contains(identifier))
    entry.isCompleted = true
    let toReleaseEntry = foregroundIdentifier != identifier
    if toReleaseEntry {
      releaseCompletedEntry(entry)
    }
    notifyActiveThreadsDidChangeWhileLocked()
    os_unfair_lock_unlock(&lock)
    if toReleaseEntry {
      queue.async { [weak self] in
        self?.acceptPendingTurnsAndRun()
      }
    }
  }

  func adoptSecurityScopedProjectAccess(
    for codeAgent: any CodeAgent, projectURL: URL, didStartAccessing: Bool
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard didStartAccessing else { return }
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    guard let entry = entries[identifier] else {
      os_unfair_lock_unlock(&lock)
      preconditionFailure("AgentScheduler must own the agent before adopting project access")
    }
    if entry.projectResources?.securityScopedProjectURL != nil {
      os_unfair_lock_unlock(&lock)
      projectURL.stopAccessingSecurityScopedResource()
      return
    }
    entry.projectResources?.securityScopedProjectURL = projectURL
    os_unfair_lock_unlock(&lock)
  }

  func stop(_ codeAgent: any CodeAgent) {
    dispatchPrecondition(condition: .onQueue(.main))
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    if foregroundIdentifier == identifier {
      stopRequests.insert(identifier)
    }
    os_unfair_lock_unlock(&lock)
  }

  func residentCodeAgent(projectPath: String, threadId: Int64) -> (any CodeAgent)? {
    dispatchPrecondition(condition: .onQueue(.main))
    let canonicalProjectPath = Self.canonicalProjectPath(projectPath)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return entries.values.first {
      $0.projectPath == canonicalProjectPath && $0.threadId == threadId
    }?.codeAgent
  }

  func residentProjectWorkspace(projectPath: String) -> SQLiteWorkspace? {
    dispatchPrecondition(condition: .onQueue(.main))
    let canonicalProjectPath = Self.canonicalProjectPath(projectPath)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return projectResources.first { $0.projectPath == canonicalProjectPath }?.projectWorkspace
  }

  func relinquishProjectResources(projectPath: String) -> (
    projectWorkspace: SQLiteWorkspace?, hadSecurityScopedAccess: Bool
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    let canonicalProjectPath = Self.canonicalProjectPath(projectPath)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard
      let projectResources = projectResources.first(where: {
        $0.projectPath == canonicalProjectPath
      })
    else { return (nil, false) }
    projectResources.shouldShutdownProjectWorkspace = false
    let hadSecurityScopedAccess = projectResources.securityScopedProjectURL != nil
    projectResources.securityScopedProjectURL = nil
    return (projectResources.projectWorkspace, hadSecurityScopedAccess)
  }

  func isForeground(_ codeAgent: any CodeAgent) -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return foregroundIdentifier == identifier
  }

  func hasActiveTurn(_ codeAgent: any CodeAgent) -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    let identifier = ObjectIdentifier(codeAgent)
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return activeTurnIdentifiers.contains(identifier)
  }

  // Safe on the main and generation queues. Completion processing may submit a queued turn or
  // memory review, so a turn remains busy until markAsCompleted acknowledges it.
  var isIdle: Bool {
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return !isHibernateRequested && pendingTurns.isEmpty && activeTurnIdentifiers.isEmpty
      && entries.values.allSatisfy(\.isCompleted)
  }

  func unloadIdleCaches() {
    dispatchPrecondition(condition: .onQueue(queue))
    precondition(!isInvokingAgent)
    guard isIdle else { return }
    os_unfair_lock_lock(&lock)
    let agents = entries.values.filter { $0.isCompleted }.map(\.codeAgent)
    os_unfair_lock_unlock(&lock)
    // New submissions can arrive on main after this snapshot, but their inference is serialized
    // behind this cleanup on queue. Keep entries and project resources available for reuse.
    for agent in agents { agent.unloadCaches() }
  }

  func hibernateAll(completion: @escaping (Result<Void, Swift.Error>) -> Void) {
    os_unfair_lock_lock(&lock)
    hibernateCompletions.append(completion)
    if isHibernateRequested {
      os_unfair_lock_unlock(&lock)
      return
    }
    isHibernateRequested = true
    os_unfair_lock_unlock(&lock)
    queue.async { [self] in
      acceptPendingTurnsAndRun()
    }
  }

  private func acceptPendingTurnsAndRun() {
    dispatchPrecondition(condition: .onQueue(queue))
    acceptPendingTurns()
    guard !isInvokingAgent else { return }
    if isHibernateRequestedWithLock {
      continueHibernation()
      return
    }
    runNext()
  }

  private func acceptPendingTurns() {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    let pendingTurns = self.pendingTurns
    self.pendingTurns.removeAll(keepingCapacity: true)
    os_unfair_lock_unlock(&lock)
    for pending in pendingTurns {
      os_unfair_lock_lock(&lock)
      let entry = entries[pending.identifier]
      os_unfair_lock_unlock(&lock)
      guard let entry else { continue }
      precondition(entry.turn == nil)
      entry.turn = pending.turn
      entry.isWaitingForTools = false
      entry.mayBlockForTools = false
      if !fifo.contains(where: { $0 === entry }) {
        fifo.append(entry)
      }
    }
  }

  private func runNext() {
    dispatchPrecondition(condition: .onQueue(queue))
    guard !isInvokingAgent else { return }
    fifo.removeAll { $0.turn == nil }
    let isHibernating = isHibernateRequestedWithLock
    let entryToHibernate = isHibernating ? nil : rebalanceHotEntries()
    if !isHibernating && entryToHibernate == nil
      && hotEntryCountWithLock > hotEntryLimitWithLock
    {
      return
    }
    let candidateIndices = fifo.indices.filter {
      isHibernating
        ? !fifo[$0].hasSuspendedTurn || fifo[$0].turn?.temporary == true
        : isHotWithLock(fifo[$0])
    }
    guard let firstCandidateIndex = candidateIndices.first else { return }

    let foregroundIdentifier = foregroundIdentifierWithLock
    let index: Int
    if let entryToHibernate,
      let hibernateIndex = candidateIndices.first(where: {
        fifo[$0] === entryToHibernate
      })
    {
      index = hibernateIndex
    } else if let foregroundIdentifier,
      let foregroundIndex = candidateIndices.first(where: {
        fifo[$0].identifier == foregroundIdentifier
      })
    {
      index = foregroundIndex
    } else {
      index = firstCandidateIndex
    }
    let entry = fifo.remove(at: index)
    if isHibernating && !isHotWithLock(entry) {
      setHotWithLock(true, for: entry)
    }
    if entry.isWaitingForTools,
      fifo.allSatisfy({ !isHotWithLock($0) || $0.isWaitingForTools || $0.turn == nil })
    {
      entry.mayBlockForTools = true
    }
    guard var turn = entry.turn else {
      queue.async { [weak self] in self?.runNext() }
      return
    }
    let codeAgent = entry.codeAgent

    entry.hasSuspendedTurn = false
    isInvokingAgent = true
    let result: CodeAgentResult
    var reason = CompletionReason.finished
    let callback: (CodeAgentProgress, CodeAgentStatistics) -> ContinuationState = {
      [weak self, weak entry] progress, statistics in
      guard let self, let entry else { return .abort }
      os_unfair_lock_lock(&self.lock)
      // A new prompt clears latestProgress. The first callback can safely read the agent's
      // tracker because it runs on the same generation queue where ask installed it.
      // Later callbacks reuse that reference across pauses and resumes.
      let bashUserInteraction =
        entry.latestProgress?.bashUserInteraction ?? codeAgent.bashUserInteraction
      entry.latestProgress = (progress, bashUserInteraction)
      entry.latestStatistics = statistics
      let foregroundIdentifier = self.foregroundIdentifier
      self.publishActivityWhileLocked()
      os_unfair_lock_unlock(&self.lock)
      if foregroundIdentifier == entry.identifier {
        turn.progress(progress, statistics)
      }

      if turn.temporary, self.isHibernateRequestedWithLock || entry.shouldHibernate {
        reason = .stopped
        return .abort
      }

      if self.isHibernateRequestedWithLock {
        turn.didRequestPause = true
        return .pause
      }

      if entry.shouldHibernate {
        turn.didRequestPause = true
        return .pause
      }

      os_unfair_lock_lock(&self.lock)
      let foregroundAfterProgress = self.foregroundIdentifier
      let shouldStop = self.stopRequests.contains(entry.identifier)
      let foregroundHasTurn =
        foregroundAfterProgress.map {
          self.activeTurnIdentifiers.contains($0)
        } ?? false
      let hasOtherHotPendingTurn = self.entries.values.contains {
        $0.identifier != entry.identifier && $0.isHot
          && self.activeTurnIdentifiers.contains($0.identifier)
      }
      os_unfair_lock_unlock(&self.lock)

      if shouldStop {
        switch progress {
        case .prefill, .compact:
          return .abort
        case .toolsWait, .timeSliceEnded:
          return .abort
        case .generate(let result):
          if let resultAtStop = turn.resultAtStop {
            if codeAgent.isCapReachedForStopping(from: resultAtStop, to: result) {
              return .abort
            }
          } else if codeAgent.canStopImmediately(with: result) {
            return .abort
          } else {
            turn.resultAtStop = result
          }
        }
      }

      if let foregroundAfterProgress, foregroundAfterProgress != entry.identifier,
        foregroundHasTurn
      {
        turn.didRequestPause = true
        return .pause
      }

      switch progress {
      case .toolsWait:
        entry.isWaitingForTools = true
        if foregroundAfterProgress == entry.identifier || entry.mayBlockForTools {
          entry.mayBlockForTools = false
          return .continue
        }
        if hasOtherHotPendingTurn {
          turn.didRequestPause = true
          return .pause
        }
      case .timeSliceEnded:
        // Nothing is running for it, so it doesn't count as waiting for tools: a thread whose tools
        // are running would otherwise find everyone waiting and block the queue until they finish.
        entry.isWaitingForTools = false
        entry.mayBlockForTools = false
        if hasOtherHotPendingTurn {
          turn.didRequestPause = true
          return .pause
        }
      case .prefill, .generate, .compact:
        entry.isWaitingForTools = false
        entry.mayBlockForTools = false
      }
      if case .generate = progress, statistics.contextUsedTokens > 0,
        statistics.contextUsedTokens.isMultiple(of: 4_096)
      {
        return .checkpoint
      }
      return .continue
    }

    if let prompt = turn.prompt {
      result = codeAgent.ask(
        prompt, imagePaths: turn.imagePaths, isMemoryEnabled: turn.isMemoryEnabled,
        temporary: turn.temporary,
        allowedTools: turn.allowedTools,
        threadId: entry.threadId,
        environment: turn.environment, progress: callback)
    } else {
      result = codeAgent.resume(progress: callback)
    }
    isInvokingAgent = false

    // A pause can retain a pending prediction after the last progress callback. Capture it
    // before hibernation clears the suspension. Completion can also change the final context.
    let statistics = codeAgent.statistics
    if turn.didRequestPause {
      os_unfair_lock_lock(&lock)
      entry.latestStatistics = statistics
      os_unfair_lock_unlock(&lock)
      turn.prompt = nil
      turn.didRequestPause = false
      entry.turn = turn
      entry.hasSuspendedTurn = true
      if !fifo.contains(where: { $0 === entry }) {
        fifo.append(entry)
      }
      if entry.shouldHibernate {
        _ = hibernate(entry)
      }
    } else {
      // Before the turn stops being active, so the reply that lists its files is saved before
      // anything sees the thread idle.
      turn.changedFilesScanner?.finish()
      entry.turn = nil
      entry.shouldHibernate = false
      entry.hasSuspendedTurn = false
      entry.isWaitingForTools = false
      entry.mayBlockForTools = false
      os_unfair_lock_lock(&lock)
      entry.latestStatistics = statistics
      if stopRequests.remove(entry.identifier) != nil { reason = .stopped }
      activeTurnIdentifiers.remove(entry.identifier)
      publishActivityWhileLocked()
      os_unfair_lock_unlock(&lock)
      turn.completion(result, reason)
    }

    if isHibernateRequestedWithLock {
      continueHibernation()
    } else {
      queue.async { [weak self] in
        self?.acceptPendingTurnsAndRun()
      }
    }
  }

  private func continueHibernation() {
    dispatchPrecondition(condition: .onQueue(queue))
    guard !isInvokingAgent else { return }
    acceptPendingTurns()
    // Temporary asks cannot be persisted. Resume suspended ones to cancel and complete them.
    if fifo.contains(where: {
      $0.turn != nil && (!$0.hasSuspendedTurn || $0.turn?.temporary == true)
    }) {
      runNext()
    } else {
      hibernateResidents()
    }
  }

  private func hibernateResidents() {
    dispatchPrecondition(condition: .onQueue(queue))
    guard !isInvokingAgent else { return }
    var firstError: Swift.Error?
    os_unfair_lock_lock(&lock)
    let residentEntries = entries.values.map { ($0, $0.isHot) }
    let projectResources = self.projectResources
    os_unfair_lock_unlock(&lock)
    for (entry, isHot) in residentEntries {
      guard isHot, entry.turn != nil, entry.hasSuspendedTurn else { continue }
      do {
        try entry.codeAgent.hibernate(threadId: entry.threadId)
      } catch {
        if firstError == nil {
          firstError = error
        }
      }
    }
    os_unfair_lock_lock(&lock)
    for resources in projectResources {
      resources.securityScopedProjectURL?.stopAccessingSecurityScopedResource()
      resources.securityScopedProjectURL = nil
      if resources.shouldShutdownProjectWorkspace {
        resources.projectWorkspace.shutdown(flags: [])
      }
    }
    fifo.removeAll()
    entries.removeAll()
    self.projectResources.removeAll()
    pendingTurns.removeAll()
    activeTurnIdentifiers.removeAll()
    notifyActiveThreadsDidChangeWhileLocked()
    publishActivityWhileLocked()
    stopRequests.removeAll()
    foregroundIdentifier = nil
    isHibernateRequested = false
    let completions = hibernateCompletions
    hibernateCompletions.removeAll()
    os_unfair_lock_unlock(&lock)
    if let firstError {
      for completion in completions {
        completion(.failure(firstError))
      }
    } else {
      for completion in completions {
        completion(.success(()))
      }
    }
  }

  private var foregroundIdentifierWithLock: ObjectIdentifier? {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return foregroundIdentifier
  }

  private var isHibernateRequestedWithLock: Bool {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return isHibernateRequested
  }

  private static func canonicalProjectPath(_ projectPath: String) -> String {
    URL(fileURLWithPath: projectPath, isDirectory: true)
      .standardizedFileURL.resolvingSymlinksInPath().path
  }

  private func releaseCompletedEntry(_ entry: Entry) {
    dispatchPrecondition(condition: .onQueue(.main))
    precondition(entry.isCompleted)
    precondition(foregroundIdentifier != entry.identifier)
    entries.removeValue(forKey: entry.identifier)
    // Let the current main-queue stack unwind before transferring the final release.
    DispatchQueue.main.async { [queue, entry] in
      queue.async {
        withExtendedLifetime(entry) {}
      }
    }
  }

  private func rebalanceHotEntries() -> Entry? {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    if let foregroundIdentifier {
      let foregroundEntry = entries[foregroundIdentifier]
      if let foregroundEntry {
        let didChangeState = foregroundEntry.state != .active
        foregroundEntry.isHot = true
        foregroundEntry.state = .active
        if didChangeState {
          notifyActiveThreadsDidChangeWhileLocked()
        }
      }
    }
    os_unfair_lock_unlock(&lock)

    while hotEntryCountWithLock > hotEntryLimitWithLock {
      guard
        let entry = fifo.reversed().first(where: {
          $0.identifier != foregroundIdentifierWithLock && isHotWithLock($0)
        })
      else { break }
      if entry.hasSuspendedTurn, entry.turn?.temporary != true {
        guard hibernate(entry) else { break }
      } else {
        entry.shouldHibernate = true
        return entry
      }
    }

    while hotEntryCountWithLock < hotEntryLimitWithLock,
      let entry = fifo.first(where: { !isHotWithLock($0) })
    {
      setHotWithLock(true, for: entry)
    }
    return nil
  }

  private func hibernate(_ entry: Entry) -> Bool {
    dispatchPrecondition(condition: .onQueue(queue))
    precondition(entry.hasSuspendedTurn)
    do {
      try entry.codeAgent.hibernate(threadId: entry.threadId)
    } catch {
      entry.shouldHibernate = false
      return false
    }
    entry.shouldHibernate = false
    setHotWithLock(false, for: entry)
    return true
  }

  private var hotEntryCountWithLock: Int {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return entries.values.lazy.filter(\.isHot).count
  }

  private var hotEntryLimitWithLock: Int {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    guard maximumHotCodeAgentCount < Int.max,
      let foregroundIdentifier,
      entries[foregroundIdentifier]?.isHot == true,
      !activeTurnIdentifiers.contains(foregroundIdentifier)
    else { return maximumHotCodeAgentCount }
    return maximumHotCodeAgentCount + 1
  }

  private func isHotWithLock(_ entry: Entry) -> Bool {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    defer { os_unfair_lock_unlock(&lock) }
    return entry.isHot
  }

  private func setHotWithLock(_ isHot: Bool, for entry: Entry) {
    dispatchPrecondition(condition: .onQueue(queue))
    os_unfair_lock_lock(&lock)
    if entries[entry.identifier] === entry {
      let state: State = isHot ? .active : .hibernated
      let didChangeState = entry.state != state
      entry.isHot = isHot
      entry.state = state
      if didChangeState {
        notifyActiveThreadsDidChangeWhileLocked()
      }
    }
    os_unfair_lock_unlock(&lock)
  }

  /// Reports what this scheduler's agents are doing to `AgentActivity` when it changes: thinking
  /// while any of them generates, reading while any takes in a prompt, a compaction or tool output
  /// (or has a turn that has not reported yet).
  private func publishActivityWhileLocked() {
    var activity = AgentActivity.idle
    for identifier in activeTurnIdentifiers where activity != .thinking {
      switch entries[identifier]?.latestProgress?.event {
      case .generate?, .timeSliceEnded?:
        activity = .thinking
      case .prefill?, .compact?, .toolsWait?, nil:
        activity = .reading
      }
    }
    guard activity != self.activity else { return }
    self.activity = activity
    AgentActivity.set(activity, for: ObjectIdentifier(self))
  }

  private func notifyActiveThreadsDidChangeWhileLocked() {
    let activeThreads: [(projectPath: String, threadId: Int64, state: State)] =
      entries.values.compactMap { entry in
        // Completion handling saves the response and may enqueue another turn. Keep the thread
        // visibly active until the caller acknowledges completion with `markAsCompleted`.
        guard !entry.isCompleted, let projectPath = entry.projectPath else { return nil }
        return (projectPath: projectPath, threadId: entry.threadId, state: entry.state)
      }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.delegate?.agentScheduler(self, didActiveThreadsChange: activeThreads)
    }
  }
}
