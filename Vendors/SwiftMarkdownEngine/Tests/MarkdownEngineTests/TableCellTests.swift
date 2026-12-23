//
//  TableCellTests.swift
//  MarkdownEngineTests
//
//  Table cells reuse the shared `InlineParser` (one parser, one truth) instead
//  of a separate regex re-implementation — so a cell formats identically to
//  body text, including nested emphasis the old per-cell regexes could not do.
//

import AppKit
import Testing

@testable import MarkdownEngine

@MainActor
@Suite("Table cell inline formatting")
struct TableCellTests {

  private func cell(_ raw: String, header: Bool = false) -> NSAttributedString {
    _ = NSApplication.shared
    let cfg = MarkdownEditorConfiguration.default
    return MarkdownStyler.formattedCellString(
      raw, baseFont: NSFont.systemFont(ofSize: 14), header: header,
      theme: cfg.theme, codeBackgroundColor: .clear, latex: cfg.services.latex,
      extensions: [HighlightExtension(), StrikethroughExtension()]
    )
  }

  /// Symbolic traits of the font on the first occurrence of `ch` in the
  /// (marker-stripped) rendered string.
  private func traits(_ s: NSAttributedString, _ ch: Character) -> NSFontDescriptor.SymbolicTraits {
    let ns = s.string as NSString
    let idx = ns.range(of: String(ch)).location
    guard idx != NSNotFound,
      let font = s.attribute(.font, at: idx, effectiveRange: nil) as? NSFont
    else { return [] }
    return font.fontDescriptor.symbolicTraits
  }

  @Test func plainCellHasNoEmphasis() {
    let s = cell("hello")
    #expect(s.string == "hello")
    #expect(!traits(s, "h").contains(.bold))
    #expect(!traits(s, "h").contains(.italic))
  }

  @Test func boldItalicStripMarkers() {
    #expect(cell("a **b** c").string == "a b c")
    #expect(traits(cell("a **b** c"), "b").contains(.bold))
    #expect(traits(cell("a *b* c"), "b").contains(.italic))
    #expect(traits(cell("***z***"), "z").contains(.bold))
    #expect(traits(cell("***z***"), "z").contains(.italic))
  }

  @Test func inlineCodeGetsCodeBackground() {
    let s = cell("`x`")
    #expect(s.string == "x")
    #expect(s.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
  }

  @Test func strikethroughIsApplied() {
    let s = cell("~~gone~~")
    #expect(s.string == "gone")
    #expect(s.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) != nil)
  }

  @Test func highlightIsApplied() {
    let s = cell("==note==")
    #expect(s.string == "note")
    #expect(s.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
  }

  @Test func headerCellStartsBold() {
    #expect(traits(cell("h", header: true), "h").contains(.bold))
  }

