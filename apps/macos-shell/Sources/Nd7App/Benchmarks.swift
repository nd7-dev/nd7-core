import AppKit
import Darwin
import Foundation
import QuartzCore

import Nd7CoreModel
import Nd7TerminalSurface

/// Single-surface benchmark window driving the same `Nd7RenderSurface` and
/// `PtyProcess` used by the full shell, without seeding interactive sessions.
@MainActor
private final class BenchWindowController: NSWindowController, TerminalSurfaceDelegate {
    let surface: Nd7RenderSurface
    private let pty = PtyProcess()
    var onProcessExit: ((Int32) -> Void)?

    init(
        frame: NSRect = NSRect(x: 100, y: 100, width: 960, height: 600),
        executable: String,
        arguments: [String],
        onFrameOnScreen: (@Sendable (UInt64, CFTimeInterval) -> Void)? = nil
    ) {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "nd7"
        window.backgroundColor = NSColor(
            srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x18 / 255.0, alpha: 1.0
        )
        window.center()

        let surface = Nd7RenderSurface(
            frame: window.contentLayoutRect,
            onFrameOnScreen: onFrameOnScreen
        )
        surface.autoresizingMask = [.width, .height]
        window.contentView = surface
        self.surface = surface

        super.init(window: window)

        surface.delegate = self
        pty.onOutput = { [weak surface] data in
            surface?.feed(data)
        }
        pty.onExit = { [weak self] code in
            self?.onProcessExit?(code)
        }

        let grid = surface.gridSize
        do {
            try pty.start(
                executable: executable,
                arguments: arguments,
                directory: NSHomeDirectory(),
                grid: GridSize(columns: max(1, grid.columns), rows: max(1, grid.rows))
            )
        } catch {
            fputs("nd7-app: failed to start benchmark process \(executable): \(error)\n", stderr)
            exit(1)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BenchWindowController is created in code, never from a nib")
    }

    func stop() {
        pty.stop()
    }

    // MARK: - TerminalSurfaceDelegate

    func surface(_ surface: any TerminalSurface, didProduceInput data: Data) {
        pty.write(data)
    }

    func surface(_ surface: any TerminalSurface, didResizeGridToColumns columns: Int, rows: Int) {
        pty.resize(to: GridSize(columns: columns, rows: rows))
    }

    func surface(_ surface: any TerminalSurface, didChangeTitle title: String) {}
    func surfaceDidRingBell(_ surface: any TerminalSurface) {}
    func surfaceDidReceiveClick(_ surface: any TerminalSurface) {}
    func surface(_ surface: any TerminalSurface, didRequestClipboardWrite text: String) {}
    func surfaceDidRequestClipboardRead(_ surface: any TerminalSurface) -> String? { nil }
    func surface(_ surface: any TerminalSurface, didClickLink url: URL) {}
}

/// Runs one benchmark against a live window hosting `Nd7RenderSurface`, prints
/// a human-readable report plus one JSON line, and terminates the app.
@MainActor
final class BenchRunner {
    private let mode: BenchMode
    private let processStartSec: CFTimeInterval
    private var controller: BenchWindowController?
    /// Set once the run has reached its final step, so no late callback reports twice.
    private var finished = false
    /// Keeps a frame in flight during `--bench-startup`; see `runStartup`.
    private var startupPump: Timer?
    private var keystrokeByFrame: [UInt64: CFTimeInterval] = [:]
    private var onScreenMs: [Double] = []
    private var presentedTimes: [CFTimeInterval] = []

    init(mode: BenchMode, processStartSec: CFTimeInterval) {
        self.mode = mode
        self.processStartSec = processStartSec
    }

    func start() {
        switch mode {
        case .latency(let iterations):
            runLatency(iterations: iterations)
        case .scroll(let path):
            runScroll(path: path)
        case .startup:
            runStartup()
        }
    }

    // MARK: - Keystroke to present and to on-screen

