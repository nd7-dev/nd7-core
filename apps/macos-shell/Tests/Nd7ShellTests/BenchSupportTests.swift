import Foundation
import Testing

import Nd7TerminalSurface

struct BenchSupportTests {
    @Test func parsesBenchmarkFlagsFromArguments() {
        #expect(BenchMode.parse(arguments: ["Nd7App"]) == nil)
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-latency"]) == .latency(iterations: 100))
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-latency", "200"]) == .latency(iterations: 200))
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-latency", "0"]) == .latency(iterations: 1))
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-scroll", "/tmp/data.txt"]) == .scroll(path: "/tmp/data.txt"))
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-scroll"]) == nil)
        #expect(BenchMode.parse(arguments: ["Nd7App", "--bench-startup"]) == .startup)
    }

    @Test func computesPercentilesAndDroppedFrames() {
        let samples = [1.0, 2.0, 3.0, 4.0, 5.0]
        #expect(benchPercentile(samples, 0.50) == 3.0)
        #expect(benchPercentile(samples, 0.0) == 1.0)
        #expect(benchPercentile(samples, 1.0) == 5.0)
        #expect(benchPercentile([], 0.50) == 0.0)

        // At 120 Hz (8.333 ms per refresh), a 1-refresh gap drops 0 frames and a
        // 3-refresh gap drops 2 frames.
        let step = 1.0 / 120.0
        let times = [0.0, step, step * 4.0, step * 5.0]
        #expect(countDroppedFrames(presentedTimes: times, refreshHz: 120) == 2)
    }
}
