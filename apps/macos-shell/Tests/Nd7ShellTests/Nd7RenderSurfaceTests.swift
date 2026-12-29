import AppKit
import CNd7Render
import Foundation
import Testing

@testable import Nd7TerminalSurface

@MainActor
struct Nd7RenderSurfaceTests {
    /// Records what a surface tells its shell.
    private final class Recorder: TerminalSurfaceDelegate {
        var grids: [(columns: Int, rows: Int)] = []
        var input = Data()
        var titles: [String] = []
        var bells = 0
        var clicks = 0
        var scrollOffsets: [Int] = []
        var openedLinks: [(target: String, isFilePath: Bool)] = []
        var remoteHostLabel: String?
        var acceptFileTransfer = false
        var transferRequests: [[StagedDropItem]] = []
        var contextMenuToReturn: NSMenu?

        func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
            input.append(data)
        }

        func surface(
            _ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int
        ) {
            grids.append((columns, rows))
        }

        func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {
            titles.append(title)
        }

        func surfaceDidRingBell(_ surface: any TerminalSurface) { bells += 1 }
        func surfaceDidReceiveClick(_ surface: any TerminalSurface) { clicks += 1 }
        func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {}
        func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? { nil }
        func surface(_ surface: any TerminalSurface, didClickLink url: URL) {}
        func surface(_ surface: any TerminalSurface, didChangeScrollOffset linesAboveBottom: Int) {
            scrollOffsets.append(linesAboveBottom)
        }
        func surface(_ surface: any TerminalSurface, didRequestOpenLink target: String, isFilePath: Bool) {
            openedLinks.append((target, isFilePath))
        }
        func surfaceRemoteHostLabel(_ surface: any TerminalSurface) -> String? {
            remoteHostLabel
        }
        func surface(_ surface: any TerminalSurface, didRequestFileTransfer items: [StagedDropItem]) -> Bool {
            transferRequests.append(items)
            return acceptFileTransfer
        }
        func surface(
            _ surface: any TerminalSurface,
            contextMenuAt point: NSPoint,
            linkTarget: String?,
            isFilePath: Bool
        ) -> NSMenu? {
            contextMenuToReturn
        }
    }

    private func surfaceAndRecorder() -> (Nd7RenderSurface, Recorder) {
        let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        let recorder = Recorder()
        surface.delegate = recorder
        return (surface, recorder)
    }

    @Test func tellsTheShellTheGridAfterAResize() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 1)
        #expect(recorder.grids.last?.columns ?? 0 > 0)
        #expect(recorder.grids.last?.rows ?? 0 > 0)
    }

    @Test func saysNothingWhenAResizeLeavesTheGridAsItWas() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 1)
    }

    @Test func aWiderSurfaceHoldsMoreColumns() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.resize(pixelSize: CGSize(width: 800, height: 960), scale: 2)
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        #expect(recorder.grids.count == 2)
        #expect(recorder.grids[1].columns > recorder.grids[0].columns)
        #expect(recorder.grids[1].rows == recorder.grids[0].rows)
    }

    @Test func fitsMoreColumnsWhenTheFontGetsSmaller() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)
        let appearance = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 8, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .white,
            selectionColor: .selectedTextBackgroundColor
        )

        surface.applyAppearance(appearance)

        #expect(recorder.grids.count == 2)
        #expect(recorder.grids[1].columns > recorder.grids[0].columns)
    }

    @Test func passesTheTerminalsOwnAnswerBackToTheShell() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        // Device status report: the terminal answers with the cursor position.
        surface.feed(Data("\u{1B}[6n".utf8))

        let answer = String(decoding: recorder.input, as: UTF8.self)
        #expect(answer == "\u{1B}[1;1R")
    }

    @Test func passesOnTheTitleTheTerminalSets() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.feed(Data("\u{1B}]0;caffeine\u{07}".utf8))

        #expect(recorder.titles == ["caffeine"])
    }

    @Test func passesOnTheBell() {
        let (surface, recorder) = surfaceAndRecorder()

        surface.feed(Data("\u{07}".utf8))

        #expect(recorder.bells == 1)
    }

    @Test func tellsTheShellTheUserClickedIt() {
        let (surface, recorder) = surfaceAndRecorder()
        guard let click = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) else {
            Issue.record("AppKit refused to make the mouse event")
            return
        }

        surface.mouseDown(with: click)

        #expect(recorder.clicks == 1)
    }

    /// A pane in a window draws the first chunk after a quiet spell at once,
    /// so typing echoes without waiting, and leaves a burst behind it to the
    /// display link instead of spending a frame on every chunk.
    @Test func drawsAnIdleChunkAtOnceAndPacesABurstBehindIt() async throws {
        let (surface, _) = surfaceAndRecorder()
        let window = NSWindow(
            contentRect: surface.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface
        surface.feed(Data("warm\r\n".utf8))
        // The surface counts as idle once a refresh has passed since its last
        // render, and 40 ms outlasts one on any display.
        try await Task.sleep(for: .milliseconds(40))

        let framesBeforeIdleChunk = framesRendered(of: surface)
        surface.injectKeyPress(key: 20, ascii: 0x61)
        surface.feed(Data("idle\r\n".utf8))
        let framesAfterIdleChunk = framesRendered(of: surface)
        // Chunks a few milliseconds apart, as a burst of output arrives: each
        // one is a turn of the main queue of its own, so nothing but the
        // pacing keeps them from costing a frame each.
        for line in 0..<20 {
            surface.feed(Data("burst \(line)\r\n".utf8))
            try await Task.sleep(for: .milliseconds(3))
        }

        #expect(framesAfterIdleChunk > framesBeforeIdleChunk)
        #expect(framesRendered(of: surface) - framesAfterIdleChunk < 8)
    }

    private func framesRendered(of surface: Nd7RenderSurface) -> UInt64 {
        guard let handle = surface.surface else { return 0 }
        return nd7_surface_stats(handle).frames_rendered
    }

    /// A pasteboard of this test's own: the general one belongs to the user.
    @Test func putsWhatIsSelectedOnTheClipboard() {
        let (surface, _) = surfaceAndRecorder()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("nd7-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        surface.pasteboard = pasteboard
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)
        surface.feed(Data("mark-5".utf8))

        surface.selectAll(nil)
        surface.copy(nil)

        #expect(pasteboard.string(forType: .string)?.contains("mark-5") == true)
    }

    @Test func sharedRenderContextCreatesMultipleLiveSurfaces() throws {
        let factory = Nd7RenderSurfaceFactory(backgroundOpacity: 0.80)
        #expect(factory.sharedContext.isValid)

        let surfaces = (0..<3).compactMap { idx in
            factory.makeSurface(blockID: "block:\(idx)", workingDirectory: "/tmp") as? Nd7RenderSurface
        }
        #expect(surfaces.count == 3)

        for (idx, surface) in surfaces.enumerated() {
            #expect(surface.surface != nil)
            #expect(abs(surface.backgroundOpacity - 0.80) < 0.001)
            #expect(surface.layer?.isOpaque == false)
            surface.feed(Data("pane-\(idx)\r\n".utf8))
            surface.renderForced()
            #expect(framesRendered(of: surface) >= 1)
        }
    }

    @Test func clampsOpacityAndTogglesMetalLayerOpacityLive() {
        #expect(Nd7RenderSurface.clampOpacity(-0.2) == 0.0)
        #expect(Nd7RenderSurface.clampOpacity(0.80) == 0.80)
        #expect(Nd7RenderSurface.clampOpacity(1.4) == 1.0)
        #expect(Nd7RenderSurface.clampOpacity(.nan) == 1.0)
        #expect(Nd7RenderSurface.clampOpacity(.infinity) == 1.0)

        let (surface, _) = surfaceAndRecorder()
        #expect(surface.backgroundOpacity == 1.0)
        #expect(surface.layer?.isOpaque == true)

        let frosted = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray,
            backgroundOpacity: 0.80
        )
        surface.applyAppearance(frosted)
        #expect(abs(surface.backgroundOpacity - 0.80) < 0.001)
        #expect(surface.layer?.isOpaque == false)

        var opaque = frosted
        opaque.backgroundOpacity = 1.0
        surface.applyAppearance(opaque)
        #expect(surface.backgroundOpacity == 1.0)
        #expect(surface.layer?.isOpaque == true)
    }

    @Test func switchesFontFamilyLiveAndRendersNerdFontIcons() {
        let (surface, _) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 1600, height: 960), scale: 2)

        let nerdAppearance = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 16, weight: .regular),
            fontFamily: "JetBrainsMono NerdFontMono",
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray
        )
        surface.applyAppearance(nerdAppearance)
        surface.feed(Data("\u{E0A0} main \u{F07B} aim\r\n".utf8))
        surface.renderForced()
        #expect(framesRendered(of: surface) >= 1)
        #expect(surface.gridSize.columns > 0 && surface.gridSize.rows > 0)

        var menlo = nerdAppearance
        menlo.fontFamily = "Menlo"
        surface.applyAppearance(menlo)
        surface.renderForced()
        #expect(surface.gridSize.columns > 0 && surface.gridSize.rows > 0)

        var system = nerdAppearance
        system.fontFamily = "SF Mono"
        surface.applyAppearance(system)
        surface.renderForced()
        #expect(surface.gridSize.columns > 0 && surface.gridSize.rows > 0)
    }

    @Test func scrollAccumulatorPreventsRunawayTrackpadMomentumTail() {
        var acc = ScrollAccumulator()
        // 20pt JetBrainsMono cell height (~26pt). A decaying trackpad momentum
        // tail of 60 tiny sub-pixel ticks totaling 18pt must emit 0 lines instead
        // of 60 lines (which previously made `git log` / `less` scroll forever).
        var totalLines: Int32 = 0
        for _ in 0..<60 {
            totalLines += acc.consume(
                deltaY: -0.3,
                hasPreciseDeltas: true,
                cellHeightPoints: 26.0,
                momentumPhase: .changed
            )
        }
        #expect(totalLines == 0)

        // A real swipe of 80pt at 26pt/line emits exactly 3 lines down.
        acc.reset()
        let swipeLines = acc.consume(
            deltaY: -80.0,
            hasPreciseDeltas: true,
            cellHeightPoints: 26.0,
            phase: .began
        )
        #expect(swipeLines == 3)

        // Direction reversal clears stale remainder immediately.
        let reverseLines = acc.consume(
            deltaY: 26.0,
            hasPreciseDeltas: true,
            cellHeightPoints: 26.0,
            phase: .changed
        )
        #expect(reverseLines == -1)

        // Physical notched mouse wheel still moves 1 line per discrete notch.
        acc.reset()
        let notchLines = acc.consume(
            deltaY: -0.4,
            hasPreciseDeltas: false,
            cellHeightPoints: 26.0
        )
        #expect(notchLines == 1)
    }

    @Test func suppressFeedAnswerbackDropsDuplicateVTQueryRepliesWhileKeepingUserInput() {
        let (surface, recorder) = surfaceAndRecorder()
        surface.suppressFeedAnswerback = true

        // Queries like DSR CPR (`ESC [ 6 n`) and DA1 (`ESC [ c`) are already
        // answered by nd7d on the server side; feeding them to the attached GUI
        // surface must not emit duplicate replies back to the PTY.
        surface.feed(Data("\u{1B}[6n\u{1B}[c".utf8))
        #expect(recorder.input.isEmpty)

        // User-initiated input (typing) must still be forwarded.
        surface.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(recorder.input == Data("hello".utf8))
    }

    @Test func pastesFinderFilesEscapedAndMaterializesClipboardImagesToPNG() throws {
        // 1. Path escaping leaves clean paths untouched and escapes spaces/metacharacters.
        #expect(
            TerminalPasteResolver.shellEscapePath("/tmp/aim-paste/shot.png")
                == "/tmp/aim-paste/shot.png"
        )
        #expect(
            TerminalPasteResolver.shellEscapePath("/Users/me/Desktop/Screenshot 2026 (1).png")
                == "/Users/me/Desktop/Screenshot\\ 2026\\ \\(1\\).png"
        )
        #expect(
            TerminalPasteResolver.shellEscapePath("/tmp/hello\nworld.txt")
                == "'/tmp/hello\nworld.txt'"
        )
        #expect(
            TerminalPasteResolver.shellEscapePath("/tmp/hello\rworld.txt")
                == "'/tmp/hello\rworld.txt'"
        )
        #expect(
            TerminalPasteResolver.shellEscapePath("/tmp/it's\nhere.txt")
                == "'/tmp/it'\\''s\nhere.txt'"
        )
        #expect(
            TerminalPasteResolver.shellEscapePath("/tmp/a\tb.txt")
                == "'/tmp/a\tb.txt'"
        )
        #expect(TerminalPasteResolver.shellEscapePath("") == "''")

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let tempImgDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-paste-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempImgDir) }

        // 2. Finder copy puts both file URL(s) and bare filename in `.string`;
        //    file URLs MUST win and emit shell-escaped full paths.
        let fileA = URL(fileURLWithPath: "/Users/me/Desktop/My Photo.png")
        let fileB = URL(fileURLWithPath: "/Users/me/notes/plan.md")
        pb.clearContents()
        pb.writeObjects([fileA as NSURL, fileB as NSURL])
        pb.setString("My Photo.png\nplan.md", forType: .string)

        let (surface, recorder) = surfaceAndRecorder()
        surface.pasteboard = pb
        surface.pastedImageDirectory = tempImgDir
        surface.paste(nil)

        let pastedFiles = String(decoding: recorder.input, as: UTF8.self)
        #expect(pastedFiles == "/Users/me/Desktop/My\\ Photo.png /Users/me/notes/plan.md ")

        // 2b. Ephemeral macOS screenshot thumbnail path (`/var/folders/.../TemporaryItems/NSIRD_screencaptureui_*`)
        //     is copied into `tempImgDir` so sandboxed agents can read it without EPERM, with a trailing space.
        let fakeScreenCapDir = URL(fileURLWithPath: "/private/var/folders", isDirectory: true)
        #expect(TerminalPasteResolver.isEphemeralStagingFile(
            fakeScreenCapDir.appendingPathComponent("vc/abc/T/TemporaryItems/NSIRD_screencaptureui_123/Shot.png")
        ))
        let ephemeralDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TemporaryItems/NSIRD_screencaptureui_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: ephemeralDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ephemeralDir) }
        let ephemeralShot = ephemeralDir.appendingPathComponent("Screenshot 2026-12-15 at 06.25.43.png")
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try fakePNG.write(to: ephemeralShot)

        pb.clearContents()
        pb.writeObjects([ephemeralShot as NSURL])
        recorder.input.removeAll()
        surface.paste(nil)

        let pastedEphemeral = String(decoding: recorder.input, as: UTF8.self)
        #expect(pastedEphemeral.hasPrefix(tempImgDir.path + "/paste-Screenshot-2026-12-15"))
        #expect(pastedEphemeral.hasSuffix(".png "))
        let copiedPath = String(pastedEphemeral.dropLast())
        #expect(try Data(contentsOf: URL(fileURLWithPath: copiedPath)) == fakePNG)

        // 3. Raw clipboard image (e.g. macOS screenshot) saves PNG and pastes its path with trailing space.
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 4,
                pixelsHigh: 4,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        let tiffData = try #require(rep.tiffRepresentation)
        pb.clearContents()
        pb.setData(tiffData, forType: .tiff)

        recorder.input.removeAll()
        surface.paste(nil)

        let pastedImagePath = String(decoding: recorder.input, as: UTF8.self)
        #expect(pastedImagePath.hasPrefix(tempImgDir.path + "/paste-"))
        #expect(pastedImagePath.hasSuffix(".png "))
        let savedBytes = try Data(contentsOf: URL(fileURLWithPath: String(pastedImagePath.dropLast())))
        // PNG magic header: 89 50 4E 47
        #expect(Array(savedBytes.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        // 4. Plain text without file URLs passes through verbatim.
        pb.clearContents()
        pb.setString("echo 'hello world'", forType: .string)
        recorder.input.removeAll()
        surface.paste(nil)
        #expect(String(decoding: recorder.input, as: UTF8.self) == "echo 'hello world'")

        // 5. Internal sidebar drag payload (`.data` only) is never accepted as a terminal drop.
        pb.clearContents()
        pb.setData(Data("session:abc".utf8), forType: .init("public.data"))
        #expect(!TerminalPasteResolver.canAcceptDrop(from: pb))
    }

    @Test func midSessionResyncResetClearsStaleScreenAndAppliesCleanSnapshot() {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let (surface, _) = surfaceAndRecorder()
        surface.pasteboard = pb

        // Simulate corrupted stale trailing text on screen.
        surface.feed(Data("STALE_CORRUPTED_LINE_TAIL_1234567890\r\nSECOND_STALE_LINE".utf8))
        // Simulate mid-session `0x04` VT resync snapshot prefixed with RIS + CSI 3 J.
        surface.feed(Data("\u{1B}c\u{1B}[3JCLEAN_RESYNC_LINE".utf8))

        surface.selectAll(nil)
        surface.copy(nil)
        let copied = pb.string(forType: .string) ?? ""
        #expect(copied.contains("CLEAN_RESYNC_LINE"))
        #expect(!copied.contains("STALE_CORRUPTED_LINE_TAIL"))
        #expect(!copied.contains("SECOND_STALE_LINE"))
    }

    @Test func smoothCursorAnimationStartsOnJumpAndStopsWhenDisabled() {
        let (surface, _) = surfaceAndRecorder()
        let smooth = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .selectedTextBackgroundColor,
            cursorAnimation: .smear,
            cursorAnimationDurationMs: 120,
            cursorTrailLength: 0.6,
            cursorAnimateTyping: true
        )
        surface.applyAppearance(smooth)

        // Initial text snaps to settled cursor position.
        surface.feed(Data("echo hello world".utf8))
        surface.renderForced()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Word jump triggers smooth cursor animation.
            surface.feed(Data("\u{1B}[1;6H\u{1B}[K".utf8))
            surface.renderForced()
            #expect(surface.isCursorAnimating)
        }

        // Switching to `.off` immediately snaps and stops animation.
        var disabled = smooth
        disabled.cursorAnimation = .off
        surface.applyAppearance(disabled)
        surface.renderForced()
        #expect(!surface.isCursorAnimating)
    }

    @Test func offScreenFeedDefersRenderUnlessHeadlessHookIsAttached() {
        let (surface, _) = surfaceAndRecorder()
        let initialFrames = framesRendered(of: surface)

        for i in 0..<5 {
            surface.feed(Data("background chunk \(i)\r\n".utf8))
        }
        #expect(framesRendered(of: surface) == initialFrames)

        var presented = 0
        surface.onFramePresented = { _, _, _ in presented += 1 }
        surface.feed(Data("headless hook\r\n".utf8))
        #expect(presented == 1)
        let framesAfterHook = framesRendered(of: surface)
        #expect(framesAfterHook > initialFrames)

        surface.onFramePresented = nil
        surface.feed(Data("deferred again\r\n".utf8))
        #expect(framesRendered(of: surface) == framesAfterHook)

        let window = NSWindow(
            contentRect: surface.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface
        #expect(framesRendered(of: surface) > framesAfterHook)
    }

    @Test func displayLinkDoesNotRetainSurfaceOnCloseOrDeallocation() {
        weak var weakSurface: Nd7RenderSurface?
        autoreleasepool {
            let surface = Nd7RenderSurface(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
            weakSurface = surface
            let window = NSWindow(
                contentRect: surface.frame,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = surface
            // Two rapid chunks start the display link.
            surface.feed(Data("chunk 1\r\n".utf8))
            surface.feed(Data("chunk 2\r\n".utf8))
            // Closing without detaching the view first must still let surface deallocate
            // because the display link targets a weak proxy rather than `self`.
            window.contentView = nil
            surface.invalidate()
            window.close()
        }
        #expect(weakSurface == nil)
    }

    @Test func applyAppearanceOffScreenDefersRenderAndSkipsRedundantFontSizeUpdate() {
        let (surface, recorder) = surfaceAndRecorder()
        let initialFrames = framesRendered(of: surface)

        let appearance = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray
        )
        surface.applyAppearance(appearance)
        surface.applyAppearance(appearance)

        #expect(framesRendered(of: surface) == initialFrames)
        #expect(recorder.grids.isEmpty)
    }

    @Test func typingPastingAndMacOSEditingNotifyScrollOffsetWhenSnappingToBottom() throws {
        let (surface, recorder) = surfaceAndRecorder()
        let window = NSWindow(
            contentRect: surface.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface
        #expect(window.makeFirstResponder(surface))

        let lines = (0..<60).map { "scroll line \($0)\r\n" }.joined()
        surface.feed(Data(lines.utf8))
        surface.renderForced()

        func scrollUp() throws {
            let cg = try #require(
                CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .line,
                    wheelCount: 1,
                    wheel1: 15,
                    wheel2: 0,
                    wheel3: 0
                )
            )
            let event = try #require(NSEvent(cgEvent: cg))
            surface.scrollWheel(with: event)
            #expect(surface.scrollLinesAboveBottom > 0)
            #expect(recorder.scrollOffsets.last == surface.scrollLinesAboveBottom)
        }

        // 1. Regular key snap notifies scroll offset = 0.
        try scrollUp()
        let keyA = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "a",
                charactersIgnoringModifiers: "a",
                isARepeat: false,
                keyCode: 0
            )
        )
        surface.keyDown(with: keyA)
        #expect(surface.scrollLinesAboveBottom == 0)
        #expect(recorder.scrollOffsets.last == 0)

        // 2. Paste snap notifies scroll offset = 0.
        try scrollUp()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("pasted", forType: .string)
        surface.pasteboard = pb
        surface.paste(nil)
        #expect(surface.scrollLinesAboveBottom == 0)
        #expect(recorder.scrollOffsets.last == 0)

        // 3. macOSEditingBytes via keyDown (Cmd+Left) snaps before sending.
        try scrollUp()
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
                keyCode: 123
            )
        )
        surface.keyDown(with: cmdLeft)
        #expect(surface.scrollLinesAboveBottom == 0)
        #expect(recorder.scrollOffsets.last == 0)
        #expect(recorder.input.last == 0x01)

        // 4. macOSEditingBytes via performKeyEquivalent (Cmd+Right) snaps before sending.
        try scrollUp()
        let cmdRight = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{F703}",
                charactersIgnoringModifiers: "\u{F703}",
                isARepeat: false,
                keyCode: 124
            )
        )
        #expect(surface.performKeyEquivalent(with: cmdRight))
        #expect(surface.scrollLinesAboveBottom == 0)
        #expect(recorder.scrollOffsets.last == 0)
        #expect(recorder.input.last == 0x05)
    }

    @Test func cmdClickLinkSuppressesMouseUpAndMouseCaptureGatesCopyOnSelect() throws {
        let (surface, recorder) = surfaceAndRecorder()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb

        let window = NSWindow(
            contentRect: surface.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surface

        let appearance = TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray,
            copyOnSelect: true
        )
        surface.applyAppearance(appearance)
        surface.feed(Data("https://example.com\r\n".utf8))
        surface.renderForced()

        // Enable SGR mouse reporting to observe whether orphan releases leak to PTY.
        surface.feed(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))
        surface.renderForced()
        recorder.input.removeAll()

        let linkPoint = NSPoint(x: 24, y: surface.bounds.height - 10)
        let cmdDown = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: linkPoint,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let cmdUp = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: linkPoint,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0
            )
        )
        surface.mouseDown(with: cmdDown)
        surface.mouseUp(with: cmdUp)

        #expect(recorder.openedLinks.count == 1)
        #expect(recorder.openedLinks.first?.target == "https://example.com")
        // Neither Press nor orphan Release should reach the mouse-reporting app.
        #expect(recorder.input.isEmpty)
        #expect(pb.string(forType: .string) == nil)

        // Create a local selection while mouse capture is off, then re-enable mouse
        // capture: regular mouseUp must NOT trigger copyOnSelect, while Shift+mouseUp must.
        surface.feed(Data("\u{1B}[?1000l\u{1B}[?1006l".utf8))
        surface.selectAll(nil)
        #expect(surface.hasActiveSelection)
        surface.feed(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))

        pb.clearContents()
        let plainUp = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: linkPoint,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 3,
                clickCount: 1,
                pressure: 0
            )
        )
        surface.mouseUp(with: plainUp)
        #expect(pb.string(forType: .string) == nil)

        let shiftUp = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: linkPoint,
                modifierFlags: [.shift],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 4,
                clickCount: 1,
                pressure: 0
            )
        )
        surface.mouseUp(with: shiftUp)
        #expect(pb.string(forType: .string)?.contains("https://example.com") == true)
    }

    @Test func otherMouseOnlyHandlesMiddleButtonAndReportsClick() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.feed(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))
        recorder.input.removeAll()

        let midDownCG = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseDown,
                mouseCursorPosition: CGPoint(x: 20, y: 20),
                mouseButton: .center
            )
        )
        let midUpCG = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseUp,
                mouseCursorPosition: CGPoint(x: 20, y: 20),
                mouseButton: .center
            )
        )
        surface.otherMouseDown(with: try #require(NSEvent(cgEvent: midDownCG)))
        surface.otherMouseUp(with: try #require(NSEvent(cgEvent: midUpCG)))

        #expect(recorder.clicks == 1)
        let middleSeq = String(decoding: recorder.input, as: UTF8.self)
        #expect(middleSeq.contains("\u{1B}[<1;"))

        // Side button (buttonNumber == 3) must not focus or impersonate middle click.
        recorder.input.removeAll()
        let sideButton = try #require(CGMouseButton(rawValue: 3))
        let sideDownCG = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseDown,
                mouseCursorPosition: CGPoint(x: 20, y: 20),
                mouseButton: sideButton
            )
        )
        let sideUpCG = try #require(
            CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseUp,
                mouseCursorPosition: CGPoint(x: 20, y: 20),
                mouseButton: sideButton
            )
        )
        surface.otherMouseDown(with: try #require(NSEvent(cgEvent: sideDownCG)))
        surface.otherMouseUp(with: try #require(NSEvent(cgEvent: sideUpCG)))

        #expect(recorder.clicks == 1)
        #expect(recorder.input.isEmpty)
    }

    @Test func declinedRemoteTransferReusesStagedEphemeralCopyWithoutLeakingDuplicates() throws {
        let (surface, recorder) = surfaceAndRecorder()
        recorder.remoteHostLabel = "jupiter"
        recorder.acceptFileTransfer = false

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb

        let imgDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aim-r1b11-img-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: imgDir) }
        surface.pastedImageDirectory = imgDir

        let ephemeralDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TemporaryItems/NSIRD_screencaptureui_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: ephemeralDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ephemeralDir) }

        let ephemeralFile = ephemeralDir.appendingPathComponent("Shot.png")
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try fakePNG.write(to: ephemeralFile)

        pb.clearContents()
        pb.writeObjects([ephemeralFile as NSURL])
        surface.paste(nil)

        #expect(recorder.transferRequests.count == 1)
        let stagedFiles = try FileManager.default.contentsOfDirectory(
            at: imgDir, includingPropertiesForKeys: nil
        )
        // Must have exactly one staged copy — fallback must NOT re-copy the ephemeral file.
        #expect(stagedFiles.count == 1)
        let pastedPath = String(decoding: recorder.input, as: UTF8.self)
        #expect(pastedPath.hasSuffix(" "))
        #expect(
            URL(fileURLWithPath: String(pastedPath.dropLast())).resolvingSymlinksInPath()
                == stagedFiles[0].resolvingSymlinksInPath()
        )

        // Also verify declined raw PNG clipboard image writes one file and pastes its path.
        recorder.input.removeAll()
        pb.clearContents()
        pb.setData(fakePNG, forType: .png)
        surface.paste(nil)

        let filesAfterImage = try FileManager.default.contentsOfDirectory(
            at: imgDir, includingPropertiesForKeys: nil
        )
        #expect(filesAfterImage.count == 2)
        let pastedImg = String(decoding: recorder.input, as: UTF8.self)
        #expect(pastedImg.hasPrefix(imgDir.path + "/paste-"))
        #expect(pastedImg.hasSuffix(".png "))
    }

    @Test func endsWithTransientEraseMatchesSplitRedrawTrailersAndIgnoresNormalOutput() {
        let transientCases: [String] = [
            "\r",
            "\r\u{1B}[2K",
            "\u{1B}[2K\r",
            "\r\u{1B}[K",
            "\r\u{1B}[0K",
            "\u{1B}[2J\u{1B}[H",
            "\u{1B}[1;1f",
            "\u{1B}[1G",
            "\u{1B}[?25l",
            "\u{1B}[?25l\r\u{1B}[2K",
            "\r" + String(repeating: " ", count: 80),
            "\r" + String(repeating: " ", count: 80) + "\r",
            "completed line\r\n\r\u{1B}[2K",
        ]
        for sample in transientCases {
            #expect(
                Nd7RenderSurface.endsWithTransientErase(Data(sample.utf8)),
                "Expected transient erase match for \(sample.debugDescription)"
            )
        }

        let nonTransientCases: [String] = [
            "",
            "a",
            " ",
            "   ",
            "hello world",
            "hello\r\n",
            "\u{1B}[D",
            "\u{1B}[C",
            "\r\u{1B}[2K[restarting] 65% [====>   ] (506/778)",
            "\u{1B}[32mOK\u{1B}[0m",
            "\u{1B}[?25h",
        ]
        for sample in nonTransientCases {
            #expect(
                !Nd7RenderSurface.endsWithTransientErase(Data(sample.utf8)),
                "Expected non-transient match for \(sample.debugDescription)"
            )
        }
    }

    @Test func splitProgressBarEraseDoesNotPresentBlankSynchronouslyAndInteractiveEchoStaysInstant() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let (surface, recorder) = surfaceAndRecorder()
        _ = recorder
        window.contentView = surface
        defer {
            surface.invalidate()
            window.contentView = nil
            window.close()
        }

        var presentedChunks: [Data] = []
        surface.onFramePresented = { chunk, _, _ in
            presentedChunks.append(chunk)
        }

        // Wait > 1 refresh interval so `sinceLastRender >= refreshIntervalNs`.
        try await Task.sleep(for: .milliseconds(30))
        presentedChunks.removeAll()

        // 1. Unsolicited split progress-bar Write 1 (`\r\x1b[2K`) must NOT render synchronously.
        let clearChunk = Data("\r\u{1B}[2K".utf8)
        let barChunk = Data("[restarting] 65% [=====>   ] (506/778)".utf8)
        surface.feed(clearChunk)
        #expect(presentedChunks.isEmpty)

        // Write 2 arrives immediately after: cancels the erase hold and paces via CADisplayLink
        // instead of rendering synchronously mid-burst; the blank clear chunk is never presented.
        surface.feed(barChunk)
        #expect(presentedChunks.isEmpty)

        try await Task.sleep(for: .milliseconds(25))
        #expect(!presentedChunks.contains(clearChunk))

        // 2. Standalone transient erase (e.g. `clear` with no follow-up) still renders
        //    once the 2 ms fallback hold expires.
        try await Task.sleep(for: .milliseconds(25))
        presentedChunks.removeAll()
        surface.feed(clearChunk)
        #expect(presentedChunks.isEmpty)
        try await Task.sleep(for: .milliseconds(25))
        #expect(presentedChunks.contains(clearChunk))

        // 3. Interactive keystroke echo renders synchronously with zero added delay when idle.
        try await Task.sleep(for: .milliseconds(25))
        presentedChunks.removeAll()
        surface.injectKeyPress(key: 20, ascii: 0x61) // 'a'
        let echoChunk = Data([0x61])
        surface.feed(echoChunk)
        #expect(presentedChunks.count == 1)
        #expect(presentedChunks.first == echoChunk)
    }

    @Test func shiftRightClickContextMenuDoesNotLeakOrphanRightMouseRelease() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        // Enable X10 button reporting + SGR extended mouse encoding (`?1000h`, `?1006h`).
        surface.feed(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))
        recorder.input.removeAll()

        recorder.contextMenuToReturn = NSMenu(title: "Test")
        var presentedMenus = 0
        surface.presentContextMenu = { _, _, _ in
            presentedMenus += 1
        }

        let shiftDown = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let plainUp = try #require(NSEvent.mouseEvent(
            with: .rightMouseUp,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))

        // 1. Shift-right-click opens context menu; releasing right button after
        //    releasing Shift must NOT leak an orphan SGR right-button release.
        surface.rightMouseDown(with: shiftDown)
        #expect(presentedMenus == 1)
        #expect(recorder.input.isEmpty)

        surface.rightMouseUp(with: plainUp)
        #expect(recorder.input.isEmpty)

        // 2. If a context menu consumes `rightMouseUp` internally (never delivered
        //    to the view), the next normal right-click press + release still works.
        surface.rightMouseDown(with: shiftDown)
        #expect(presentedMenus == 2)
        #expect(recorder.input.isEmpty)

        let plainDown = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        surface.rightMouseDown(with: plainDown)
        let pressOutput = String(decoding: recorder.input, as: UTF8.self)
        #expect(pressOutput.hasPrefix("\u{1B}[<2;"))
        #expect(pressOutput.hasSuffix("M"))

        recorder.input.removeAll()
        surface.rightMouseUp(with: plainUp)
        let releaseOutput = String(decoding: recorder.input, as: UTF8.self)
        #expect(releaseOutput.hasPrefix("\u{1B}[<2;"))
        #expect(releaseOutput.hasSuffix("m"))
    }

    @Test func copyOnSelectHonorsShiftLatchedAtMouseDownWhenShiftReleasedBeforeMouseUp() throws {
        let (surface, recorder) = surfaceAndRecorder()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb
        surface.applyAppearance(TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray,
            copyOnSelect: true
        ))
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        surface.feed(Data("hello world\r\n".utf8))
        surface.feed(Data("\u{1B}[?1002h\u{1B}[?1006h".utf8))
        surface.renderForced()
        recorder.input.removeAll()

        let y = surface.bounds.height - 14
        let shiftDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 10, y: y),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let shiftDrag = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 65, y: y),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        // Release Shift BEFORE releasing left mouse button.
        let plainUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 65, y: y),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))

        surface.mouseDown(with: shiftDown)
        surface.mouseDragged(with: shiftDrag)
        surface.mouseUp(with: plainUp)

        let copied = pb.string(forType: .string) ?? ""
        #expect(copied.contains("hello"))
    }

    @Test func reattachingSurfaceReArmsSyncOutputFallbackWhenRenderIsHeld() {
        let (surface, _) = surfaceAndRecorder()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(surface)
        defer { surface.removeFromSuperview() }

        // Assert DEC 2026 synchronized output hold while attached -> fallback timer armed.
        surface.feed(Data("\u{1B}[?2026hhello".utf8))
        #expect(surface.hasPendingSyncOutputFallback)

        // Detaching cancels the timer while hidden.
        surface.removeFromSuperview()
        #expect(!surface.hasPendingSyncOutputFallback)

        // Re-attaching while still held (without triggering a backing-size resize
        // that clears DEC 2026) must re-arm the safety fallback timer.
        surface.setFrameSize(.zero)
        window.contentView?.addSubview(surface)
        #expect(surface.hasPendingSyncOutputFallback)

        // Releasing DEC 2026 cancels the fallback timer cleanly.
        surface.feed(Data("\u{1B}[?2026l".utf8))
        #expect(!surface.hasPendingSyncOutputFallback)
    }

    @Test func rightAndMiddleMouseDraggedEmitSGRMotionEvents() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        // Enable button-event mouse motion reporting + SGR extended encoding (`?1002h`, `?1006h`).
        surface.feed(Data("\u{1B}[?1002h\u{1B}[?1006h".utf8))
        recorder.input.removeAll()

        // 1. Right-button drag after normal rightMouseDown emits SGR button 2+32=34 motion.
        let rightDown = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 20, y: 200),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let rightDrag = try #require(NSEvent.mouseEvent(
            with: .rightMouseDragged,
            location: NSPoint(x: 90, y: 200),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        let rightUp = try #require(NSEvent.mouseEvent(
            with: .rightMouseUp,
            location: NSPoint(x: 90, y: 200),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))
        surface.rightMouseDown(with: rightDown)
        recorder.input.removeAll()
        surface.rightMouseDragged(with: rightDrag)
        let rightMotion = String(decoding: recorder.input, as: UTF8.self)
        #expect(rightMotion.hasPrefix("\u{1B}[<34;"))
        #expect(rightMotion.hasSuffix("M"))
        surface.rightMouseUp(with: rightUp)

        // 2. Right-button drag without an active terminal right press (e.g. context menu) is ignored.
        recorder.input.removeAll()
        surface.rightMouseDragged(with: rightDrag)
        #expect(recorder.input.isEmpty)

        // 3. Middle-button (`buttonNumber == 2`) drag emits SGR button 1+32=33 motion.
        let midDownCG = try #require(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: CGPoint(x: 20, y: 200),
            mouseButton: .center
        ))
        let midDragCG = try #require(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDragged,
            mouseCursorPosition: CGPoint(x: 90, y: 200),
            mouseButton: .center
        ))
        let midUpCG = try #require(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseUp,
            mouseCursorPosition: CGPoint(x: 90, y: 200),
            mouseButton: .center
        ))
        let midDown = try #require(NSEvent(cgEvent: midDownCG))
        let midDrag = try #require(NSEvent(cgEvent: midDragCG))
        let midUp = try #require(NSEvent(cgEvent: midUpCG))
        #expect(midDown.buttonNumber == 2)
        #expect(midDrag.buttonNumber == 2)
        surface.otherMouseDown(with: midDown)
        recorder.input.removeAll()
        surface.otherMouseDragged(with: midDrag)
        let midMotion = String(decoding: recorder.input, as: UTF8.self)
        #expect(midMotion.hasPrefix("\u{1B}[<33;"))
        #expect(midMotion.hasSuffix("M"))
        surface.otherMouseUp(with: midUp)
    }

    @Test func mousePasteAndScrollDiscardActiveIMEComposition() throws {
        let (surface, recorder) = surfaceAndRecorder()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        // Populate scrollback so scrollWheel actually scrolls.
        let lines = (0..<60).map { "line \($0)\r\n" }.joined()
        surface.feed(Data(lines.utf8))
        surface.renderForced()
        let noRange = NSRange(location: NSNotFound, length: 0)

        // 1. Clicking with the mouse discards an in-flight IME composition.
        surface.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        #expect(surface.hasMarkedText())
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDown(with: click)
        #expect(!surface.hasMarkedText())

        // 2. Pasting text discards an in-flight IME composition and sends the pasted text.
        surface.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        #expect(surface.hasMarkedText())
        pb.clearContents()
        pb.setString("pasted-value", forType: .string)
        recorder.input.removeAll()
        surface.paste(nil)
        #expect(!surface.hasMarkedText())
        #expect(String(decoding: recorder.input, as: UTF8.self).contains("pasted-value"))

        // 3. Scrolling discards an in-flight IME composition.
        surface.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
        #expect(surface.hasMarkedText())
        let scrollCG = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 3,
            wheel2: 0,
            wheel3: 0
        ))
        let scrollEvent = try #require(NSEvent(cgEvent: scrollCG))
        surface.scrollWheel(with: scrollEvent)
        #expect(!surface.hasMarkedText())
    }

    @Test func unfocusedPaneInstallsAndCleansUpHoverFlagsMonitorOnCmdRelease() throws {
        let (surface, _) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        surface.feed(Data("https://example.com/docs\r\n".utf8))
        surface.renderForced()
        #expect(!surface.isHoveringLinkForTesting)
        #expect(!surface.hasActiveHoverFlagsMonitor)

        // Hover over the URL with Command held -> link underlined & flags monitor armed.
        let y = surface.bounds.height - 14
        let cmdMove = try #require(NSEvent.mouseEvent(
            with: .mouseMoved,
            location: NSPoint(x: 40, y: y),
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0
        ))
        surface.mouseMoved(with: cmdMove)
        #expect(surface.isHoveringLinkForTesting)
        #expect(surface.hasActiveHoverFlagsMonitor)

        // Releasing Command (delivered via local flagsChanged monitor even when unfocused)
        // clears the hovered link and removes the monitor immediately.
        let cmdReleased = try #require(NSEvent.keyEvent(
            with: .flagsChanged,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 55 // kVK_Command
        ))
        surface.handleObservedFlagsChanged(cmdReleased)
        #expect(!surface.isHoveringLinkForTesting)
        #expect(!surface.hasActiveHoverFlagsMonitor)

        // Hover again and verify invalidate() also tears down the monitor cleanly.
        surface.mouseMoved(with: cmdMove)
        #expect(surface.hasActiveHoverFlagsMonitor)
        surface.invalidate()
        #expect(!surface.isHoveringLinkForTesting)
        #expect(!surface.hasActiveHoverFlagsMonitor)
    }

    @Test func selectionAutoScrollSpeedCurveZonesAndGuards() {
        var auto = SelectionAutoScroll()
        #expect(!auto.isActive)
        let idleStep = auto.advance(dt: 0.05)
        #expect(idleStep == 0)

        // Interior of a 240 pt pane stays inactive.
        let interiorActive = auto.update(localY: 120, boundsHeight: 240)
        #expect(!interiorActive)
        #expect(!auto.isActive)
        #expect(auto.linesPerSecond() == 0)

        // Tiny / collapsed pane never activates.
        let tinyActive = auto.update(localY: 0, boundsHeight: 6)
        #expect(!tinyActive)
        #expect(!auto.isActive)

        // Entering the top edge band activates upward scrolling (-1).
        let topEdgeActive = auto.update(localY: 240, boundsHeight: 240)
        #expect(topEdgeActive)
        #expect(auto.isActive)
        #expect(auto.direction == -1)
        let edgeSpeed = auto.linesPerSecond()
        #expect(edgeSpeed >= SelectionAutoScroll.baseLinesPerSecond)
        #expect(edgeSpeed < 10.0)

        // Pulling further above the top accelerates smoothly and respects the max cap.
        let midActive = auto.update(localY: 320, boundsHeight: 240)
        #expect(midActive)
        let midSpeed = auto.linesPerSecond()
        #expect(midSpeed > edgeSpeed * 3)
        let farActive = auto.update(localY: 1200, boundsHeight: 240)
        #expect(farActive)
        #expect(auto.linesPerSecond() == SelectionAutoScroll.maxLinesPerSecond)

        // dt is clamped to maxStepSeconds so a stall never causes a giant jump.
        let stepUp = auto.advance(dt: 5.0)
        #expect(stepUp < 0)
        #expect(abs(stepUp) <= Int32(SelectionAutoScroll.maxLinesPerSecond * SelectionAutoScroll.maxStepSeconds) + 1)

        // Reversing to the bottom edge flips direction to +1 (down/newer).
        let bottomActive = auto.update(localY: -30, boundsHeight: 240)
        #expect(bottomActive)
        #expect(auto.direction == 1)
        let stepDown = auto.advance(dt: 0.1)
        #expect(stepDown > 0)

        // Returning inside bounds stops auto-scroll cleanly.
        let returnedInside = auto.update(localY: 100, boundsHeight: 240)
        #expect(!returnedInside)
        #expect(!auto.isActive)
        let postResetStep = auto.advance(dt: 0.1)
        #expect(postResetStep == 0)
    }

    @Test func edgeAutoScrollExtendsSelectionUpAndDownAndCopiesOnRelease() throws {
        let (surface, recorder) = surfaceAndRecorder()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb
        surface.applyAppearance(TerminalAppearance(
            font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            foreground: .white,
            background: .black,
            cursorColor: .green,
            selectionColor: .gray,
            copyOnSelect: true
        ))
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        let lines = (0..<120).map { String(format: "line-%03d content\r\n", $0) }.joined()
        surface.feed(Data(lines.utf8))
        surface.renderForced()
        recorder.scrollOffsets.removeAll()

        // Press near the bottom of the viewport -> click alone must not start auto-scroll.
        let startDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 24),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDown(with: startDown)
        #expect(!surface.isSelectionAutoScrollingForTesting)

        // Drag above the top edge -> activates upward edge auto-scroll.
        let dragAboveTop = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 40, y: surface.bounds.height + 60),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDragged(with: dragAboveTop)
        #expect(surface.isSelectionAutoScrollingForTesting)

        // Step several display-link intervals and confirm scrollback advances & delegate is notified.
        var totalScrolledUp: Int32 = 0
        for _ in 0..<6 {
            totalScrolledUp += surface.stepSelectionAutoScrollForTesting(dt: 0.05)
        }
        #expect(totalScrolledUp < 0)
        let scrolledAfterUp = surface.scrollLinesAboveBottom
        #expect(scrolledAfterUp >= 10)
        #expect(recorder.scrollOffsets.last == scrolledAfterUp)

        // Drag below the bottom edge -> reverses direction and scrolls back down.
        let dragBelowBottom = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 40, y: -60),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDragged(with: dragBelowBottom)
        #expect(surface.isSelectionAutoScrollingForTesting)
        let downStep = surface.stepSelectionAutoScrollForTesting(dt: 0.1)
        #expect(downStep > 0)
        #expect(surface.scrollLinesAboveBottom < scrolledAfterUp)

        // Drag above top again so the selection covers multiple scrolled pages, then release.
        surface.mouseDragged(with: dragAboveTop)
        for _ in 0..<6 {
            _ = surface.stepSelectionAutoScrollForTesting(dt: 0.05)
        }
        let release = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 40, y: surface.bounds.height + 60),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 0
        ))
        surface.mouseUp(with: release)
        #expect(!surface.isSelectionAutoScrollingForTesting)

        let copied = pb.string(forType: .string) ?? ""
        #expect(copied.split(separator: "\n").count >= 15)
    }

    @Test func edgeAutoScrollRespectsMouseCaptureShiftLatchAndFocusLoss() throws {
        let (surface, recorder) = surfaceAndRecorder()
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        let lines = (0..<80).map { "line-\($0)\r\n" }.joined()
        surface.feed(Data(lines.utf8))
        surface.feed(Data("\u{1B}[?1002h\u{1B}[?1006h".utf8))
        surface.renderForced()
        recorder.input.removeAll()

        // 1. Plain drag while mouse tracking is active routes to PTY and never starts auto-scroll.
        let ptyDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let ptyDragAbove = try #require(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 40, y: surface.bounds.height + 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1
        ))
        let ptyUp = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 40, y: surface.bounds.height + 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 3,
            clickCount: 1,
            pressure: 0
        ))
        surface.mouseDown(with: ptyDown)
        surface.mouseDragged(with: ptyDragAbove)
        #expect(!surface.isSelectionAutoScrollingForTesting)
        surface.mouseUp(with: ptyUp)

        // 2. Shift+drag latches local selection -> auto-scrolls even if Shift is released mid-drag,
        //    and emits no PTY bytes.
        recorder.input.removeAll()
        let shiftDown = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [.shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 4,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDown(with: shiftDown)
        surface.mouseDragged(with: ptyDragAbove) // Shift released mid-drag
        #expect(surface.isSelectionAutoScrollingForTesting)
        let scrolled = surface.stepSelectionAutoScrollForTesting(dt: 0.1)
        #expect(scrolled < 0)
        #expect(surface.scrollLinesAboveBottom > 0)
        #expect(recorder.input.isEmpty)

        // 3. Losing focus stops auto-scroll cleanly.
        surface.setFocus(false)
        #expect(!surface.isSelectionAutoScrollingForTesting)
        #expect(surface.stepSelectionAutoScrollForTesting(dt: 0.1) == 0)
    }

    @Test func scrollWheelWhileHoldingLeftButtonExtendsSelectionLive() throws {
        let (surface, _) = surfaceAndRecorder()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        surface.pasteboard = pb
        surface.resize(pixelSize: CGSize(width: 800, height: 480), scale: 2)
        let lines = (0..<80).map { String(format: "wheel-row-%02d text\r\n", $0) }.joined()
        surface.feed(Data(lines.utf8))
        surface.renderForced()

        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 40, y: 40),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        surface.mouseDown(with: down)
        #expect(!surface.hasActiveSelection)

        // Scroll up while left button stays down -> extends selection immediately.
        let scrollUpCG = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 8,
            wheel2: 0,
            wheel3: 0
        ))
        let scrollUp = try #require(NSEvent(cgEvent: scrollUpCG))
        surface.scrollWheel(with: scrollUp)

        #expect(surface.scrollLinesAboveBottom >= 5)
        #expect(surface.hasActiveSelection)
        surface.copy(nil)
        let selected = pb.string(forType: .string) ?? ""
        #expect(selected.split(separator: "\n").count >= 5)
    }
}
