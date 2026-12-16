import CoreFoundation
import Darwin
import Foundation
import Observation

import Nd7CoreModel

// MARK: - Snapshot & Pure Formatting Types

/// Raw cumulative CPU tick totals across all cores from `host_processor_info`.
public struct CPUTickSample: Equatable, Sendable {
    public let user: UInt64
    public let system: UInt64
    public let idle: UInt64

    public init(user: UInt64, system: UInt64, idle: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
    }
}

/// Normalized CPU load breakdown (`0.0...1.0` fractions).
public struct CPUReading: Equatable, Sendable {
    public let userFraction: Double
    public let systemFraction: Double

    public var totalFraction: Double {
        min(1.0, max(0.0, userFraction + systemFraction))
    }

    public init(userFraction: Double, systemFraction: Double) {
        self.userFraction = min(1.0, max(0.0, userFraction))
        self.systemFraction = min(1.0 - self.userFraction, max(0.0, systemFraction))
    }

    /// Computes normalized user/system CPU usage between two tick snapshots.
    public static func delta(from previous: CPUTickSample, to current: CPUTickSample) -> CPUReading {
        let dUser = current.user >= previous.user ? current.user - previous.user : 0
        let dSys = current.system >= previous.system ? current.system - previous.system : 0
        let dIdle = current.idle >= previous.idle ? current.idle - previous.idle : 0
        let total = dUser &+ dSys &+ dIdle
        guard total > 0 else {
            return CPUReading(userFraction: 0, systemFraction: 0)
        }
        return CPUReading(
            userFraction: Double(dUser) / Double(total),
            systemFraction: Double(dSys) / Double(total)
        )
    }

    public var compactLabel: String {
        "\(Int((totalFraction * 100).rounded()))%"
    }

    public var detailTooltip: String {
        let total = Int((totalFraction * 100).rounded())
        let user = Int((userFraction * 100).rounded())
        let sys = Int((systemFraction * 100).rounded())
        return "CPU: \(total)% (\(user)% user · \(sys)% sys)"
    }
}

/// Activity Monitor–aligned RAM breakdown.
public struct MemoryReading: Equatable, Sendable {
    public let activeBytes: UInt64
    public let compressedBytes: UInt64
    public let totalBytes: UInt64

    public var usedBytes: UInt64 {
        min(totalBytes, activeBytes &+ compressedBytes)
    }

    public var activeFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(activeBytes) / Double(totalBytes))
    }

    public var compressedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        let remaining = max(0.0, 1.0 - activeFraction)
        return min(remaining, Double(compressedBytes) / Double(totalBytes))
    }

    public var totalFraction: Double {
        min(1.0, activeFraction + compressedFraction)
    }

    public init(activeBytes: UInt64, compressedBytes: UInt64, totalBytes: UInt64) {
        self.activeBytes = activeBytes
        self.compressedBytes = compressedBytes
        self.totalBytes = totalBytes
    }

    public var compactLabel: String {
        SystemStatsFormatting.compactRatio(used: usedBytes, total: totalBytes, binary: true)
    }

    public var detailTooltip: String {
        let used = SystemStatsFormatting.detailedBytes(usedBytes, binary: true)
        let total = SystemStatsFormatting.detailedBytes(totalBytes, binary: true)
        let comp = SystemStatsFormatting.detailedBytes(compressedBytes, binary: true)
        let pct = Int((totalFraction * 100).rounded())
        return "RAM: \(used) / \(total) (\(pct)% · \(comp) compressed)"
    }
}

/// macOS thermal severity level matching `ProcessInfo.ThermalState`.
public enum ThermalSeverity: Int, Equatable, Comparable, Sendable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    public static func < (lhs: ThermalSeverity, rhs: ThermalSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }

    public var shortLabel: String {
        switch self {
        case .nominal: "Cool"
        case .fair: "Warm"
        case .serious: "Hot"
        case .critical: "Crit"
        }
    }

    public var displayName: String {
        switch self {
        case .nominal: "Nominal"
        case .fair: "Warm"
        case .serious: "Hot"
        case .critical: "Critical"
        }
    }

    public var fallbackBarFraction: Double {
        switch self {
        case .nominal: 0.22
        case .fair: 0.50
        case .serious: 0.78
        case .critical: 1.0
        }
    }
}

