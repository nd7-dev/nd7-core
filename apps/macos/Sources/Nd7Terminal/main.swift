import AppKit
import Foundation

let startNs = DispatchTime.now().uptimeNanoseconds

var benchIters: Int? = nil
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--bench-latency") {
    if idx + 1 < args.count, let n = Int(args[idx + 1]), n > 0 {
        benchIters = n
    } else {
        benchIters = 100
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate(processStartNs: startNs, benchIterations: benchIters)
app.delegate = delegate
app.run()
