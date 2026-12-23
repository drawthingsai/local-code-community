import Foundation

enum MarkdownTableAlignment {
  case left
  case center
  case right
}

struct MarkdownTable {
  /// Compare exact URL spellings and hash all bytes, including the middle of long paths.
  struct UTF8Key: Hashable {
    let string: String

    init(string: String) {
      // Keep the UTF-8 conversion of a Cocoa substring across cache lookups.
      var string = string
      string.makeContiguousUTF8()
      self.string = string
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.string.utf8.elementsEqual(rhs.string.utf8)
    }

    func hash(into hasher: inout Hasher) {
      var string = string
      string.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
      // Separate adjacent fields with a byte that cannot occur in UTF-8.
      hasher.combine(0xFF as UInt8)
    }
  }

  let header: [String]
  let alignments: [MarkdownTableAlignment]
  let rows: [[String]]

  struct LinkCells {
    var destinations = Set<UTF8Key>()
    var nodes: [UTF8Key: [InlineNode]] = [:]
  }

  /// Parse candidate cells once for both link collection and rendering.
  ///
  /// The document parser can pair delimiters across cells and hide a link between them.
  func linkCells(registry: ExtensionRegistry) -> LinkCells {
    var links = LinkCells()
    func collect(_ nodes: [InlineNode], in text: NSString) {
      for node in nodes {
        switch node {
        case .link(_, _, let destination, _, let children):
          links.destinations.insert(UTF8Key(string: text.substring(with: destination)))
          collect(children, in: text)
        case .emphasis(_, _, _, let children):
          collect(children, in: text)
        case .ext(let span):
          collect(span.children, in: text)
        default:
          break
        }
      }
    }
    for row in [header] + rows {
      for cell in row where cell.utf8.contains("](".utf8) {
        let key = UTF8Key(string: cell)
        guard links.nodes[key] == nil else { continue }
        let nodes = InlineParser.parse(cell, registry: registry)
        links.nodes[key] = nodes
        collect(nodes, in: cell as NSString)
      }
    }
    return links
  }
}

enum MarkdownTableParser {
  static func parse(_ source: String) -> MarkdownTable? {
    let rawLines = source.components(separatedBy: CharacterSet.newlines)
    let lines = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    guard lines.count >= 2 else { return nil }

    let header = parseRow(lines[0])
    let alignments = parseAlignments(lines[1])
    guard !header.isEmpty, !alignments.isEmpty else { return nil }

    let columnCount = max(header.count, alignments.count)
    let bodyLines = Array(lines.dropFirst(2))

    func pad<T>(_ array: [T], to count: Int, with fill: T) -> [T] {
      if array.count == count { return array }
      if array.count > count { return Array(array.prefix(count)) }
      return array + Array(repeating: fill, count: count - array.count)
    }

    let paddedHeader = pad(header, to: columnCount, with: "")
    let paddedAlign = pad(alignments, to: columnCount, with: .left)
    let rows = bodyLines.map { pad(parseRow($0), to: columnCount, with: "") }

    return MarkdownTable(header: paddedHeader, alignments: paddedAlign, rows: rows)
  }

  static func stableContentHash(for source: String) -> Int {
    var hasher = Hasher()
    hasher.combine("table-overlay-v1")
    hasher.combine(source)
    return hasher.finalize()
  }

  static func stableSourceID(for source: String, occurrenceIndex: Int) -> Int {
    var hasher = Hasher()
    hasher.combine("table-overlay-v2")
    hasher.combine(source)
    hasher.combine(occurrenceIndex)
    return hasher.finalize()
  }

  private static func parseRow(_ line: String) -> [String] {
    var s = line.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("|") { s.removeFirst() }
    if s.hasSuffix("|") { s.removeLast() }
    return s.split(separator: "|", omittingEmptySubsequences: false).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
  }

  private static func parseAlignments(_ line: String) -> [MarkdownTableAlignment] {
    let cells = parseRow(line)
    return cells.map { cell in
      let trimmed = cell.trimmingCharacters(in: .whitespaces)
      let leading = trimmed.hasPrefix(":")
      let trailing = trimmed.hasSuffix(":")
      switch (leading, trailing) {
      case (true, true): return .center
      case (false, true): return .right
      default: return .left
      }
    }
  }
}
