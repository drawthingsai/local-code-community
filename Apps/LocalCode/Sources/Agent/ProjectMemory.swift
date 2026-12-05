import CryptoKit
import Foundation
import Yams

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

enum ProjectMemory {
  enum Target: String, CaseIterable, Sendable {
    case user
    case memory

    var fileName: String { self == .user ? "USER.md" : "MEMORY.md" }
    var topicDirectoryName: String { self == .user ? "user" : "memory" }
    var limit: Int { 3_600 }
    var relativePath: String { ".localc/\(fileName)" }
    var topicDirectoryRelativePath: String { ".localc/\(topicDirectoryName)" }
  }

  struct TopicEntry: Equatable, Sendable {
    let target: Target
    let slug: String
    let description: String?

    var fileName: String { "\(slug).md" }
    var relativePath: String { "\(target.topicDirectoryRelativePath)/\(fileName)" }
    var renderedLine: String {
      "[\(ProjectMemory.escapeMarkdownLinkLabel(description ?? fileName))](\(relativePath))"
    }
  }

  enum Error: LocalizedError {
    case invalidArguments(String)
    case unavailableProject
    case invalidPath
    case invalidFile(String)
    case busy
    case changed
    case writeFailed

    var errorDescription: String? {
      switch self {
      case .invalidArguments(let message), .invalidFile(let message): return message
      case .unavailableProject: return "No project is available for memory."
      case .invalidPath: return "Memory paths must stay inside the project and use regular files."
      case .busy: return "Memory is being updated by another writer. Retry later."
      case .changed:
        return "The memory file changed during this call. Read it again before retrying."
      case .writeFailed: return "Unable to write the memory file."
      }
    }
  }

  static let maximumBytes = 64 * 1_024
  static let frontmatterPrefixBytes = 4 * 1_024
  static let maximumSlugLength = 64
  // Every topic's description is listed in the prompt, so it stays one short line.
  static let maximumTopicDescriptionLength = 160
  static let memoryReviewInterval = 10
  static let unavailableMarker = "(unavailable; inspect this target with the memory tool)"

  // Follows Hermes's review cadence while aligning target routing with MemoryContext:
  // USER.md + .localc/user/ cover user preferences, work style, and collaboration expectations;
  // MEMORY.md + .localc/memory/ cover durable project/environment facts, conventions, and quirks.
  // Detailed multi-sentence notes (e.g., corrections with Why:/How to apply:) go into topic files.
  // Source comparison and wording rationale: Apps/LocalCode/DDDoc/ProjectMemory.md, section 12.
  static let reviewPrompt = """
    Review the conversation and consider saving to memory if appropriate:

    1. USER.md (and .localc/user/ topic files): Has the user revealed things about themselves — their persona, preferences, work style, or standing expectations/corrections about how you should collaborate?
    2. MEMORY.md (and .localc/memory/ topic files): Did any durable project or environment fact, convention, tool quirk, or constraint emerge that is not already in project instructions?

    Read both targets with the memory tool before making changes (and use read to inspect any relevant topic file). Keep one-sentence facts inline in USER.md or MEMORY.md; when a correction or note needs rationale (such as Why: and How to apply:), save or update a topic file by passing detail on memory. Briefly report what changed. If nothing needs saving, say "Nothing to save."
    """

