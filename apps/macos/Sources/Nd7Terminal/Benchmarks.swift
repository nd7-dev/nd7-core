import AppKit
import CNd7Render
import Darwin
import Foundation
import QuartzCore

/// Which benchmark this process was started for.
enum BenchMode {
    /// Keystroke to `present()` and keystroke to on-screen, over `iterations` samples.
    case latency(iterations: Int)
    /// `/bin/cat <path>` on the PTY, measuring scroll throughput and dropped frames.
    case scroll(path: String)
    /// Process start to first frame on screen, and RSS before and after 100k lines.
    case startup
}

/// Runs one benchmark against a live window, prints a report plus one JSON line,
/// and terminates the app.
final class BenchRunner {
    private let mode: BenchMode
    private let processStartSec: CFTimeInterval
    private var controller: TerminalWindowController?
    /// Set once the run has reached its final step, so no late callback reports twice.
    private var finished = false
    /// Keeps a frame in flight during `--bench-startup`; see `runStartup`.
    private var startupPump: Timer?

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
        var keystrokeByFrame: [UInt64: CFTimeInterval] = [:]
        var presentMs: [Double] = []
        var onScreenMs: [Double] = []
        var buildUs: [Double] = []
        var gpuUs: [Double] = []
        var lastStats = Nd7FrameStats()

