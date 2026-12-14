import AppKit
import Foundation
import QuartzCore

// Every benchmark timestamp in this app, including the presented times Core Animation
// reports for a drawable, is on the `CACurrentMediaTime` clock.
let startSec = CACurrentMediaTime()

let args = CommandLine.arguments
var benchMode: BenchMode? = nil
if let idx = args.firstIndex(of: "--bench-latency") {
    let parsed = idx + 1 < args.count ? Int(args[idx + 1]) : nil
    benchMode = .latency(iterations: parsed.map { max(1, $0) } ?? 100)
} else if let idx = args.firstIndex(of: "--bench-scroll"), idx + 1 < args.count {
    benchMode = .scroll(path: args[idx + 1])
} else if args.contains("--bench-startup") {
    benchMode = .startup
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(processStartSec: startSec, benchMode: benchMode)
app.delegate = delegate
app.run()
