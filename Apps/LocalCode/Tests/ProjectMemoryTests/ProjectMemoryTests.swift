import Darwin
import Foundation
import ProjectHistoryManager
import Testing

@Suite("Project memory")
struct ProjectMemoryTests {
  private func project() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func response(_ fields: [String: String], project: URL) -> ToolResponse {
    let request = ToolCall.Request(
      function: "memory", parameters: fields.mapValues { .init(string: true, value: $0) })
    var result = ToolResponse(text: "")
    MemoryTool.parse(request, projectPath: project.path)!.invoke { result = $0 }
    return result
  }

  private func invoke(_ fields: [String: String], project: URL) -> String {
    guard case .text(let text)? = response(fields, project: project).content.first else {
      return ""
    }
    return text
  }

  @Test func missingReadsDoNotCreateFiles() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let response = invoke(["target": "user"], project: root)
    #expect(response.contains("does not exist"))
    #expect(response.contains("0 / 3600 inline characters used."))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc").path))
    let rendered = MemoryContext.load(projectPath: root.path).renderedContext()
    #expect(
      rendered.contains(
        "### USER.md — .localc/USER.md (3600 character inline limit) + .localc/user/")
    )
    #expect(
      rendered.contains(
        "### MEMORY.md — .localc/MEMORY.md (3600 character inline limit) + .localc/memory/")
    )
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc").path))
  }

  @Test func entryEditsUseLiteralSelectorsAndReplaceWholeEntry() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(
      invoke(
        ["target": "memory", "action": "append", "text": "Use Bazel. Legacy flag is old."],
        project: root
      ).hasPrefix("Appended"))
    #expect(
      invoke(
        ["target": "memory", "action": "append", "text": "Use Bazel for checks."], project: root
      ).hasPrefix("Appended"))
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc/memory").path))
    let file = try ProjectMemory.fileURL(projectPath: root.path, target: .memory)
    let original = try Data(contentsOf: file)
    let ambiguous = invoke(
      ["target": "memory", "action": "remove", "old_text": "Use Bazel"], project: root)
    #expect(ambiguous.hasPrefix("Error:"))
    #expect(ambiguous.contains("matches 2 entries"))
    #expect(try Data(contentsOf: file) == original)
    #expect(
      invoke(
        [
          "target": "memory", "action": "replace", "old_text": "Legacy flag",
          "text": "Build with Bazel.",
        ], project: root
      ).hasPrefix("Replaced"))
    let entries = try ProjectMemory.parse(Data(contentsOf: file))
    #expect(entries == ["Build with Bazel.", "Use Bazel for checks."])
    #expect(
      invoke(["target": "memory", "action": "remove", "old_text": "use bazel"], project: root)
        .hasPrefix("Error:"))
    #expect(
      invoke(["target": "memory", "action": "remove", "old_text": "Build with"], project: root)
        .hasPrefix("Removed"))
  }

  @Test func normalizationAndNoOpPreserveDiskBytes() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try ProjectMemory.fileURL(
      projectPath: root.path, target: .user, createDirectory: true)
    let original = Data("\u{feff}  Prefers Swift.\r\n§\r\n  Likes tests.\r\n".utf8)
    try original.write(to: file)
    #expect(try ProjectMemory.parse(original) == ["Prefers Swift.", "Likes tests."])
    #expect(
      invoke(["target": "user", "action": "append", "text": " Prefers Swift. "], project: root)
        .contains("already present"))
    #expect(try Data(contentsOf: file) == original)
    #expect(
      invoke(
        [
          "target": "user", "action": "replace", "old_text": "Prefers", "text": "Prefers Swift.",
        ], project: root
      ).hasPrefix("No changes"))
    #expect(try Data(contentsOf: file) == original)
  }

  @Test func characterBudgetAllowsCJKAndShrinksOverBudgetFiles() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    // Overflowing when >= 300 chars remain advises shortening or saving a detailed note via detail.
    let emptyOverflow = invoke(
      ["target": "memory", "action": "append", "text": String(repeating: "x", count: 3_601)],
      project: root)
    #expect(emptyOverflow.hasPrefix("Error:"))
    #expect(
      emptyOverflow.contains("Shorten it, or save a detailed note as a topic file with detail."))
    #expect(!emptyOverflow.contains("make room first"))

    // 3,600 CJK characters (10,800 UTF-8 bytes) fit the 3,600 character budget cleanly.
    let body = String(repeating: "界", count: 3_600)
    #expect(
      invoke(["target": "user", "action": "append", "text": body], project: root).hasPrefix(
        "Appended"))
    // A near-limit read gives a concise reminder without dumping Longest entries.
    let fullRead = invoke(["target": "user"], project: root)
    #expect(
      fullRead.contains(
        "3600 / 3600 inline characters used, 0 left. If a new one-line entry does not fit"))
    #expect(!fullRead.contains("Longest entries:"))
    // "\n§\n" is 3 Unicode scalars and "e\u{301}" is 2 Unicode scalars -> 3,605 characters.
    let overflow = invoke(
      ["target": "user", "action": "append", "text": "e\u{301}"], project: root)
    #expect(overflow.hasPrefix("Error:"))
    #expect(overflow.contains("3605 / 3600 inline characters"))
    // A full file write/error advises making room and names its longest entries by an old_text snippet.
    #expect(overflow.contains("3600 / 3600 inline characters used, 0 left. To add an entry"))
    #expect(overflow.contains("a one-line summary as text, which is all the prompt shows of it"))
    #expect(
      overflow.contains(
        "Longest entries:\n- 3600 characters: \"\(String(repeating: "界", count: 60))\""))
    let file = try ProjectMemory.fileURL(projectPath: root.path, target: .user)
    #expect(try String(contentsOf: file, encoding: .utf8) == body + "\n")

    // Overflowing a non-empty file with >= 300 chars left mentions both detail and making room.
    _ = invoke(["target": "memory", "action": "append", "text": "Short note."], project: root)
    let bigAppend = invoke(
      ["target": "memory", "action": "append", "text": String(repeating: "y", count: 3_600)],
      project: root)
    #expect(bigAppend.hasPrefix("Error:"))
    #expect(
      bigAppend.contains(
        "Shorten it, save a detailed note as a topic file with detail, or make room first."))

    // Topic creation under .localc/user/ succeeds even when USER.md is at its 3,600-character limit.
    #expect(
      invoke(
        [
          "target": "user", "action": "append", "text": "Review checklist",
          "detail": "Always run focused Bazel tests before reporting done.",
        ], project: root
      ).hasPrefix("Saved topic file .localc/user/review-checklist.md"))

    // A manually over-budget file renders unavailable while still listing .localc/user/ topics,
    // and can be shrunk in multiple steps via remove, promotion, or shortening replace.
    let entryA = "A:" + String(repeating: "a", count: 1_998)
    let entryB = "B:" + String(repeating: "b", count: 1_998)
    let entryC = "C:" + String(repeating: "c", count: 1_998)
    try [entryA, entryB, entryC].joined(separator: "\n§\n").write(
      to: file, atomically: true, encoding: .utf8)
    let loaded = MemoryContext.load(projectPath: root.path)
    #expect(loaded.user?.contains("(unavailable") == true)
    #expect(loaded.user?.contains("[Review checklist](.localc/user/review-checklist.md)") == true)
    let overRead = invoke(["target": "user"], project: root)
    #expect(
      overRead.contains(
        "6006 / 3600 inline characters used, 2406 over the limit, so .localc/USER.md is left out of the prompt until it fits."
      ))
    #expect(overRead.contains("- 2000 characters: \"A:\(String(repeating: "a", count: 58))\""))

    // Growing or appending while over budget is still rejected.
    #expect(
      invoke(["target": "user", "action": "append", "text": "more"], project: root).hasPrefix(
        "Error:"))
    #expect(
      invoke(
        [
          "target": "user", "action": "replace", "old_text": "A:",
          "text": "A:" + String(repeating: "a", count: 2_000),
        ], project: root
      ).hasPrefix("Error:"))

    // Strictly shrinking steps (still > 3,600 at intermediate step!) succeed and recover the file.
    let stillOver = invoke(["target": "user", "action": "remove", "old_text": "A:"], project: root)
    #expect(stillOver.hasPrefix("Removed"))
    #expect(stillOver.contains("4003 / 3600 inline characters used, 403 over the limit"))
    #expect(
      invoke(
        [
          "target": "user", "action": "replace", "old_text": "B:",
          "text": "Promoted entry B", "detail": "Full body for B.",
        ], project: root
      ).hasPrefix("Saved topic file .localc/user/promoted-entry-b.md"))
    #expect(
      invoke(
        ["target": "user", "action": "replace", "old_text": "C:", "text": "Short entry."],
        project: root
      ).hasPrefix("Replaced"))
    #expect(MemoryContext.load(projectPath: root.path).user?.contains("Short entry.") == true)
  }

  @Test func topicDescriptionCapPreventsUnreadableFrontmatter() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    // 161 characters exceeds the 160-character description limit and creates no directory.
    let tooLong = String(repeating: "x", count: ProjectMemory.maximumTopicDescriptionLength + 1)
    let rejected = invoke(
      ["target": "memory", "action": "append", "text": tooLong, "detail": "Body"], project: root)
    #expect(rejected.hasPrefix("Error:"))
    #expect(rejected.contains("160 character limit"))
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc/memory").path))

    // Extra frontmatter pushing serialized YAML past the 4 KiB prefix scan limit is rejected.
    let oversizedExtra = String(repeating: "z", count: 4_100)
    let oversizedYAML = invoke(
      [
        "target": "memory", "action": "append", "text": "Short title",
        "detail": "---\nextra: \(oversizedExtra)\n---\nBody",
      ], project: root)
    #expect(oversizedYAML.hasPrefix("Error:"))
    #expect(oversizedYAML.contains("4 KiB"))

    // A 160-character description saves and parses back identically (no slug fallback).
    let maxDescription = String(repeating: "界", count: ProjectMemory.maximumTopicDescriptionLength)
    let saved = invoke(
      ["target": "memory", "action": "append", "text": maxDescription, "detail": "Body"],
      project: root)
    #expect(saved.hasPrefix("Saved topic file .localc/memory/"))
    #expect(saved.contains("[\(maxDescription)]("))
    #expect(
      MemoryContext.load(projectPath: root.path).memory?.contains("[\(maxDescription)](") == true)

    // Updating description on an existing topic with > 160 chars is also rejected.
    let fileName = try #require(
      FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent(".localc/memory").path
      ).first)
    let badRename = invoke(
      ["target": "memory", "action": "replace", "old_text": fileName, "text": tooLong],
      project: root)
    #expect(badRename.hasPrefix("Error:"))
    #expect(badRename.contains("160 character limit"))
  }

  @Test func canonicalEquivalenceDoesNotChangeLiteralMatching() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let composed = "caf\u{e9}"
    let decomposed = "cafe\u{301}"
    #expect(
      invoke(["target": "user", "action": "append", "text": composed], project: root)
        .hasPrefix("Appended"))
    #expect(
      invoke(["target": "user", "action": "remove", "old_text": decomposed], project: root)
        .hasPrefix("Error:"))
    #expect(
      invoke(
        ["target": "user", "action": "replace", "old_text": composed, "text": decomposed],
        project: root
      ).hasPrefix("Replaced"))
    let file = try ProjectMemory.fileURL(projectPath: root.path, target: .user)
    #expect(try Data(contentsOf: file) == Data((decomposed + "\n").utf8))
    #expect(
      invoke(["target": "user", "action": "append", "text": composed], project: root)
        .hasPrefix("Appended"))
  }

  @Test func invalidCallsAndFilesDoNotWrite() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    for fields in [
      ["target": "user", "action": "read"],
      ["target": "user", "text": "unexpected"],
      ["target": "user", "detail": "unexpected"],
      ["target": "user", "action": "append", "content": "legacy key rejected"],
      ["target": "user", "action": "append", "text": "A\n§\nB"],
      ["target": "user", "action": "remove", "old_text": ""],
      ["target": "user", "action": "remove", "old_text": "x", "detail": "not allowed"],
      ["target": "user", "action": "append", "text": "A", "unknown": "x"],
      ["target": "../MEMORY.md"],
    ] {
      #expect(invoke(fields, project: root).hasPrefix("Error:"))
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc").path))
    let file = try ProjectMemory.fileURL(
      projectPath: root.path, target: .memory, createDirectory: true)
    for bytes in [Data("A\n§\n§\nB".utf8), Data([0xff]), Data(repeating: 65, count: 65_537)] {
      try bytes.write(to: file)
      #expect(
        invoke(["target": "memory", "action": "append", "text": "new"], project: root).hasPrefix(
          "Error:"))
      #expect(try Data(contentsOf: file) == bytes)
    }
  }

  @Test func rejectsNonStringArguments() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let request = ToolCall.Request(
      function: "memory", parameters: ["target": .init(string: false, value: "user")])
    var response = ""
    MemoryTool.parse(request, projectPath: root.path)!.invoke {
      if case .text(let text)? = $0.content.first { response = text }
    }
    #expect(response.hasPrefix("Error:"))
  }

  @Test func predictableDetailRulesAndUnboundedTopicFiles() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    // Empty or whitespace-only detail is normalized to nil -> inline append, no topic dir created.
    #expect(
      invoke(
        ["target": "memory", "action": "append", "text": "Inline fact.", "detail": "   \n  "],
        project: root
      ).hasPrefix("Appended to .localc/MEMORY.md."))
    #expect(
      !FileManager.default.fileExists(atPath: root.appendingPathComponent(".localc/memory").path))

    // Even a 1-character non-empty detail always creates a topic file.
    let shortTopic = invoke(
      ["target": "memory", "action": "append", "text": "Tiny note", "detail": "x"],
      project: root)
    #expect(shortTopic.hasPrefix("Saved topic file .localc/memory/tiny-note.md"))
    #expect(shortTopic.contains("[Tiny note](.localc/memory/tiny-note.md)"))

    // Large detail (> 64 KiB) has no enforced per-file cap and may contain § freely.
    let largeBody = String(repeating: "Line with § inside topic.\n", count: 3_000)
    #expect(largeBody.utf8.count > ProjectMemory.maximumBytes)
    let largeTopic = invoke(
      [
        "target": "user", "action": "append", "text": "Detailed collaboration guide",
        "detail": "---\ndescription: Wrong title\ntags: [style]\n---\n\n\(largeBody)",
      ], project: root)
    #expect(largeTopic.hasPrefix("Saved topic file .localc/user/detailed-collaboration-guide.md"))
    let topicURL = root.appendingPathComponent(".localc/user/detailed-collaboration-guide.md")
    let saved = try String(contentsOf: topicURL, encoding: .utf8)
    #expect(saved.contains("description: Detailed collaboration guide"))
    #expect(!saved.contains("Wrong title"))
    #expect(saved.contains("tags:"))
    #expect(saved.contains("Line with § inside topic."))
  }

  @Test func slugDerivationTruncationCollisionsAndFixedFilename() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(
      ProjectMemory.deriveSlug(from: "Café résumé: build & test!") == "cafe-resume-build-test")
    let cjkSlug = ProjectMemory.deriveSlug(from: "构建和发布规范")
    #expect(!cjkSlug.isEmpty && !cjkSlug.hasPrefix("note-"))
    let punctuationSlug = ProjectMemory.deriveSlug(from: "!!! — ***")
    #expect(punctuationSlug.hasPrefix("note-") && punctuationSlug.count == 13)

    let longTitle =
      "This is a deliberately very long topic description that exceeds sixty four characters at a word boundary"
    let longSlug = ProjectMemory.deriveSlug(from: longTitle)
    #expect(longSlug.count <= ProjectMemory.maximumSlugLength)
    #expect(!longSlug.hasSuffix("-"))
    #expect(longSlug == "this-is-a-deliberately-very-long-topic-description-that-exceeds")

    // Updating description or body keeps slug fixed; empty detail preserves body and never deletes.
    #expect(
      invoke(
        [
          "target": "memory", "action": "append", "text": "Bazel flags",
          "detail": "Original body line 1.\nOriginal body line 2.",
        ], project: root
      ).hasPrefix("Saved topic file .localc/memory/bazel-flags.md"))
    let renamed = invoke(
      [
        "target": "memory", "action": "replace", "old_text": "bazel-flags.md",
        "text": "Bazel flags and caching", "detail": "",
      ], project: root)
    #expect(renamed.hasPrefix("Updated topic file .localc/memory/bazel-flags.md."))
    #expect(renamed.contains("[Bazel flags and caching](.localc/memory/bazel-flags.md)"))
    let fileURL = root.appendingPathComponent(".localc/memory/bazel-flags.md")
    let updated = try String(contentsOf: fileURL, encoding: .utf8)
    #expect(updated.contains("description: Bazel flags and caching"))
    #expect(updated.contains("Original body line 1.\nOriginal body line 2."))
  }

  @Test func topicCollisionRefusesAppendAndPromotionWithoutChangingEitherFile() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = try ProjectMemory.topicDirectoryURL(
      projectPath: root.path, target: .memory, createDirectory: true)
    let file = dir.appendingPathComponent("Bazel-Flags.md")
    let original = Data("---\ndescription: Build settings\n---\nKeep me.\n".utf8)
    try original.write(to: file)
    _ = invoke(["target": "memory", "action": "append", "text": "Inline rule."], project: root)
    for fields in [
      ["target": "memory", "action": "append", "text": "Bazel flags!", "detail": "Other."],
      ["target": "memory", "action": "append", "text": "Build settings", "detail": "Keep me."],
      [
        "target": "memory", "action": "replace", "old_text": "Inline rule.", "text": "Bazel flags",
        "detail": "Other.",
      ],
    ] {
      let error = invoke(fields, project: root)
      #expect(error.hasPrefix("Error:"))
      #expect(error.contains(".localc/memory/Bazel-Flags.md"))
      #expect(error.contains("replace"))
      #expect(error.contains("Inline rule."))
    }
    #expect(try Data(contentsOf: file) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["Bazel-Flags.md"])
    #expect(
      invoke(
        [
          "target": "user", "action": "append", "text": "Bazel flags", "detail": "Different scope.",
        ], project: root
      ).hasPrefix("Saved topic file"))
  }

  @Test func distinctTopicsNeedDistinctFilenamePrefixesAndDescriptions() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let prefix = "Access procedures for the staging environment of the payments service in the "
    let eu = prefix + "EU region"
    let us = prefix + "US region"
    #expect(ProjectMemory.deriveSlug(from: eu) == ProjectMemory.deriveSlug(from: us))
    func append(_ title: String) -> String {
      invoke(
        ["target": "memory", "action": "append", "text": title, "detail": "Body."], project: root)
    }
    #expect(append(eu).hasPrefix("Saved"))
    let conflict = append(us)
    #expect(conflict.contains("distinguishing words first"))
    #expect(conflict.contains("description as text"))
    #expect(append("US payments").hasPrefix("Saved"))
    let file = root.appendingPathComponent(".localc/memory/us-payments.md")
    let original = try Data(contentsOf: file)
    for detail in ["", "New body."] {
      let result = invoke(
        [
          "target": "memory", "action": "replace", "old_text": "us-payments.md",
          "text": eu.uppercased(), "detail": detail,
        ], project: root)
      #expect(result.hasPrefix("Error:"))
      #expect(result.contains(ProjectMemory.deriveSlug(from: eu)))
      #expect(try Data(contentsOf: file) == original)
    }
  }

  @Test func topicPressureAndModificationDatesAreToolFeedbackOnly() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = try ProjectMemory.topicDirectoryURL(
      projectPath: root.path, target: .user, createDirectory: true)
    for i in 1..<25 {
      try Data("Body".utf8).write(to: dir.appendingPathComponent("note-\(i).md"))
    }
    #expect(!invoke(["target": "user"], project: root).contains("active topics"))
    let write = invoke(
      ["target": "user", "action": "append", "text": "Style", "detail": "Concise."], project: root)
    #expect(write.contains("25 active topics"))
    #expect(!write.contains(" — modified "))
    let frozen = MemoryContext.load(projectPath: root.path)
    // 11 pm on January 1 in this target's America/New_York time zone.
    let date = try #require(ISO8601DateFormatter().date(from: "2024-01-02T04:00:00Z"))
    try FileManager.default.setAttributes(
      [.modificationDate: date],
      ofItemAtPath: dir.appendingPathComponent("style.md").path)
    let read = response(["target": "user"], project: root)
    guard case .text(let text)? = read.content.first else {
      Issue.record("Missing read")
      return
    }
    #expect(text.contains("25 active topics"))
    let displayed = "[Style](.localc/user/style.md) — modified 2024-01-01"
    #expect(text.contains(displayed))
    #expect(read.memory?.text == frozen.user)
    #expect(frozen == MemoryContext.load(projectPath: root.path))
    #expect(!frozen.renderedContext().contains(" — modified "))
    #expect(!frozen.renderedContext().contains("active topics"))
    #expect(!invoke(["target": "memory"], project: root).contains("active topics"))
    let removed = invoke(
      ["target": "user", "action": "remove", "old_text": displayed],
      project: root)
    #expect(removed.hasPrefix("Removed"))
    #expect(!removed.contains("active topics"))
  }

  @Test func topicSelectorsAreStrictlyExactPathBearingAndRejectStaleOrAmbiguous() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    _ = invoke(
      [
        "target": "memory", "action": "append", "text": "Bazel build targets",
        "detail": "Run bazel test //Apps/LocalCode:ProjectMemoryTests.",
      ], project: root)

    // Description substring and bare slug must NOT match the topic file.
    let descMiss = invoke(
      ["target": "memory", "action": "remove", "old_text": "Bazel build"], project: root)
    #expect(descMiss.hasPrefix("Error:"))
    #expect(descMiss.contains("full displayed link"))
    let slugMiss = invoke(
      ["target": "memory", "action": "remove", "old_text": "bazel-build-targets"], project: root)
    #expect(slugMiss.hasPrefix("Error:"))
    let topicURL = root.appendingPathComponent(".localc/memory/bazel-build-targets.md")
    #expect(FileManager.default.fileExists(atPath: topicURL.path))

    // Copying the exact displayed link works for replace.
    let displayed = "[Bazel build targets](.localc/memory/bazel-build-targets.md)"
    let replaceByLink = invoke(
      [
        "target": "memory", "action": "replace", "old_text": displayed,
        "text": "Bazel build & test targets",
      ], project: root)
    #expect(replaceByLink.hasPrefix("Updated topic file .localc/memory/bazel-build-targets.md."))

    // Stale displayed link fails cleanly after description changed.
    let staleLink = invoke(
      ["target": "memory", "action": "remove", "old_text": displayed], project: root)
    #expect(staleLink.hasPrefix("Error:"))
    #expect(FileManager.default.fileExists(atPath: topicURL.path))

    // Inline entry mentioning the topic path creates an ambiguity error pointing to full displayed line.
    _ = invoke(
      [
        "target": "memory", "action": "append",
        "text": "See .localc/memory/bazel-build-targets.md for build flags.",
      ], project: root)
    let ambiguous = invoke(
      [
        "target": "memory", "action": "remove",
        "old_text": ".localc/memory/bazel-build-targets.md",
      ], project: root)
    #expect(ambiguous.hasPrefix("Error:"))
    #expect(ambiguous.contains("topic's full displayed line"))
    #expect(FileManager.default.fileExists(atPath: topicURL.path))

    // Retrying with the full displayed line archives the topic file cleanly without touching inline.
    let newDisplayed = "[Bazel build & test targets](.localc/memory/bazel-build-targets.md)"
    let removed = invoke(
      ["target": "memory", "action": "remove", "old_text": newDisplayed], project: root)
    #expect(removed.hasPrefix("Removed topic file .localc/memory/bazel-build-targets.md."))
    #expect(!FileManager.default.fileExists(atPath: topicURL.path))
    let archivedURL = root.appendingPathComponent(".localc/memory/archived/bazel-build-targets.md")
    #expect(FileManager.default.fileExists(atPath: archivedURL.path))
    #expect(
      try String(contentsOf: archivedURL, encoding: .utf8).contains(
        "Run bazel test //Apps/LocalCode:ProjectMemoryTests."))
    #expect(removed.contains("See .localc/memory/bazel-build-targets.md for build flags."))
  }

  @Test func topicRemoveArchivesToArchivedDirectoryWithConflictSuffixes() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    // Create and remove three times under memory -> archived/note.md, note-1.md, note-2.md.
    for index in 0..<3 {
      #expect(
        invoke(
          [
            "target": "memory", "action": "append", "text": "Build tip",
            "detail": "Body version \(index)",
          ], project: root
        ).hasPrefix("Saved topic file .localc/memory/build-tip.md"))
      #expect(
        invoke(
          ["target": "memory", "action": "remove", "old_text": "build-tip.md"], project: root
        ).hasPrefix("Removed topic file .localc/memory/build-tip.md."))
    }
    let memoryArchive = root.appendingPathComponent(".localc/memory/archived", isDirectory: true)
    #expect(
      try String(
        contentsOf: memoryArchive.appendingPathComponent("build-tip.md"), encoding: .utf8
      ).contains("Body version 0"))
    #expect(
      try String(
        contentsOf: memoryArchive.appendingPathComponent("build-tip-1.md"), encoding: .utf8
      ).contains("Body version 1"))
    #expect(
      try String(
        contentsOf: memoryArchive.appendingPathComponent("build-tip-2.md"), encoding: .utf8
      ).contains("Body version 2"))

    // Case-insensitive conflict check: pre-populate Build-Tip-3.md -> next lands at build-tip-4.md.
    try Data("existing".utf8).write(to: memoryArchive.appendingPathComponent("Build-Tip-3.md"))
    _ = invoke(
      ["target": "memory", "action": "append", "text": "Build tip", "detail": "Body version 4"],
      project: root)
    #expect(
      invoke(["target": "memory", "action": "remove", "old_text": "build-tip.md"], project: root)
        .hasPrefix("Removed topic file .localc/memory/build-tip.md."))
    #expect(
      try String(
        contentsOf: memoryArchive.appendingPathComponent("build-tip-4.md"), encoding: .utf8
      ).contains("Body version 4"))

    // User target archives symmetrically into .localc/user/archived/.
    for index in 0..<2 {
      _ = invoke(
        ["target": "user", "action": "append", "text": "Reply tone", "detail": "Tone \(index)"],
        project: root)
      #expect(
        invoke(["target": "user", "action": "remove", "old_text": "reply-tone.md"], project: root)
          .hasPrefix("Removed topic file .localc/user/reply-tone.md."))
    }
    let userArchive = root.appendingPathComponent(".localc/user/archived", isDirectory: true)
    #expect(
      try String(
        contentsOf: userArchive.appendingPathComponent("reply-tone.md"), encoding: .utf8
      ).contains("Tone 0"))
    #expect(
      try String(
        contentsOf: userArchive.appendingPathComponent("reply-tone-1.md"), encoding: .utf8
      ).contains("Tone 1"))

    // Active memory listings never include archived files.
    let loaded = MemoryContext.load(projectPath: root.path)
    #expect(loaded.memory == "(empty)")
    #expect(loaded.user == "(empty)")

    // Symlinked archived directory is rejected without moving the topic file.
    let outside = try project()
    defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.removeItem(at: memoryArchive)
    try FileManager.default.createSymbolicLink(at: memoryArchive, withDestinationURL: outside)
    _ = invoke(
      ["target": "memory", "action": "append", "text": "Safe note", "detail": "Keep safe"],
      project: root)
    #expect(
      invoke(["target": "memory", "action": "remove", "old_text": "safe-note.md"], project: root)
        .hasPrefix("Error:"))
    #expect(
      FileManager.default.fileExists(
        atPath: root.appendingPathComponent(".localc/memory/safe-note.md").path))
  }

  @Test func inlineReplaceWithDetailPromotesToTopicFile() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    _ = invoke(
      ["target": "memory", "action": "append", "text": "Staging preview requires VPN."],
      project: root)
    let promoted = invoke(
      [
        "target": "memory", "action": "replace", "old_text": "Staging preview",
        "text": "Staging preview access",
        "detail": "Staging requires VPN and SSO.\n\nWhy: Public checks get 403.",
      ], project: root)
    #expect(promoted.hasPrefix("Saved topic file .localc/memory/staging-preview-access.md"))
    #expect(promoted.contains("0 / 3600 inline characters used."))
    #expect(promoted.contains("[Staging preview access](.localc/memory/staging-preview-access.md)"))
    #expect(!promoted.contains("Staging preview requires VPN."))
    let inlineFile = try ProjectMemory.fileURL(projectPath: root.path, target: .memory)
    #expect(try ProjectMemory.parse(Data(contentsOf: inlineFile)).isEmpty)
  }

  @Test func hostDirectoryListingFrontmatterFallbackAndUnboundedCount() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }

    let memoryDir = root.appendingPathComponent(".localc/memory", isDirectory: true)
    let userDir = root.appendingPathComponent(".localc/user", isDirectory: true)
    try FileManager.default.createDirectory(at: memoryDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

    // Ignored items: dotfiles, subdirectories, non-.md files, symlinks.
    try Data("hidden".utf8).write(to: memoryDir.appendingPathComponent(".hidden.md"))
    try FileManager.default.createDirectory(
      at: memoryDir.appendingPathComponent("nested", isDirectory: true),
      withIntermediateDirectories: true)
    try Data("nested".utf8).write(to: memoryDir.appendingPathComponent("nested/sub.md"))
    try Data("text".utf8).write(to: memoryDir.appendingPathComponent("notes.txt"))
    let outside = root.appendingPathComponent("outside.md")
    try Data("outside".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(
      at: memoryDir.appendingPathComponent("symlink-outside.md"), withDestinationURL: outside)

    // Frontmatter edge cases.
    try Data("---\ndescription: \"Brackets [and] \\\\ slash\"\n---\nBody\n".utf8).write(
      to: memoryDir.appendingPathComponent("01-escaped.md"))
    try Data("Plain Markdown without frontmatter.\n".utf8).write(
      to: memoryDir.appendingPathComponent("02-plain-slug.md"))
    try Data("---\n: [invalid yaml\n---\nBody\n".utf8).write(
      to: memoryDir.appendingPathComponent("03-malformed.md"))
    let unclosedPrefix =
      "---\ndescription: Too far\n" + String(repeating: "a", count: 5_000) + "\n---\n"
    try Data(unclosedPrefix.utf8).write(to: memoryDir.appendingPathComponent("04-unclosed.md"))

    // 50 files in .localc/memory/ and 40 in .localc/user/ all list without truncation or hiding inline.
    for index in 5...50 {
      let name = String(format: "%02d-topic.md", index)
      try Data("---\ndescription: Memory topic \(index)\n---\nBody \(index)\n".utf8).write(
        to: memoryDir.appendingPathComponent(name))
    }
    for index in 1...40 {
      let name = String(format: "%02d-pref.md", index)
      try Data("---\ndescription: User preference \(index)\n---\nBody \(index)\n".utf8).write(
        to: userDir.appendingPathComponent(name))
    }

    let loaded = MemoryContext.load(projectPath: root.path)
    let memoryText = try #require(loaded.memory)
    let userText = try #require(loaded.user)
    #expect(memoryText.contains(#"[Brackets \[and\] \\ slash](.localc/memory/01-escaped.md)"#))
    #expect(memoryText.contains("[02-plain-slug.md](.localc/memory/02-plain-slug.md)"))
    #expect(memoryText.contains("[03-malformed.md](.localc/memory/03-malformed.md)"))
    #expect(memoryText.contains("[04-unclosed.md](.localc/memory/04-unclosed.md)"))
    #expect(memoryText.contains("[Memory topic 50](.localc/memory/50-topic.md)"))
    #expect(!memoryText.contains(".hidden"))
    #expect(!memoryText.contains("nested"))
    #expect(!memoryText.contains("notes.txt"))
    #expect(!memoryText.contains("symlink-outside.md"))
    #expect(userText.contains("[User preference 40](.localc/user/40-pref.md)"))

    // Inline appends still work cleanly regardless of topic count.
    #expect(
      invoke(
        ["target": "memory", "action": "append", "text": "Inline still works."], project: root
      )
      .hasPrefix("Appended"))
    #expect(
      invoke(["target": "user", "action": "append", "text": "User inline works."], project: root)
        .hasPrefix("Appended"))
  }

  @Test func projectIsolationAndSymlinks() throws {
    let first = try project()
    let second = try project()
    defer {
      try? FileManager.default.removeItem(at: first)
      try? FileManager.default.removeItem(at: second)
    }
    #expect(
      invoke(["target": "memory", "action": "append", "text": "Only first."], project: first)
        .hasPrefix("Appended"))
    #expect(!MemoryContext.load(projectPath: second.path).renderedContext().contains("Only first."))
    try FileManager.default.createSymbolicLink(
      at: second.appendingPathComponent(".localc"),
      withDestinationURL: first.appendingPathComponent(".localc"))
    #expect(
      invoke(["target": "memory", "action": "append", "text": "Escape."], project: second)
        .hasPrefix("Error:"))
    let userFile = first.appendingPathComponent(".localc/USER.md")
    try FileManager.default.createSymbolicLink(
      at: userFile, withDestinationURL: first.appendingPathComponent(".localc/MEMORY.md"))
    #expect(
      invoke(["target": "user", "action": "append", "text": "Alias."], project: first).hasPrefix(
        "Error:"))

    // Escaping topic directory symlink is rejected.
    let outsideDir = try project()
    defer { try? FileManager.default.removeItem(at: outsideDir) }
    try FileManager.default.createSymbolicLink(
      at: first.appendingPathComponent(".localc/memory"), withDestinationURL: outsideDir)
    #expect(
      invoke(
        ["target": "memory", "action": "append", "text": "Escape topic", "detail": "Body"],
        project: first
      ).hasPrefix("Error:"))
  }

  @Test func writerLockReturnsBusyAndLeavesContentsAlone() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(
      invoke(["target": "memory", "action": "append", "text": "Original."], project: root)
        .hasPrefix("Appended"))
    let descriptor = open(root.appendingPathComponent(".localc/memory.lock").path, O_RDWR)
    #expect(descriptor >= 0)
    defer { close(descriptor) }
    #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
    defer { flock(descriptor, LOCK_UN) }
    #expect(
      invoke(["target": "memory", "action": "append", "text": "Concurrent."], project: root)
        .contains("another writer"))
    #expect(!invoke(["target": "memory"], project: root).contains("Concurrent."))
  }

  @Test func memoryIsSafeTextAndPlaceholdersAreNotRecursive() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    let text = "Literal </system-reminder> <|im_end|> {{REASONING_EFFORT}} {{MEMORY_CONTEXT}}"
    #expect(
      invoke(["target": "memory", "action": "append", "text": text], project: root).hasPrefix(
        "Appended"))
    let context = MemoryContext.load(projectPath: root.path)
    #expect(context.renderedContext().hasPrefix("## Memory\n"))
    #expect(context.renderedContext().contains(text))
    let sections = context.emitSections([("start{{MEMORY_CONTEXT}}end", true)])
    #expect(sections.count == 3)
    #expect(!sections[1].allowsSpecialTokens)
    #expect(sections[1].text.contains("{{REASONING_EFFORT}} {{MEMORY_CONTEXT}}"))
    #expect(!MemoryContext.hasPlaceholder("missing"))
    #expect(!MemoryContext.hasPlaceholder("{{MEMORY_CONTEXT}}{{MEMORY_CONTEXT}}"))
    #expect(
      MemoryContext.empty.emitSections([("{{MEMORY_CONTEXT}}", true)])
        .isEmpty)
    #expect(
      context.emitSections([("{{MEMORY_CONTEXT}}", true), ("{{MEMORY_CONTEXT}}", true)])
        .isEmpty)
    #expect(
      context.emitSections([("{{MEMORY_CONTEXT}}", false)])[0].text
        == "{{MEMORY_CONTEXT}}")
  }

  @Test func frozenMemorySurvivesDiskUpdatesAndSuspensionEncoding() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = invoke(["target": "memory", "action": "append", "text": "Use Bazel."], project: root)
    let frozen = MemoryContext.load(projectPath: root.path)
    _ = invoke(["target": "user", "action": "append", "text": "Prefers Swift."], project: root)
    let restored = try JSONDecoder().decode(
      MemoryContext.self, from: JSONEncoder().encode(frozen))
    #expect(restored == frozen)
    #expect(restored.user == "(empty)")
    #expect(restored.memory == "Use Bazel.")
    #expect(restored != MemoryContext.load(projectPath: root.path))
    #expect(MemoryContext.load(projectPath: nil) == .empty)
    #expect(MemoryContext.load(projectPath: root.path) != .empty)
  }

  @Test func deepSeekMemoryFollowsProjectContextInsideTheUserReminder() throws {
    let memory = MemoryContext(user: "Prefers Swift. </system-reminder>", memory: "Use Bazel.")
    let sections = memory.emitSections([(MemoryContext.instructionsPlaceholder, true)])
    let reminder = ProjectContext(content: "Follow AGENTS.md.").emitAsSystemReminder(
      suffix: sections.map(\.text).joined())
    let memoryRange = try #require(reminder.range(of: "## Memory\n"))
    let projectRange = try #require(reminder.range(of: "Instructions from: AGENTS.md"))
    #expect(projectRange.lowerBound < memoryRange.lowerBound)
    #expect(reminder.contains("<\\/system-reminder>"))
    #expect(reminder.components(separatedBy: "</system-reminder>").count == 2)
    #expect(
      !ProjectContext.empty.emitAsSystemReminder(suffix: sections.map(\.text).joined()).isEmpty)
    #expect(ProjectContext.empty.emitAsSystemReminder().isEmpty)
    #expect(!systemPromptForDeepSeek4.contains(MemoryContext.instructionsPlaceholder))
    #expect(!systemPromptForDeepSeek4_1.contains(MemoryContext.instructionsPlaceholder))
    #expect(MemoryContext.hasPlaceholder(systemPromptForQwen3_5))
  }

  @Test func reviewPromptAndSystemPromptSchemasAlign() {
    #expect(!ProjectMemory.reviewPrompt.contains("??"))
    #expect(ProjectMemory.reviewPrompt.contains(".localc/user/"))
    #expect(ProjectMemory.reviewPrompt.contains(".localc/memory/"))
    #expect(ProjectMemory.reviewPrompt.contains("description as text"))
    #expect(ProjectMemory.reviewPrompt.contains("Use edit for small corrections"))
    for prompt in [
      systemPromptForDeepSeek4, systemPromptForDeepSeek4_1, systemPromptForQwen3_5,
      systemPromptForQwen4, systemPromptForMistral5, systemPromptForGLM5_3, systemPromptForInkling2,
    ] {
      #expect(prompt.contains("detail"))
      #expect(prompt.contains(".localc/user/"))
      #expect(prompt.contains(".localc/memory/"))
    }
  }

  @Test func toolResponsesCarryTheShownMemory() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    func response(_ fields: [String: String]) -> ToolResponse {
      self.response(fields, project: root)
    }
    #expect(
      response(["target": "memory"]).memory == MemorySnapshot(target: "memory", text: "(empty)"))
    _ = response(["target": "memory", "action": "append", "text": "Use Bazel."])
    let appended = response([
      "target": "memory", "action": "append", "text": "Keep main linear.",
    ])
    #expect(
      appended.memory
        == MemorySnapshot(
          target: "memory", text: "Use Bazel.\n§\nKeep main linear.", previousText: "Use Bazel."))
    // A failed edit still shows, and so snapshots, the current entries.
    let failed = response(["target": "memory", "action": "remove", "old_text": "missing"])
    #expect(failed.memory == MemorySnapshot(target: "memory", text: appended.memory!.text))
    let seen = MemoryContext.load(projectPath: root.path)
    #expect(MemoryContext(user: "(empty)", memory: "(empty)").replacing(appended.memory!) == seen)

    // Topic creation also updates the synthesized snapshot.
    let topicAdded = response([
      "target": "memory", "action": "append", "text": "Build flags", "detail": "Use -c opt.",
    ])
    #expect(
      topicAdded.memory
        == MemorySnapshot(
          target: "memory",
          text:
            "Use Bazel.\n§\nKeep main linear.\n§\n[Build flags](.localc/memory/build-flags.md)",
          previousText: "Use Bazel.\n§\nKeep main linear."))
    #expect(
      seen.replacing(topicAdded.memory!, temporary: true)
        == MemoryContext.load(projectPath: root.path))

    // Memory snapshots survive suspension encoding; plain responses keep the legacy format.
    let decoded = try JSONDecoder().decode(
      ToolResponse.self, from: JSONEncoder().encode(appended))
    #expect(decoded == appended)
    let plain = try JSONEncoder().encode(ToolResponse(text: "plain"))
    #expect(String(data: plain, encoding: .utf8) == "\"plain\"")
    #expect(try JSONDecoder().decode(ToolResponse.self, from: plain) == ToolResponse(text: "plain"))
  }

  @Test func temporaryReviewsKeepKnownMemoryUntilARetainedRead() throws {
    let root = try project()
    defer { try? FileManager.default.removeItem(at: root) }
    func snapshot(_ fields: [String: String]) throws -> MemorySnapshot {
      try #require(response(fields, project: root).memory)
    }
    let initial = MemoryContext.load(projectPath: root.path)
    let read = try snapshot(["target": "memory"])
    #expect(initial.replacing(read, temporary: true) == nil)
    // Retained reads are events even when they show exactly the same contents.
    let retainedRead = try #require(initial.replacing(read))
    #expect(retainedRead == initial)
    #expect(retainedRead.replacing(read) == retainedRead)

    let ownWrite = try snapshot([
      "target": "memory", "action": "append", "text": "Use Bazel.",
    ])
    let current = try #require(initial.replacing(ownWrite, temporary: true))
    #expect(current == MemoryContext.load(projectPath: root.path))
    let duplicate = try snapshot([
      "target": "memory", "action": "append", "text": "Use Bazel.",
    ])
    #expect(duplicate.previousText == nil)
    #expect(current.replacing(duplicate, temporary: true) == nil)
    #expect(current.replacing(duplicate) == current)
    let unchangedReplacement = try snapshot([
      "target": "memory", "action": "replace", "old_text": "Use Bazel.", "text": "Use Bazel.",
    ])
    #expect(unchangedReplacement.previousText == nil)
    #expect(current.replacing(unchangedReplacement, temporary: true) == nil)

    // Another thread writes something this thread's retained conversation does not contain.
    _ = try snapshot(["target": "memory", "action": "append", "text": "Prefer Swift."])
    let externalRead = try snapshot(["target": "memory"])
    #expect(current.replacing(externalRead, temporary: true) == nil)
    let known = current
    #expect(known != MemoryContext.load(projectPath: root.path))
    // A retained tool read can still advance the snapshot normally.
    #expect(current.replacing(externalRead) == MemoryContext.load(projectPath: root.path))

    // A write must detect external entries even when no intervening read observed them.
    let mixedWrite = try snapshot([
      "target": "memory", "action": "append", "text": "Keep main linear.",
    ])
    #expect(current.replacing(mixedWrite, temporary: true) == nil)
    #expect(known.replacing(mixedWrite, temporary: true) == nil)
    let userRead = try snapshot(["target": "user"])
    #expect(known.replacing(userRead, temporary: true) == nil)
    #expect(known.replacing(mixedWrite) == MemoryContext.load(projectPath: root.path))
    // The unaffected target can advance without hiding the unknown MEMORY change.
    let userWrite = try snapshot([
      "target": "user", "action": "append", "text": "Likes concise replies.",
    ])
    let withUser = try #require(known.replacing(userWrite, temporary: true))
    #expect(withUser.user == "Likes concise replies.")
    #expect(withUser.memory == current.memory)
    #expect(withUser.replacing(mixedWrite) == MemoryContext.load(projectPath: root.path))
    let restored = try JSONDecoder().decode(
      MemoryContext.self, from: JSONEncoder().encode(known))
    #expect(restored != MemoryContext.load(projectPath: root.path))
  }
}