  static func parse(_ data: Data) throws -> [String] {
    guard data.count <= maximumBytes else {
      throw Error.invalidFile("Memory exceeds the 64 KiB read limit.")
    }
    guard var text = String(data: data, encoding: .utf8) else {
      throw Error.invalidFile("Memory must be UTF-8 text.")
    }
    if text.hasPrefix("\u{feff}") { text.removeFirst() }
    text = text.replacingOccurrences(of: "\r\n", with: "\n")
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
    var entries = [String]()
    var lines = [String]()
    for line in text.components(separatedBy: "\n") {
      if line == "§" {
        entries.append(
          lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
        lines.removeAll(keepingCapacity: true)
      } else {
        lines.append(line)
      }
    }
    entries.append(lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    guard entries.allSatisfy({ !$0.isEmpty }) else {
      throw Error.invalidFile(
        "Memory contains an empty entry around a § separator. Correct the file before editing it.")
    }
    return entries
  }

  static func sanitizeSingleLine(_ text: String) -> String {
    text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(
      separator: " ")
  }

  static func escapeMarkdownLinkLabel(_ text: String) -> String {
    text.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "[", with: "\\[")
      .replacingOccurrences(of: "]", with: "\\]")
  }

  static func isValidTopicFileName(_ fileName: String) -> Bool {
    !fileName.isEmpty && !fileName.hasPrefix(".") && fileName.hasSuffix(".md")
      && fileName.count > 3 && !fileName.contains("/") && !fileName.contains("\0")
  }

  private static func projectRootURL(projectPath: String?) throws -> URL {
    guard let projectPath, !projectPath.isEmpty else { throw Error.unavailableProject }
    let root = URL(fileURLWithPath: projectPath, isDirectory: true)
      .standardizedFileURL.resolvingSymlinksInPath()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw Error.unavailableProject
    }
    return root
  }

  private static func verifiedDirectoryURL(
    parent: URL, name: String, createDirectory: Bool
  ) throws -> URL {
    let rawDirectory = parent.appendingPathComponent(name, isDirectory: true)
    if let attributes = try? FileManager.default.attributesOfItem(atPath: rawDirectory.path) {
      guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw Error.invalidPath
      }
    }
    let directory = rawDirectory.resolvingSymlinksInPath()
    guard directory.path == rawDirectory.path else { throw Error.invalidPath }
    if createDirectory {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    return directory
  }

  private static func dotLocalcURL(projectPath: String?, createDirectory: Bool = false) throws
    -> URL
  {
    try verifiedDirectoryURL(
      parent: try projectRootURL(projectPath: projectPath), name: ".localc",
      createDirectory: createDirectory)
  }

  static func fileURL(projectPath: String?, target: Target, createDirectory: Bool = false) throws
    -> URL
  {
    let directory = try dotLocalcURL(projectPath: projectPath, createDirectory: createDirectory)
    let file = directory.appendingPathComponent(target.fileName)
    if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      attributes[.type] as? FileAttributeType != .typeRegular
    {
      throw Error.invalidPath
    }
    return file
  }

  static func topicDirectoryURL(
    projectPath: String?, target: Target, createDirectory: Bool = false
  ) throws -> URL {
    try verifiedDirectoryURL(
      parent: try dotLocalcURL(projectPath: projectPath, createDirectory: createDirectory),
      name: target.topicDirectoryName, createDirectory: createDirectory)
  }

  static func archivedDirectoryURL(
    projectPath: String?, target: Target, createDirectory: Bool = false
  ) throws -> URL {
    try verifiedDirectoryURL(
      parent: try topicDirectoryURL(
        projectPath: projectPath, target: target, createDirectory: createDirectory),
      name: "archived", createDirectory: createDirectory)
  }

  private static func nextArchivedFileURL(
    in archivedDirectory: URL, slug: String
  ) throws -> URL {
    let existingLowercased = Set(
      ((try? FileManager.default.contentsOfDirectory(atPath: archivedDirectory.path)) ?? [])
        .map { $0.lowercased() })
    var candidateName = "\(slug).md"
    if existingLowercased.contains(candidateName.lowercased()) {
      var suffix = 1
      while existingLowercased.contains("\(slug)-\(suffix).md".lowercased()) {
        suffix += 1
      }
      candidateName = "\(slug)-\(suffix).md"
    }
    let destination = archivedDirectory.appendingPathComponent(candidateName)
    if (try? FileManager.default.attributesOfItem(atPath: destination.path)) != nil {
      throw Error.invalidPath
    }
    return destination
  }

  static func topicFileURL(
    projectPath: String?, target: Target, fileName: String, createDirectory: Bool = false
  ) throws -> URL {
    guard isValidTopicFileName(fileName) else { throw Error.invalidPath }
    let directory = try topicDirectoryURL(
      projectPath: projectPath, target: target, createDirectory: createDirectory)
    let file = directory.appendingPathComponent(fileName)
    if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
      attributes[.type] as? FileAttributeType != .typeRegular
    {
      throw Error.invalidPath
    }
    return file
  }

