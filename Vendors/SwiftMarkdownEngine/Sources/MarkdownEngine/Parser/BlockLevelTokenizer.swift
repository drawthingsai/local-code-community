//
//  BlockLevelTokenizer.swift
//  MarkdownEngine
//
//  Builds the block-level MarkdownTokens (heading, blockquote, fenced code,
//  table, block LaTeX) directly from already-classified block substrings —
//  replacing the legacy `parseTokens` regexes. Inline tokens come from the AST
//  (`InlineParser` → `InlineASTAdapter`); this only covers block-level kinds.
//
//  Token shapes are reproduced 1:1 from the old regex tokenizer so every
//  downstream consumer (ContextMenu, code/LaTeX detection, the NSImage render
//  passes) sees identical tokens. A parity check pins that during the swap.
//

import Foundation

enum BlockLevelTokenizer {

  private static let dollar: unichar = 0x24
  private static let backslash: unichar = 0x5C
  private static let lbracket: unichar = 0x5B
  private static let hash: unichar = 0x23
  private static let pipe: unichar = 0x7C
  private static let gt: unichar = 0x3E
  private static let dash: unichar = 0x2D
  private static let colon: unichar = 0x3A
  private static let space: unichar = 0x20
  private static let tab: unichar = 0x09
  private static let lf: unichar = 0x0A
  private static let cr: unichar = 0x0D

  private static func isWS(_ c: unichar) -> Bool { c == space || c == tab }

  /// Content end (excludes trailing CR/LF) and next-line start for the line at `start`.
  private static func line(in s: NSString, from start: Int) -> (contentEnd: Int, nextStart: Int) {
    let len = s.length
    var i = start
    while i < len, s.character(at: i) != lf, s.character(at: i) != cr { i += 1 }
    let contentEnd = i
    if i < len, s.character(at: i) == cr { i += 1 }
    if i < len, s.character(at: i) == lf { i += 1 }
    return (contentEnd, i)
  }

  /// Block-level tokens for one block substring, dispatched by its kind.
  static func tokens(for kind: BlockKind, in sub: NSString, registry: ExtensionRegistry = .empty)
    -> [MarkdownToken]
  {
    switch kind {
    case .fencedCode: return codeBlock(in: sub)
    case .heading: return heading(in: sub)
    case .blockquote: return blockquote(in: sub)
    case .table: return table(in: sub)
    case .blockLatex: return blockLatex(in: sub)
    case .ext(let id):
      return extensionBlock(
        in: sub, id: id,
        fence: registry.blockEntry(for: id)?.fence ?? "")
    case .paragraph, .list, .thematicBreak, .blank:
      // Safety-net table scan; tables/block LaTeX are their own blocks now, inline `$$…$$` stays plain.
      return table(in: sub)
    }
  }

  // MARK: - Extension fenced block  (open fence line … closing fence line / EOF)

  private static func extensionBlock(in s: NSString, id: String, fence: String) -> [MarkdownToken] {
    let len = s.length
    guard len > 0 else { return [] }
    let afterOpenLine = line(in: s, from: 0).nextStart
    // Closing fence: the LAST line, when it starts with the fence (the
    // block parser guarantees no interior fence line).
    var closeStart = -1
    var closeEnd = -1
    if afterOpenLine < len, !fence.isEmpty {
      var lineStart = afterOpenLine
      while lineStart < len {
        let (contentEnd, next) = line(in: s, from: lineStart)
        if next >= len {
          let text = s.substring(with: NSRange(location: lineStart, length: contentEnd - lineStart))
          if text.hasPrefix(fence) {
            closeStart = lineStart
            closeEnd = contentEnd
          }
          break
        }
        if next <= lineStart { break }
        lineStart = next
      }
    }
    let contentEnd = closeStart >= 0 ? closeStart : len
    var markers = [NSRange(location: 0, length: afterOpenLine)]
    if closeStart >= 0 {
      markers.append(NSRange(location: closeStart, length: closeEnd - closeStart))
    }
    return [
      MarkdownToken(
        kind: .extensionBlock(id),
        range: NSRange(location: 0, length: len),
        contentRange: NSRange(location: afterOpenLine, length: max(0, contentEnd - afterOpenLine)),
        markerRanges: markers)
    ]
  }

  // MARK: - Heading  (legacy `^\s*(#{1,6}) +(.*)$`)

