import Combine
import RemoteAPI
import XCTest

final class AgentActivityTests: XCTestCase {
  func testRemoteTurnStaysActiveThroughToolExecution() {
    let remote = RemoteAgentActivity()
    var changes = [AgentActivity]()
    let subscription = AgentActivity.current.sink { changes.append($0) }
    defer { subscription.cancel() }
    remote.update(isActive: true, progress: nil)
    var progress = RemoteAgentProgress(text: "", streamingToolCalls: [], tools: [])
    remote.update(isActive: true, progress: progress)
    progress.thinking = "Plan"
    remote.update(isActive: true, progress: progress)
    progress.thinking = ""
    progress.streamingToolCalls = [RemoteToolCall(id: "1", name: "bash", arguments: "{}")]
    remote.update(isActive: true, progress: progress)
    progress.streamingToolCalls = []
    progress.text = "Starting generation"
    progress.tools = [
      RemoteAgentToolProgress(id: "1", subtitle: "draw-things-cli", isCompleted: false)
    ]
    remote.update(isActive: true, progress: progress)
    progress.tools[0].isCompleted = true
    progress.text = "Finished"
    remote.update(isActive: true, progress: progress)
    remote.update(isActive: false, progress: nil)
    XCTAssertEqual(changes, [.idle, .reading, .thinking, .reading, .thinking, .idle])
  }

  func testOverlappingRemoteAndLocalTurns() {
    let local = ObjectIdentifier(self)
    defer { AgentActivity.set(.idle, for: local) }
    let first = RemoteAgentActivity()
    var second: RemoteAgentActivity? = RemoteAgentActivity()
    first.update(isActive: true, progress: nil)
    second?.update(
      isActive: true,
      progress: RemoteAgentProgress(text: "Reply", streamingToolCalls: [], tools: []))
    AgentActivity.set(.reading, for: local)
    XCTAssertEqual(AgentActivity.current.value, .thinking)
    AgentActivity.set(.idle, for: local)
    XCTAssertEqual(AgentActivity.current.value, .thinking)
    second = nil
    XCTAssertEqual(AgentActivity.current.value, .reading)
    first.update(isActive: false, progress: nil)
    XCTAssertEqual(AgentActivity.current.value, .idle)
  }
}