  private static func withLock<T>(
    projectPath: String?, createDirectory: Bool = true, _ body: (URL) throws -> T
  ) throws -> T {
    let dotLocalc = try dotLocalcURL(projectPath: projectPath, createDirectory: createDirectory)
    let lockPath = dotLocalc.appendingPathComponent("memory.lock").path
    let descriptor = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
    guard descriptor >= 0 else { throw Error.writeFailed }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Error.busy }
    defer { flock(descriptor, LOCK_UN) }
    return try body(dotLocalc)
  }

  static func read(_ file: URL) throws -> Data? {
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
    guard data.count <= maximumBytes else {
      throw Error.invalidFile("Memory exceeds the 64 KiB read limit.")
    }
    return data
  }

  static func listTopics(projectPath: String?, target: Target) throws -> [TopicEntry] {
    let dotLocalc = try dotLocalcURL(projectPath: projectPath, createDirectory: false)
    let rawDirectory = dotLocalc.appendingPathComponent(
      target.topicDirectoryName, isDirectory: true)
    guard let dirAttributes = try? FileManager.default.attributesOfItem(atPath: rawDirectory.path)
    else {
      return []
    }
    guard dirAttributes[.type] as? FileAttributeType == .typeDirectory,
      rawDirectory.resolvingSymlinksInPath().path == rawDirectory.path
    else {
      throw Error.invalidPath
    }
    let names = try FileManager.default.contentsOfDirectory(atPath: rawDirectory.path)
    var validNames = [String]()
    for name in names {
      guard isValidTopicFileName(name) else { continue }
      let file = rawDirectory.appendingPathComponent(name)
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        file.resolvingSymlinksInPath().path == file.path
      else { continue }
      validNames.append(name)
    }
    validNames.sort { lhs, rhs in
      let lowerLHS = lhs.lowercased()
      let lowerRHS = rhs.lowercased()
      if lowerLHS != lowerRHS { return lowerLHS < lowerRHS }
      return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }
    return validNames.map { name in
      let file = rawDirectory.appendingPathComponent(name)
      let description = readFrontmatterDescription(from: file)
      return TopicEntry(target: target, slug: String(name.dropLast(3)), description: description)
    }
  }

  private static func readFrontmatterDescription(from file: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    guard let prefix = try? handle.read(upToCount: frontmatterPrefixBytes), !prefix.isEmpty else {
      return nil
    }
    return parseFrontmatterDescription(from: prefix)
  }

  static func parseFrontmatterDescription(from prefix: Data) -> String? {
    let split = splitFrontmatter(String(decoding: prefix, as: UTF8.self))
    guard let rawDescription = split.metadata?["description"] as? String else { return nil }
    let sanitized = sanitizeSingleLine(rawDescription)
    return sanitized.isEmpty ? nil : sanitized
  }

  private static func splitFrontmatter(
    _ content: String
  ) -> (metadata: [String: Any]?, hasValidFrontmatter: Bool, body: String) {
    var normalized = content
    if normalized.hasPrefix("\u{feff}") { normalized.removeFirst() }
    normalized = normalized.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.components(separatedBy: "\n")
    guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
      let closingIndex = lines.dropFirst().firstIndex(where: {
        $0.trimmingCharacters(in: .whitespaces) == "---"
      })
    else {
      return (nil, false, normalized)
    }
    let yaml = lines[1..<closingIndex].joined(separator: "\n")
    let body = lines[(closingIndex + 1)...].joined(separator: "\n")
    if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return ([:], true, body)
    }
    if let parsed = (try? Yams.load(yaml: yaml)) as? [String: Any] {
      return (parsed, true, body)
    }
    return (nil, false, normalized)
  }

  private static func frontmatterHeader(
    description: String, metadata: [String: Any]?
  ) throws -> String {
    let clean = sanitizeSingleLine(description)
    guard !clean.isEmpty else {
      throw Error.invalidArguments("Topic description must not be empty.")
    }
    guard clean.unicodeScalars.count <= maximumTopicDescriptionLength else {
      throw Error.invalidArguments(
        "Topic description exceeds the \(maximumTopicDescriptionLength) character limit. Keep text as a concise single-line summary and put the full note in detail."
      )
    }
    var merged = metadata ?? [:]
    merged["description"] = clean
    let yaml: String
    if let dumped = try? Yams.dump(object: merged, sortKeys: true) {
      yaml = dumped.trimmingCharacters(in: .newlines)
    } else {
      let escaped =
        clean
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
      yaml = "description: \"\(escaped)\""
    }
    let header = "---\n\(yaml)\n---\n"
    guard header.utf8.count <= frontmatterPrefixBytes else {
      throw Error.invalidArguments(
        "Topic frontmatter exceeds the 4 KiB listing scan limit. Shorten text or extra frontmatter fields."
      )
    }
    return header
  }

  static func serializeTopicFile(description: String, detail: String) throws -> String {
    let split = splitFrontmatter(detail)
    let header = try frontmatterHeader(description: description, metadata: split.metadata)
    let body = split.body.trimmingCharacters(in: .newlines)
    return body.isEmpty ? header : "\(header)\n\(body)\n"
  }

  static func updateTopicDescription(_ existingContent: String, description: String) throws
    -> String
  {
    let split = splitFrontmatter(existingContent)
    let header = try frontmatterHeader(description: description, metadata: split.metadata)
    if split.hasValidFrontmatter {
      return split.body.isEmpty ? header : "\(header)\(split.body)"
    }
    let body = split.body.trimmingCharacters(in: .newlines)
    return body.isEmpty ? header : "\(header)\n\(body)\n"
  }

  static func deriveSlug(from text: String, existingFileNames: Set<String> = []) -> String {
    let transliterated =
      text.applyingTransform(.toLatin, reverse: false)?
      .applyingTransform(.stripDiacritics, reverse: false) ?? text
    let lowercased = transliterated.lowercased()
    var words = [String]()
    var current = ""
    for scalar in lowercased.unicodeScalars {
      let value = scalar.value
      if (value >= 97 && value <= 122) || (value >= 48 && value <= 57) {
        current.unicodeScalars.append(scalar)
      } else if !current.isEmpty {
        words.append(current)
        current.removeAll(keepingCapacity: true)
      }
    }
    if !current.isEmpty { words.append(current) }

    func truncated(_ words: [String], maxLength: Int) -> String {
      guard !words.isEmpty else { return "" }
      var result = ""
      for word in words {
        if result.isEmpty {
          result = String(word.prefix(maxLength))
        } else if result.count + 1 + word.count <= maxLength {
          result += "-\(word)"
        } else {
          break
        }
      }
      return result
    }

    let base: String
    if !words.isEmpty {
      base = truncated(words, maxLength: maximumSlugLength)
    } else {
      let digest = SHA256.hash(data: Data(text.utf8))
      let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
      base = "note-\(hex)"
    }

    let existingLowercased = Set(existingFileNames.map { $0.lowercased() })
    if !existingLowercased.contains("\(base).md") {
      return base
    }
    var suffixNumber = 2
    while true {
      let suffix = "-\(suffixNumber)"
      let allowedBaseLength = max(1, maximumSlugLength - suffix.count)
      let prefix: String
      if !words.isEmpty {
        let bounded = truncated(words, maxLength: allowedBaseLength)
        prefix = bounded.isEmpty ? String(base.prefix(allowedBaseLength)) : bounded
      } else {
        prefix = String(base.prefix(allowedBaseLength))
      }
      let candidate = "\(prefix)\(suffix)"
      if !existingLowercased.contains("\(candidate).md") {
        return candidate
      }
      suffixNumber += 1
    }
  }

  static func synthesizedBody(entries: [String], topics: [TopicEntry]) -> String {
    (entries + topics.map(\.renderedLine)).joined(separator: "\n§\n")
  }

  /// Renders one target as `MemoryContext.load` does; returns `nil` if inline entries exceed budget.
  static func synthesizedText(entries: [String], topics: [TopicEntry], target: Target) -> String? {
    let inlineBody = entries.joined(separator: "\n§\n")
    guard inlineBody.unicodeScalars.count <= target.limit else { return nil }
    let combined = synthesizedBody(entries: entries, topics: topics)
    return combined.isEmpty ? "(empty)" : combined
  }

  /// Loads the rendered text for one target, keeping inline failures independent from topic listings.
  static func loadRenderedTarget(projectPath: String?, target: Target) -> String {
    let inlineText: String
    do {
      let file = try fileURL(projectPath: projectPath, target: target)
      let entries = try parse(read(file) ?? Data())
      let body = entries.joined(separator: "\n§\n")
      guard body.unicodeScalars.count <= target.limit else {
        throw Error.invalidFile(
          "\(target.relativePath) exceeds its \(target.limit) character inline budget.")
      }
      inlineText = body
    } catch {
      print("Memory: \(error.localizedDescription)")
      inlineText = unavailableMarker
    }
    let topicLines: [String]
    do {
      topicLines = try listTopics(projectPath: projectPath, target: target).map(\.renderedLine)
    } catch {
      print("Memory: \(error.localizedDescription)")
      topicLines = []
    }
    var parts = [String]()
    if !inlineText.isEmpty { parts.append(inlineText) }
    parts.append(contentsOf: topicLines)
    return parts.isEmpty ? "(empty)" : parts.joined(separator: "\n§\n")
  }

  static func contents(
    _ entries: [String], topics: [TopicEntry] = [], target: Target, isRead: Bool = false
  ) -> String {
    let inlineBody = entries.joined(separator: "\n§\n")
    let count = inlineBody.unicodeScalars.count
    let left = target.limit - count
    var usage = "\(count) / \(target.limit) inline characters used."
    // Advise wherever the model decides, not only on a rejected write: given a bare "N / limit",
    // models stopped shrinking while still over, or saved a one-line fact as a topic file.
    if left < 0 || (left < 300 && !isRead) {
      let state =
        left < 0
        ? "\(-left) over the limit, so \(target.relativePath) is left out of the prompt until it fits. Shrink it below the limit before adding anything"
        : "\(left) left. To add an entry that does not fit, make room first"
      // Each snippet opens its entry, so it works as old_text.
      let longest = entries.enumerated().sorted {
        ($0.element.unicodeScalars.count, $1.offset) > ($1.element.unicodeScalars.count, $0.offset)
      }.prefix(3).map { _, entry in
        "\n- \(entry.unicodeScalars.count) characters: \"\(entry.prefix { $0 != "\n" }.prefix(60))\""
      }
      // Inkling 2 Mini promoted with text "see topic file", a listing line that says nothing.
      usage =
        "\(count) / \(target.limit) inline characters used, \(state): promote one of the longest entries to a topic file (replace with its old_text, detail, and a one-line summary as text, which is all the prompt shows of it), shorten one, or remove one that is outdated. A one-line entry belongs inline, not in its own topic file.\nLongest entries:"
        + longest.joined()
    } else if left < 300 {
      usage =
        "\(count) / \(target.limit) inline characters used, \(left) left. If a new one-line entry does not fit, make room first rather than putting it in its own topic file."
    }
    let body = synthesizedBody(entries: entries, topics: topics)
    return body.isEmpty ? "\(usage)\nNo entries." : "\(usage)\n\nCurrent contents:\n\(body)"
  }

  /// Returns the response, current snapshot text (if inline target fits budget), and pre-write
  /// snapshot text only when a write changed the synthesized target representation.
  static func update(
    projectPath: String?, target: Target, action: String, text: String?, detail: String?,
    oldText: String?
  ) throws -> (response: String, snapshotText: String?, previousSnapshotText: String?) {
    try withLock(projectPath: projectPath, createDirectory: true) { _ in
      let file = try fileURL(projectPath: projectPath, target: target, createDirectory: false)
      let originalTopics = try listTopics(projectPath: projectPath, target: target)
      let original = try read(file)
      let entries = try parse(original ?? Data())
      let currentInlineBody = entries.joined(separator: "\n§\n")
      let currentCharacterCount = currentInlineBody.unicodeScalars.count
      let beforeSnapshot = synthesizedText(entries: entries, topics: originalTopics, target: target)

      func finish(
        result: String, newEntries: [String], newTopics: [TopicEntry], didWrite: Bool
      ) -> (String, String?, String?) {
        let afterSnapshot = synthesizedText(entries: newEntries, topics: newTopics, target: target)
        let previous: String? =
          didWrite && beforeSnapshot != nil && afterSnapshot != nil
            && beforeSnapshot != afterSnapshot
          ? beforeSnapshot : nil
        return (
          "\(result)\n\(contents(newEntries, topics: newTopics, target: target))",
          afterSnapshot, previous
        )
      }

      func validateInlineBudget(_ candidateBody: String, allowShrinkOverBudget: Bool) throws {
        let newCount = candidateBody.unicodeScalars.count
        let allowed =
          newCount <= target.limit
          || (allowShrinkOverBudget && currentCharacterCount > target.limit
            && newCount < currentCharacterCount)
        guard allowed else {
          let guidance: String
          if target.limit - currentCharacterCount < 300 {
            guidance = "Make it shorter or make room first, then retry."
          } else if entries.isEmpty {
            guidance = "Shorten it, or save a detailed note as a topic file with detail."
          } else {
            guidance =
              "Shorten it, save a detailed note as a topic file with detail, or make room first."
          }
          throw Error.invalidArguments(
            "The change would use \(newCount) / \(target.limit) inline characters in \(target.relativePath). \(guidance)"
          )
        }
      }

      func writeInline(_ body: String) throws {
        let currentFile = try fileURL(projectPath: projectPath, target: target)
        guard currentFile == file, try read(currentFile) == original else { throw Error.changed }
        try Data((body.isEmpty ? "" : body + "\n").utf8).write(to: file, options: .atomic)
      }

      func createTopicFile(description: String, fileContent: String) throws -> String {
        let topicDirectory = try topicDirectoryURL(
          projectPath: projectPath, target: target, createDirectory: true)
        let existingNames = Set(
          (try? FileManager.default.contentsOfDirectory(atPath: topicDirectory.path)) ?? [])
        let slug = deriveSlug(from: description, existingFileNames: existingNames)
        let topicFile = try topicFileURL(
          projectPath: projectPath, target: target, fileName: "\(slug).md", createDirectory: false)
        try Data(fileContent.utf8).write(to: topicFile, options: .atomic)
        return "\(target.topicDirectoryRelativePath)/\(slug).md"
      }

      switch action {
      case "append":
        guard let text else { throw Error.invalidArguments("append requires text.") }
        if let detail {
          let fileContent = try serializeTopicFile(description: text, detail: detail)
          let relativePath = try createTopicFile(description: text, fileContent: fileContent)
          let updatedTopics = try listTopics(projectPath: projectPath, target: target)
          return finish(
            result:
              "Saved topic file \(relativePath) (use read and edit on that path to inspect or update it).",
            newEntries: entries, newTopics: updatedTopics, didWrite: true)
        }
        if entries.contains(where: { $0.utf8.elementsEqual(text.utf8) }) {
          return finish(
            result: "Entry already present in \(target.relativePath); no changes.",
            newEntries: entries, newTopics: originalTopics, didWrite: false)
        }
        var candidate = entries
        candidate.append(text)
        let body = candidate.joined(separator: "\n§\n")
        try validateInlineBudget(body, allowShrinkOverBudget: false)
        try writeInline(body)
        return finish(
          result: "Appended to \(target.relativePath).",
          newEntries: candidate, newTopics: originalTopics, didWrite: true)

      case "remove", "replace":
        guard let oldText else {
          throw Error.invalidArguments("\(action) requires old_text.")
        }
        let inlineMatches = entries.indices.filter {
          entries[$0].range(of: oldText, options: .literal) != nil
        }
        let trimmedOld = oldText.trimmingCharacters(in: .whitespacesAndNewlines)
        let topicMatches = originalTopics.filter { topic in
          trimmedOld == topic.renderedLine || trimmedOld == topic.relativePath
            || trimmedOld == topic.fileName
        }
        if !inlineMatches.isEmpty && !topicMatches.isEmpty {
          throw Error.invalidArguments(
            "old_text matches both an inline entry in \(target.relativePath) and topic file \(topicMatches[0].relativePath). Use a longer inline snippet or the topic's full displayed line."
          )
        }
        if inlineMatches.count > 1 {
          throw Error.invalidArguments(
            "old_text matches \(inlineMatches.count) entries in \(target.relativePath). Use a longer substring that identifies one entry."
          )
        }
        if inlineMatches.isEmpty && topicMatches.isEmpty {
          throw Error.invalidArguments(
            "No entry matches old_text in \(target.relativePath). To select a topic file, pass its path (\(target.topicDirectoryRelativePath)/<slug>.md), filename (<slug>.md), or full displayed link."
          )
        }

        if let index = inlineMatches.first {
          var candidate = entries
          if action == "remove" {
            candidate.remove(at: index)
            let body = candidate.joined(separator: "\n§\n")
            try validateInlineBudget(body, allowShrinkOverBudget: true)
            try writeInline(body)
            return finish(
              result: "Removed entry from \(target.relativePath).",
              newEntries: candidate, newTopics: originalTopics, didWrite: true)
          }
          guard let text else { throw Error.invalidArguments("replace requires text.") }
          if let detail {
            // Promote inline entry to a topic file: write topic file first, then remove inline entry.
            candidate.remove(at: index)
            let body = candidate.joined(separator: "\n§\n")
            try validateInlineBudget(body, allowShrinkOverBudget: true)
            let fileContent = try serializeTopicFile(description: text, detail: detail)
            let currentFile = try fileURL(projectPath: projectPath, target: target)
            guard currentFile == file, try read(currentFile) == original else {
              throw Error.changed
            }
            let relativePath = try createTopicFile(description: text, fileContent: fileContent)
            try writeInline(body)
            let updatedTopics = try listTopics(projectPath: projectPath, target: target)
            return finish(
              result:
                "Saved topic file \(relativePath) and removed the replaced entry from \(target.relativePath) (use read and edit on that path to inspect or update it).",
              newEntries: candidate, newTopics: updatedTopics, didWrite: true)
          }
          candidate[index] = text
          let body = candidate.joined(separator: "\n§\n")
          try validateInlineBudget(body, allowShrinkOverBudget: true)
          if body.utf8.elementsEqual(currentInlineBody.utf8) {
            return finish(
              result: "No changes to \(target.relativePath).",
              newEntries: entries, newTopics: originalTopics, didWrite: false)
          }
          try writeInline(body)
          return finish(
            result: "Replaced entry in \(target.relativePath).",
            newEntries: candidate, newTopics: originalTopics, didWrite: true)
        }

        // Exact topic match.
        let topic = topicMatches[0]
        let topicFile = try topicFileURL(
          projectPath: projectPath, target: target, fileName: topic.fileName,
          createDirectory: false)
        if action == "remove" {
          let archivedDirectory = try archivedDirectoryURL(
            projectPath: projectPath, target: target, createDirectory: true)
          let destination = try nextArchivedFileURL(in: archivedDirectory, slug: topic.slug)
          try FileManager.default.moveItem(at: topicFile, to: destination)
          let updatedTopics = try listTopics(projectPath: projectPath, target: target)
          return finish(
            result: "Removed topic file \(topic.relativePath).",
            newEntries: entries, newTopics: updatedTopics, didWrite: true)
        }
        guard let text else { throw Error.invalidArguments("replace requires text.") }
        let existingData = try Data(contentsOf: topicFile)
        guard let existingContent = String(data: existingData, encoding: .utf8) else {
          throw Error.invalidFile("\(topic.relativePath) must be UTF-8 text.")
        }
        let updatedContent: String
        if let detail {
          updatedContent = try serializeTopicFile(description: text, detail: detail)
        } else {
          updatedContent = try updateTopicDescription(existingContent, description: text)
        }
        let updatedData = Data(updatedContent.utf8)
        if updatedData == existingData {
          return finish(
            result: "No changes to \(topic.relativePath).",
            newEntries: entries, newTopics: originalTopics, didWrite: false)
        }
        try updatedData.write(to: topicFile, options: .atomic)
        let updatedTopics = try listTopics(projectPath: projectPath, target: target)
        return finish(
          result: "Updated topic file \(topic.relativePath).",
          newEntries: entries, newTopics: updatedTopics, didWrite: true)

      default:
        throw Error.invalidArguments("Unsupported memory action.")
      }
    }
  }
}
