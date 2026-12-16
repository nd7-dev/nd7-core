import Darwin
import Foundation
import Testing

import Nd7CoreModel
@testable import Nd7Shell

@MainActor
struct SystemStatsTests {
    @Test func computesCPUTickDeltasCleanlyAndGuardsZeroAndWrap() {
        let prev = CPUTickSample(user: 1000, system: 500, idle: 8500)
        let curr = CPUTickSample(user: 1250, system: 600, idle: 9150)
        // Delta: 250 user, 100 sys, 650 idle -> total 1000 -> 25% user, 10% sys = 35%
        let reading = CPUReading.delta(from: prev, to: curr)
        #expect(abs(reading.userFraction - 0.25) < 0.0001)
        #expect(abs(reading.systemFraction - 0.10) < 0.0001)
        #expect(abs(reading.totalFraction - 0.35) < 0.0001)
        #expect(reading.compactLabel == "35%")
        #expect(reading.detailTooltip.contains("25% user"))
        #expect(reading.detailTooltip.contains("10% sys"))

        // Zero delta stays 0%.
        let idle = CPUReading.delta(from: curr, to: curr)
        #expect(idle.totalFraction == 0)
        #expect(idle.compactLabel == "0%")

        // Decreasing counter (wrap/reset) stays non-negative and finite.
        let wrapped = CPUReading.delta(from: curr, to: prev)
        #expect(wrapped.totalFraction == 0)
    }

    @Test func formatsRAMAndDiskRatiosCompactlyAcrossUnits() {
        let gib: UInt64 = 1024 * 1024 * 1024
        let ram = MemoryReading(activeBytes: 18 * gib, compressedBytes: 4 * gib, totalBytes: 32 * gib)
        #expect(ram.compactLabel == "22/32G")
        #expect(abs(ram.totalFraction - (22.0 / 32.0)) < 0.0001)
        #expect(ram.detailTooltip.contains("22.0 GB / 32.0 GB"))

        let gb: UInt64 = 1_000_000_000
        let diskGB = DiskReading(usedBytes: 312 * gb, totalBytes: 500 * gb)
        #expect(diskGB.compactLabel == "312/500G")
        #expect(abs(diskGB.usedFraction - 0.624) < 0.0001)
        #expect(diskGB.detailTooltip.contains("188.0 GB free"))

        let tb: UInt64 = 1_000_000_000_000
        let diskTB = DiskReading(usedBytes: 1_200 * gb, totalBytes: 2 * tb)
        #expect(diskTB.compactLabel == "1.2/2T")
    }

    @Test func mapsThermalReadingsForBothCelsiusAndThermalStateFallback() {
        let cool = ThermalReading(celsius: 48.2, state: .nominal)
        #expect(cool.compactLabel == "48°C")
        #expect(cool.effectiveSeverity == .nominal)
        #expect(cool.barFraction > 0.2 && cool.barFraction < 0.35)
        #expect(cool.detailTooltip.contains("48.2°C"))

        let warm = ThermalReading(celsius: 68.0, state: .nominal)
        #expect(warm.effectiveSeverity == .fair)

        let serious = ThermalReading(celsius: 82.0, state: .nominal)
        #expect(serious.effectiveSeverity == .serious)

        let critical = ThermalReading(celsius: 94.0, state: .nominal)
        #expect(critical.effectiveSeverity == .critical)

        // OS thermal state escalates severity even if sensor temp is lower.
        let escalated = ThermalReading(celsius: 50.0, state: .serious)
        #expect(escalated.effectiveSeverity == .serious)

        // Fallback when HID sensor is unavailable.
        let fallback = ThermalReading(celsius: nil, state: .fair)
        #expect(fallback.compactLabel == "Warm")
        #expect(fallback.effectiveSeverity == .fair)
        #expect(fallback.barFraction == ThermalSeverity.fair.fallbackBarFraction)

        // Out-of-range bogus sensor values fall back cleanly to thermalState.
        let bogus = ThermalReading(celsius: 999.0, state: .nominal)
        #expect(bogus.celsius == nil)
        #expect(bogus.compactLabel == "Cool")
    }

    @Test func nativeMacOSSamplerProducesValidLiveReadings() throws {
        let ticks = try #require(NativeSystemStatsSampler.readCPUTicks())
        #expect(ticks.user + ticks.system + ticks.idle > 0)

        let mem = try #require(NativeSystemStatsSampler.readMemory())
        #expect(mem.totalBytes > 0)
        #expect(mem.usedBytes > 0 && mem.usedBytes <= mem.totalBytes)

        let disk = try #require(NativeSystemStatsSampler.readDisk())
        #expect(disk.totalBytes > 0)
        #expect(disk.usedBytes <= disk.totalBytes)

        let thermal = NativeSystemStatsSampler.readThermal()
        #expect(!thermal.compactLabel.isEmpty)
        #expect(thermal.barFraction > 0 && thermal.barFraction <= 1.0)
    }

