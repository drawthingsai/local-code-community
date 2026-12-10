//
//  MarkdownToken.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// Defines the basic Markdown building blocks the editor works with (bold,
// links, code, LaTeX, etc.), plus shared text attributes.
import Foundation

extension NSAttributedString.Key {
  public static let wikiLinkID = NSAttributedString.Key("NodeLinkID")
  public static let taskCheckbox = NSAttributedString.Key("TaskCheckbox")

  #if canImport(UIKit)
    // The AppKit renderer declares these keys beside its TextKit layout
    // fragment. UIKit does not compile that renderer, but its native styler
    // uses the same attribute names for overlays.
    static let latexImage = NSAttributedString.Key("LatexRenderedImage")
    static let latexBounds = NSAttributedString.Key("LatexImageBounds")
    static let latexIsBlock = NSAttributedString.Key("LatexIsBlock")
    static let latexBlockOffsetY = NSAttributedString.Key("LatexBlockOffsetY")
    static let codeBlockBackground = NSAttributedString.Key("CodeBlockBackground")
  #endif
}

enum MarkdownTokenKind: Equatable {
  case italic
  case boldItalic
  case bold
  case link
  case wikiLink
  case heading
  /// One blockquote line; `markerRanges[0]` is the `>` run, nesting = count of `>`.
  case blockquote
  case codeBlock
  case inlineCode
  case blockLatex
  case inlineLatex
  case imageEmbed
  case imageLink
  case table
  /// A CommonMark backslash escape; marker is the `\`, content the escaped literal char.
  case backslashEscape
  /// A span contributed by a registered `MarkdownExtension`,
  /// carrying the extension's id (e.g. `.extensionSpan("highlight")`).
  case extensionSpan(String)
  /// A fenced block contributed by a registered `MarkdownExtension`,
  /// carrying the extension's id (e.g. `.extensionBlock("container")`).
  case extensionBlock(String)
}

struct MarkdownToken {
  let kind: MarkdownTokenKind
  let range: NSRange
  let contentRange: NSRange
  let markerRanges: [NSRange]
}

extension MarkdownToken {
  func standaloneParagraphRange(in text: NSString) -> NSRange? {
    let paragraphRange = text.paragraphRange(for: range)
    let paragraphText = text.substring(with: paragraphRange) as NSString
    let tokenRelativeRange = NSRange(
      location: range.location - paragraphRange.location,
      length: range.length
    )
    let mutableParagraph = paragraphText.mutableCopy() as! NSMutableString
    mutableParagraph.replaceCharacters(in: tokenRelativeRange, with: "")
    // Block LaTeX in a quote has the quote's markers before it, which are not text beside it.
    if quotedBlockLatexLines(in: text) != nil {
      var markersEnd = 0
      while let end = BlockLevelTokenizer.quoteMarkerEnd(
        in: mutableParagraph, lineStart: markersEnd, contentEnd: tokenRelativeRange.location)
      {
        markersEnd = end
      }
      mutableParagraph.deleteCharacters(in: NSRange(location: 0, length: markersEnd))
    }
    return mutableParagraph.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? paragraphRange : nil
  }

  /// The math of a block-LaTeX token in a quote, line by line, or nil for a token that is not in
  /// one. Such a token starts after its quote's `>` markers, one for a level of quote, and spans
  /// those of each of its lines after the first. A line here starts after as many markers as the
  /// first line has; a `>` after them is math.
  func quotedBlockLatexLines(in text: NSString) -> [NSRange]? {
    guard kind == .blockLatex else { return nil }
    let firstLine = text.lineRange(for: NSRange(location: range.location, length: 0))
    var depth = 0
    var markersEnd = firstLine.location
    while let end = BlockLevelTokenizer.quoteMarkerEnd(
      in: text, lineStart: markersEnd, contentEnd: range.location)
    {
      markersEnd = end
      depth += 1
    }
    guard depth > 0,
      text.substring(with: NSRange(location: markersEnd, length: range.location - markersEnd))
        .trimmingCharacters(in: .whitespaces).isEmpty
    else { return nil }
    var lines: [NSRange] = []
    var location = contentRange.location
    let end = NSMaxRange(contentRange)
    while location < end {
      let line = text.lineRange(for: NSRange(location: location, length: 0))
      if line.location > firstLine.location {
        for _ in 0..<depth {
          guard
            let markerEnd = BlockLevelTokenizer.quoteMarkerEnd(
              in: text, lineStart: location, contentEnd: NSMaxRange(line))
          else { break }
          location = markerEnd
        }
        location = min(location, end)
      }
      lines.append(NSRange(location: location, length: min(NSMaxRange(line), end) - location))
      location = NSMaxRange(line)
    }
    return lines
  }

  func containsSelectionOrStandaloneParagraph(_ selectionLocation: Int, in text: NSString) -> Bool {
    let start = range.location
    let end = NSMaxRange(range) - 1
    if selectionLocation >= start && selectionLocation <= end {
      return true
    }

    guard let paragraphRange = standaloneParagraphRange(in: text) else {
      return false
    }
    let paragraphEnd = NSMaxRange(paragraphRange)
    // Reveal source when caret is at document end right after the image, unless that line ends in a newline.
    let endsWithNewline =
      paragraphEnd > paragraphRange.location
      && (text.character(at: paragraphEnd - 1) == 0x0A
        || text.character(at: paragraphEnd - 1) == 0x0D)
    let isAtLastParagraphEnd =
      selectionLocation == text.length
      && paragraphEnd == text.length && !endsWithNewline
    return (selectionLocation >= paragraphRange.location && selectionLocation < paragraphEnd)
      || isAtLastParagraphEnd
  }
}