  @Test func linkDestinationsRespectCellBoundaries() throws {
    for rows in [
      "| ` | [spec](spec.md) | ` |",
      "| ` | [spec](spec.md) | |\n| | | ` |",
      "| ![ | [spec](spec.md) | |",
      "| [[ | [spec](spec.md) | ]] |",
      "| ![[ | [spec](spec.md) | ]] |",
      "| $10 | [spec](spec.md) | 20$ |",
      #"| \( | [spec](spec.md) | \) |"#,
    ] {
      let table = try #require(MarkdownTableParser.parse("| A | B | C |\n|---|---|---|\n" + rows))
      #expect(
        table.linkCells(registry: .empty).destinations.map(\.string) == ["spec.md"], "\(rows)")
    }
  }

  @Test func linkDestinationsPreserveExactURLSpelling() throws {
    let table = try #require(
      MarkdownTableParser.parse("| A | B |\n|---|---|\n| [a](caf\u{E9}) | [b](cafe\u{301}) |"))
    #expect(table.linkCells(registry: .empty).destinations.count == 2)
  }

  @Test func repeatedLinkCellsShareTheirParse() throws {
    let table = try #require(
      MarkdownTableParser.parse(
        """
        | [a](file.md) | Plain |
        |---|---|
        | [a](file.md) | [b](file.md) |
        """))
    let cells = table.linkCells(registry: .empty)
    #expect(cells.destinations.map(\.string) == ["file.md"])
    #expect(Set(cells.nodes.keys.map(\.string)) == ["[a](file.md)", "[b](file.md)"])
  }

  private struct TableResolver: MarkdownLinkResolver {
    let context: String?
    let resolve: @Sendable (String) -> URL?

    var tableLinkCacheKey: AnyHashable? { context }
    func url(for destination: String) -> URL? { resolve(destination) }
  }

  @Test func appendingRowsResolvesOnlyNewDestinations() {
    let first = MarkdownTable.UTF8Key(string: "<file.md>")
    let rejected = MarkdownTable.UTF8Key(string: "denied")
    let next = MarkdownTable.UTF8Key(string: "new.md")
    let file = URL(fileURLWithPath: "/project/file.md")
    let initial = MarkdownTableLinks(
      resolver: TableResolver(context: "project") { $0 == "file.md" ? file : nil },
      previous: nil, edit: nil, textLength: 50)
    #expect(initial.url(for: first) == file)
    #expect(initial.url(for: rejected) == nil)

    let appended = MarkdownTableLinks(
      resolver: TableResolver(context: "project") { destination in
        #expect(destination == "new.md")
        return file.deletingLastPathComponent().appendingPathComponent(destination)
      },
      previous: initial,
      edit: ParseEditDescriptor(editedRange: NSRange(location: 50, length: 10), delta: 10),
      textLength: 60)
    #expect(appended.url(for: first) == file)
    #expect(appended.url(for: rejected) == nil)
    #expect(appended.url(for: next)?.lastPathComponent == "new.md")
  }

  @Test func tableLinksRequireAnAppendAndMatchingContext() {
    let path = MarkdownTable.UTF8Key(string: "file.md")
    let file = URL(fileURLWithPath: "/project/file.md")
    let append = ParseEditDescriptor(editedRange: NSRange(location: 50, length: 1), delta: 1)
    let insert = ParseEditDescriptor(editedRange: NSRange(location: 10, length: 1), delta: 1)
    let replace = ParseEditDescriptor(editedRange: NSRange(location: 49, length: 2), delta: 1)
    let changes: [(String?, String?, ParseEditDescriptor?)] = [
      ("project", "revoked", append),
      ("project", nil, append),
      (nil, nil, append),
      ("project", "project", nil),
      ("project", "project", insert),
      ("project", "project", replace),
    ]
    for (before, after, edit) in changes {
      let initial = MarkdownTableLinks(
        resolver: TableResolver(context: before) { _ in file },
        previous: nil, edit: nil, textLength: 50)
      #expect(initial.url(for: path) == file)
      let updated = MarkdownTableLinks(
        resolver: TableResolver(context: after) { _ in nil },
        previous: initial, edit: edit, textLength: 51)
      #expect(updated.url(for: path) == nil)
    }
  }

  @Test func longDestinationsHashTheirInterior() {
    let prefix = String(repeating: "a", count: 128)
    let suffix = String(repeating: "b", count: 512)
    let keys = (100..<200).map { MarkdownTable.UTF8Key(string: "\(prefix)\($0)\(suffix)") }
    // Sampling just the start, middle and end gives this entire group one hash.
    #expect(Set(keys.map(\.hashValue)).count > 1)
  }

  @Test func tableKeyKeepsContiguousUTF8ForCocoaSubstrings() {
    let source = String(repeating: "| 文档 → [cafe\u{301}](file.md) |\n", count: 100)
    let prefix = "before\n"
    let document = (prefix + source + "after") as NSString
    let slice = document.substring(
      with: NSRange(location: prefix.utf16.count, length: source.utf16.count))
    let key = MarkdownTable.UTF8Key(string: slice)
    #expect(key.string.isContiguousUTF8)
    #expect(key.string.utf8.elementsEqual(source.utf8))
  }

  @Test func tableKeyHashesIncludeFieldBoundaries() {
    let hashes = (0...32).map { split in
      var hasher = Hasher()
      hasher.combine(MarkdownTable.UTF8Key(string: String(repeating: "a", count: split)))
      hasher.combine(MarkdownTable.UTF8Key(string: String(repeating: "a", count: 32 - split)))
      return hasher.finalize()
    }
    #expect(Set(hashes).count > 1)
  }

  @Test func linkDestinationsIncludeFormattedLinksAndSkipOpaqueContent() throws {
    let table = try #require(
      MarkdownTableParser.parse(
        """
        | **[docs](docs.md)** | `[code](skip.md)` |
        |---|---|
        | ~~[old](old.md)~~ | ![image](skip.png) | [extra](skip.md) |
        """))
    let registry = ExtensionRegistry(extensions: [StrikethroughExtension()])
    let links = table.linkCells(registry: registry)
    #expect(Set(links.destinations.map(\.string)) == ["docs.md", "old.md"])
  }

  /// The headline win: the old per-cell regex `\*\*([^*]+)\*\*` cannot match
  /// emphasis nested inside emphasis (the `[^*]+` stops at the inner `*`), so
  /// `**a *b* c**` left `a`/`c` unbolded. The shared InlineParser composes to
  /// any depth.
  @Test func nestedEmphasisComposesToAnyDepth() {
    let s = cell("**a *b* c**")
    #expect(traits(s, "a").contains(.bold))
    #expect(!traits(s, "a").contains(.italic))
    #expect(traits(s, "b").contains(.bold))
    #expect(traits(s, "b").contains(.italic))
    #expect(traits(s, "c").contains(.bold))
  }
}
