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
    let modified: Date?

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
  static let topicReviewThreshold = 25
  static let memoryReviewInterval = 10
  static let unavailableMarker = "(unavailable; inspect this target with the memory tool)"

  // Follows Hermes's review cadence while aligning target routing with MemoryContext:
  // USER.md + .localc/user/ cover user preferences, work style, and collaboration expectations;
  // MEMORY.md + .localc/memory/ cover durable project/environment facts, conventions, and quirks.
  // Detailed multi-sentence notes (e.g., corrections with Why:/How to apply:) go into topic files.
  // Source comparison and wording rationale: Apps/LocalCode/DDDoc/ProjectMemory.md, section 12.
  static let reviewPrompt = """
    Review the conversation and update memory if needed.

    1. USER.md (and .localc/user/ topic files): Has the user revealed things about themselves — their persona, preferences, work style, or standing expectations/corrections about how you should collaborate?
    2. MEMORY.md (and .localc/memory/ topic files): Did any durable project or environment fact, convention, tool quirk, or constraint emerge that is not already in project instructions?
    3. Is anything saved now wrong, outdated, or duplicated? Compare only facts about the same subject and scope. Different environments, components, or users can have different rules.

    Use the memory tool to read the user target, then the memory target. Omit the action both times. Use read to inspect relevant topic files before making changes. Do not save one-time exceptions or instructions for using the memory tool. Keep one-sentence facts inline. Correct existing entries in place. Use edit for small corrections to an existing topic body. Use memory for inline entries, topic descriptions, and creating, replacing or removing topics. To replace a topic, give its current path, the description as text, and the full updated body as detail. Merge duplicate topics, preserving unique details before removing a redundant topic. Inline removal is permanent. Keep inline entries unless the user explicitly asks to forget them or corrects the same fact. If unsure, leave it alone. Only memory, read, more and edit are available. Briefly report changes or say "Nothing to change."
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

  // Review shares the ordinary edit syntax and line tags, but can only change an active
  // topic's body. The header contributes to the frozen index and must go through memory.
  static func editTopic(
    projectPath: String?, path: String, apply: (inout String) throws -> String
  ) throws -> String {
    let components = path.components(separatedBy: "/")
    let prefix = components.dropLast(3)
    let parts = Array(components.suffix(3))
    // Resolve aliases of the project root (such as /tmp and /private/tmp) only.
    // Keep the topic path literal so its directory and file symlink checks still apply.
    let inProject: Bool
    if path.hasPrefix("/"), !prefix.contains("..") {
      let root = URL(fileURLWithPath: prefix.joined(separator: "/") + "/", isDirectory: true)
      inProject =
        try root.resolvingSymlinksInPath().path == projectRootURL(projectPath: projectPath).path
    } else {
      inProject = prefix.allSatisfy { $0 == "." }
    }
    guard inProject, parts.count == 3, parts[0] == ".localc",
      let target = Target(rawValue: parts[1]),
      isValidTopicFileName(parts[2])
    else {
      throw Error.invalidArguments(
        "Review can edit only existing topics. Copy the exact .localc/user/ or .localc/memory/ path shown by memory."
      )
    }
    return try withLock(projectPath: projectPath, createDirectory: false) { _ in
      let file = try topicFileURL(projectPath: projectPath, target: target, fileName: parts[2])
      guard let data = try? Data(contentsOf: file),
        var content = String(data: data, encoding: .utf8)
      else { throw Error.invalidFile("Read an existing UTF-8 topic file before editing it.") }
      let header = splitFrontmatter(content).header
      let result = try apply(&content)
      let updated = splitFrontmatter(content)
      guard updated.header == header else {
        throw Error.invalidArguments(
          "Use memory to change a topic description. Edit only the body.")
      }
      guard !updated.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw Error.invalidArguments("Use memory to remove a topic instead of emptying it.")
      }
      let newData = Data(content.utf8)
      if newData != data {
        guard
          try topicFileURL(projectPath: projectPath, target: target, fileName: parts[2]) == file,
          try Data(contentsOf: file) == data
        else { throw Error.changed }
        try newData.write(to: file, options: .atomic)
      }
      return result
    }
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
    var topics = [TopicEntry]()
    for name in names {
      guard isValidTopicFileName(name) else { continue }
      let file = rawDirectory.appendingPathComponent(name)
      guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        file.resolvingSymlinksInPath().path == file.path
      else { continue }
      topics.append(
        TopicEntry(
          target: target, slug: String(name.dropLast(3)),
          description: readFrontmatterDescription(from: file),
          modified: attributes[.modificationDate] as? Date))
    }
    return topics.sorted { lhs, rhs in
      let lowerLHS = lhs.fileName.lowercased()
      let lowerRHS = rhs.fileName.lowercased()
      if lowerLHS != lowerRHS { return lowerLHS < lowerRHS }
      return lhs.fileName.utf8.lexicographicallyPrecedes(rhs.fileName.utf8)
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
  ) -> (metadata: [String: Any]?, header: String?, body: String) {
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
      return (nil, nil, normalized)
    }
    let yaml = lines[1..<closingIndex].joined(separator: "\n")
    let body = lines[(closingIndex + 1)...].joined(separator: "\n")
    if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return ([:], yaml, body)
    }
    if let parsed = (try? Yams.load(yaml: yaml)) as? [String: Any] {
      return (parsed, yaml, body)
    }
    return (nil, nil, normalized)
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
    if split.header != nil {
      return split.body.isEmpty ? header : "\(header)\(split.body)"
    }
    let body = split.body.trimmingCharacters(in: .newlines)
    return body.isEmpty ? header : "\(header)\n\(body)\n"
  }

  static func deriveSlug(from text: String) -> String {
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

    guard let first = words.first else {
      let digest = SHA256.hash(data: Data(text.utf8))
      let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
      return "note-\(hex)"
    }
    var slug = String(first.prefix(maximumSlugLength))
    for word in words.dropFirst() {
      guard slug.count + 1 + word.count <= maximumSlugLength else { break }
      slug += "-" + word
    }
    return slug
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
    if topics.count >= topicReviewThreshold {
      usage +=
        "\n\(topics.count) active topics. Before adding another, merge overlapping notes or remove clearly obsolete ones. Keep distinct scopes separate."
    }
    // Modification dates help the model inspect conflicts. They must not affect snapshot equality.
    let body: String
    if isRead && !topics.isEmpty {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withFullDate]
      formatter.timeZone = .current
      let lines = topics.map { topic in
        topic.renderedLine
          + (topic.modified.map { " — modified \(formatter.string(from: $0))" } ?? "")
      }
      body = (entries + lines).joined(separator: "\n§\n")
    } else {
      body = synthesizedBody(entries: entries, topics: topics)
    }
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
        let slug = deriveSlug(from: description)
        let name = "\(slug).md"
        let label = sanitizeSingleLine(description).lowercased()
        if let match = originalTopics.first(where: { $0.description?.lowercased() == label }) {
          throw Error.invalidArguments(
            "Topic already exists at \(match.relativePath). Read it first. Use edit for a small correction or replace with the current path as old_text, the description as text, and the full updated body as detail."
          )
        }
        if let match = originalTopics.first(where: { $0.fileName.lowercased() == name }) {
          throw Error.invalidArguments(
            "This description produces the same filename as \(match.relativePath). For a distinct topic, put distinguishing words first so the filename differs. For the same topic, read it and use edit or replace with the current path as old_text, the description as text, and the full updated body as detail."
          )
        }
        // Also refuse occupied names excluded from the active listing (directories and symlinks).
        guard
          try !FileManager.default.contentsOfDirectory(atPath: topicDirectory.path)
            .contains(where: { $0.lowercased() == name })
        else { throw Error.invalidPath }
        let topicFile = try topicFileURL(
          projectPath: projectPath, target: target, fileName: name, createDirectory: false)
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
        let link = trimmedOld.replacingOccurrences(
          of: #" — modified [0-9]{4}-[0-9]{2}-[0-9]{2}$"#, with: "", options: .regularExpression)
        let topicMatches = originalTopics.filter { topic in
          link == topic.renderedLine || trimmedOld == topic.relativePath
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
        let label = sanitizeSingleLine(text).lowercased()
        if label != topic.description?.lowercased(),
          let match = originalTopics.first(where: { $0.description?.lowercased() == label })
        {
          throw Error.invalidArguments(
            "That description already belongs to \(match.relativePath). Choose a distinct description or merge the topics."
          )
        }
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
