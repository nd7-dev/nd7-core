import AppKit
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
}
