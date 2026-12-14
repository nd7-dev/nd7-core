import AppKit
import CNd7Render
import Darwin
import Foundation

final class TerminalWindowController: NSWindowController, NSWindowDelegate {
    let terminalView: TerminalView

    init(
        frame: NSRect = NSRect(x: 0, y: 0, width: 960, height: 600),
        executable: String = "/bin/zsh",
        arguments: [String] = ["-l"]
    ) {
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let window = NSWindow(
            contentRect: frame,
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        window.title = "nd7"
        window.backgroundColor = NSColor(srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x18 / 255.0, alpha: 1.0)
        window.center()

        let view = TerminalView(frame: window.contentLayoutRect)
        view.autoresizingMask = [.width, .height]
        view.shellExecutable = executable
        view.shellArguments = arguments
        window.contentView = view
        self.terminalView = view

        super.init(window: window)
        window.delegate = self

        view.onProcessExit = { [weak window] _ in
            window?.close()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        terminalView.setFocused(true)
    }

    func windowDidResignKey(_ notification: Notification) {
        terminalView.setFocused(false)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let processStartNs: UInt64
    private let benchIterations: Int?
    private var controllers: [TerminalWindowController] = []

    init(processStartNs: UInt64, benchIterations: Int?) {
        self.processStartNs = processStartNs
        self.benchIterations = benchIterations
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        if let iters = benchIterations {
            runLatencyBenchmark(iterations: iters)
        } else {
            openNewWindow()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    @objc func newWindowAction(_ sender: Any?) {
        openNewWindow()
    }

    private func openNewWindow() {
        let controller = TerminalWindowController()
        controllers.append(controller)
        controller.showWindow(nil)
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit nd7", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Shell menu
        let shellItem = NSMenuItem()
        let shellMenu = NSMenu(title: "Shell")
        shellMenu.addItem(withTitle: "New Window", action: #selector(newWindowAction(_:)), keyEquivalent: "n")
        shellMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        shellItem.submenu = shellMenu
        mainMenu.addItem(shellItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Bigger", action: #selector(TerminalView.increaseFontSize(_:)), keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Smaller", action: #selector(TerminalView.decreaseFontSize(_:)), keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Actual Size", action: #selector(TerminalView.resetFontSize(_:)), keyEquivalent: "0")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Spike S2 End-to-End Latency Benchmark

    private func runLatencyBenchmark(iterations: Int) {
        // Use `/bin/stty -icanon -echo`? No: raw PTY echo with `/bin/cat` after setting raw mode
        // via `/bin/sh -c "stty raw -echo; exec /bin/cat"` gives exact 1-byte immediate round-trip!
        let controller = TerminalWindowController(
            frame: NSRect(x: 100, y: 100, width: 960, height: 600),
            executable: "/bin/sh",
            arguments: ["-c", "stty raw -echo; exec /bin/cat"]
        )
        controllers.append(controller)
        controller.showWindow(nil)

        let startupMs = Double(DispatchTime.now().uptimeNanoseconds - processStartNs) / 1_000_000.0
        let view = controller.terminalView

        var latenciesUs: [Double] = []
        var buildUs: [UInt64] = []
        var gpuUs: [UInt64] = []
        latenciesUs.reserveCapacity(iterations)
        buildUs.reserveCapacity(iterations)
        gpuUs.reserveCapacity(iterations)

        var pendingStartNs: UInt64 = 0
        var expectedByte: UInt8 = 0
        var completed = 0
        let warmup = 10
        let totalRuns = warmup + iterations
        var sentCount = 0

        func sendNext() {
            guard sentCount < totalRuns else { return }
            let ascii = UInt8(0x61 + (sentCount % 26)) // 'a'..'z'
            let key = Int32(20 + (sentCount % 26))     // KeyA..KeyZ
            expectedByte = ascii
            pendingStartNs = DispatchTime.now().uptimeNanoseconds
            sentCount += 1
            view.injectKeyPress(key: key, ascii: ascii)
        }

        view.onFramePresented = { chunk, stats in
            guard pendingStartNs != 0, chunk.contains(expectedByte) else { return }
            let elapsedUs = Double(DispatchTime.now().uptimeNanoseconds - pendingStartNs) / 1_000.0
            pendingStartNs = 0
            completed += 1
            if completed > warmup {
                latenciesUs.append(elapsedUs)
                buildUs.append(stats.last_build_us)
                gpuUs.append(stats.last_gpu_us)
            }
            if completed >= totalRuns {
                let rssMb = Self.residentMemoryMB()
                Self.printBenchReport(
                    startupMs: startupMs,
                    rssMb: rssMb,
                    latenciesUs: latenciesUs,
                    buildUs: buildUs,
                    gpuUs: gpuUs,
                    stats: stats
                )
                NSApp.terminate(nil)
            } else {
                // Space keystrokes by 8 ms so each measures an independent uncoalesced frame.
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) {
                    sendNext()
                }
            }
        }

        // Wait 150 ms for `/bin/sh -c "stty raw -echo; exec /bin/cat"` to initialize.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            sendNext()
        }
    }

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

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let idx = min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))
        return sorted[idx]
    }

    private static func printBenchReport(
        startupMs: Double,
        rssMb: Double,
        latenciesUs: [Double],
        buildUs: [UInt64],
        gpuUs: [UInt64],
        stats: Nd7FrameStats
    ) {
        let sortedLat = latenciesUs.sorted()
        let sortedBuild = buildUs.map { Double($0) }.sorted()
        let sortedGpu = gpuUs.map { Double($0) }.sorted()
        let p50Ms = percentile(sortedLat, 0.50) / 1000.0
        let p95Ms = percentile(sortedLat, 0.95) / 1000.0
        let p99Ms = percentile(sortedLat, 0.99) / 1000.0
        let minMs = (sortedLat.first ?? 0.0) / 1000.0
        let maxMs = (sortedLat.last ?? 0.0) / 1000.0
        let buildP50 = percentile(sortedBuild, 0.50)
        let gpuP50 = percentile(sortedGpu, 0.50)
        let gpuP95 = percentile(sortedGpu, 0.95)
        let ver = String(cString: nd7_render_version())
        let f2: (Double) -> String = { String(format: "%.2f", $0) }
        let f3: (Double) -> String = { String(format: "%.3f", $0) }
        let f1: (Double) -> String = { String(format: "%.1f", $0) }

        print("nd7-render \(ver) — Spike S2 End-to-End CAMetalLayer + PTY Benchmark (\(latenciesUs.count) samples)")
        print("  startup_to_first_frame_ms : \(f2(startupMs))")
        print("  resident_memory_mb        : \(f2(rssMb))")
        print("  keystroke_to_present_p50  : \(f3(p50Ms)) ms")
        print("  keystroke_to_present_p95  : \(f3(p95Ms)) ms")
        print("  keystroke_to_present_p99  : \(f3(p99Ms)) ms")
        print("  keystroke_to_present_min  : \(f3(minMs)) ms")
        print("  keystroke_to_present_max  : \(f3(maxMs)) ms")
        print("  scene_build_p50_us        : \(f1(buildP50)) us")
        print("  gpu_render_present_p50_us : \(f1(gpuP50)) us")
        print("  gpu_render_present_p95_us : \(f1(gpuP95)) us")
        print("  final_atlas_glyphs        : \(stats.atlas_glyphs)")
        print("  last_frame_stats_raw      : frames=\(stats.frames_rendered) rects=\(stats.rects_drawn) glyphs=\(stats.glyphs_drawn) build_us=\(stats.last_build_us) gpu_us=\(stats.last_gpu_us)")
        fflush(stdout)
    }
}
