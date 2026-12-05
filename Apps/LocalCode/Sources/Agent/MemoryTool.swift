import Foundation
import Localization
import ProjectHistoryManager

public struct MemoryTool {
  private let request: ToolCall.Request
  private let projectPath: String?

  public static func parse(_ request: ToolCall.Request, projectPath: String?) -> MemoryTool? {
    guard request.function == "memory" else { return nil }
    return MemoryTool(request: request, projectPath: projectPath)
  }

  public func subtitle(for moment: ToolSubtitleMoment) -> String {
    let title: String
    switch (request.parameters["action"]?.value, moment) {
    case (nil, .now):
      title = LocalizedString.forKey("tool_memory_read_now")
    case (nil, .past):
      title = LocalizedString.forKey("tool_memory_read_past")
    case ("append", .now):
      title = LocalizedString.forKey("tool_memory_append_now")
    case ("append", .past):
      title = LocalizedString.forKey("tool_memory_append_past")
    case ("replace", .now):
      title = LocalizedString.forKey("tool_memory_replace_now")
    case ("replace", .past):
      title = LocalizedString.forKey("tool_memory_replace_past")
    case ("remove", .now):
      title = LocalizedString.forKey("tool_memory_remove_now")
    case ("remove", .past):
      title = LocalizedString.forKey("tool_memory_remove_past")
    default:
      title = LocalizedString.forKey("tool_memory")
    }
    guard
      let target = request.parameters["target"].flatMap({
        ProjectMemory.Target(rawValue: $0.value)
      })
    else { return "**\(title)**" }
    return "**\(title)**: `\(target.fileName)`"
  }

  /// The response carries the target's synthesized entries it shows, so the agent can track what
  /// the conversation has seen.
  public func invoke(completion: @escaping (ToolResponse) -> Void) {
    let target = request.parameters["target"].flatMap { ProjectMemory.Target(rawValue: $0.value) }
    do {
      let parameters = request.parameters
      let nonDetailBytes = parameters.reduce(0) { sum, pair in
        pair.key == "detail" ? sum : sum + pair.value.value.utf8.count
      }
      guard Set(parameters.keys).isSubset(of: ["target", "action", "text", "detail", "old_text"]),
        parameters.values.allSatisfy(\.string),
        nonDetailBytes <= ProjectMemory.maximumBytes,
        let target
      else {
        throw ProjectMemory.Error.invalidArguments(
          "Supply target=user or memory, with string arguments only (64 KiB maximum for non-detail arguments)."
        )
      }
      let action = parameters["action"]?.value
      let text: String?
      if let value = parameters["text"]?.value {
        let entries = try ProjectMemory.parse(Data(value.utf8))
        guard entries.count == 1 else {
          throw ProjectMemory.Error.invalidArguments(
            "text must be one non-empty entry without a § separator line.")
        }
        text = entries[0]
      } else {
        text = nil
      }
      let hasDetailParameter = parameters["detail"] != nil
      let detail: String?
      if let rawDetail = parameters["detail"]?.value,
        !rawDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        detail = rawDetail
      } else {
        detail = nil
      }
      let oldText = parameters["old_text"]?.value
      if let oldText, oldText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw ProjectMemory.Error.invalidArguments("old_text must not be empty.")
      }
      switch action {
      case nil:
        guard text == nil, !hasDetailParameter, oldText == nil else {
          throw ProjectMemory.Error.invalidArguments(
            "A read accepts only target; omit action, text, detail, and old_text.")
        }
        let file = try ProjectMemory.fileURL(projectPath: projectPath, target: target)
        let data = try ProjectMemory.read(file)
        let entries = try ProjectMemory.parse(data ?? Data())
        let topics = try ProjectMemory.listTopics(projectPath: projectPath, target: target)
        let header =
          data == nil && topics.isEmpty
          ? "\(target.relativePath) does not exist; no entries."
          : "Read \(target.relativePath)."
        let snapshot = MemoryContext.text(entries: entries, topics: topics, target: target).map {
          MemorySnapshot(target: target.rawValue, text: $0)
        }
        completion(
          ToolResponse(
            text:
              "\(header)\n\(ProjectMemory.contents(entries, topics: topics, target: target, isRead: true))",
            memory: snapshot))
      case "append" where text != nil && oldText == nil,
        "replace" where text != nil && oldText != nil,
        "remove" where text == nil && !hasDetailParameter && oldText != nil:
        let (response, snapshotText, previousSnapshotText) = try ProjectMemory.update(
          projectPath: projectPath, target: target, action: action!, text: text, detail: detail,
          oldText: oldText)
        let snapshot = snapshotText.map {
          MemorySnapshot(target: target.rawValue, text: $0, previousText: previousSnapshotText)
        }
        completion(ToolResponse(text: response, memory: snapshot))
      default:
        throw ProjectMemory.Error.invalidArguments(
          "Omit action to read; append needs text (and optional detail for a topic file), replace needs old_text and text (and optional detail), and remove needs old_text."
        )
      }
    } catch {
      var response = "Error: \(error.localizedDescription)\nNo changes were written by this call."
      var memory: MemorySnapshot? = nil
      if let target {
        do {
          let file = try ProjectMemory.fileURL(projectPath: projectPath, target: target)
          let data = try ProjectMemory.read(file)
          let entries = try ProjectMemory.parse(data ?? Data())
          let topics = try ProjectMemory.listTopics(projectPath: projectPath, target: target)
          response += "\n\n" + ProjectMemory.contents(entries, topics: topics, target: target)
          memory = MemoryContext.text(entries: entries, topics: topics, target: target).map {
            MemorySnapshot(target: target.rawValue, text: $0)
          }
        } catch {}
      }
      completion(ToolResponse(text: response, memory: memory))
    }
  }
}
