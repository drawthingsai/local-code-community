import RemoteAPI

/// Each conversation reports independently, including while another thread is selected.
final class RemoteAgentActivity {
  private var activity = AgentActivity.idle

  func update(isActive: Bool, progress: RemoteAgentProgress?) {
    let next: AgentActivity
    if !isActive {
      next = .idle
    } else if let progress, progress.tools.last?.isCompleted != false,
      !progress.thinking.isEmpty || !progress.text.isEmpty || !progress.streamingToolCalls.isEmpty
    {
      next = .thinking
    } else {
      // Preparing a request or waiting for a tool, as on the local scheduler.
      next = .reading
    }
    guard next != activity else { return }
    activity = next
    AgentActivity.set(next, for: ObjectIdentifier(self))
  }

  deinit {
    AgentActivity.set(.idle, for: ObjectIdentifier(self))
  }
}