  private static func heading(in s: NSString) -> [MarkdownToken] {
    let len = s.length
    var i = 0
    while i < len, isWS(s.character(at: i)) { i += 1 }
    let hashStart = i
    while i < len, s.character(at: i) == hash { i += 1 }
    let hashEnd = i
    guard hashEnd > hashStart, hashEnd - hashStart <= 6,
      hashEnd < len, s.character(at: hashEnd) == space
    else { return [] }
    var contentStart = hashEnd
    while contentStart < len, s.character(at: contentStart) == space { contentStart += 1 }
    let lineEnd = line(in: s, from: 0).contentEnd
    let tokenRange = NSRange(location: hashStart, length: lineEnd - hashStart)
    let markers = [
      NSRange(location: hashStart, length: hashEnd - hashStart),
      NSRange(location: hashEnd, length: 1),
    ]
    let content = NSRange(location: contentStart, length: max(0, lineEnd - contentStart))
    return [
      MarkdownToken(kind: .heading, range: tokenRange, contentRange: content, markerRanges: markers)
    ]
  }

  // MARK: - Blockquote  (legacy `^[ \t]{0,3}((?:>[ \t]?)+)(.*)$`, one token per line)

  private static func blockquote(in s: NSString) -> [MarkdownToken] {
    let len = s.length
    var tokens: [MarkdownToken] = []
    var lineStart = 0
    while lineStart < len {
      let (contentEnd, nextStart) = line(in: s, from: lineStart)
      var i = lineStart
      var indent = 0
      while i < contentEnd, indent < 3, isWS(s.character(at: i)) {
        i += 1
        indent += 1
      }
      let markerStart = i
      if i < contentEnd, s.character(at: i) == gt {
        while i < contentEnd, s.character(at: i) == gt {
          i += 1
          if i < contentEnd, isWS(s.character(at: i)) { i += 1 }
        }
        let markerEnd = i
        tokens.append(
          MarkdownToken(
            kind: .blockquote,
            range: NSRange(location: lineStart, length: contentEnd - lineStart),
            contentRange: NSRange(location: markerEnd, length: contentEnd - markerEnd),
            markerRanges: [NSRange(location: markerStart, length: markerEnd - markerStart)]))
      }
      if nextStart <= lineStart { break }
      lineStart = nextStart
    }
    // Display math among the lines comes after the lines' tokens, so its styling is the later one.
    if s.range(of: "\\[").location != NSNotFound || s.range(of: "$$").location != NSNotFound {
      // Its lines are the block parser's, which end at a line or paragraph separator too.
      var lines: [(start: Int, end: Int)] = []
      var location = 0
      while location < len {
        let line = s.lineRange(for: NSRange(location: location, length: 0))
        lines.append((line.location, NSMaxRange(line)))
        location = NSMaxRange(line)
      }
      tokens += quotedBlockLatex(in: s, lines: lines)
    }
    return tokens
  }

  /// Where the `>` that starts a quote's line ends, with the space after it, or nil when the line
  /// from `lineStart` to `contentEnd` is not a quote's. This is one level of quote: the line of a
  /// quote in a quote has another marker after this one.
  static func quoteMarkerEnd(in s: NSString, lineStart: Int, contentEnd: Int) -> Int? {
    var i = lineStart
    var indent = 0
    while i < contentEnd, indent < 3, isWS(s.character(at: i)) {
      i += 1
      indent += 1
    }
    guard i < contentEnd, s.character(at: i) == gt else { return nil }
    i += 1
    if i < contentEnd, isWS(s.character(at: i)) { i += 1 }
    return i
  }

