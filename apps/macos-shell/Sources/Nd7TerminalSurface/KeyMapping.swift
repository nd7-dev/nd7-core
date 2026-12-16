import AppKit
import Carbon.HIToolbox

/// Turns macOS virtual key codes and modifier flags into the `Key` and
/// `mod_bits` numbers `nd7_surface_key` expects.
enum KeyMapping {
    // Matches `nd7term::input::mouse::mod_bits`.
    static let modShift: UInt16 = 1 << 0
    static let modCtrl: UInt16 = 1 << 1
    static let modAlt: UInt16 = 1 << 2
    static let modSuper: UInt16 = 1 << 3
    static let modCapsLock: UInt16 = 1 << 4
    static let modNumLock: UInt16 = 1 << 5

    // Device-dependent Option modifier masks from IOKit (`IOLLEvent.h`).
    static let deviceLeftAltMask: UInt = UInt(NX_DEVICELALTKEYMASK)
    static let deviceRightAltMask: UInt = UInt(NX_DEVICERALTKEYMASK)

    // Matches `Nd7SurfaceConfig.option_as_alt`: 0=none, 1=both, 2=left, 3=right.
    static let optionAsAltNone: Int32 = 0
    static let optionAsAltBoth: Int32 = 1
    static let optionAsAltLeft: Int32 = 2
    static let optionAsAltRight: Int32 = 3

    static func modifiers(from flags: NSEvent.ModifierFlags) -> UInt16 {
        var bits: UInt16 = 0
        if flags.contains(.shift) { bits |= modShift }
        if flags.contains(.control) { bits |= modCtrl }
        if flags.contains(.option) { bits |= modAlt }
        if flags.contains(.command) { bits |= modSuper }
        if flags.contains(.capsLock) { bits |= modCapsLock }
        return bits
    }

    /// Returns whether the pressed Option key matches `optionAsAlt` mode,
    /// distinguishing left vs. right Option via macOS device-dependent flags
    /// (`NX_DEVICELALTKEYMASK` / `NX_DEVICERALTKEYMASK`).
    static func shouldTreatOptionAsAlt(
        flags: NSEvent.ModifierFlags,
        optionAsAlt: Int32
    ) -> Bool {
        guard flags.contains(.option) else { return false }
        let raw = flags.rawValue
        let leftPressed = (raw & deviceLeftAltMask) != 0
        let rightPressed = (raw & deviceRightAltMask) != 0
        switch optionAsAlt {
        case optionAsAltBoth:
            return true
        case optionAsAltLeft:
            if leftPressed { return true }
            if rightPressed { return false }
            // Synthetic `.option` events without device-side bits default to left.
            return true
        case optionAsAltRight:
            return rightPressed
        default:
            return false
        }
    }

    /// Returns the terminal byte sequence for standard macOS line-editing
    /// (`Cmd+Left/Right/Backspace/ForwardDelete`) and word-editing
    /// (`Opt+Left/Right/Backspace/ForwardDelete`) shortcuts.
    ///
    /// Matches ONLY when no extra modifiers are held so pane-focus bindings
    /// like `Cmd+Opt+Arrows` remain completely untouched.
    static func macOSEditingBytes(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags
    ) -> [UInt8]? {
        let mods = flags.intersection([.command, .option, .control, .shift])
        switch (mods, Int(keyCode)) {
        case ([.command], kVK_LeftArrow):
            return [0x01]          // Ctrl+A (beginning of line)
        case ([.command], kVK_RightArrow):
            return [0x05]          // Ctrl+E (end of line)
        case ([.command], kVK_Delete):
            return [0x15]          // Ctrl+U (delete to start of line)
        case ([.command], kVK_ForwardDelete):
            return [0x0B]          // Ctrl+K (delete to end of line)
        case ([.option], kVK_LeftArrow):
            return [0x1B, 0x62]    // ESC b (word backward)
        case ([.option], kVK_RightArrow):
            return [0x1B, 0x66]    // ESC f (word forward)
        case ([.option], kVK_Delete):
            return [0x1B, 0x7F]    // ESC DEL (delete word backward)
        case ([.option], kVK_ForwardDelete):
            return [0x1B, 0x64]    // ESC d (delete word forward)
        default:
            return nil
        }
    }