/// Temperature reading combining Apple Silicon die sensors (`°C`, when readable)
/// with the public `ProcessInfo.thermalState` level.
public struct ThermalReading: Equatable, Sendable {
    public let celsius: Double?
    public let state: ThermalSeverity

    public init(celsius: Double?, state: ThermalSeverity) {
        if let c = celsius, c.isFinite, c >= 10, c <= 130 {
            self.celsius = c
        } else {
            self.celsius = nil
        }
        self.state = state
    }

    /// Bar fill fraction (`0.0...1.0`), mapped cleanly across `30°C...100°C`
    /// when a sensor reading is present, or derived from `ThermalSeverity`.
    public var barFraction: Double {
        if let celsius {
            return min(1.0, max(0.06, (celsius - 30.0) / 70.0))
        }
        return state.fallbackBarFraction
    }

    /// Visual severity tier driving bar color (`nominal` < 60°C, `fair` 60–75°C,
    /// `serious` 75–88°C, `critical` >= 88°C, elevated if OS thermal state is higher).
    public var effectiveSeverity: ThermalSeverity {
        let fromTemp: ThermalSeverity
        if let celsius {
            switch celsius {
            case ..<60: fromTemp = .nominal
            case 60..<75: fromTemp = .fair
            case 75..<88: fromTemp = .serious
            default: fromTemp = .critical
            }
        } else {
            fromTemp = state
        }
        return max(fromTemp, state)
    }

    public var compactLabel: String {
        if let celsius {
            return "\(Int(celsius.rounded()))°C"
        }
        return state.shortLabel
    }

    public var detailTooltip: String {
        if let celsius {
            return String(format: "Heat: %.1f°C (%@)", celsius, state.displayName)
        }
        return "Heat: \(state.displayName) (macOS thermal state)"
    }
}

/// Boot volume disk capacity snapshot.
public struct DiskReading: Equatable, Sendable {
    public let usedBytes: UInt64
    public let totalBytes: UInt64

    public var availableBytes: UInt64 {
        totalBytes > usedBytes ? totalBytes - usedBytes : 0
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(usedBytes) / Double(totalBytes))
    }

    public init(usedBytes: UInt64, totalBytes: UInt64) {
        self.usedBytes = min(usedBytes, totalBytes)
        self.totalBytes = totalBytes
    }

    public var compactLabel: String {
        SystemStatsFormatting.compactRatio(used: usedBytes, total: totalBytes, binary: false)
    }

    public var detailTooltip: String {
        let used = SystemStatsFormatting.detailedBytes(usedBytes, binary: false)
        let total = SystemStatsFormatting.detailedBytes(totalBytes, binary: false)
        let free = SystemStatsFormatting.detailedBytes(availableBytes, binary: false)
        let pct = Int((usedFraction * 100).rounded())
        return "Disk (/): \(used) / \(total) (\(pct)% · \(free) free)"
    }
}

/// Combined immutable telemetry snapshot published to `SystemStatsFooterView`.
public struct SystemStatsSnapshot: Equatable, Sendable {
    public var cpu: CPUReading?
    public var ram: MemoryReading?
    public var heat: ThermalReading?
    public var disk: DiskReading?

    public init(
        cpu: CPUReading? = nil,
        ram: MemoryReading? = nil,
        heat: ThermalReading? = nil,
        disk: DiskReading? = nil
    ) {
        self.cpu = cpu
        self.ram = ram
        self.heat = heat
        self.disk = disk
    }
}

/// Pure formatting utilities shared across RAM and Disk rows.
public enum SystemStatsFormatting {
    /// Formats a `used/total` ratio into a short fixed-width-friendly label
    /// such as `22/32G`, `312/500G`, or `1.2/2T`.
    public static func compactRatio(used: UInt64, total: UInt64, binary: Bool) -> String {
        let base: Double = binary ? 1024.0 : 1000.0
        let kb = base
        let mb = kb * base
        let gb = mb * base
        let tb = gb * base

        let totalD = Double(total)
        let usedD = Double(used)

        if totalD >= tb {
            let u = usedD / tb
            let t = totalD / tb
            return "\(formatCompactNumber(u))/\(formatCompactTotal(t))T"
        }
        if totalD >= gb {
            let u = usedD / gb
            let t = totalD / gb
            return "\(formatCompactNumber(u))/\(formatCompactTotal(t))G"
        }
        let u = usedD / mb
        let t = totalD / mb
        return "\(formatCompactNumber(u))/\(formatCompactTotal(t))M"
    }

