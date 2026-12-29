import Foundation
import Darwin
import IOKit

// MARK: - Resource Budget (`devpulse budget`)
//
// An admission check an agent runs before starting heavy work:
//
//   devpulse budget --cpu 6 --mem 8G --wait && python heavy.py
//
// It answers "is there room for this right now?" from live numbers: cores not
// busy over a short sample, memory available without swapping, swap in use,
// the kernel's own pressure level, and optionally how long the user has been
// away from keyboard and mouse. The decision is a pure function of a request
// and a sample (`ResourceBudget.evaluate`), so it is unit-tested.

struct BudgetRequest: Equatable {
    /// Cores that must be free (not busy) right now.
    var cpuCores: Double? = nil
    /// Memory that must be available (free + reclaimable), in MB.
    var memMB: Int? = nil
    /// Max swap in use: a percentage of the swap file total, or an absolute size.
    var swapMax: SwapLimit? = nil
    /// The user must have been idle at least this long (seconds).
    var idleSec: Int? = nil

    enum SwapLimit: Equatable {
        case percent(Double)
        case mb(Int)
    }
}

struct BudgetSample: Equatable {
    var totalCores: Int
    /// Sum of per-core busy fractions over the sample window (0…totalCores).
    var busyCores: Double
    var availableMemMB: Int
    var swapUsedMB: Int
    var swapTotalMB: Int
    var pressure: MemoryPressureLevel
    /// Seconds since the last keyboard/mouse input; nil if unreadable.
    var idleSec: Int?

    var freeCores: Double { max(0, Double(totalCores) - busyCores) }
    var swapPercent: Double { swapTotalMB > 0 ? Double(swapUsedMB) / Double(swapTotalMB) * 100 : 0 }
}

struct BudgetCheck: Equatable {
    let name: String
    let ok: Bool
    let detail: String
}

struct BudgetDecision: Equatable {
    let fits: Bool
    let checks: [BudgetCheck]
    var failures: [BudgetCheck] { checks.filter { !$0.ok } }
}

enum ResourceBudget {

    static func evaluate(_ req: BudgetRequest, _ s: BudgetSample) -> BudgetDecision {
        var checks: [BudgetCheck] = []

        if let want = req.cpuCores {
            checks.append(BudgetCheck(
                name: "cpu",
                ok: s.freeCores >= want,
                detail: String(format: "%.1f", s.freeCores) + " of \(s.totalCores) cores free, need \(trim(want))"
            ))
        }

        if let want = req.memMB {
            checks.append(BudgetCheck(
                name: "memory",
                ok: s.availableMemMB >= want,
                detail: "\(fmtMB(s.availableMemMB)) available, need \(fmtMB(want))"
            ))
        }

        if let limit = req.swapMax {
            switch limit {
            case .percent(let pct):
                checks.append(BudgetCheck(
                    name: "swap",
                    ok: s.swapPercent <= pct,
                    detail: "\(fmtMB(s.swapUsedMB)) of \(fmtMB(s.swapTotalMB)) swap used (\(Int(s.swapPercent.rounded()))%), max \(trim(pct))%"
                ))
            case .mb(let mb):
                checks.append(BudgetCheck(
                    name: "swap",
                    ok: s.swapUsedMB <= mb,
                    detail: "\(fmtMB(s.swapUsedMB)) swap used, max \(fmtMB(mb))"
                ))
            }
        }

        // The kernel's pressure level is always checked: critical means the
        // machine is already paging hard and nothing heavy should start.
        // Elevated (warning) only blocks a request that asks for memory.
        let pressureOK: Bool
        switch s.pressure {
        case .normal:   pressureOK = true
        case .warning:  pressureOK = req.memMB == nil
        case .critical: pressureOK = false
        }
        checks.append(BudgetCheck(
            name: "pressure",
            ok: pressureOK,
            detail: "kernel memory pressure \(s.pressure.label.lowercased())"
                + (pressureOK ? "" : (s.pressure == .critical ? " (critical blocks all heavy work)" : " (blocks memory requests)"))
        ))

        if let want = req.idleSec {
            if let idle = s.idleSec {
                checks.append(BudgetCheck(
                    name: "idle",
                    ok: idle >= want,
                    detail: "user idle \(formatElapsed(idle)), need \(formatElapsed(want))"
                ))
            } else {
                checks.append(BudgetCheck(name: "idle", ok: false, detail: "idle time unreadable"))
            }
        }

        return BudgetDecision(fits: checks.allSatisfy(\.ok), checks: checks)
    }

    // MARK: Parsing (pure)

