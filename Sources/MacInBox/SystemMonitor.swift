import Foundation
import IOKit
import IOKit.ps
import SwiftUI

struct SystemSnapshot: Sendable {
    struct Memory: Sendable { var used: Double, total: Double, swap: Double, pressure: Int }
    struct Rate: Sendable { var input: Double, output: Double }
    struct Battery: Sendable {
        var level: Int
        var isCharging: Bool
        var onBattery: Bool
        var minutes: Int?
        var watts: Double?
        var health: Int?
        var cycles: Int?
    }

    var cpu: Double?
    var gpu: Double?
    var memory: Memory?
    var network: Rate?
    var disk: Rate?
    var diskFree: Double?
    var diskTotal: Double?
    var cpuTemperature: Double?
    var gpuTemperature: Double?
    var fans: [Double] = []
    var battery: Battery?
}

/// Cumulative byte counters, one entry per interface or drive.
struct ByteCounters {
    var values: [UInt64: (input: UInt64, output: UInt64)]
    var time: TimeInterval

    /// Entries that just appeared or whose counter went backwards are ignored,
    /// so plugging a drive or reconnecting Wi-Fi never shows as a spike.
    func rate(since previous: ByteCounters?) -> SystemSnapshot.Rate? {
        guard let previous, time > previous.time else { return nil }
        var rate = SystemSnapshot.Rate(input: 0, output: 0)
        for (id, now) in values {
            guard let old = previous.values[id] else { continue }
            if now.input >= old.input { rate.input += Double(now.input - old.input) }
            if now.output >= old.output { rate.output += Double(now.output - old.output) }
        }
        let elapsed = time - previous.time
        return .init(input: rate.input / elapsed, output: rate.output / elapsed)
    }
}

