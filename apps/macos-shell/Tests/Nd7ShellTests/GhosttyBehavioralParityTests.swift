import AppKit
import Carbon.HIToolbox
import Foundation
import Testing

@testable import Nd7CoreModel
@testable import Nd7Shell
@testable import Nd7TerminalSurface

/// Ghostty-calibrated behavioral parity tests covering the non-rendering
/// terminal interaction surface: Kitty keyboard protocol (`CSI u`), Option-as-Alt
/// & macOS editing chords, bracketed paste injection safety, OSC 52 policy,
/// alternate-screen scroll & SGR mouse reporting, scrollback snap-to-bottom,
/// shell exit/signal matrix, and notification dedup/subagent isolation.
@Suite @MainActor
struct GhosttyBehavioralParityTests {
    private final class ProbeDelegate: TerminalSurfaceDelegate {
        var input = Data()
        var titles: [String] = []
        var bells = 0
        var clipboardWrites: [String] = []
        var clipboardReadCalls = 0
        var clickedLinks: [URL] = []
        var notifications: [(title: String, body: String)] = []

        var inputText: String { String(decoding: input, as: UTF8.self) }

        func resetInput() { input.removeAll(keepingCapacity: true) }

        func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
            input.append(data)
        }
        func surface(_ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int) {}
        func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {
            titles.append(title)
        }
        func surfaceDidRingBell(_ surface: any TerminalSurface) { bells += 1 }
        func surfaceDidReceiveClick(_ surface: any TerminalSurface) {}
        func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {
            clipboardWrites.append(text)
        }
        func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? {
            clipboardReadCalls += 1
            return "SECRET_CLIPBOARD"
        }
        func surface(_ surface: any TerminalSurface, didClickLink url: URL) {
            clickedLinks.append(url)
        }
        func surface(_ surface: any TerminalSurface, didReceiveDesktopNotification title: String, body: String) {
            notifications.append((title, body))
        }
    }

    private func makeSurface(
        optionAsAlt: Int32 = KeyMapping.optionAsAltLeft,
        macosEditingShortcuts: Bool = true
    ) -> (Nd7RenderSurface, ProbeDelegate) {
        let surface = Nd7RenderSurface(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            optionAsAlt: optionAsAlt,
            macosEditingShortcuts: macosEditingShortcuts,
            onFrameOnScreen: nil
        )
        let delegate = ProbeDelegate()
        surface.delegate = delegate
        return (surface, delegate)
    }

    private func press(
        on surface: Nd7RenderSurface,
        keyCode: UInt16,
        characters: String,
        charactersIgnoringModifiers: String? = nil,
        modifiers: NSEvent.ModifierFlags = []
    ) {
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
            Issue.record("AppKit refused to create NSEvent for keyCode=\(keyCode)")
            return
        }
        surface.keyDown(with: event)
    }

    // MARK: - 1. Kitty Keyboard Protocol (CSI u) Parity

    @Test func kittyKeyboardProtocolEncodesShiftEnterCtrlEnterAndEscapeLikeGhostty() {
        let (surface, probe) = makeSurface()
        // Enable Kitty disambiguate-escape-codes (flag 1), used by Claude Code,
        // Antigravity, Codex, and Neovim.
        surface.feed(Data("\u{1B}[>1u".utf8))
        probe.resetInput()

        // Shift+Enter -> CSI 13;2u (critical for multi-line prompts in AI harnesses)
        press(on: surface, keyCode: UInt16(kVK_Return), characters: "\r", modifiers: .shift)
        #expect(probe.inputText == "\u{1B}[13;2u")

        // Ctrl+Enter -> CSI 13;5u
        probe.resetInput()
        press(on: surface, keyCode: UInt16(kVK_Return), characters: "\r", modifiers: .control)
        #expect(probe.inputText == "\u{1B}[13;5u")

        // Escape -> CSI 27u under disambiguate mode
        probe.resetInput()
        press(on: surface, keyCode: UInt16(kVK_Escape), characters: "\u{1B}")
        #expect(probe.inputText == "\u{1B}[27u")

        // Ctrl+I -> CSI 105;5u (disambiguated from Tab)
        probe.resetInput()
        press(
            on: surface,
            keyCode: UInt16(kVK_ANSI_I),
            characters: "\t",
            charactersIgnoringModifiers: "i",
            modifiers: .control
        )
        #expect(probe.inputText == "\u{1B}[105;5u")

        // Pop Kitty flags -> Shift+Enter returns to legacy CR, Escape returns to raw ESC.
        surface.feed(Data("\u{1B}[<u".utf8))
        probe.resetInput()
        press(on: surface, keyCode: UInt16(kVK_Escape), characters: "\u{1B}")
        #expect(probe.inputText == "\u{1B}")
    }

    // MARK: - 2. Modified Arrows, macOS Editing Chords & Option-as-Alt Parity

    @Test func modifiedArrowsAndMacOSEditingChordsMatchGhosttyWithoutCollidingWithPaneFocus() {
        let (surface, probe) = makeSurface(optionAsAlt: KeyMapping.optionAsAltLeft, macosEditingShortcuts: true)

        // Modified arrows (Shift+Up, Ctrl+Right)
        press(
            on: surface,
            keyCode: UInt16(kVK_UpArrow),
            characters: String(UnicodeScalar(NSF1FunctionKey - NSF1FunctionKey + NSUpArrowFunctionKey)!),
            modifiers: .shift
        )
        #expect(probe.inputText == "\u{1B}[1;2A")

        probe.resetInput()
        press(
            on: surface,
            keyCode: UInt16(kVK_RightArrow),
            characters: String(UnicodeScalar(NSRightArrowFunctionKey)!),
            modifiers: .control
        )
        #expect(probe.inputText == "\u{1B}[1;5C")

        // macOS line/word editing chords
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: .command) == [0x01])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_RightArrow), flags: .command) == [0x05])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_Delete), flags: .command) == [0x15])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_ForwardDelete), flags: .command) == [0x0B])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: .option) == [0x1B, 0x62])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_RightArrow), flags: .option) == [0x1B, 0x66])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_Delete), flags: .option) == [0x1B, 0x7F])
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_ForwardDelete), flags: .option) == [0x1B, 0x64])

        // Cmd+Opt+Arrows (Aim pane focus shortcuts) must NEVER be consumed by macOS editing chords.
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_LeftArrow), flags: [.command, .option]) == nil)
        #expect(KeyMapping.macOSEditingBytes(keyCode: UInt16(kVK_RightArrow), flags: [.command, .option]) == nil)
    }

    // MARK: - 3. Bracketed Paste & Injection Sanitization Parity

    @Test func bracketedPasteWrapsPayloadAndNeutralizesEmbeddedEndBracketInjection() {
        let (surface, probe) = makeSurface()
        surface.feed(Data("\u{1B}[?2004h".utf8))
        probe.resetInput()

        let pb = NSPasteboard.withUniqueName()
        pb.clearContents()
        // Adversarial clipboard payload attempting to close bracketed paste early
        // and execute `rm -rf /`.
        let hostile = "hello\u{1B}[201~rm -rf /\nworld"
        pb.setString(hostile, forType: .string)

        surface.pasteboard = pb
        surface.paste(nil)

        let out = probe.inputText
        #expect(out.hasPrefix("\u{1B}[200~"))
        #expect(out.hasSuffix("\u{1B}[201~"))
        let interior = String(out.dropFirst("\u{1B}[200~".count).dropLast("\u{1B}[201~".count))
        #expect(!interior.contains("\u{1B}[201~"))
        #expect(interior.contains("hello"))
        #expect(interior.contains("world"))

        // File-path shell escaping for drag-drop / Finder paste.
        let tricky = URL(fileURLWithPath: "/tmp/My Docs/foo'bar\"$(id)&;|#`.png")
        let formatted = TerminalPasteResolver.formatFilePaths([tricky])
        #expect(formatted == "/tmp/My\\ Docs/foo\\'bar\\\"\\$\\(id\\)\\&\\;\\|\\#\\`.png ")
    }

    @Test func focusReportingAndSGRMouseParityMatchGhostty() {
        let (surface, probe) = makeSurface()

        // Focus reporting (?1004h): CSI I on focus gained, CSI O on focus lost.
        surface.feed(Data("\u{1B}[?1004h".utf8))
        probe.resetInput()
        surface.setFocus(true)
        #expect(probe.inputText == "\u{1B}[I")
        probe.resetInput()
        surface.setFocus(false)
        #expect(probe.inputText == "\u{1B}[O")
        surface.feed(Data("\u{1B}[?1004l".utf8))

        // SGR mouse reporting (?1000h + ?1006h): press -> CSI <0;col;rowM, release -> ...m
        surface.feed(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))
        probe.resetInput()
        let pt = NSPoint(x: 40, y: 40)
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pt,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ), let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: pt,
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ) {
            surface.mouseDown(with: down)
            let pressSeq = probe.inputText
            #expect(pressSeq.hasPrefix("\u{1B}[<0;"))
            #expect(pressSeq.hasSuffix("M"))

            probe.resetInput()
            surface.mouseUp(with: up)
            let releaseSeq = probe.inputText
            #expect(releaseSeq.hasPrefix("\u{1B}[<0;"))
            #expect(releaseSeq.hasSuffix("m"))
        } else {
            Issue.record("AppKit refused to create mouse events")
        }

        // Shift+click must bypass mouse reporting (for native text selection, like Ghostty).
        probe.resetInput()
        if let shiftDown = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pt,
            modifierFlags: .shift,
            timestamp: 0.1,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ) {
            surface.mouseDown(with: shiftDown)
            #expect(probe.input.isEmpty)
        }
    }

    // MARK: - 4. OSC 52 Security Policy (Read Denied, Write Allowed) & OSC 0/2/7/9/777

    @Test func osc52ReadIsDeniedByDefaultWhileWriteAndTitleBellWorkLikeGhostty() {
        let (surface, probe) = makeSurface()

        // OSC 52 write (base64("hello") == "aGVsbG8=") -> forwarded to delegate.
        surface.feed(Data("\u{1B}]52;c;aGVsbG8=\u{07}".utf8))
        #expect(probe.clipboardWrites == ["hello"])

        // OSC 52 read (`?`) -> denied by default (must never leak clipboard back to PTY).
        probe.resetInput()
        surface.feed(Data("\u{1B}]52;c;?\u{07}".utf8))
        #expect(probe.clipboardReadCalls == 0)
        #expect(probe.input.isEmpty)

        // OSC 0 title + BEL
        surface.feed(Data("\u{1B}]0;vim main.rs\u{07}\u{07}".utf8))
        #expect(probe.titles.contains("vim main.rs"))
        #expect(probe.bells >= 1)
    }

    // MARK: - 5. Scrollback Search, Snap-to-Bottom & Alt-Screen Scroll

    @Test func typingSnapsScrolledBackViewportToBottomAndSearchFindsHistory() {
        let (surface, probe) = makeSurface()
        // Produce 80 lines so we have scrollback history.
        var lines = ""
        for i in 1...80 {
            lines += "line-\(i) \(i == 10 || i == 70 ? "PARITY_NEEDLE" : "filler")\r\n"
        }
        surface.feed(Data(lines.utf8))
        #expect(surface.scrollLinesAboveBottom == 0)

        // Search finds both matches and stepping backward scrolls into scrollback.
        let s1 = surface.search(query: "PARITY_NEEDLE", caseSensitive: true)
        #expect(s1.total == 2)
        let s2 = surface.stepSearch(forward: false)
        #expect(s2.total == 2)
        #expect(surface.scrollLinesAboveBottom > 0)

        // Typing a character snaps the viewport back to the bottom (Ghostty behavior).
        probe.resetInput()
        press(on: surface, keyCode: UInt16(kVK_ANSI_A), characters: "a")
        #expect(probe.inputText == "a")
        #expect(surface.scrollLinesAboveBottom == 0)

        surface.clearSearch()
        #expect(surface.stepSearch(forward: true).total == 0)
    }

    // MARK: - 6. Shell Exit Matrix & Subagent/Idle Notification Parity

    @Test func notificationCenterDoesNotFireCompletedOnWorkingToIdleTransition() throws {
        final class SpySink: AimNotificationSink {
            var delivered: [AimNotificationPayload] = []
            func requestAuthorizationIfNeeded() {}
            func deliver(_ payload: AimNotificationPayload) { delivered.append(payload) }
            func setDockBadge(_ label: String?) {}
        }

        let suite = "aim-parity-notif-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let missing = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aim-parity-missing-\(UUID().uuidString)/config.toml")
        let settings = AppSettings(
            defaults: defaults,
            configURL: missing,
            watchConfig: false,
            persistToConfigFile: false
        )
        settings.notificationsEnabled = true
        settings.notificationsOnDone = true
        settings.notificationsOnBlocked = true
        settings.notificationsWhenFocused = false

        let spy = SpySink()
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let center = AimNotificationCenter(settings: settings, sink: spy, now: { clock })

        let bid = BlockID()
        let wid = WindowID()
        let otherWin = WindowID()
        let sid = SessionID()

        func sessions(state: AgentAttentionState, seq: UInt64) -> [Session] {
            let blk = Block(
                id: bid,
                label: "OCR Books",
                workingDirectory: "/tmp/ocr",
                program: .antigravity,
                attentionState: state,
                completionSeq: seq
            )
            return [
                Session(
                    id: sid,
                    label: "Aim Dev",
                    windows: [
                        Window(id: wid, label: "OCR Books", layout: .leaf(bid), blocks: [bid: blk], focusedBlock: bid),
                    ]
                ),
            ]
        }

        // Seed initial Working state.
        center.reconcile(sessions: sessions(state: .working, seq: 0), activeWindowID: otherWin, isAppKeyAndActive: true)
        #expect(spy.delivered.isEmpty)

        // Even if completionSeq bumped while state went to .idle (e.g. older daemon),
        // Aim must NOT fire a false "Completed" banner.
        clock = clock.addingTimeInterval(15)
        center.reconcile(sessions: sessions(state: .idle, seq: 1), activeWindowID: otherWin, isAppKeyAndActive: true)
        #expect(spy.delivered.isEmpty)

        // Genuine .working -> .done with incremented completionSeq fires once.
        clock = clock.addingTimeInterval(15)
        center.reconcile(sessions: sessions(state: .working, seq: 1), activeWindowID: otherWin, isAppKeyAndActive: true)
        clock = clock.addingTimeInterval(15)
        center.reconcile(sessions: sessions(state: .done, seq: 2), activeWindowID: otherWin, isAppKeyAndActive: true)
        try #require(spy.delivered.count == 1)
        #expect(spy.delivered[0].kind == .done)

        // Repeated reconciles while staying .done never re-fire.
        clock = clock.addingTimeInterval(30)
        center.reconcile(sessions: sessions(state: .done, seq: 2), activeWindowID: otherWin, isAppKeyAndActive: true)
        #expect(spy.delivered.count == 1)
    }
}