    /// "8G", "8GB", "512M", "1.5g", "8192" (bare number = MB) → MB.
    static func parseSizeMB(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces).uppercased()
            .replacingOccurrences(of: "IB", with: "").replacingOccurrences(of: "B", with: "")
        guard let last = t.last else { return nil }
        let mult: Double
        var num = t
        switch last {
        case "T": mult = 1024 * 1024; num.removeLast()
        case "G": mult = 1024; num.removeLast()
        case "M": mult = 1; num.removeLast()
        case "K": mult = 1.0 / 1024; num.removeLast()
        default:  mult = 1
        }
        guard let v = Double(num), v >= 0 else { return nil }
        return Int((v * mult).rounded())
    }

    /// "30s", "5m", "2h", "1d", "90" (bare number = seconds) → seconds.
    static func parseDurationSec(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard let last = t.last else { return nil }
        let mult: Double
        var num = t
        switch last {
        case "s": mult = 1; num.removeLast()
        case "m": mult = 60; num.removeLast()
        case "h": mult = 3600; num.removeLast()
        case "d": mult = 86_400; num.removeLast()
        default:  mult = 1
        }
        guard let v = Double(num), v >= 0 else { return nil }
        return Int((v * mult).rounded())
    }

    /// "80%" → percent; "8G" → absolute.
    static func parseSwapLimit(_ s: String) -> BudgetRequest.SwapLimit? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("%") {
            guard let v = Double(t.dropLast()), v >= 0 else { return nil }
            return .percent(v)
        }
        return parseSizeMB(t).map { .mb($0) }
    }

    private static func trim(_ d: Double) -> String {
        d == d.rounded() ? String(Int(d)) : String(format: "%.1f", d)
    }

    private static func fmtMB(_ mb: Int) -> String {
        mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
    }

    // MARK: Live sampling

    /// Take a live sample. Blocks for `cpuWindow` seconds to measure CPU.
    static func sample(cpuWindow: TimeInterval = 1.0) -> BudgetSample {
        let before = cpuTicks()
        Thread.sleep(forTimeInterval: cpuWindow)
        let after = cpuTicks()

        var busy = 0.0
        if let before, let after { busy = CPULoad.busyCores(from: before, to: after) ?? 0 }

        let stats = MemoryStats.current()
        return BudgetSample(
            totalCores: Foundation.ProcessInfo.processInfo.activeProcessorCount,
            busyCores: busy,
            availableMemMB: Int(stats.freeGB * 1024),
            swapUsedMB: Int(stats.swapUsedMB),
            swapTotalMB: Int(stats.swapTotalMB),
            pressure: currentMemoryPressureLevel(),
            idleSec: userIdleSeconds()
        )
    }

    /// Per-core (busy, total) tick counters from the Mach host.
    static func cpuTicks() -> [(busy: UInt64, total: UInt64)]? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        guard host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        var out: [(UInt64, UInt64)] = []
        let stride = Int(CPU_STATE_MAX)
        for i in 0..<Int(cpuCount) {
            let user = UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_USER)]))
            let sys = UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_SYSTEM)]))
            let nice = UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_NICE)]))
            let idle = UInt64(UInt32(bitPattern: info[i * stride + Int(CPU_STATE_IDLE)]))
            out.append((user + sys + nice, user + sys + nice + idle))
        }
        return out
    }

    /// Seconds since the last keyboard / mouse / trackpad input (IOHIDSystem
    /// HIDIdleTime). No permission prompt needed.
    static func userIdleSeconds() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return Int(prop.uint64Value / 1_000_000_000)
    }
}

// MARK: - CPU load

/// CPU load of the whole Mac, 0 to 100, as "User" plus "System" in Activity
/// Monitor. Each reading covers the time since the reading before it.
final class CPULoad {
    typealias Ticks = [(busy: UInt64, total: UInt64)]
    private var last: Ticks?

    /// Nil on the first call: a load needs two readings.
    func next() -> Int? {
        let now = ResourceBudget.cpuTicks()
        defer { last = now }
        guard let last, let now else { return nil }
        return Self.percent(from: last, to: now)
    }

    static func percent(from: Ticks, to: Ticks) -> Int? {
        busyCores(from: from, to: to).map { Int(($0 / Double(to.count) * 100).rounded()) }
    }

    /// Nil when the readings do not match or no time passed.
    static func busyCores(from: Ticks, to: Ticks) -> Double? {
        guard from.count == to.count else { return nil }
        var busy = 0.0
        var measured = false
        for (b, a) in zip(from, to) where a.total > b.total && a.busy >= b.busy {
            busy += Double(a.busy - b.busy) / Double(a.total - b.total)
            measured = true
        }
        return measured ? busy : nil
    }
}