/// Reads the system counters off the main thread. No subprocess, network request or extra permission.
actor SystemSampler {
    private let host = mach_host_self()
    private var previousTicks: [UInt32]?
    private var previousNetwork: ByteCounters?
    private var previousDisk: ByteCounters?
    private var capacity: (free: Double, total: Double, time: TimeInterval)?
    private var smc: SMC?
    private var smcReady = false
    private var cpuKeys: [String] = []
    private var gpuKeys: [String] = []

    /// Forgets the last counters so a rate never averages the time spent paused.
    func reset() {
        previousTicks = nil
        previousNetwork = nil
        previousDisk = nil
    }

    func sample() -> SystemSnapshot {
        prepareSensors()
        var snapshot = SystemSnapshot()
        snapshot.cpu = readCPU()
        snapshot.gpu = readGPU()
        snapshot.memory = readMemory()
        let network = readNetwork(), disk = readDisk()
        snapshot.network = network?.rate(since: previousNetwork)
        snapshot.disk = disk.rate(since: previousDisk)
        previousNetwork = network
        previousDisk = disk
        let capacity = readCapacity()
        snapshot.diskFree = capacity?.free
        snapshot.diskTotal = capacity?.total
        snapshot.cpuTemperature = temperature(cpuKeys)
        snapshot.gpuTemperature = temperature(gpuKeys)
        if let smc, let count = smc.value("FNum"), (1...10).contains(count) {
            snapshot.fans = (0..<Int(count)).compactMap { smc.value("F\($0)Ac") }
        }
        snapshot.battery = readBattery()
        return snapshot
    }

    // MARK: - CPU, GPU, memory

    private func readCPU() -> Double? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
        defer { previousTicks = ticks }
        guard let previousTicks else { return nil }
        // The 32-bit tick counters wrap around.
        let delta = zip(ticks, previousTicks).map { Double($0 &- $1) }
        let total = delta.reduce(0, +)
        return total > 0 ? 1 - delta[Int(CPU_STATE_IDLE)] / total : nil
    }

    private func readGPU() -> Double? {
        services("IOAccelerator") { service in
            let stats = property(service, "PerformanceStatistics") as? [String: Any]
            return (stats?["Device Utilization %"] ?? stats?["GPU Activity(%)"]) as? Double
        }.max().map { min(max($0 / 100, 0), 1) }
    }

    private func readMemory() -> SystemSnapshot.Memory? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Same definition as Activity Monitor: file cache and purgeable pages are not "used".
        let occupied = [stats.active_count, stats.inactive_count, stats.speculative_count,
                        stats.wire_count, stats.compressor_page_count].reduce(0.0) { $0 + Double($1) }
        let used = max(0, occupied - Double(stats.purgeable_count) - Double(stats.external_page_count))

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        var pressure: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0)
        return .init(used: used * Double(vm_kernel_page_size), total: Double(ProcessInfo.processInfo.physicalMemory),
                     swap: Double(swap.xsu_used), pressure: Int(pressure))
    }

    // MARK: - Network and disk

    /// Physical interfaces only (`en*`): VPN traffic already goes through one of them.
    private func readNetwork() -> ByteCounters? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        var values: [UInt64: (input: UInt64, output: UInt64)] = [:]
        buffer.withUnsafeBytes { raw in
            var offset = 0
            // Every routing message starts with its length (2 bytes), version and type.
            while offset + 4 <= size {
                let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4 else { break }
                if Int32(raw[offset + 3]) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                    let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(message.ifm_index), &name) != nil, String(cString: name).hasPrefix("en") {
                        values[UInt64(message.ifm_index)] = (message.ifm_data.ifi_ibytes, message.ifm_data.ifi_obytes)
                    }
                }
                offset += length
            }
        }
        return .init(values: values, time: ProcessInfo.processInfo.systemUptime)
    }

    private func readDisk() -> ByteCounters {
        let drives = services("IOBlockStorageDriver") { service -> (UInt64, (input: UInt64, output: UInt64))? in
            // Mounted disk images would count the same bytes twice.
            let protocolInfo = IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? [String: Any]
            guard protocolInfo?["Physical Interconnect"] as? String != "Virtual Interface",
                  let stats = property(service, "Statistics") as? [String: Any],
                  let read = stats["Bytes (Read)"] as? NSNumber,
                  let written = stats["Bytes (Write)"] as? NSNumber else { return nil }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS else { return nil }
            return (id, (read.uint64Value, written.uint64Value))
        }
        return .init(values: Dictionary(drives, uniquingKeysWith: { first, _ in first }),
                     time: ProcessInfo.processInfo.systemUptime)
    }

    private func readCapacity() -> (free: Double, total: Double, time: TimeInterval)? {
        let now = ProcessInfo.processInfo.systemUptime
        // The purgeable estimate is comparatively slow and changes little.
        if let capacity, now - capacity.time < 60 { return capacity }
        let values = try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        guard let total = values?.volumeTotalCapacity, total > 0 else { return nil }
        let important = values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? Double($0) : nil }
        guard let free = important ?? values?.volumeAvailableCapacity.map(Double.init) else { return nil }
        capacity = (free, Double(total), now)
        return capacity
    }

    // MARK: - Sensors and battery

    private func prepareSensors() {
        guard !smcReady else { return }
        smcReady = true
        guard let smc = SMC() else { return }
        self.smc = smc
        // Key names differ on every chip generation. Prefixes avoid maintaining one table per Mac:
        // Tp/Te/Tf are Apple silicon CPU cores, Tg its GPU, TC/TG the Intel equivalents.
        let keys = smc.allKeys()
        #if arch(arm64)
        cpuKeys = keys.filter { $0.hasPrefix("Tp") || $0.hasPrefix("Te") }
        if cpuKeys.isEmpty { cpuKeys = keys.filter { $0.hasPrefix("Tf") } }
        gpuKeys = keys.filter { $0.hasPrefix("Tg") }
        #else
        cpuKeys = keys.filter { ["TC0D", "TC0E", "TC0F", "TC0P", "TCAD"].contains($0) }
        gpuKeys = keys.filter { ["TG0D", "TG0P", "TGDD", "TCGC"].contains($0) }
        #endif
    }

    private func temperature(_ keys: [String]) -> Double? {
        // Powered-down cores report 0 or nonsense.
        let values = keys.compactMap { smc?.value($0) }.filter { (10...120).contains($0) }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    private func readBattery() -> SystemSnapshot.Battery? {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        let descriptions = sources.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        guard let source = descriptions.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }),
              let level = source[kIOPSCurrentCapacityKey] as? Int else { return nil }
        let charging = source[kIOPSIsChargingKey] as? Bool ?? false
        let onBattery = source[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
        var battery = SystemSnapshot.Battery(level: level, isCharging: charging, onBattery: onBattery)
        if charging || onBattery {
            // -1 means that macOS is still estimating.
            let minutes = source[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? Int
            battery.minutes = minutes.flatMap { $0 > 0 ? $0 : nil }
        }
        let details = services("AppleSmartBattery") { service -> SystemSnapshot.Battery in
            var result = battery
            func number(_ key: String) -> NSNumber? { property(service, key) as? NSNumber }
            let data = property(service, "BatteryData") as? [String: Any]
            result.cycles = number("CycleCount")?.intValue
            if let milliamps = number("Amperage")?.int64Value, let millivolts = number("Voltage")?.int64Value, milliamps != 0 {
                result.watts = abs(Double(milliamps) * Double(millivolts)) / 1_000_000
            }
            let full = number("NominalChargeCapacity") ?? data?["NominalChargeCapacity"] as? NSNumber
                ?? number("AppleRawMaxCapacity") ?? data?["FullChargeCapacity"] as? NSNumber
            let design = number("DesignCapacity") ?? data?["DesignCapacity"] as? NSNumber
            if let full, let design, full.doubleValue > 0, design.doubleValue > 0 {
                result.health = min(100, Int((full.doubleValue / design.doubleValue * 100).rounded()))
            }
            return result
        }
        return details.first ?? battery
    }

    // MARK: - IORegistry

    private func services<T>(_ className: String, _ read: (io_service_t) -> T?) -> [T] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var results: [T] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            if let value = read(service) { results.append(value) }
            IOObjectRelease(service)
        }
        return results
    }

    private func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