        // `stty raw -echo` makes the PTY echo each byte straight back, so a sample is an
        // exact single-byte round trip rather than a shell's reaction to a line.
        let controller = TerminalWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/sh",
            arguments: ["-c", "stty raw -echo; exec /bin/cat"],
            onFrameOnScreen: { id, presentedTime in
                DispatchQueue.main.async {
                    guard let keystroke = keystrokeByFrame.removeValue(forKey: id),
                        presentedTime > 0
                    else { return }
                    onScreenMs.append((presentedTime - keystroke) * 1000.0)
                }
            }
        )
        self.controller = controller
        let view = controller.terminalView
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
            view.injectKeyPress(key: key, ascii: ascii)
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
            NSApp.terminate(nil)
        }

        view.onFramePresented = { chunk, stats, frameId in
            guard pendingStart != 0, chunk.contains(expectedByte) else { return }
            let keystroke = pendingStart
            pendingStart = 0
            completed += 1
            lastStats = stats
            if completed > warmup {
                presentMs.append((CACurrentMediaTime() - keystroke) * 1000.0)
                buildUs.append(Double(stats.last_build_us))
                gpuUs.append(Double(stats.last_gpu_us))
                keystrokeByFrame[frameId] = keystroke
            }
            if completed >= totalRuns {
                // Let the last frames reach the screen before reporting.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: finish)
            } else {
                // Space keystrokes by 8 ms so each measures an independent uncoalesced frame.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8), execute: sendNext)
            }
        }

        // Wait 150 ms for `/bin/sh -c "stty raw -echo; exec /bin/cat"` to initialize.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: sendNext)
    }

    private static func reportLatency(
        startupMs: Double,
        rssMb: Double,
        presentMs: [Double],
        onScreenMs: [Double],
        buildUs: [Double],
        gpuUs: [Double],
        stats: Nd7FrameStats
    ) {
        let present = presentMs.sorted()
        let onScreen = onScreenMs.sorted()
        let build = buildUs.sorted()
        let gpu = gpuUs.sorted()
        let ver = String(cString: nd7_render_version())

        print(
            "nd7-render \(ver) — CAMetalLayer + PTY keystroke benchmark (\(present.count) samples)"
        )
        print("  startup_to_first_present_ms : \(f(startupMs, 2))")
        print("  resident_memory_mb          : \(f(rssMb, 2))")
        for (label, values) in [("present", present), ("on_screen", onScreen)] {
            print("  keystroke_to_\(label)_p50  : \(f(pct(values, 0.50), 3)) ms")
            print("  keystroke_to_\(label)_p95  : \(f(pct(values, 0.95), 3)) ms")
            print("  keystroke_to_\(label)_p99  : \(f(pct(values, 0.99), 3)) ms")
            print("  keystroke_to_\(label)_min  : \(f(values.first ?? 0, 3)) ms")
            print("  keystroke_to_\(label)_max  : \(f(values.last ?? 0, 3)) ms")
        }
        print("  scene_build_p50_us          : \(f(pct(build, 0.50), 1)) us")
        print("  gpu_render_present_p50_us   : \(f(pct(gpu, 0.50), 1)) us")
        print("  gpu_render_present_p95_us   : \(f(pct(gpu, 0.95), 1)) us")
        print("  final_atlas_glyphs          : \(stats.atlas_glyphs)")
        print(
            "  last_frame_stats_raw        : frames=\(stats.frames_rendered) "
                + "rects=\(stats.rects_drawn) glyphs=\(stats.glyphs_drawn) "
                + "build_us=\(stats.last_build_us) gpu_us=\(stats.last_gpu_us)")
        printJson(
            [
                "\"mode\":\"latency\"",
                "\"nd7_render_version\":\"\(ver)\"",
                "\"startup_to_first_present_ms\":\(f(startupMs, 3))",
                "\"resident_memory_mb\":\(f(rssMb, 2))",
                percentilesJson("keystroke_to_present_ms", present),
                percentilesJson("keystroke_to_on_screen_ms", onScreen),
                percentilesJson("scene_build_us", build),
                percentilesJson("gpu_render_present_us", gpu),
                "\"atlas_glyphs\":\(stats.atlas_glyphs)",
            ]
        )
    }

    // MARK: - Scroll throughput

    private func runScroll(path: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
            let fileBytes = (attrs[.size] as? NSNumber)?.intValue, fileBytes > 0
        else {
            FileHandle.standardError.write(Data("nd7-terminal: cannot size \(path)\n".utf8))
            exit(2)
        }

        var presentedTimes: [CFTimeInterval] = []
        var exitSec: CFTimeInterval = 0
        var exitCode: Int32 = -1

        let controller = TerminalWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/cat",
            arguments: [path],
            onFrameOnScreen: { _, presentedTime in
                DispatchQueue.main.async {
                    if presentedTime > 0 {
                        presentedTimes.append(presentedTime)
                    }
                }
            }
        )
        // The PTY is spawned while the view joins the window, inside the initializer above.
        let spawnSec = CACurrentMediaTime()
        self.controller = controller

        func finish() {
            guard !finished else { return }
            finished = true
            let refreshHz = Double(
                (controller.window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60)
            let frames = presentedTimes.sorted()
            // A refresh interval inside the run that carried no new frame counts as dropped.
            var dropped = 0
            for i in 1..<max(1, frames.count) {
                let intervals = Int((((frames[i] - frames[i - 1]) * refreshHz)).rounded())
                dropped += max(0, intervals - 1)
            }
            let spawnToExitS = exitSec - spawnSec
            let spawnToScreenS = max((frames.last ?? exitSec) - spawnSec, spawnToExitS)
            let bytesPerSec = Double(fileBytes) / spawnToScreenS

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
            NSApp.terminate(nil)
        }

        controller.terminalView.onProcessExit = { code in
            exitCode = code
            exitSec = CACurrentMediaTime()
            // The final chunk was fed and rendered on this queue before the exit callback;
            // wait for that frame to reach the screen before stopping the clock.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500), execute: finish)
        }
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Startup and memory

    private func runStartup() {
        let controller = TerminalWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/cat",
            arguments: [],
            onFrameOnScreen: { [weak self] _, presentedTime in
                DispatchQueue.main.async { self?.reportStartup(firstFrameSec: presentedTime) }
            }
        )
        self.controller = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        // The surface renders only when the terminal is dirty, and an idle shell never is,
        // so the one frame drawn at startup can sit unpresented while the window appears.
        // Keep a frame in flight until one reaches the screen; the measurement is still the
        // first frame the window server displays.
        startupPump = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { [weak self] _ in
            self?.controller?.terminalView.renderForced()
        }
    }

    private func reportStartup(firstFrameSec: CFTimeInterval) {
        guard !finished, firstFrameSec > 0, let view = controller?.terminalView else { return }
        finished = true
        startupPump?.invalidate()
        startupPump = nil
        let startupMs = (firstFrameSec - processStartSec) * 1000.0
        let rssFirstFrameMb = Self.residentMemoryMB()

        let lines = 100_000
        let feedStart = CACurrentMediaTime()
        Self.feedScrollback(view, lines: lines)
        view.renderForced()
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
        NSApp.terminate(nil)
    }

    /// Feed `lines` deterministic ASCII lines through the surface in 256 KiB chunks,
    /// without first materializing the whole text, which would show up in RSS.
    private static func feedScrollback(_ view: TerminalView, lines: Int) {
        var chunk: [UInt8] = []
        chunk.reserveCapacity(256 * 1024)
        for i in 0..<lines {
            chunk.append(
                contentsOf: "line \(i) the quick brown fox jumps over the lazy dog 0123456789\r\n"
                    .utf8)
            if chunk.count >= 256 * 1024 {
                view.injectOutput(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            view.injectOutput(chunk)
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

/// Value at percentile `p` of an already sorted sample.
private func pct(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    let idx = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
    return sorted[idx]
}

private func f(_ value: Double, _ digits: Int) -> String {
    String(format: "%.\(digits)f", value)
}

private func percentilesJson(_ name: String, _ sorted: [Double]) -> String {
    let body = [
        "\"p50\":\(f(pct(sorted, 0.50), 3))",
        "\"p95\":\(f(pct(sorted, 0.95), 3))",
        "\"p99\":\(f(pct(sorted, 0.99), 3))",
        "\"min\":\(f(sorted.first ?? 0, 3))",
        "\"max\":\(f(sorted.last ?? 0, 3))",
        "\"n\":\(sorted.count)",
    ]
    return "\"\(name)\":{\(body.joined(separator: ","))}"
}
