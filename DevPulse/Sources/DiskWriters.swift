import Foundation

// MARK: - Which programs write to the disk
//
// ChurnWatch says which folders change. This says which program writes, with
// the counter behind "Bytes Written" on the Disk tab of Activity Monitor. The
// kernel lets us read it for the user's own processes only. A process that
// starts and ends between two samples is not seen, so a build with many short
// processes shows less than it wrote.

struct DiskWriter: Equatable {
    let name: String
    let mb: Int
}

struct WriteReading: Equatable {
    let name: String
    /// Start time in kernel ticks: tells a new process from an old one with the same pid.
    let start: UInt64
    let bytes: UInt64
}

enum DiskWriterRules {
    /// Bytes written by each program between two samples.
    /// - lastAt: kernel ticks at the earlier sample. A process that started
    ///   after it counts from zero. An older one without an earlier reading has
    ///   an unknown share, so it does not count.
    static func written(from last: [Int32: WriteReading], lastAt: UInt64, to now: [Int32: WriteReading]) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        for (pid, n) in now {
            let bytes: UInt64
            if let l = last[pid], l.start == n.start {
                bytes = n.bytes >= l.bytes ? n.bytes - l.bytes : 0
            } else if n.start > lastAt {
                bytes = n.bytes
            } else {
                continue
            }
            if bytes > 0 { out[n.name, default: 0] += bytes }
        }
        return out
    }

    static func top(_ bytes: [String: UInt64], limit: Int) -> [(name: String, bytes: UInt64)] {
        bytes.map { (name: $0.key, bytes: $0.value) }
            .sorted { ($0.bytes, $1.name) > ($1.bytes, $0.name) }
            .prefix(limit).map { $0 }
    }

    /// The app of a process, or its own name. `node` alone says little, so it
    /// gets the project folder when its command line has one.
    static func programName(args: String) -> String {
        if let app = extractAppBundleName(from: args) { return app }
        let name = processName(fromArgs: args)
        if name == "claude" { return "Claude CLI" }
        if name == "node", let r = args.range(of: #"/Users/[^/]+/[Aa]pps/[^/ ]+"#, options: .regularExpression),
           let project = args[r].split(separator: "/").last {
            return "node (\(project))"
        }
        // Python.app runs scripts: its arguments follow the name. Keep the script only.
        let words = name.split(separator: " ")
        if words.count > 1, words[0] == "Python" { return "Python (\((String(words[1]) as NSString).lastPathComponent))" }
        return name
    }
}

final class DiskWriters {
    private let lock = NSLock()
    private var last: [Int32: WriteReading] = [:]
    private var lastAt: UInt64?
    private var buckets: [(start: Date, bytes: [String: UInt64])] = []
    static let window: TimeInterval = 3600
    static let bucketLength: TimeInterval = 300

    /// Take a sample and return the programs that wrote most in the last hour.
    func sample(rows: [PSRow], now: Date = Date()) -> [DiskWriter] {
        lock.lock(); defer { lock.unlock() }
        let at = mach_absolute_time()
        let reading = Self.read(rows: rows)
        if let lastAt {
            add(DiskWriterRules.written(from: last, lastAt: lastAt, to: reading), at: now)
        }
        last = reading
        lastAt = at
        return DiskWriterRules.top(lastHour(now: now), limit: 5).map { DiskWriter(name: $0.name, mb: Int($0.bytes >> 20)) }
    }

    func add(_ bytes: [String: UInt64], at now: Date) {
        if let b = buckets.last, now.timeIntervalSince(b.start) < Self.bucketLength {
            buckets[buckets.count - 1].bytes.merge(bytes, uniquingKeysWith: +)
        } else {
            buckets.append((now, bytes))
        }
        buckets.removeAll { now.timeIntervalSince($0.start) >= Self.window }
    }

    func lastHour(now: Date) -> [String: UInt64] {
        buckets.filter { now.timeIntervalSince($0.start) < Self.window }
            .reduce(into: [:]) { $0.merge($1.bytes, uniquingKeysWith: +) }
    }

    static func read(rows: [PSRow]) -> [Int32: WriteReading] {
        let uid = getuid()
        var out: [Int32: WriteReading] = [:]
        for r in rows where r.uid == uid {
            guard let c = writeCounter(r.pid) else { continue }
            out[r.pid] = WriteReading(name: DiskWriterRules.programName(args: r.args), start: c.start, bytes: c.bytes)
        }
        return out
    }

    private static func writeCounter(_ pid: Int32) -> (start: UInt64, bytes: UInt64)? {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return ok == 0 ? (info.ri_proc_start_abstime, info.ri_diskio_byteswritten) : nil
    }
}

// MARK: - devpulse writers

extension CLI {

    /// `devpulse writers [--seconds N] [--json]`: the programs that write most
    /// to the disk now, and since they started.
    static func runWriters(flags: [String], json: Bool) -> Int32 {
        let seconds = min(max(parseIntFlag(flags, name: "--seconds") ?? 5, 1), 300)
        let at = mach_absolute_time()
        let before = DiskWriters.read(rows: readPSTable())
        Thread.sleep(forTimeInterval: Double(seconds))
        let after = DiskWriters.read(rows: readPSTable())

        let now = DiskWriterRules.top(DiskWriterRules.written(from: before, lastAt: at, to: after), limit: 10)
        let total = DiskWriterRules.top(
            after.values.reduce(into: [:]) { $0[$1.name, default: 0] += $1.bytes }, limit: 10)

        if json {
            printJSON([
                "seconds": seconds,
                "now": now.map { ["name": $0.name, "bytes": Int($0.bytes)] as [String: Any] },
                "sinceStart": total.map { ["name": $0.name, "mb": Int($0.bytes >> 20)] as [String: Any] },
            ])
            return 0
        }
        print("Writes in \(seconds) s:")
        if now.isEmpty { print("  none") }
        for w in now {
            print("  " + column(String(format: "%.1f MB/s", Double(w.bytes) / 1_048_576 / Double(seconds)), 12, right: true) + "  \(w.name)")
        }
        print("")
        print("Written since each program started:")
        for w in total { print("  " + column(formatMB(Int(w.bytes >> 20)), 12, right: true) + "  \(w.name)") }
        print("")
        print("Your own processes only: macOS does not show the counters of system processes.")
        return 0
    }
}
