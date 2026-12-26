// SPDX-License-Identifier: MIT

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Jetsam-accurate memory introspection. `phys_footprint` is the value the OS compares
/// against the per-app limit; `os_proc_available_memory` is the real remaining budget.
/// (Pure Swift, no platform-specific UI.)
public enum MemoryProbe {

    /// Resident memory billed against the jetsam limit (bytes).
    public static func residentBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
        #else
        return 0
        #endif
    }

    /// Bytes the app may still allocate before hitting its limit. Returns `.max` where the
    /// jetsam-style probe doesn't apply (e.g. macOS).
    public static func availableBytes() -> UInt64 {
        #if os(iOS) || os(visionOS) || targetEnvironment(macCatalyst)
        return UInt64(os_proc_available_memory())
        #else
        return .max
        #endif
    }

    public static func residentMB() -> Double { Double(residentBytes()) / 1_048_576 }
    public static func availableMB() -> Double {
        let b = availableBytes()
        return b == .max ? .infinity : Double(b) / 1_048_576
    }
}

public struct EngineMemoryReading: Decodable {
    public let total: UInt64
    public let used: UInt64
    public let headroom: UInt64
    public let reserve: UInt64
    public let time: Double

    public init(total: UInt64, used: UInt64, headroom: UInt64, reserve: UInt64, time: Double) {
        self.total = total
        self.used = used
        self.headroom = headroom
        self.reserve = reserve
        self.time = time
    }

    public func target(_ percent: Int) -> UInt64 {
        total * UInt64(min(80, max(25, percent))) / 100
    }
    public func effective(_ percent: Int) -> UInt64 {
        let growth = headroom > reserve ? headroom - reserve : 0
        return min(target(percent), used + min(UInt64.max - used, growth))
    }

    public func remaining(_ percent: Int) -> UInt64 {
        let limit = effective(percent)
        return limit > used ? limit - used : 0
    }

    /// Remaining room under the configured physical-RAM target, ignoring passive OS headroom.
    /// Used on macOS so the VM can reclaim compressed and file-backed pages on demand.
    public func targetRemaining(_ percent: Int) -> UInt64 {
        let limit = target(percent)
        return limit > used ? limit - used : 0
    }

    public func allocationRoom(percent: Int, enforceHeadroom: Bool) -> UInt64 {
        enforceHeadroom ? remaining(percent) : targetRemaining(percent)
    }

    /// True only when active execution is genuinely unsafe (imminent OS Jetsam pressure or
    /// materially over the user's configured budget). Reaching `remaining == 0` after a model
    /// allocates its planned working set is expected and must not abort or reload it.
    public func isCriticallyOver(_ percent: Int, graceBytes: UInt64 = 256 << 20,
                                 criticalHeadroom: UInt64 = 256 << 20) -> Bool {
        if headroom < criticalHeadroom { return true }
        let limit = target(percent)
        let allowed = limit > UInt64.max - graceBytes ? UInt64.max : limit + graceBytes
        return used > allowed
    }
}
extension MemoryProbe {
    #if os(macOS)
    private static var sharedDirectory: URL {
        // Sandboxed Foundation home URLs point inside the application container.
        let home = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir), isDirectory: true)
        return home.appending(path: "Library/Application Support/ESPA2-Dev/EngineMemory")
    }
    public static func syncEnginePercent(_ value: Int) throws {
        try FileManager.default.createDirectory(at: sharedDirectory, withIntermediateDirectories: true)
        try String(min(80, max(25, value))).write(to: sharedDirectory.appending(path: "percent"),
            atomically: true, encoding: .utf8)
    }
    #endif
    public static func markEngine(_ name: String, loaded: Bool) {
        #if os(macOS)
        let directory = sharedDirectory
        let marker = directory.appending(path: "engine-\(name)-\(ProcessInfo.processInfo.processIdentifier).pid")
        if loaded {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? String(ProcessInfo.processInfo.processIdentifier).write(to: marker, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: marker)
        }
        #endif
    }
    public static var enginePercent: Int {
        let defaults = UserDefaults.standard
        let percent = defaults.object(forKey: "lumiRAMPercent") == nil ? 65 : defaults.integer(forKey: "lumiRAMPercent")
        return min(80, max(25, percent))
    }
    public static func engineReading() -> EngineMemoryReading? {
        #if os(macOS)
        let url = sharedDirectory.appending(path: "engine-memory.json")
        guard let data = try? Data(contentsOf: url),
              let row = try? JSONDecoder().decode(EngineMemoryReading.self, from: data),
              abs(Date().timeIntervalSince1970 - row.time) < 10 else { return nil }
        return row
        #else
        let total = ProcessInfo.processInfo.physicalMemory
        // `os_proc_available_memory()` is already bounded by the iOS per-process Jetsam ceiling;
        // reserving 512 MiB (instead of 10% of total physical RAM) avoids locking ~700 MiB away
        // from on-device expert caches on 12 GB iPhones while preserving Jetsam headroom.
        return EngineMemoryReading(total: total, used: residentBytes(), headroom: availableBytes(),
            reserve: 1 << 29, time: Date().timeIntervalSince1970)
        #endif
    }
    #if os(macOS)
    /// macOS has no per-process Jetsam ceiling; passive `vm_stat` headroom excludes
    /// compressed and file-backed pages that macOS reclaims only when memory is allocated.
    static let enforcesHeadroomGate = false
    #else
    /// iOS/visionOS enforce a hard per-process Jetsam ceiling via `os_proc_available_memory()`.
    static let enforcesHeadroomGate = true
    #endif

    /// New allocations fit the user's configured target; platforms with a hard per-process
    /// Jetsam ceiling also bound allocations by live OS headroom.
    public static func allocationRoom(percent: Int = enginePercent) -> UInt64 {
        engineReading()?.allocationRoom(percent: percent, enforceHeadroom: enforcesHeadroomGate) ?? 0
    }

    /// True when the running engine has breached safe runtime memory bounds (imminent Jetsam on
    /// iOS/visionOS, or materially over the configured budget). Safe to call while a model holds
    /// its planned cache.
    public static func isOverBudget(percent: Int = enginePercent) -> Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard let row = engineReading() else { return false }
        return row.isCriticallyOver(percent, graceBytes: 256 << 20,
                                    criticalHeadroom: enforcesHeadroomGate ? 256 << 20 : 0)
        #endif
    }

    public static func checkEngineBudget() throws {
        #if !targetEnvironment(simulator)
        if isOverBudget() {
            throw NSError(domain: "LUMI", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "本机引擎内存已达预算，或系统可用内存不足。请调整内存预算或选择更小的模型。"])
        }
        #endif
    }
}
