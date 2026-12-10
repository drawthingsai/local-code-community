//
//  QuotedBlockLatexEditorTests.swift
//  MarkdownEngineTests
//
//  Block LaTeX in a quote has a token, which the UIKit styler renders. The AppKit editor does
//  not render it, and nothing there that handles block LaTeX may take it for one on lines of
//  its own: it stays the quote's text.
//

import AppKit
import SwiftUI
import Testing

@testable import MarkdownEngine

@MainActor
@Suite("Block LaTeX in a quote stays text in the AppKit editor")
struct QuotedBlockLatexEditorTests {

  @Test func parsedDocumentLeavesItOut() {
    let coordinator = NativeTextViewCoordinator(
      text: .constant(""), fontName: "SF Pro Text", fontSize: 14,
      isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil
    )
    let text = "> $$x$$\n> next\n\n$$y$$\n"
    let parsed = coordinator.parsedDocument(for: text)

    #expect(
      parsed.blockLatexTokens.map { (text as NSString).substring(with: $0.range) } == ["$$y$$"])
    #expect(parsed.tokens.filter { $0.kind == .blockLatex }.count == 1)
    #expect(parsed.classified.blockLatex.count == 1)
  }

  @Test func typingAfterItStaysOnItsLine() {
    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))

    // After block LaTeX on lines of its own, what is typed goes to the next line.
    textView.string = "$$x$$\nnext"
    #expect(
      MarkdownInputHandler.handleBlockLatexAutoWrap(
        textView: textView, affectedCharRange: NSRange(location: 5, length: 0),
        replacementString: "!", blockLatexTokens: nil))
    #expect(textView.string == "$$x$$\n!next")

    // In a quote that would put it before the next line's marker.
    textView.string = "> $$x$$\n> next"
    #expect(
      !MarkdownInputHandler.handleBlockLatexAutoWrap(
        textView: textView, affectedCharRange: NSRange(location: 7, length: 0),
        replacementString: "!", blockLatexTokens: nil))
    #expect(textView.string == "> $$x$$\n> next")
  }
}