    /// Maps a macOS hardware virtual `keyCode` (`kVK_*`) to
    /// `nd7term::input::key::Key` (`i32`); `0` is Unidentified.
    static func physicalKey(from keyCode: UInt16) -> Int32 {
        switch Int(keyCode) {
        case kVK_ANSI_Grave: return 1          // Backquote
        case kVK_ANSI_Backslash: return 2      // Backslash
        case kVK_ANSI_LeftBracket: return 3    // BracketLeft
        case kVK_ANSI_RightBracket: return 4   // BracketRight
        case kVK_ANSI_Comma: return 5          // Comma
        case kVK_ANSI_0: return 6              // Digit0
        case kVK_ANSI_1: return 7
        case kVK_ANSI_2: return 8
        case kVK_ANSI_3: return 9
        case kVK_ANSI_4: return 10
        case kVK_ANSI_5: return 11
        case kVK_ANSI_6: return 12
        case kVK_ANSI_7: return 13
        case kVK_ANSI_8: return 14
        case kVK_ANSI_9: return 15             // Digit9
        case kVK_ANSI_Equal: return 16         // Equal
        case kVK_ISO_Section: return 17        // IntlBackslash
        case kVK_JIS_Underscore: return 18     // IntlRo
        case kVK_JIS_Yen: return 19            // IntlYen
        case kVK_ANSI_A: return 20             // KeyA
        case kVK_ANSI_B: return 21
        case kVK_ANSI_C: return 22
        case kVK_ANSI_D: return 23
        case kVK_ANSI_E: return 24
        case kVK_ANSI_F: return 25
        case kVK_ANSI_G: return 26
        case kVK_ANSI_H: return 27
        case kVK_ANSI_I: return 28
        case kVK_ANSI_J: return 29
        case kVK_ANSI_K: return 30
        case kVK_ANSI_L: return 31
        case kVK_ANSI_M: return 32
        case kVK_ANSI_N: return 33
        case kVK_ANSI_O: return 34
        case kVK_ANSI_P: return 35
        case kVK_ANSI_Q: return 36
        case kVK_ANSI_R: return 37
        case kVK_ANSI_S: return 38
        case kVK_ANSI_T: return 39
        case kVK_ANSI_U: return 40
        case kVK_ANSI_V: return 41
        case kVK_ANSI_W: return 42
        case kVK_ANSI_X: return 43
        case kVK_ANSI_Y: return 44
        case kVK_ANSI_Z: return 45             // KeyZ
        case kVK_ANSI_Minus: return 46         // Minus
        case kVK_ANSI_Period: return 47        // Period
        case kVK_ANSI_Quote: return 48         // Quote
        case kVK_ANSI_Semicolon: return 49     // Semicolon
        case kVK_ANSI_Slash: return 50         // Slash
        case kVK_Option: return 51             // AltLeft
        case kVK_RightOption: return 52        // AltRight
        case kVK_Delete: return 53             // Backspace
        case kVK_CapsLock: return 54           // CapsLock
        case kVK_Control: return 56            // ControlLeft
        case kVK_RightControl: return 57       // ControlRight
        case kVK_Return: return 58             // Enter
        case kVK_Command: return 59            // MetaLeft
        case kVK_RightCommand: return 60       // MetaRight
        case kVK_Shift: return 61              // ShiftLeft
        case kVK_RightShift: return 62         // ShiftRight
        case kVK_Space: return 63              // Space
        case kVK_Tab: return 64                // Tab
        case kVK_ForwardDelete: return 68      // Delete
        case kVK_End: return 69                // End
        case kVK_Help: return 70               // Help
        case kVK_Home: return 71               // Home
        case kVK_PageDown: return 73           // PageDown
        case kVK_PageUp: return 74             // PageUp
        case kVK_DownArrow: return 75          // ArrowDown
        case kVK_LeftArrow: return 76          // ArrowLeft
        case kVK_RightArrow: return 77         // ArrowRight
        case kVK_UpArrow: return 78            // ArrowUp
        case kVK_ANSI_Keypad0: return 80
        case kVK_ANSI_Keypad1: return 81
        case kVK_ANSI_Keypad2: return 82
        case kVK_ANSI_Keypad3: return 83
        case kVK_ANSI_Keypad4: return 84
        case kVK_ANSI_Keypad5: return 85
        case kVK_ANSI_Keypad6: return 86
        case kVK_ANSI_Keypad7: return 87
        case kVK_ANSI_Keypad8: return 88
        case kVK_ANSI_Keypad9: return 89
        case kVK_ANSI_KeypadPlus: return 90
        case kVK_ANSI_KeypadClear: return 92
        case kVK_ANSI_KeypadDecimal: return 95
        case kVK_ANSI_KeypadDivide: return 96
        case kVK_ANSI_KeypadEnter: return 97
        case kVK_ANSI_KeypadEquals: return 98
        case kVK_ANSI_KeypadMultiply: return 104
        case kVK_ANSI_KeypadMinus: return 107
        case kVK_Escape: return 120            // Escape
        case kVK_F1: return 121
        case kVK_F2: return 122
        case kVK_F3: return 123
        case kVK_F4: return 124
        case kVK_F5: return 125
        case kVK_F6: return 126
        case kVK_F7: return 127
        case kVK_F8: return 128
        case kVK_F9: return 129
        case kVK_F10: return 130
        case kVK_F11: return 131
        case kVK_F12: return 132
        default: return 0                      // Unidentified
        }
    }

    /// Returns `true` for Apple's Private Use Area function-key sentinels
    /// (`NSUpArrowFunctionKey` `U+F700` .. `NSModeSwitchFunctionKey` `U+F8FF`)
    /// that AppKit puts in `NSEvent.characters` for arrows, nav keys, and F-keys.
    ///
    /// Those scalars are NOT printable text: forwarding them as `utf8` causes
    /// Kitty keyboard protocol (`DISAMBIGUATE`) to emit raw UTF-8 PUA bytes
    /// instead of `CSI B` / `CSI A` / etc.
    static func isFunctionKeyScalar(_ scalar: UnicodeScalar) -> Bool {
        (0xF700...0xF8FF).contains(scalar.value)
    }

    /// Strips AppKit function-key sentinel text (`U+F700...U+F8FF`) so command
    /// and navigation keys encode from their physical `Key` instead of raw PUA
    /// bytes.
    static func sanitizedText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        if text.unicodeScalars.allSatisfy(isFunctionKeyScalar) {
            return ""
        }
        return text
    }

    static func unshiftedCodepoint(from event: NSEvent) -> UInt32 {
        let unshifted = event.characters(byApplyingModifiers: [])
        let chars = (unshifted?.isEmpty == false ? unshifted : nil) ?? event.charactersIgnoringModifiers
        guard let chars,
              let first = chars.unicodeScalars.first,
              !isFunctionKeyScalar(first),
              first.value >= 0x20,
              first.value != 0x7F
        else {
            return 0
        }
        return first.value
    }
}
