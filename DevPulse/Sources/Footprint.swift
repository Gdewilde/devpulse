import Foundation

// MARK: - Process memory, as Activity Monitor counts it
//
// The "Memory" column of Activity Monitor is the physical footprint. `ps` RSS
// is wrong in both directions: it leaves out compressed and swapped memory, and
// it counts shared pages again in each process. WindowServer can
// show 0.4 GB RSS and use more than 4 GB; Chrome shows more than it uses.

/// Physical footprint in KB. Nil when the kernel does not let us read it (a
/// process of another user) or the process is gone.
func processFootprintKB(_ pid: Int32) -> Int? {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return ok == 0 && info.ri_phys_footprint > 0 ? Int(info.ri_phys_footprint / 1024) : nil
}

/// Physical footprint in MB, 0 when it is unknown.
func processFootprintMB(_ pid: Int32) -> Int { (processFootprintKB(pid) ?? 0) / 1024 }

/// The footprint, or RSS when the footprint is not readable.
func processMemoryKB(_ pid: Int32, rssKB: Int) -> Int { processFootprintKB(pid) ?? rssKB }

/// Footprints of the processes of other users (WindowServer, mds_stores…).
/// Only `top` can read them, and it takes about 1 s of CPU time, so the result
/// stays valid for 2 minutes.
final class SystemFootprints {
    static let shared = SystemFootprints()

    struct Entry: Equatable {
        let mb: Int
        let command: String
    }

    private let lock = NSLock()
    private var entries: [Int32: Entry] = [:]
    private var readAt = Date.distantPast
    private let maxAge: TimeInterval = 120

    /// Blocks for about 1.5 s when the values are old: call off main.
    func current(now: Date = Date()) -> [Int32: Entry] {
        lock.lock(); defer { lock.unlock() }
        if now.timeIntervalSince(readAt) >= maxAge {
            let fresh = Self.parse(SessionLink.runToolLimited("/usr/bin/top", ["-l", "1", "-stats", "pid,mem,command"], seconds: 15))
            if !fresh.isEmpty { entries = fresh }
            readAt = now
        }
        return entries
    }

    static func parse(_ output: String) -> [Int32: Entry] {
        var out: [Int32: Entry] = [:]
        for line in output.split(separator: "\n") {
            let cols = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard cols.count == 3, let pid = Int32(cols[0]),
                  let mb = PressurePlanner.parseTopSize(String(cols[1])) else { continue }
            out[pid] = Entry(mb: mb, command: cols[2].trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    /// The size of `pid`. The name must agree, because macOS uses a pid again
    /// after its process ends. `top` cuts names at 16 characters.
    static func mb(pid: Int32, name: String, in entries: [Int32: Entry]) -> Int? {
        guard let e = entries[pid], !e.command.isEmpty, name.hasPrefix(e.command) else { return nil }
        return e.mb
    }
}