    private func runLatency(iterations: Int) {
        keystrokeByFrame.removeAll()
        onScreenMs.removeAll()
        var presentMs: [Double] = []
        var buildUs: [Double] = []
        var gpuUs: [Double] = []
        var lastStats = SurfaceFrameStats()

        // `stty raw -echo` makes the PTY echo each byte straight back, so a sample is an
        // exact single-byte round trip rather than a shell's reaction to a line.
        let controller = BenchWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/sh",
            arguments: ["-c", "stty raw -echo; exec /bin/cat"],
            onFrameOnScreen: { [weak self] id, presentedTime in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self,
                              let keystroke = self.keystrokeByFrame.removeValue(forKey: id),
                              presentedTime > 0
                        else { return }
                        self.onScreenMs.append((presentedTime - keystroke) * 1000.0)
                    }
                }
            }
        )
        self.controller = controller
        let surface = controller.surface
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        let startupMs = (CACurrentMediaTime() - processStartSec) * 1000.0

        var pendingStart: CFTimeInterval = 0
        var expectedByte: UInt8 = 0
        var completed = 0
        let warmup = 10
        let totalRuns = warmup + iterations
        var sentCount = 0

        func sendNext() {
            guard sentCount < totalRuns else { return }
            let ascii = UInt8(0x61 + (sentCount % 26))  // 'a'..'z'
            let key = Int32(20 + (sentCount % 26))  // KeyA..KeyZ
            expectedByte = ascii
            pendingStart = CACurrentMediaTime()
            sentCount += 1
            surface.injectKeyPress(key: key, ascii: ascii)
        }

        func finish() {
            guard !finished else { return }
            finished = true
            Self.reportLatency(
                startupMs: startupMs,
                rssMb: Self.residentMemoryMB(),
                presentMs: presentMs,
                onScreenMs: onScreenMs,
                buildUs: buildUs,
                gpuUs: gpuUs,
                stats: lastStats
            )
            controller.stop()
            NSApp.terminate(nil)
        }

        surface.onFramePresented = { [weak self] chunk, stats, frameId in
            guard let self, pendingStart != 0, chunk.contains(expectedByte) else { return }
            let keystroke = pendingStart
            pendingStart = 0
            completed += 1
            lastStats = stats
            if completed > warmup {
                presentMs.append((CACurrentMediaTime() - keystroke) * 1000.0)
                buildUs.append(Double(stats.lastBuildUs))
                gpuUs.append(Double(stats.lastGpuUs))
                self.keystrokeByFrame[frameId] = keystroke
            }
            if completed >= totalRuns {
                // Let the last frames reach the screen before reporting.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
                    MainActor.assumeIsolated(finish)
                }
            } else {
                // Space keystrokes by 8 ms so each measures an independent uncoalesced frame.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) {
                    MainActor.assumeIsolated(sendNext)
                }
            }
        }

        // Wait 150 ms for `/bin/sh -c "stty raw -echo; exec /bin/cat"` to initialize.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            MainActor.assumeIsolated(sendNext)
        }
    }

    private static func reportLatency(
        startupMs: Double,
        rssMb: Double,
        presentMs: [Double],
        onScreenMs: [Double],
        buildUs: [Double],
        gpuUs: [Double],
        stats: SurfaceFrameStats
    ) {
        let present = presentMs.sorted()
        let onScreen = onScreenMs.sorted()
        let build = buildUs.sorted()
        let gpu = gpuUs.sorted()
        let ver = Nd7RenderSurface.rendererVersion()

        print(
            "nd7-render \(ver) — CAMetalLayer + PTY keystroke benchmark (\(present.count) samples)"
        )
        print("  startup_to_first_present_ms : \(f(startupMs, 2))")
        print("  resident_memory_mb          : \(f(rssMb, 2))")
        for (label, values) in [("present", present), ("on_screen", onScreen)] {
            print("  keystroke_to_\(label)_p50  : \(f(benchPercentile(values, 0.50), 3)) ms")
            print("  keystroke_to_\(label)_p95  : \(f(benchPercentile(values, 0.95), 3)) ms")
            print("  keystroke_to_\(label)_p99  : \(f(benchPercentile(values, 0.99), 3)) ms")
            print("  keystroke_to_\(label)_min  : \(f(values.first ?? 0, 3)) ms")
            print("  keystroke_to_\(label)_max  : \(f(values.last ?? 0, 3)) ms")
        }
        print("  scene_build_p50_us          : \(f(benchPercentile(build, 0.50), 1)) us")
        print("  gpu_render_present_p50_us   : \(f(benchPercentile(gpu, 0.50), 1)) us")
        print("  gpu_render_present_p95_us   : \(f(benchPercentile(gpu, 0.95), 1)) us")
        print("  final_atlas_glyphs          : \(stats.atlasGlyphs)")
        print(
            "  last_frame_stats_raw        : frames=\(stats.framesRendered) "
                + "rects=\(stats.rectsDrawn) glyphs=\(stats.glyphsDrawn) "
                + "build_us=\(stats.lastBuildUs) gpu_us=\(stats.lastGpuUs)"
        )
        printJson([
            "\"mode\":\"latency\"",
            "\"nd7_render_version\":\"\(ver)\"",
            "\"startup_to_first_present_ms\":\(f(startupMs, 3))",
            "\"resident_memory_mb\":\(f(rssMb, 2))",
            percentilesJson("keystroke_to_present_ms", present),
            percentilesJson("keystroke_to_on_screen_ms", onScreen),
            percentilesJson("scene_build_us", build),
            percentilesJson("gpu_render_present_us", gpu),
            "\"atlas_glyphs\":\(stats.atlasGlyphs)",
        ])
    }

    // MARK: - Scroll throughput

    private func runScroll(path: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileBytes = (attrs[.size] as? NSNumber)?.intValue, fileBytes > 0
        else {
            FileHandle.standardError.write(Data("nd7-app: cannot size \(path)\n".utf8))
            exit(2)
        }

        presentedTimes.removeAll()
        var exitSec: CFTimeInterval = 0
        var exitCode: Int32 = -1

        let controller = BenchWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/cat",
            arguments: [path],
            onFrameOnScreen: { [weak self] _, presentedTime in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if presentedTime > 0 {
                            self?.presentedTimes.append(presentedTime)
                        }
                    }
                }
            }
        )
        let spawnSec = CACurrentMediaTime()
        self.controller = controller

        func finish() {
            guard !finished else { return }
            finished = true
            let refreshHz = Double(
                (controller.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60
            )
            let frames = presentedTimes.sorted()
            let dropped = countDroppedFrames(presentedTimes: frames, refreshHz: refreshHz)
            let spawnToExitS = exitSec - spawnSec
            let spawnToScreenS = max((frames.last ?? exitSec) - spawnSec, spawnToExitS)
            let bytesPerSec = Double(fileBytes) / max(spawnToScreenS, 1e-6)

            print("nd7-render — scroll throughput (\(path))")
            print("  file_bytes              : \(fileBytes)")
            print("  cat_exit_code           : \(exitCode)")
            print("  spawn_to_exit_s         : \(f(spawnToExitS, 4))")
            print("  spawn_to_last_frame_s   : \(f(spawnToScreenS, 4))")
            print("  bytes_per_s             : \(f(bytesPerSec, 0))")
            print("  mib_per_s               : \(f(bytesPerSec / (1024 * 1024), 2))")
            print("  frames_presented        : \(frames.count)")
            print("  frames_dropped          : \(dropped)")
            print("  refresh_hz              : \(f(refreshHz, 0))")
            Self.printJson([
                "\"mode\":\"scroll\"",
                "\"file\":\"\(path)\"",
                "\"file_bytes\":\(fileBytes)",
                "\"cat_exit_code\":\(exitCode)",
                "\"spawn_to_exit_s\":\(f(spawnToExitS, 4))",
                "\"spawn_to_last_frame_s\":\(f(spawnToScreenS, 4))",
                "\"bytes_per_s\":\(f(bytesPerSec, 0))",
                "\"frames_presented\":\(frames.count)",
                "\"frames_dropped\":\(dropped)",
                "\"refresh_hz\":\(f(refreshHz, 0))",
            ])
            controller.stop()
            NSApp.terminate(nil)
        }

        controller.onProcessExit = { code in
            exitCode = code
            exitSec = CACurrentMediaTime()
            // The final chunk was fed on this queue before the exit callback;
            // wait for that frame to reach the screen before stopping the clock.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
                MainActor.assumeIsolated(finish)
            }
        }
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Startup and memory

    private func runStartup() {
        let controller = BenchWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/cat",
            arguments: [],
            onFrameOnScreen: { [weak self] _, presentedTime in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.reportStartup(firstFrameSec: presentedTime)
                    }
                }
            }
        )
        self.controller = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        // The surface renders only when the terminal is dirty, and an idle process never is,
        // so the one frame drawn at startup can sit unpresented while the window appears.
        // Keep a frame in flight until one reaches the screen; the measurement is still the
        // first frame the window server displays.
        startupPump = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controller?.surface.renderForced()
            }
        }
    }

    private func reportStartup(firstFrameSec: CFTimeInterval) {
        guard !finished, firstFrameSec > 0, let controller else { return }
        finished = true
        startupPump?.invalidate()
        startupPump = nil
        let surface = controller.surface
        let startupMs = (firstFrameSec - processStartSec) * 1000.0
        let rssFirstFrameMb = Self.residentMemoryMB()

        let lines = 100_000
        let feedStart = CACurrentMediaTime()
        Self.feedScrollback(surface, lines: lines)
        surface.renderForced()
        let feedMs = (CACurrentMediaTime() - feedStart) * 1000.0
        let rssScrollbackMb = Self.residentMemoryMB()

        print("nd7-render — startup and memory")
        print("  startup_to_first_frame_ms  : \(f(startupMs, 2))")
        print("  rss_at_first_frame_mb      : \(f(rssFirstFrameMb, 2))")
        print("  scrollback_lines           : \(lines)")
        print("  scrollback_feed_render_ms  : \(f(feedMs, 2))")
        print("  rss_after_scrollback_mb    : \(f(rssScrollbackMb, 2))")
        Self.printJson([
            "\"mode\":\"startup\"",
            "\"startup_to_first_frame_ms\":\(f(startupMs, 3))",
            "\"rss_at_first_frame_mb\":\(f(rssFirstFrameMb, 2))",
            "\"scrollback_lines\":\(lines)",
            "\"scrollback_feed_render_ms\":\(f(feedMs, 3))",
            "\"rss_after_scrollback_mb\":\(f(rssScrollbackMb, 2))",
        ])
        controller.stop()
        NSApp.terminate(nil)
    }

    /// Feed `lines` deterministic ASCII lines through the surface in 256 KiB chunks,
    /// without first materializing the whole text, which would show up in RSS.
    private static func feedScrollback(_ surface: Nd7RenderSurface, lines: Int) {
        var chunk: [UInt8] = []
        chunk.reserveCapacity(256 * 1024)
        for i in 0..<lines {
            chunk.append(
                contentsOf: "line \(i) the quick brown fox jumps over the lazy dog 0123456789\r\n"
                    .utf8
            )
            if chunk.count >= 256 * 1024 {
                surface.injectOutput(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            surface.injectOutput(chunk)
        }
    }

    // MARK: - Shared reporting

    private static func residentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1.0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func printJson(_ fields: [String]) {
        print("{\(fields.joined(separator: ","))}")
        fflush(stdout)
    }
}

private func f(_ value: Double, _ digits: Int) -> String {
    String(format: "%.\(digits)f", value)
}

private func percentilesJson(_ name: String, _ sorted: [Double]) -> String {
    let body = [
        "\"p50\":\(f(benchPercentile(sorted, 0.50), 3))",
        "\"p95\":\(f(benchPercentile(sorted, 0.95), 3))",
        "\"p99\":\(f(benchPercentile(sorted, 0.99), 3))",
        "\"min\":\(f(sorted.first ?? 0, 3))",
        "\"max\":\(f(sorted.last ?? 0, 3))",
        "\"n\":\(sorted.count)",
    ]
    return "\"\(name)\":{\(body.joined(separator: ","))}"
}