    public static func detailedBytes(_ bytes: UInt64, binary: Bool) -> String {
        let base: Double = binary ? 1024.0 : 1000.0
        let gb = base * base * base
        let tb = gb * base
        let mb = base * base
        let value = Double(bytes)
        if value >= tb {
            return String(format: "%.2f TB", value / tb)
        }
        if value >= gb {
            return String(format: "%.1f GB", value / gb)
        }
        return String(format: "%.0f MB", value / mb)
    }

    private static func formatCompactNumber(_ value: Double) -> String {
        if value < 10.0 {
            let rounded = (value * 10).rounded() / 10
            if abs(rounded - rounded.rounded()) < 0.05 {
                return "\(Int(rounded.rounded()))"
            }
            return String(format: "%.1f", rounded)
        }
        return "\(Int(value.rounded()))"
    }

    private static func formatCompactTotal(_ value: Double) -> String {
        if value < 10.0 && abs(value - value.rounded()) >= 0.05 {
            return String(format: "%.1f", value)
        }
        return "\(Int(value.rounded()))"
    }
}

// MARK: - Native macOS Telemetry Probes (In-Process, Zero Subprocesses)

/// Low-overhead native macOS system probes. Safe to call off the main actor.
public enum NativeSystemStatsSampler {
    public static func readCPUTicks() -> CPUTickSample? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0

        let kr = host_processor_info(
            host,
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCpuInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else { return nil }
        defer {
            let byteCount = vm_size_t(Int(numCpuInfo) * MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }

        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        let stride = Int(CPU_STATE_MAX)
        for cpu in 0..<Int(numCPUs) {
            let base = cpu * stride
            user &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            user &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            system &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            idle &+= UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
        }
        return CPUTickSample(user: user, system: system, idle: idle)
    }

    public static func readMemory() -> MemoryReading? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        var rawPageSize: vm_size_t = 0
        let pageSize: UInt64 = host_page_size(host, &rawPageSize) == KERN_SUCCESS
            ? UInt64(rawPageSize)
            : UInt64(max(4096, Int(getpagesize())))
        let internalBytes = UInt64(stats.internal_page_count) &* pageSize
        let purgeableBytes = UInt64(stats.purgeable_count) &* pageSize
        let appBytes = internalBytes > purgeableBytes ? internalBytes - purgeableBytes : 0
        let wiredBytes = UInt64(stats.wire_count) &* pageSize
        let compressedBytes = UInt64(stats.compressor_page_count) &* pageSize
        let totalBytes = ProcessInfo.processInfo.physicalMemory

        return MemoryReading(
            activeBytes: appBytes &+ wiredBytes,
            compressedBytes: compressedBytes,
            totalBytes: totalBytes
        )
    }

    public static func readDisk(path: String = "/") -> DiskReading? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity,
              total > 0
        else { return nil }

        let totalBytes = UInt64(total)
        let availableBytes: UInt64
        if let important = values.volumeAvailableCapacityForImportantUsage, important >= 0 {
            availableBytes = UInt64(important)
        } else if let avail = values.volumeAvailableCapacity, avail >= 0 {
            availableBytes = UInt64(avail)
        } else {
            return nil
        }
        let usedBytes = totalBytes > availableBytes ? totalBytes - availableBytes : 0
        return DiskReading(usedBytes: usedBytes, totalBytes: totalBytes)
    }

    public static func readThermal() -> ThermalReading {
        let severity = ThermalSeverity(ProcessInfo.processInfo.thermalState)
        let celsius = AppleSiliconThermalProbe.readDieTemperatureCelsius()
        return ThermalReading(celsius: celsius, state: severity)
    }
}

