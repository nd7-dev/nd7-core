import AppKit
import Foundation
import Testing

@testable import Nd7TerminalSurface

@MainActor
struct KeyInputTests {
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

    private func bytes(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = []
    ) -> String {
        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = Recorder()
        surface.delegate = recorder

        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            Issue.record("AppKit refused to make the key event")
            return ""
        }
        surface.keyDown(with: event)

        return recorder.text
    }

    // MARK: - The mapping on its own

    @Test func namesThePhysicalKeyBehindAKeyCode() {
        #expect(KeyMapping.physicalKey(from: 0) == 20)    // A
        #expect(KeyMapping.physicalKey(from: 36) == 58)   // Return
        #expect(KeyMapping.physicalKey(from: 123) == 76)  // Left arrow
        #expect(KeyMapping.physicalKey(from: 255) == 0)   // Unidentified
    }

    @Test func gathersTheModifiersThatAreHeld() {
        #expect(KeyMapping.modifiers(from: []) == 0)
        #expect(KeyMapping.modifiers(from: [.control]) == KeyMapping.modCtrl)
        #expect(
            KeyMapping.modifiers(from: [.shift, .command])
                == KeyMapping.modShift | KeyMapping.modSuper
        )
    }

    // MARK: - Keys through the surface

    @Test func sendsALetterAsItself() {
        #expect(bytes(keyCode: 0, characters: "a") == "a")
    }

    @Test func sendsReturnAsACarriageReturn() {
        #expect(bytes(keyCode: 36, characters: "\r") == "\r")
    }

    @Test func sendsTheLeftArrowAsItsEscapeSequence() {
        #expect(bytes(keyCode: 123, characters: "\u{F702}") == "\u{1B}[D")
    }

    @Test func sendsControlCAsTheInterruptByte() {
        #expect(bytes(keyCode: 8, characters: "\u{03}", modifiers: [.control]) == "\u{03}")
    }
}