    @Test func monitorStopsPollingWhenAllStatsDisabledOrPaused() async throws {
        let monitor = SystemStatsMonitor()
        defer { monitor.stop() }

        // All disabled -> must not start polling.
        monitor.update(config: AimConfig.Stats(cpu: false, ram: false, heat: false, disk: false))
        #expect(!monitor.isRunning)

        // Enable RAM + Disk -> starts polling and populates only enabled metrics.
        monitor.update(
            config: AimConfig.Stats(cpu: false, ram: true, heat: false, disk: true, intervalSeconds: 0.5)
        )
        #expect(monitor.isRunning)

        // Give the background sampler enough wall time even when all Swift Testing
        // suites contend on @MainActor in parallel.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, (monitor.snapshot.ram == nil || monitor.snapshot.disk == nil) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(monitor.snapshot.ram != nil)
        #expect(monitor.snapshot.disk != nil)
        #expect(monitor.snapshot.cpu == nil)
        #expect(monitor.snapshot.heat == nil)

        // Pausing stops polling immediately; disabling clears individual snapshots.
        monitor.setPaused(true)
        #expect(!monitor.isRunning)

        monitor.setPaused(false)
        #expect(monitor.isRunning)

        monitor.update(config: AimConfig.Stats(cpu: false, ram: false, heat: false, disk: false))
        #expect(!monitor.isRunning)
        #expect(monitor.snapshot.ram == nil)
        #expect(monitor.snapshot.disk == nil)
    }

    @Test("HtopMeterLayout maintains exact inner cell width, multi-segment pipes, and breathing gap")
    func htopMeterLayoutKeepsExactCellWidthAndBreathingGap() {
        let cpu = HtopMeterLayout.compute(
            innerCells: 24,
            segmentFractions: [0.10, 0.03],
            value: "13%"
        )
        #expect(cpu.segmentPipes == [2, 1])
        #expect(cpu.segmentPipes.reduce(0, +) + cpu.paddingSpaces + cpu.valueText.count == 24)
        #expect(cpu.valueText == "13%")

        // Saturated bar (96% disk) leaves a 1-cell breathing space before valueText.
        let disk = HtopMeterLayout.compute(
            innerCells: 24,
            segmentFractions: [0.96],
            value: "474/494G"
        )
        #expect(disk.segmentPipes == [15])
        #expect(disk.paddingSpaces == 1)
        #expect(disk.segmentPipes.reduce(0, +) + disk.paddingSpaces + disk.valueText.count == 24)

        // Very narrow rail never underflows or exceeds innerCells.
        let narrow = HtopMeterLayout.compute(
            innerCells: 6,
            segmentFractions: [0.5],
            value: "474/494G"
        )
        #expect(narrow.segmentPipes == [0])
        #expect(narrow.paddingSpaces == 0)
        #expect(narrow.valueText.count == 6)
    }

    @Test func nativeSamplersDoNotLeakMachHostSendRights() {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var refsBefore: mach_port_urefs_t = 0
        let krBefore = mach_port_get_refs(mach_task_self_, host, MACH_PORT_RIGHT_SEND, &refsBefore)
        #expect(krBefore == KERN_SUCCESS)

        for _ in 0..<50 {
            _ = NativeSystemStatsSampler.readCPUTicks()
            _ = NativeSystemStatsSampler.readMemory()
        }

        var refsAfter: mach_port_urefs_t = 0
        let krAfter = mach_port_get_refs(mach_task_self_, host, MACH_PORT_RIGHT_SEND, &refsAfter)
        #expect(krAfter == KERN_SUCCESS)
        // Must not accumulate 150+ leaked send rights; allow small unrelated OS jitter.
        #expect(refsAfter <= refsBefore + 5)
    }

    @Test func monitorDeallocatesWhilePollingWithoutRetainCycle() async throws {
        weak var weakMonitor: SystemStatsMonitor?
        do {
            let monitor = SystemStatsMonitor()
            weakMonitor = monitor
            monitor.update(
                config: AimConfig.Stats(cpu: false, ram: true, heat: false, disk: false, intervalSeconds: 5.0)
            )
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, monitor.snapshot.ram == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(monitor.snapshot.ram != nil)
            // Let the pollTask advance into Task.sleep before dropping the sole strong reference.
            await Task.yield()
        }
        // Yield briefly to ensure any transient main-actor hop completes.
        for _ in 0..<5 where weakMonitor != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(weakMonitor == nil)
    }
}