/// Best-effort read-only Apple Silicon die temperature probe via IOKit HID
/// (`IOHIDEventSystemClient`), returning `nil` gracefully if unavailable so
/// callers seamlessly fall back to `ProcessInfo.thermalState`.
private enum AppleSiliconThermalProbe {
    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias SetMatchingFn = @convention(c) (CFTypeRef, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyPropertyFn = @convention(c) (CFTypeRef, CFString) -> Unmanaged<CFTypeRef>?
    private typealias CopyEventFn = @convention(c) (CFTypeRef, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    private typealias GetFloatValueFn = @convention(c) (CFTypeRef, Int32) -> Double

    private struct Symbols: @unchecked Sendable {
        let createClient: CreateClientFn
        let setMatching: SetMatchingFn
        let copyServices: CopyServicesFn
        let copyProperty: CopyPropertyFn
        let copyEvent: CopyEventFn
        let getFloatValue: GetFloatValueFn
    }

    private static let symbols: Symbols? = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let sCreate = dlsym(handle, "IOHIDEventSystemClientCreate"),
              let sMatch = dlsym(handle, "IOHIDEventSystemClientSetMatching"),
              let sServices = dlsym(handle, "IOHIDEventSystemClientCopyServices"),
              let sProp = dlsym(handle, "IOHIDServiceClientCopyProperty"),
              let sEvent = dlsym(handle, "IOHIDServiceClientCopyEvent"),
              let sFloat = dlsym(handle, "IOHIDEventGetFloatValue")
        else {
            return nil
        }
        return Symbols(
            createClient: unsafeBitCast(sCreate, to: CreateClientFn.self),
            setMatching: unsafeBitCast(sMatch, to: SetMatchingFn.self),
            copyServices: unsafeBitCast(sServices, to: CopyServicesFn.self),
            copyProperty: unsafeBitCast(sProp, to: CopyPropertyFn.self),
            copyEvent: unsafeBitCast(sEvent, to: CopyEventFn.self),
            getFloatValue: unsafeBitCast(sFloat, to: GetFloatValueFn.self)
        )
    }()

    /// kIOHIDEventTypeTemperature = 15, field = kIOHIDEventTypeTemperature << 16.
    private static let temperatureEventType: Int64 = 15
    private static let temperatureField: Int32 = 15 << 16

    static func readDieTemperatureCelsius() -> Double? {
        guard let sym = symbols,
              let client = sym.createClient(kCFAllocatorDefault)?.takeRetainedValue()
        else { return nil }

        let matching: [String: Any] = [
            "PrimaryUsagePage": 0xFF00, // kHIDPage_AppleVendor
            "PrimaryUsage": 5,          // kHIDUsage_AppleVendor_TemperatureSensor
        ]
        sym.setMatching(client, matching as CFDictionary)

        guard let servicesCF = sym.copyServices(client)?.takeRetainedValue() else {
            return nil
        }
        let services = servicesCF as [AnyObject]

        var dieReadings: [Double] = []
        var fallbackReadings: [Double] = []

        for service in services {
            guard let event = sym.copyEvent(service, temperatureEventType, 0, 0)?.takeRetainedValue() else {
                continue
            }
            let temp = sym.getFloatValue(event, temperatureField)
            guard temp.isFinite, temp >= 15.0, temp <= 125.0 else { continue }

            let prop = sym.copyProperty(service, "Product" as CFString)?.takeRetainedValue()
            let name = (prop as? String) ?? ""
            let lower = name.lowercased()
            if lower.contains("tdie") || lower.contains("pacc") || lower.contains("eacc")
                || lower.contains("soc mtr") || lower.contains("pmu tdev")
            {
                dieReadings.append(temp)
            } else {
                fallbackReadings.append(temp)
            }
        }

        let pool = dieReadings.isEmpty ? fallbackReadings : dieReadings
        guard !pool.isEmpty else { return nil }
        return pool.reduce(0, +) / Double(pool.count)
    }
}

// MARK: - Observable Periodic Monitor

/// Periodic system-telemetry monitor owned by `MainWindowController` and
/// observed by `SystemStatsFooterView`.
///
/// Automatically halts polling when all stats are disabled, when the sidebar
/// is collapsed, or when the window is occluded/closed.
@Observable
@MainActor
public final class SystemStatsMonitor {
    public private(set) var snapshot = SystemStatsSnapshot()
    public private(set) var isRunning = false