@MainActor
final class SystemMonitor: ObservableObject {
    @Published private(set) var snapshot = SystemSnapshot()
    var onUpdate: (() -> Void)?
    private let sampler = SystemSampler()
    private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        task = Task { [weak self, sampler] in
            await sampler.reset()
            // Loads and rates need two readings: take the second one quickly, then slow down.
            var delay = 0.5
            while !Task.isCancelled {
                let snapshot = await sampler.sample()
                guard !Task.isCancelled, let self else { return }
                self.snapshot = snapshot
                self.onUpdate?()
                try? await Task.sleep(for: .seconds(delay))
                delay = 2
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

enum BarMetric: String, CaseIterable, Identifiable {
    case cpu, memory, gpu, temperature, network

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Mémoire"
        case .gpu: return "GPU"
        case .temperature: return "Température CPU"
        case .network: return "Réseau"
        }
    }

    func text(_ snapshot: SystemSnapshot) -> String? {
        switch self {
        case .cpu: return snapshot.cpu.map { "CPU \(StatsFormat.percent($0))" }
        case .memory: return snapshot.memory.map { "RAM \(StatsFormat.percent($0.used / $0.total))" }
        case .gpu: return snapshot.gpu.map { "GPU \(StatsFormat.percent($0))" }
        case .temperature: return snapshot.cpuTemperature.map(StatsFormat.temperature)
        case .network: return snapshot.network.map { "↓ \(StatsFormat.rate($0.input)) ↑ \(StatsFormat.rate($0.output))" }
        }
    }
}

enum StatsFormat {
    static func percent(_ value: Double) -> String { "\(Int((value * 100).rounded())) %" }
    static func temperature(_ value: Double) -> String { "\(Int(value.rounded())) °C" }
    static func rate(_ value: Double) -> String { bytes(value) + "/s" }

    /// macOS counts memory in powers of 1024 and storage in powers of 1000.
    static func bytes(_ value: Double, base: Double = 1000) -> String {
        let units = ["o", "Ko", "Mo", "Go", "To"]
        var value = max(0, value), unit = 0
        while value >= base, unit < units.count - 1 {
            value /= base
            unit += 1
        }
        let text = String(format: unit >= 2 && value < 100 ? "%.1f" : "%.0f", locale: Locale(identifier: "fr_FR"), value)
        return (text.hasSuffix(",0") ? String(text.dropLast(2)) : text) + " " + units[unit]
    }

    static func duration(minutes: Int) -> String {
        minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(String(format: "%02d", minutes % 60))"
    }
}

struct StatsMenuView: View {
    @ObservedObject var monitor: SystemMonitor

    var body: some View {
        let stats = monitor.snapshot
        VStack(alignment: .leading, spacing: 7) {
            row("CPU", "cpu", stats.cpu.map(StatsFormat.percent), stats.cpuTemperature.map(StatsFormat.temperature))
            row("GPU", "square.stack.3d.up", stats.gpu.map(StatsFormat.percent), stats.gpuTemperature.map(StatsFormat.temperature))
            row("Mémoire", "memorychip", stats.memory.map {
                "\(StatsFormat.bytes($0.used, base: 1024)) / \(StatsFormat.bytes($0.total, base: 1024))"
            }, stats.memory.map(memoryDetail))
            row("Réseau", "network", stats.network.map { "↓ \(StatsFormat.rate($0.input))  ↑ \(StatsFormat.rate($0.output))" })
            row("Disque", "internaldrive", stats.diskFree.map { "\(StatsFormat.bytes($0)) libres" }, stats.disk.map {
                "Lecture \(StatsFormat.rate($0.input)) · Écriture \(StatsFormat.rate($0.output))"
            })
            if !stats.fans.isEmpty {
                row("Ventilateurs", "fan", stats.fans.allSatisfy { $0 < 1 } ? "À l’arrêt"
                    : stats.fans.map { "\(Int($0.rounded()))" }.joined(separator: " · ") + " tr/min")
            }
            if let battery = stats.battery {
                row("Batterie", battery.isCharging ? "battery.100percent.bolt" : "battery.75percent",
                    batteryValue(battery), batteryDetail(battery))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: 310)
    }

    private func row(_ title: String, _ image: String, _ value: String?, _ detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: image).frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(value ?? "—").monospacedDigit()
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func memoryDetail(_ memory: SystemSnapshot.Memory) -> String {
        let pressure = memory.pressure == 4 ? "Pression critique" : memory.pressure == 2 ? "Pression élevée" : "Pression normale"
        return memory.swap > 0 ? "\(pressure) · Swap \(StatsFormat.bytes(memory.swap, base: 1024))" : pressure
    }

    private func batteryValue(_ battery: SystemSnapshot.Battery) -> String {
        guard let minutes = battery.minutes else { return "\(battery.level) %" }
        return "\(battery.level) % · \(battery.isCharging ? "pleine dans" : "reste") \(StatsFormat.duration(minutes: minutes))"
    }

    private func batteryDetail(_ battery: SystemSnapshot.Battery) -> String {
        [battery.watts.map { String(format: "%.1f W", locale: Locale(identifier: "fr_FR"), $0) },
         battery.health.map { "Santé \($0) %" },
         battery.cycles.map { "\($0) cycles" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}