  /// Display math in a quote: `\[ … \]` or `$$ … $$` on lines of its own, by the rules for one
  /// outside a quote, read off the quote's lines without their markers. `lines` are the quote's
  /// lines in `s`, each from where its marker starts to the end of its line break.
  ///
  /// A token starts after its quote's markers and spans those of each of its lines after the
  /// first (see `MarkdownToken.quotedBlockLatexLines`). Only one marker goes for a level of quote,
  /// so in `> $$`, `> x`, `> > 0`, `> $$` the second `>` of the third line is math. A quote in the
  /// quote is read the same way, one level in, and math there ends with that quote. A `$$ … $$`
  /// beside text stays text, as it was.
  private static func quotedBlockLatex(in s: NSString, lines: [(start: Int, end: Int)])
    -> [MarkdownToken]
  {
    // The quote without its markers, and where each of its lines starts there and in `s`.
    let content = NSMutableString()
    var contentLines: [(start: Int, source: Int, end: Int)] = []
    for line in lines {
      let source = quoteMarkerEnd(in: s, lineStart: line.start, contentEnd: line.end) ?? line.start
      contentLines.append((content.length, source, line.end))
      content.append(s.substring(with: NSRange(location: source, length: line.end - source)))
    }
    guard
      content.range(of: "\\[").location != NSNotFound
        || content.range(of: "$$").location != NSNotFound
    else { return [] }
    func source(_ location: Int) -> Int {
      // The last line that starts at or before the location.
      var low = 0
      var high = contentLines.count - 1
      while low < high {
        let middle = (low + high + 1) / 2
        if contentLines[middle].start <= location { low = middle } else { high = middle - 1 }
      }
      return contentLines[low].source + location - contentLines[low].start
    }
    func source(_ range: NSRange) -> NSRange {
      // An end at the start of a line is after that line's marker, so the math up to a closing
      // delimiter that starts its line reaches the delimiter, as it does outside a quote.
      let start = source(range.location)
      return NSRange(location: start, length: source(NSMaxRange(range)) - start)
    }
    var tokens: [MarkdownToken] = []
    var lineIndex = 0
    for block in BlockParser.computeBlocks(content as String) {
      if block.kind == .blockLatex {
        let blockText = content.substring(with: block.range) as NSString
        let math = blockLatex(in: blockText)
        guard math.count == 1, let token = math.first else { continue }
        let beside =
          blockText.substring(to: token.range.location)
          + blockText.substring(from: NSMaxRange(token.range))
        guard beside.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
        func shifted(_ range: NSRange) -> NSRange {
          source(NSRange(location: range.location + block.range.location, length: range.length))
        }
        tokens.append(
          MarkdownToken(
            kind: .blockLatex, range: shifted(token.range),
            contentRange: shifted(token.contentRange),
            markerRanges: token.markerRanges.map(shifted)))
      } else if block.kind == .blockquote {
        var quoted: [(start: Int, end: Int)] = []
        while lineIndex < contentLines.count, contentLines[lineIndex].start < block.range.location {
          lineIndex += 1
        }
        while lineIndex < contentLines.count,
          contentLines[lineIndex].start < NSMaxRange(block.range)
        {
          quoted.append((contentLines[lineIndex].source, contentLines[lineIndex].end))
          lineIndex += 1
        }
        tokens += quotedBlockLatex(in: s, lines: quoted)
      }
    }
    return tokens
  }

  // MARK: - Fenced code  (legacy ```lang\n…\n```)

  private static func codeBlock(in s: NSString) -> [MarkdownToken] {
    let len = s.length
    guard len >= 3 else { return [] }
    let openLine = line(in: s, from: 0)
    guard
      let openingFence = BacktickFence.match(
        in: s, lineRange: NSRange(location: 0, length: openLine.contentEnd))
    else { return [] }
    let afterOpenLine = openLine.nextStart
    var lineStart = afterOpenLine
    var closingLineStart = -1
    var closingMarkerEnd = -1
    while lineStart < len {
      let currentLine = line(in: s, from: lineStart)
      if let closingFence = BacktickFence.match(
        in: s,
        lineRange: NSRange(location: lineStart, length: currentLine.contentEnd - lineStart)
      ), closingFence.closes(openingFence) {
        closingLineStart = lineStart
        closingMarkerEnd = closingFence.markerLocation + closingFence.length
        break
      }
      let next = currentLine.nextStart
      if next <= lineStart { break }
      lineStart = next
    }
    guard closingMarkerEnd >= 0 else { return [] }  // no closing fence → legacy didn't match
    return [
      MarkdownToken(
        kind: .codeBlock,
        range: NSRange(location: 0, length: closingMarkerEnd),
        contentRange: NSRange(location: afterOpenLine, length: closingLineStart - afterOpenLine),
        markerRanges: [
          NSRange(location: 0, length: afterOpenLine),
          NSRange(location: closingLineStart, length: closingMarkerEnd - closingLineStart),
        ])
    ]
  }

  // MARK: - Table  (legacy header `|…|` + separator `|-…-|` + data rows)