    @ObservationIgnored private var config: AimConfig.Stats = AimConfig.Stats()
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var previousCPUTicks: CPUTickSample?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    public init() {}

    /// Updates which metrics are enabled and the polling cadence.
    public func update(config: AimConfig.Stats) {
        let changed = self.config != config
        self.config = config
        if !config.cpu {
            snapshot.cpu = nil
            previousCPUTicks = nil
        }
        if !config.ram { snapshot.ram = nil }
        if !config.heat { snapshot.heat = nil }
        if !config.disk { snapshot.disk = nil }
        if changed || (shouldPoll && !isRunning) || (!shouldPoll && isRunning) {
            reconcilePolling()
        }
    }

    /// Pauses or resumes polling (e.g. when the sidebar collapses or the
    /// window is occluded).
    public func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        reconcilePolling()
    }

    /// Stops polling immediately and clears pending work.
    public func stop() {
        isPaused = true
        pollTask?.cancel()
        pollTask = nil
        isRunning = false
    }

    private var shouldPoll: Bool {
        !isPaused && config.anyEnabled
    }

    @ObservationIgnored private var pollGeneration: UInt64 = 0

    private func reconcilePolling() {
        pollGeneration &+= 1
        let generation = pollGeneration
        pollTask?.cancel()
        pollTask = nil

        guard shouldPoll else {
            isRunning = false
            return
        }

        isRunning = true
        let activeConfig = config
        pollTask = Task { @MainActor [weak self] in
            if let strongSelf = self {
                await strongSelf.sampleOnce(for: activeConfig, generation: generation)
            } else {
                return
            }

            // If CPU had no baseline yet, take one fast follow-up sample so
            // the initial CPU bar reflects real load within ~250 ms instead
            // of waiting a full polling interval.
            let needsInitialCPUBaseline: Bool = {
                guard let self, activeConfig.cpu, self.snapshot.cpu == nil,
                      !Task.isCancelled, self.pollGeneration == generation
                else { return false }
                return true
            }()
            if needsInitialCPUBaseline {
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled, let strongSelf = self,
                   strongSelf.pollGeneration == generation, strongSelf.shouldPoll
                {
                    await strongSelf.sampleOnce(for: activeConfig, generation: generation)
                }
            }

            let intervalNs = max(
                500_000_000,
                UInt64((AimConfig.Stats.clampInterval(activeConfig.intervalSeconds) * 1_000_000_000).rounded())
            )
            while !Task.isCancelled {
                let keepPolling: Bool = {
                    guard let self, self.pollGeneration == generation, self.shouldPoll else {
                        return false
                    }
                    return true
                }()
                guard keepPolling else { break }

                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let strongSelf = self,
                      strongSelf.pollGeneration == generation, strongSelf.shouldPoll
                else { break }
                await strongSelf.sampleOnce(for: activeConfig, generation: generation)
            }
            if let self, self.pollGeneration == generation {
                self.isRunning = false
            }
        }
    }

    private func sampleOnce(for activeConfig: AimConfig.Stats, generation: UInt64) async {
        let prevTicks = previousCPUTicks
        let result = await Task.detached(priority: .medium) {
            var next = SystemStatsSnapshot()
            var latestTicks = prevTicks
            if activeConfig.cpu, let ticks = NativeSystemStatsSampler.readCPUTicks() {
                if let prevTicks {
                    next.cpu = CPUReading.delta(from: prevTicks, to: ticks)
                }
                latestTicks = ticks
            }
            if activeConfig.ram {
                next.ram = NativeSystemStatsSampler.readMemory()
            }
            if activeConfig.heat {
                next.heat = NativeSystemStatsSampler.readThermal()
            }
            if activeConfig.disk {
                next.disk = NativeSystemStatsSampler.readDisk()
            }
            return (next, latestTicks)
        }.value

        guard !Task.isCancelled, pollGeneration == generation else { return }
        previousCPUTicks = result.1
        var merged = result.0
        if activeConfig.cpu && merged.cpu == nil {
            merged.cpu = snapshot.cpu
        }
        snapshot = merged
    }
}
