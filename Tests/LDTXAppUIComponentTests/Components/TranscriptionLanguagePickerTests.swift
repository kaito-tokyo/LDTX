// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @MainActor
  @Suite(.serialized)
  struct TranscriptionLanguagePickerIntegrationTestSuite {
    @Test("Search accepts language tags, English names and native names")
    func searchTerms() {
      let locales = ["gu-IN", "ja-JP"]
      for term in ["ja", " JA-jp ", "Japan", "日本語"] {
        expectEqual(TranscriptionLanguageSearch.results(in: locales, query: term).first, "ja-JP")
      }
      expectEqual(TranscriptionLanguageSearch.results(in: locales, query: "French"), [])
      expectEqual(TranscriptionLanguageSearch.results(in: locales, query: " "), locales)
    }

    @Test("Language search takes focus from character count and only commits on Return")
    func keyboardSelection() async throws {
      var language = "ja-JP"
      let picker = TranscriptionLanguagePicker(
        selection: Binding(get: { language }, set: { language = $0 }),
        locales: ["en-AU", "en-US", "ja-JP"])
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      let host = NSHostingView(rootView: picker.frame(width: 320, height: 50))
      host.frame = NSRect(x: 0, y: 60, width: 320, height: 50)
      let count = NSTextField(string: "60")
      count.frame = NSRect(x: 200, y: 10, width: 90, height: 24)
      window.contentView?.addSubview(host)
      window.contentView?.addSubview(count)
      window.center()
      window.makeKeyAndOrderFront(nil)

      func openSearch() async throws -> NSWindow {
        window.makeFirstResponder(count)
        await settleWorkspaceToolbar(window)
        expectTrue(count.currentEditor() != nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
          let event = try require(
            NSEvent.mouseEvent(
              with: type, location: NSPoint(x: 190, y: 85), modifierFlags: [], timestamp: 0,
              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
              clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
          window.sendEvent(event)
        }
        await settleWorkspaceToolbar(window)
        let popup = try require(window.childWindows?.first { $0.firstResponder is NSTextView })
        let editor = try require(popup.firstResponder as? NSTextView)
        expectEqual(editor.string, "")
        editor.insertText("en", replacementRange: editor.selectedRange())
        await settleWorkspaceToolbar(popup)
        expectEqual(editor.string, "en")
        return popup
      }

      func press(_ code: UInt16, _ text: String, in popup: NSWindow) async throws {
        let event = try require(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero,
            modifierFlags: [125, 126].contains(code) ? [.function, .numericPad] : [],
            timestamp: 0, windowNumber: popup.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        popup.sendEvent(event)
        await settleWorkspaceToolbar(window)
      }

      let first = try await openSearch()
      try await press(53, "\u{1b}", in: first)
      expectEqual(language, "ja-JP")
      let second = try await openSearch()
      try await press(125, "\u{f701}", in: second)
      expectEqual(language, "ja-JP")
      try await press(36, "\r", in: second)
      expectEqual(language, "en-US")
      let third = try await openSearch()
      try await press(125, "\u{f701}", in: third)
      try await press(126, "\u{f700}", in: third)
      try await press(36, "\r", in: third)
      expectEqual(language, "en-AU")
      expectEqual(count.stringValue, "60")
    }
  }
}
