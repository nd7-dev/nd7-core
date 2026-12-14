import Foundation

/// Benchmark mode selected on the command line for `Nd7App`.
public enum BenchMode: Equatable, Sendable {
    /// Keystroke to `present()` and keystroke to on-screen, over `iterations` samples.
    case latency(iterations: Int)
    /// `/bin/cat <path>` on the PTY, measuring scroll throughput and dropped frames.
    case scroll(path: String)
    /// Process start to first frame on screen, and RSS before and after 100k lines.
    case startup

    /// Parses `--bench-latency [N]`, `--bench-scroll <path>`, or `--bench-startup`
    /// from process arguments (including `argv[0]`). Returns `nil` for normal
    /// interactive launch.
    public static func parse(arguments: [String]) -> BenchMode? {
        if let idx = arguments.firstIndex(of: "--bench-latency") {
            let parsed = idx + 1 < arguments.count ? Int(arguments[idx + 1]) : nil
            return .latency(iterations: parsed.map { max(1, $0) } ?? 100)
        }
        if let idx = arguments.firstIndex(of: "--bench-scroll"), idx + 1 < arguments.count {
            return .scroll(path: arguments[idx + 1])
        }
        if arguments.contains("--bench-startup") {
            return .startup
        }
        return nil
    }
}

/// Value at percentile `p` (`0.0...1.0`) of an already sorted sample.
public func benchPercentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0.0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

/// Counts refresh intervals inside a scroll run that carried no new frame,
/// matching the renderer benchmark harness definition.
public func countDroppedFrames(presentedTimes: [CFTimeInterval], refreshHz: Double) -> Int {
    guard presentedTimes.count > 1, refreshHz > 0 else { return 0 }
    let sorted = presentedTimes.sorted()
    var dropped = 0
    for index in 1..<sorted.count {
        let intervals = Int(((sorted[index] - sorted[index - 1]) * refreshHz).rounded())
        dropped += max(0, intervals - 1)
    }
    return dropped
}
