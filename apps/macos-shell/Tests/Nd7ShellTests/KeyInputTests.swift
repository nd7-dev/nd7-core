import AppKit
import Carbon.HIToolbox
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
        charactersIgnoringModifiers: String? = nil,
        modifiers: NSEvent.ModifierFlags = [],
        optionAsAlt: Int32 = 0,
        macosEditingShortcuts: Bool = true
    ) -> Data {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            optionAsAlt: optionAsAlt,
            macosEditingShortcuts: macosEditingShortcuts,
            onFrameOnScreen: nil
        )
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
            charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            Issue.record("AppKit refused to make the key event")
            return Data()
        }
        surface.keyDown(with: event)

        return recorder.input
    }

    private func text(
        keyCode: UInt16,
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        modifiers: NSEvent.ModifierFlags = [],
        optionAsAlt: Int32 = 0
    ) -> String {
        String(
            decoding: bytes(
                keyCode: keyCode,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers,
                modifiers: modifiers,
                optionAsAlt: optionAsAlt
            ),
            as: UTF8.self
        )
    }

    private var leftOption: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | KeyMapping.deviceLeftAltMask)
    }

    private var rightOption: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | KeyMapping.deviceRightAltMask)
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

    @Test func distinguishesLeftAndRightOptionAsAltModes() {
        #expect(!KeyMapping.shouldTreatOptionAsAlt(flags: leftOption, optionAsAlt: KeyMapping.optionAsAltNone))
        #expect(!KeyMapping.shouldTreatOptionAsAlt(flags: rightOption, optionAsAlt: KeyMapping.optionAsAltNone))

        #expect(KeyMapping.shouldTreatOptionAsAlt(flags: leftOption, optionAsAlt: KeyMapping.optionAsAltBoth))
        #expect(KeyMapping.shouldTreatOptionAsAlt(flags: rightOption, optionAsAlt: KeyMapping.optionAsAltBoth))

        #expect(KeyMapping.shouldTreatOptionAsAlt(flags: leftOption, optionAsAlt: KeyMapping.optionAsAltLeft))
        #expect(!KeyMapping.shouldTreatOptionAsAlt(flags: rightOption, optionAsAlt: KeyMapping.optionAsAltLeft))

        #expect(!KeyMapping.shouldTreatOptionAsAlt(flags: leftOption, optionAsAlt: KeyMapping.optionAsAltRight))
        #expect(KeyMapping.shouldTreatOptionAsAlt(flags: rightOption, optionAsAlt: KeyMapping.optionAsAltRight))

        #expect(!KeyMapping.shouldTreatOptionAsAlt(flags: [], optionAsAlt: KeyMapping.optionAsAltBoth))
    }

    @Test func leavesCmdOptArrowsAndOtherModifierCombosUntouchedForPaneFocus() {
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: [.command, .option]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_RightArrow), flags: [.command, .option]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: [.command, .shift]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: [.command, .control]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: [.option, .shift]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_Delete), flags: [.command, .option]) == nil)
    }

    // MARK: - Keys through the surface

    @Test func sendsALetterAsItself() {
        #expect(text(keyCode: 0, characters: "a") == "a")
    }

    @Test func sendsReturnAsACarriageReturn() {
        #expect(text(keyCode: 36, characters: "\r") == "\r")
    }

    @Test func sendsTheLeftArrowAsItsEscapeSequence() {
        #expect(text(keyCode: 123, characters: "\u{F702}") == "\u{1B}[D")
    }

    @Test func sendsControlCAsTheInterruptByte() {
        #expect(text(keyCode: 8, characters: "\u{03}", modifiers: [.control]) == "\u{03}")
    }

    // MARK: - macOS line & word editing shortcuts

    @Test func mapsMacOSLineEditingCommandShortcuts() {
        #expect(
            bytes(keyCode: UInt16(kVK_LeftArrow), characters: "\u{F702}", modifiers: [.command])
                == Data([0x01])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_RightArrow), characters: "\u{F703}", modifiers: [.command])
                == Data([0x05])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_Delete), characters: "\u{7F}", modifiers: [.command])
                == Data([0x15])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_ForwardDelete), characters: "\u{F728}", modifiers: [.command])
                == Data([0x0B])
        )
    }

    @Test func mapsMacOSWordEditingOptionShortcutsEvenWhenOptionAsAltIsNone() {
        #expect(
            bytes(keyCode: UInt16(kVK_LeftArrow), characters: "\u{F702}", modifiers: leftOption, optionAsAlt: 0)
                == Data([0x1B, 0x62])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_RightArrow), characters: "\u{F703}", modifiers: leftOption, optionAsAlt: 0)
                == Data([0x1B, 0x66])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_Delete), characters: "\u{7F}", modifiers: leftOption, optionAsAlt: 0)
                == Data([0x1B, 0x7F])
        )
        #expect(
            bytes(keyCode: UInt16(kVK_ForwardDelete), characters: "\u{F728}", modifiers: leftOption, optionAsAlt: 0)
                == Data([0x1B, 0x64])
        )
    }

    @Test func performKeyEquivalentClaimsCmdLineEditingWithoutStealingCmdOptArrows() throws {
        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = Recorder()
        surface.delegate = recorder

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface
        #expect(window.makeFirstResponder(surface))

        let cmdLeft = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{F702}",
                charactersIgnoringModifiers: "\u{F702}",
                isARepeat: false,
                keyCode: UInt16(kVK_LeftArrow)
            )
        )
        #expect(surface.performKeyEquivalent(with: cmdLeft))
        #expect(recorder.input == Data([0x01]))

        let cmdOptLeft = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .option],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{F702}",
                charactersIgnoringModifiers: "\u{F702}",
                isARepeat: false,
                keyCode: UInt16(kVK_LeftArrow)
            )
        )
        #expect(!surface.performKeyEquivalent(with: cmdOptLeft))
        #expect(recorder.input == Data([0x01]))
    }

    // MARK: - Option-as-Alt Emacs Meta encoding

    @Test func optionAsAltLeftSendsMetaForLeftOptionAndSymbolForRightOption() {
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltLeft
            ) == "\u{1B}b"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_F),
                characters: "ƒ",
                charactersIgnoringModifiers: "f",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltLeft
            ) == "\u{1B}f"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_D),
                characters: "∂",
                charactersIgnoringModifiers: "d",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltLeft
            ) == "\u{1B}d"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_Period),
                characters: "≥",
                charactersIgnoringModifiers: ".",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltLeft
            ) == "\u{1B}."
        )
        // Right Option stays native macOS symbol composition when option_as_alt = left.
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: rightOption,
                optionAsAlt: KeyMapping.optionAsAltLeft
            ) == "∫"
        )
    }

    @Test func optionAsAltRightBothAndNoneRespectConfiguredSide() {
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: rightOption,
                optionAsAlt: KeyMapping.optionAsAltRight
            ) == "\u{1B}b"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltRight
            ) == "∫"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltBoth
            ) == "\u{1B}b"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: rightOption,
                optionAsAlt: KeyMapping.optionAsAltBoth
            ) == "\u{1B}b"
        )
        #expect(
            text(
                keyCode: UInt16(kVK_ANSI_B),
                characters: "∫",
                charactersIgnoringModifiers: "b",
                modifiers: leftOption,
                optionAsAlt: KeyMapping.optionAsAltNone
            ) == "∫"
        )
    }

    @Test func disablingMacOSEditingShortcutsSendsRawKeysToSurface() throws {
        // With macos_editing_shortcuts = false, Opt+Left and Cmd+Left bypass
        // Emacs translation and pass straight to `nd7_surface_key`.
        let optLeftRaw = bytes(
            keyCode: UInt16(kVK_LeftArrow),
            characters: "\u{F702}",
            modifiers: leftOption,
            optionAsAlt: KeyMapping.optionAsAltLeft,
            macosEditingShortcuts: false
        )
        #expect(optLeftRaw != Data([0x1B, 0x62]))
        #expect(String(decoding: optLeftRaw, as: UTF8.self) == "\u{1B}[1;3D")

        let cmdLeftRaw = bytes(
            keyCode: UInt16(kVK_LeftArrow),
            characters: "\u{F702}",
            modifiers: [.command],
            optionAsAlt: KeyMapping.optionAsAltLeft,
            macosEditingShortcuts: false
        )
        #expect(cmdLeftRaw != Data([0x01]))

        // `performKeyEquivalent` also does not claim Cmd+Left when disabled.
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            optionAsAlt: KeyMapping.optionAsAltLeft,
            macosEditingShortcuts: false,
            onFrameOnScreen: nil
        )
        let recorder = Recorder()
        surface.delegate = recorder
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface
        #expect(window.makeFirstResponder(surface))

        let cmdLeft = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{F702}",
                charactersIgnoringModifiers: "\u{F702}",
                isARepeat: false,
                keyCode: UInt16(kVK_LeftArrow)
            )
        )
        #expect(!surface.performKeyEquivalent(with: cmdLeft))
        #expect(recorder.input.isEmpty)
    }

    @Test func liveAppearanceReloadUpdatesMacOSEditingAndOptionAsAltOnOpenSurface() throws {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            optionAsAlt: KeyMapping.optionAsAltNone,
            macosEditingShortcuts: true,
            onFrameOnScreen: nil
        )
        let recorder = Recorder()
        surface.delegate = recorder

        func makeEvent(
            keyCode: Int,
            characters: String,
            ignoring: String,
            modifiers: NSEvent.ModifierFlags
        ) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: ignoring,
                    isARepeat: false,
                    keyCode: UInt16(keyCode)
                )
            )
        }

        let optLeft = try makeEvent(
            keyCode: kVK_LeftArrow, characters: "\u{F702}", ignoring: "\u{F702}", modifiers: leftOption
        )
        let optB = try makeEvent(
            keyCode: kVK_ANSI_B, characters: "∫", ignoring: "b", modifiers: leftOption
        )

        // Initially: macosEditingShortcuts = true, optionAsAlt = none.
        surface.keyDown(with: optLeft)
        #expect(recorder.input == Data([0x1B, 0x62]))
        recorder.input.removeAll()

        surface.keyDown(with: optB)
        #expect(recorder.text == "∫")
        recorder.input.removeAll()

        // Live reload via applyAppearance: macosEditingShortcuts = false, optionAsAlt = left.
        let reloaded = TerminalAppearance(
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray,
            optionAsAlt: KeyMapping.optionAsAltLeft,
            macosEditingShortcuts: false
        )
        surface.applyAppearance(reloaded)

        surface.keyDown(with: optLeft)
        #expect(recorder.text == "\u{1B}[1;3D")
        recorder.input.removeAll()

        surface.keyDown(with: optB)
        #expect(recorder.text == "\u{1B}b")
        recorder.input.removeAll()

        // Live reload back: macosEditingShortcuts = true, optionAsAlt = none.
        var restored = reloaded
        restored.optionAsAlt = KeyMapping.optionAsAltNone
        restored.macosEditingShortcuts = true
        surface.applyAppearance(restored)

        surface.keyDown(with: optLeft)
        #expect(recorder.input == Data([0x1B, 0x62]))
        recorder.input.removeAll()

        surface.keyDown(with: optB)
        #expect(recorder.text == "∫")
    }

    // MARK: - Kitty keyboard protocol & DECCKM arrow/navigation keys

    @Test func kittyKeyboardProtocolEncodesArrowsAndNavigationKeysWithoutLeakingPUASentinels() throws {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            onFrameOnScreen: nil
        )
        let recorder = Recorder()
        surface.delegate = recorder

        // Enable Kitty keyboard protocol DISAMBIGUATE (exact mode used by Claude Code / Ink).
        surface.feed(Data("\u{1B}[>1u".utf8))

        func press(
            _ keyCode: Int,
            characters: String,
            modifiers: NSEvent.ModifierFlags = [.function, .numericPad]
        ) throws -> String {
            recorder.input.removeAll()
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: UInt16(keyCode)
                )
            )
            surface.keyDown(with: event)
            return recorder.text
        }

        // Unmodified arrows and nav keys MUST emit standard CSI sequences,
        // never raw macOS Private Use Area function-key scalars (U+F700..U+F8FF).
        #expect(try press(kVK_DownArrow, characters: "\u{F701}") == "\u{1B}[B")
        #expect(try press(kVK_UpArrow, characters: "\u{F700}") == "\u{1B}[A")
        #expect(try press(kVK_LeftArrow, characters: "\u{F702}") == "\u{1B}[D")
        #expect(try press(kVK_RightArrow, characters: "\u{F703}") == "\u{1B}[C")
        #expect(try press(kVK_Home, characters: "\u{F729}") == "\u{1B}[H")
        #expect(try press(kVK_End, characters: "\u{F72B}") == "\u{1B}[F")
        #expect(try press(kVK_PageUp, characters: "\u{F72C}") == "\u{1B}[5~")
        #expect(try press(kVK_PageDown, characters: "\u{F72D}") == "\u{1B}[6~")
        #expect(try press(kVK_ForwardDelete, characters: "\u{F728}") == "\u{1B}[3~")
        #expect(try press(kVK_Return, characters: "\r", modifiers: []) == "\r")
        #expect(try press(kVK_Return, characters: "\r", modifiers: [.shift]) == "\u{1B}[13;2u")
        #expect(try press(kVK_Escape, characters: "\u{1B}", modifiers: []) == "\u{1B}[27u")
        #expect(try press(kVK_Delete, characters: "\u{7F}", modifiers: []) == "\u{7F}")
    }

    @Test func applicationCursorKeysModeEncodesArrowsWithSS3() throws {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 400, height: 240),
            onFrameOnScreen: nil
        )
        let recorder = Recorder()
        surface.delegate = recorder

        // Enable DECCKM (Application Cursor Keys).
        surface.feed(Data("\u{1B}[?1h".utf8))

        let down = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.function, .numericPad],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{F701}",
                charactersIgnoringModifiers: "\u{F701}",
                isARepeat: false,
                keyCode: UInt16(kVK_DownArrow)
            )
        )
        surface.keyDown(with: down)
        #expect(recorder.text == "\u{1B}OB")
    }

    @Test func unshiftedCodepointStripsShiftForKittyKeyboardProtocol() throws {
        // Real CGEvent-backed Shift+A has charactersIgnoringModifiers == "A"
        // (because AppKit still applies Shift there), so unshiftedCodepoint
        // must query characters(byApplyingModifiers: []) and yield 'a' (97).
        let cg = try #require(
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true)
        )
        cg.flags = .maskShift
        let shiftedA = try #require(NSEvent(cgEvent: cg))
        #expect(KeyMapping.unshiftedCodepoint(from: shiftedA) == UInt32(UnicodeScalar("a").value))

        // Synthetic NSEvent fallback without CGEvent layout still resolves.
        let synthetic = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "z",
                charactersIgnoringModifiers: "z",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_Z)
            )
        )
        #expect(KeyMapping.unshiftedCodepoint(from: synthetic) == UInt32(UnicodeScalar("z").value))
    }
}