  private static func table(in s: NSString) -> [MarkdownToken] {
    let len = s.length
    var tokens: [MarkdownToken] = []
    var lineStart = 0
    while lineStart < len {
      let (contentEnd, nextStart) = line(in: s, from: lineStart)
      if isTableRow(s, lineStart, contentEnd), nextStart < len {
        let (sepEnd, afterSep) = line(in: s, from: nextStart)
        if isTableSeparator(s, nextStart, sepEnd) {
          var rowEnd = sepEnd
          var cursor = afterSep
          while cursor < len {
            let (cEnd, cNext) = line(in: s, from: cursor)
            guard isTableRow(s, cursor, cEnd) else { break }
            rowEnd = cEnd
            if cNext <= cursor {
              cursor = cEnd
              break
            }
            cursor = cNext
          }
          tokens.append(
            MarkdownToken(
              kind: .table,
              range: NSRange(location: lineStart, length: rowEnd - lineStart),
              contentRange: NSRange(location: lineStart, length: rowEnd - lineStart),
              markerRanges: []))
          lineStart = cursor
          continue
        }
      }
      if nextStart <= lineStart { break }
      lineStart = nextStart
    }
    return tokens
  }

  /// `^[ \t]*\|.+\|[ \t]*$` — a pipe, ≥1 char, a pipe (trailing ws allowed).
  private static func isTableRow(_ s: NSString, _ start: Int, _ end: Int) -> Bool {
    var i = start
    while i < end, isWS(s.character(at: i)) { i += 1 }
    guard i < end, s.character(at: i) == pipe else { return false }
    var j = end
    while j > i, isWS(s.character(at: j - 1)) { j -= 1 }
    guard j - 1 > i, s.character(at: j - 1) == pipe else { return false }
    return (j - 1) - (i + 1) >= 1
  }

  /// `^[ \t]*\|[- \t:|]+\|[ \t]*$` — outer pipes, inner only `- : | space tab`.
  private static func isTableSeparator(_ s: NSString, _ start: Int, _ end: Int) -> Bool {
    var i = start
    while i < end, isWS(s.character(at: i)) { i += 1 }
    guard i < end, s.character(at: i) == pipe else { return false }
    var j = end
    while j > i, isWS(s.character(at: j - 1)) { j -= 1 }
    guard j - 1 > i, s.character(at: j - 1) == pipe else { return false }
    var k = i + 1
    var count = 0
    while k < j - 1 {
      let c = s.character(at: k)
      guard c == dash || c == space || c == tab || c == colon || c == pipe else { return false }
      count += 1
      k += 1
    }
    return count >= 1
  }

  // MARK: - Block LaTeX  (legacy `(?s)(?<!\$)\$\$(.+?)\$\$`, and `\[…\]`)

  private static func blockLatex(in s: NSString) -> [MarkdownToken] {
    let len = s.length
    // `\[…\]`: the block parser makes this block only when `\]` is the last thing in it. It
    // reads both delimiters off lines it has trimmed of all white space, which is more than
    // spaces, tabs and line breaks: a no-break space or a paragraph separator too.
    let notWhiteSpace = CharacterSet.whitespacesAndNewlines.inverted
    let start = s.rangeOfCharacter(from: notWhiteSpace).location
    if start != NSNotFound, start + 1 < len, s.character(at: start) == backslash,
      s.character(at: start + 1) == lbracket
    {
      let end = NSMaxRange(s.rangeOfCharacter(from: notWhiteSpace, options: .backwards))
      guard end - start >= 4 else { return [] }
      return [
        MarkdownToken(
          kind: .blockLatex,
          range: NSRange(location: start, length: end - start),
          contentRange: NSRange(location: start + 2, length: end - start - 4),
          markerRanges: [
            NSRange(location: start, length: 2),
            NSRange(location: end - 2, length: 2),
          ])
      ]
    }
    var tokens: [MarkdownToken] = []
    var i = 0
    while i + 1 < len {
      if s.character(at: i) == dollar, s.character(at: i + 1) == dollar {
        if i > 0, s.character(at: i - 1) == dollar {
          i += 1
          continue
        }  // (?<!\$)
        var j = i + 2
        var closeAt = -1
        while j + 1 < len {
          if s.character(at: j) == dollar, s.character(at: j + 1) == dollar, j > i + 2 {
            closeAt = j
            break
          }
          j += 1
        }
        if closeAt >= 0 {
          tokens.append(
            MarkdownToken(
              kind: .blockLatex,
              range: NSRange(location: i, length: (closeAt + 2) - i),
              contentRange: NSRange(location: i + 2, length: closeAt - (i + 2)),
              markerRanges: [
                NSRange(location: i, length: 2),
                NSRange(location: closeAt, length: 2),
              ]))
          i = closeAt + 2
          continue
        }
      }
      i += 1
    }
    return tokens
  }
}
