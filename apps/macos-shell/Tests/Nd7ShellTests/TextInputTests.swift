import AppKit
import CNd7Render
import Foundation
import Testing

@testable import Nd7TerminalSurface

@MainActor
struct TextInputTests {
    /// Collects the bytes a surface sends to its shell.
    private final class Recorder: TerminalSurfaceDelegate {
        var input = Data()
        var text: String { String(decoding: input, as: UTF8.self) }

        func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
            input.append(data)
        }

        func surface(
            _ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int
        ) {}
        func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {}
        func surfaceDidRingBell(_ surface: any TerminalSurface) {}
        func surfaceDidReceiveClick(_ surface: any TerminalSurface) {}
        func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {}
        func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? { nil }
        func surface(_ surface: any TerminalSurface, didClickLink url: URL) {}
    }

    private func surfaceAndRecorder() -> (Nd7RenderSurface, Recorder) {
        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = Recorder()
        surface.delegate = recorder
        return (surface, recorder)
    }

    private let noRange = NSRange(location: NSNotFound, length: 0)

    @Test func sendsNothingWhileAnInputMethodComposes() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.setMarkedText(
            "ش",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: noRange
        )

        #expect(surface.hasMarkedText())
        #expect(surface.markedRange() == NSRange(location: 0, length: 1))
        #expect(recorder.input.isEmpty)
    }

    @Test func sendsTheComposedTextOnceTheInputMethodSettles() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.setMarkedText(
            "ش",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: noRange
        )

        surface.insertText("شب", replacementRange: noRange)

        #expect(recorder.text == "شب")
        #expect(!surface.hasMarkedText())
    }

    /// Where an input method would put its candidate window, with no window
    /// to convert into: the rectangle stays in the view's own coordinates.
    private func anchor(of surface: Nd7RenderSurface) -> NSRect {
        surface.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
    }

    /// The composition follows the cursor: a column to the right moves it one
    /// cell right, a new line moves it one row down the view, and the marked
    /// text overlay sits on the same cell.
    @Test func putsTheCompositionWhereTheCursorIs() throws {
        let (surface, _) = surfaceAndRecorder()

        surface.feed(Data("abc\r\nde".utf8))
        surface.renderForced()
        let thirdColumn = anchor(of: surface)
        surface.feed(Data("f".utf8))
        surface.renderForced()
        let fourthColumn = anchor(of: surface)
        surface.feed(Data("\r\ng".utf8))
        surface.renderForced()
        let rowBelow = anchor(of: surface)

        let cellWidth = fourthColumn.origin.x - thirdColumn.origin.x
        #expect(cellWidth > 0)
        #expect(abs(rowBelow.origin.x - (thirdColumn.origin.x - cellWidth)) < 0.5)
        #expect(abs(rowBelow.origin.y - (thirdColumn.origin.y - rowBelow.height)) < 0.5)

        surface.setMarkedText(
            "かん",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: noRange
        )
        let overlay = try #require(surface.subviews.first)
        #expect(abs(overlay.frame.origin.x - rowBelow.origin.x) < 0.5)
        #expect(abs(overlay.frame.origin.y - rowBelow.origin.y) < 0.5)
    }

    /// When the user has scrolled up into scrollback so the cursor is off
    /// screen, the anchor falls back to the pane's bottom-left cell.
    @Test func fallsBackToBottomLeftWhenTheCursorIsOffScreen() throws {
        let (surface, _) = surfaceAndRecorder()
        let handle = try #require(surface.surface)

        let lines = (0..<60).map { "line \($0)\r\n" }.joined()
        surface.feed(Data(lines.utf8))
        surface.renderForced()
        let atCursor = anchor(of: surface)
        #expect(atCursor.origin != .zero)

        _ = nd7_surface_scroll(handle, -30, 0, 0, 0)
        _ = nd7_surface_render_force(handle)
        let fallback = anchor(of: surface)
        #expect(fallback.origin == .zero)
        #expect(fallback.width > 0)
        #expect(fallback.height > 0)
    }

    /// The key the Arabic layout puts on the physical `A` key.
    @Test func sendsTheTextOfAKeyFromANonLatinLayout() {
        let (surface, recorder) = surfaceAndRecorder()
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "ش",
            charactersIgnoringModifiers: "ش",
            isARepeat: false,
            keyCode: 0
        ) else {
            Issue.record("AppKit refused to make the key event")
            return
        }

        surface.keyDown(with: event)

        #expect(recorder.text == "ش")
    }

    /// While an IME composition is active, Option shortcuts do not hijack keys
    /// or leak Meta sequences ahead of the composed text.
    @Test func doesNotHijackOptionShortcutsMidIMEComposition() throws {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            optionAsAlt: KeyMapping.optionAsAltBoth,
            onFrameOnScreen: nil
        )
        let recorder = Recorder()
        surface.delegate = recorder

        surface.setMarkedText(
            "かん",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: noRange
        )
        let leftOpt = NSEvent.ModifierFlags(
            rawValue: NSEvent.ModifierFlags.option.rawValue | KeyMapping.deviceLeftAltMask
        )
        let optLeft = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: leftOpt,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{F702}",
                charactersIgnoringModifiers: "\u{F702}",
                isARepeat: false,
                keyCode: 123
            )
        )
        surface.keyDown(with: optLeft)
        #expect(recorder.input.isEmpty)
        #expect(surface.hasMarkedText())
    }

    /// While an IME composition is active, Ctrl shortcuts (Ctrl+N/P/J/K/H/G)
    /// must flow through `interpretKeyEvents` instead of bypassing the IME.
    @Test func doesNotBypassIMEForControlShortcutsMidComposition() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.setMarkedText(
            "かん",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: noRange
        )

        let ctrlN = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.control],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{0E}",
                charactersIgnoringModifiers: "n",
                isARepeat: false,
                keyCode: 45 // kVK_ANSI_N
            )
        )
        surface.keyDown(with: ctrlN)
        #expect(recorder.input.isEmpty)
        #expect(surface.hasMarkedText())

        // Once composition finishes, Ctrl+N encodes normally to 0x0E.
        surface.unmarkText()
        surface.keyDown(with: ctrlN)
        #expect(recorder.input == Data([0x0E]))
    }

    /// Committing an active IME composition via Ctrl+M / Ctrl+J / Ctrl+K / Ctrl+L
    /// must emit the composed text instead of dropping it and encoding a raw Ctrl byte.
    @Test func committingIMECompositionWithControlKeyEmitsComposedText() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: noRange
        )

        let ctrlM = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.control],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "m",
                isARepeat: false,
                keyCode: 46 // kVK_ANSI_M
            )
        )

        // Simulate `interpretKeyEvents` invoking `insertText(_:replacementRange:)`
        // while `Ctrl+M` is in flight to commit the Japanese IME composition.
        surface.keyInFlight = ctrlM
        surface.insertText("漢字", replacementRange: noRange)
        surface.keyInFlight = nil

        #expect(!surface.hasMarkedText())
        #expect(recorder.text == "漢字")
        #expect(recorder.input == Data("漢字".utf8))
    }
}
