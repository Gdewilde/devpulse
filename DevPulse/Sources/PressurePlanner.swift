import Foundation

// MARK: - Pressure Planner
//
// Decides what to offer the user when memory pressure is critical. Pure
// functions, no side effects, so the rules are unit-tested.
//
// The rules, in order:
//   1. Find the cause, not only the largest app. A bloated system daemon
//      (fseventsd at 14 GB) cannot be killed by DevPulse, and killing the
//      next app (Chrome) does not remove the cause. Offer a daemon restart.
//   2. Offer a kill only when it gives real relief: at least 5% of RAM and
//      at least 1 GB. Killing a 3 GB app on a machine with 40 GB of swap only
//      loses work.
//   3. Skip what DevPulse cannot signal (root-owned processes) and what the
//      user said "not now" to.
//   4. Prefer apps without unsaved-work risk; editors and terminals only as
//      a last resort.

enum PressurePlanner {

    struct DaemonRemedy {
        let thresholdMB: Int
        let what: String
    }

    /// Root-owned daemons known to bloat. launchd starts each one again at
    /// once after a restart, with its memory back to normal.
    static let daemonRemedies: [String: DaemonRemedy] = [
        "fseventsd": DaemonRemedy(
            thresholdMB: 2048,
            what: "fseventsd records file changes for Spotlight, Time Machine and file watchers. It grows when tools write many files (node_modules, build output)."
        ),
        "mds_stores": DaemonRemedy(
            thresholdMB: 3072,
            what: "mds_stores keeps the Spotlight index. It grows while Spotlight indexes build folders."
        ),
        "mds": DaemonRemedy(
            thresholdMB: 2048,
            what: "mds runs Spotlight."
        ),
    ]

    struct Candidate: Equatable {
        let name: String
        let displayName: String
        let memoryMB: Int
        let pids: [Int32]
        let appBundleName: String?
        let canSignal: Bool
        let hardProtected: Bool
        let softProtected: Bool
        /// Set when the candidate is a choice of idle agent CLI sessions, not
        /// the whole group. The prompt names each one.
        var agentSessions: [AgentSessionUsage] = []
        /// Sessions of this kind that keep running after the kill.
        var agentSessionsKept: Int = 0
    }

    // MARK: Agent CLI sessions

    /// One agent CLI session (Claude Code, Codex…) and its process tree.
    struct AgentSessionUsage: Equatable {
        let pid: Int32
        let kind: String
        let label: String
        /// The session and its descendants.
        let pids: [Int32]
        let memoryMB: Int
        /// Recent CPU of the whole tree, as `ps` reports it.
        let cpuPercent: Double
        /// Seconds since the session last did work. nil: unknown.
        let idleSec: Int?
        /// The session name Claude Code shows ("File cleanup"). nil: unknown.
        var name: String? = nil
        /// Claude Code's own status: "busy", "idle", "shell", "waiting"…
        var status: String? = nil
        /// The Orca terminal that runs the session (see SessionLink).
        var orcaHandle: String? = nil
        var orcaTitle: String? = nil
        /// The folder the session works in. nil: unknown.
        var cwd: String? = nil
    }

    /// The group names `getTopProcesses` gives agent CLIs.
    static func agentKind(forGroup name: String) -> String? {
        if name == "Claude CLI" { return "claude" }
        return AgentCLI.names.contains(name) ? name : nil
    }

    static let busyCPUPercent = 5.0
    static let busyIdleSec = 600

    /// A session that works, or may work, is never offered: on 21 Dec 2026 one
    /// "Kill Claude CLI" answer ended all 20 sessions, the working ones too.
    static func isBusy(_ s: AgentSessionUsage) -> Bool {
        if s.cpuPercent >= busyCPUPercent { return true }
        guard let idle = s.idleSec else { return true }
        return idle < busyIdleSec
    }

    /// The idle sessions to offer, largest first, until together they free
    /// `reliefMB`. At most `maxCount`, and at least one session of the kind
    /// always keeps running. Empty when none is idle.
    static func idleSessionsToEnd(
        _ sessions: [AgentSessionUsage], reliefMB: Int, maxCount: Int = 5
    ) -> [AgentSessionUsage] {
        var out: [AgentSessionUsage] = []
        var freed = 0
        for s in sessions.filter({ !isBusy($0) }).sorted(by: { $0.memoryMB > $1.memoryMB }) {
            guard out.count < maxCount, freed < reliefMB else { break }
            out.append(s)
            freed += s.memoryMB
        }
        if !out.isEmpty && out.count == sessions.count { out.removeLast() }
        return out
    }

    /// Replace each agent CLI group with a candidate for its idle sessions
    /// only, or drop the group when none is idle. Other candidates stay.
    static func replacingAgentGroups(
        _ candidates: [Candidate], sessions: [AgentSessionUsage], totalRAMMB: Int
    ) -> [Candidate] {
        candidates.compactMap { c in
            guard let kind = agentKind(forGroup: c.name) else { return c }
            let ofKind = sessions.filter { $0.kind == kind }
            let chosen = idleSessionsToEnd(ofKind, reliefMB: minimumReliefMB(totalRAMMB: totalRAMMB))
            guard !chosen.isEmpty else { return nil }
            let noun = chosen.count == 1 ? "session" : "sessions"
            var out = Candidate(
                name: c.name,
                displayName: "\(chosen.count) idle \(agentTitle(kind)) \(noun)",
                memoryMB: chosen.reduce(0) { $0 + $1.memoryMB },
                pids: chosen.flatMap(\.pids),
                appBundleName: nil,
                canSignal: c.canSignal,
                hardProtected: c.hardProtected,
                softProtected: c.softProtected
            )
            out.agentSessions = chosen
            out.agentSessionsKept = ofKind.count - chosen.count
            return out
        }
    }

    static func agentTitle(_ kind: String) -> String {
        switch kind {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "gemini": return "Gemini CLI"
        default: return kind
        }
    }

    /// "3 h", "45 min"
    static func idleText(_ sec: Int) -> String {
        sec >= 3600 ? "\(sec / 3600) h" : "\(max(1, sec / 60)) min"
    }

    enum Recommendation: Equatable {
        case restartDaemon(name: String, memoryMB: Int)
        case kill(Candidate, lastResort: Bool)
    }

    /// Parse a `top -stats pid,command,mem` size: "54G", "6655M", "512K",
    /// "12B", with an optional trailing "+" or "-". Returns MB.
    static func parseTopSize(_ raw: String) -> Int? {
        var t = raw.trimmingCharacters(in: .whitespaces)
        while let last = t.last, last == "+" || last == "-" { t.removeLast() }
        guard let unit = t.last, let value = Double(t.dropLast()) else { return nil }
        switch unit {
        case "T": return Int(value * 1024 * 1024)
        case "G": return Int(value * 1024)
        case "M": return Int(value)
        case "K": return Int(value / 1024)
        case "B": return 0
        default: return nil
        }
    }

    /// Parse `top -l 1 -stats pid,command,mem` output into the footprint of
    /// each known daemon, in MB. Lines for other processes are ignored.
    static func parseDaemonFootprints(_ output: String) -> [String: Int] {
        var out: [String: Int] = [:]
        for line in output.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 3, Int(cols[0]) != nil else { continue }
            let name = String(cols[1])
            guard daemonRemedies[name] != nil, let mb = parseTopSize(String(cols[cols.count - 1])) else { continue }
            out[name] = max(out[name] ?? 0, mb)
        }
        return out
    }

    // MARK: Swap room

    /// The least room swap needs to stay safe: free swap plus free space on
    /// the disk that holds the swap files.
    static func swapRoomFloorMB(totalRAMMB: Int) -> Int {
        max(16 * 1024, totalRAMMB / 4)
    }

    /// True when swap is about to run out. macOS grows swap in files on the
    /// boot disk, so a full disk stops it. The kernel can still report only
    /// "warning" pressure at this point, and the next step is the macOS
    /// "Your system has run out of application memory" dialog.
    static func swapRoomIsLow(swapUsedMB: Int, swapTotalMB: Int, diskFreeMB: Int, totalRAMMB: Int) -> Bool {
        guard swapUsedMB >= 4096 else { return false }
        let room = max(0, swapTotalMB - swapUsedMB) + max(0, diskFreeMB)
        return room < swapRoomFloorMB(totalRAMMB: totalRAMMB)
    }

    /// Minimum memory a kill must free to be worth the lost work.
    static func minimumReliefMB(totalRAMMB: Int) -> Int {
        max(1024, totalRAMMB / 20)
    }

    /// The largest bloated daemon that is not snoozed.
    static func bloatedDaemon(in candidates: [Candidate], snoozed: Set<String> = []) -> Candidate? {
        candidates
            .filter { c in
                guard let r = daemonRemedies[c.name] else { return false }
                return c.memoryMB >= r.thresholdMB && !snoozed.contains(c.name)
            }
            .max(by: { $0.memoryMB < $1.memoryMB })
    }

    /// The process to offer to kill, or nil when no kill would help enough.
    /// `ceilingMB` > 0 prefers groups over the per-process RAM ceiling.
    static func killTarget(
        in candidates: [Candidate],
        totalRAMMB: Int,
        ceilingMB: Int = 0,
        snoozed: Set<String> = []
    ) -> (Candidate, lastResort: Bool)? {
        let minRelief = minimumReliefMB(totalRAMMB: totalRAMMB)
        let pool = candidates.filter {
            !$0.hardProtected && $0.canSignal && !snoozed.contains($0.name) && $0.memoryMB >= minRelief
        }
        let breaches = ceilingMB > 0 ? pool.filter { $0.memoryMB >= ceilingMB } : []
        let shortlist = breaches.isEmpty ? pool : breaches

        let safe = shortlist.filter { !$0.softProtected }
        if let best = safe.max(by: { $0.memoryMB < $1.memoryMB }) { return (best, false) }
        if let best = shortlist.max(by: { $0.memoryMB < $1.memoryMB }) { return (best, true) }
        return nil
    }

    /// What to offer at critical pressure, most useful first. Empty means
    /// "warn only": nothing DevPulse can do would help enough.
    static func plan(
        candidates: [Candidate],
        totalRAMMB: Int,
        ceilingMB: Int = 0,
        snoozed: Set<String> = []
    ) -> [Recommendation] {
        var out: [Recommendation] = []
        if let d = bloatedDaemon(in: candidates, snoozed: snoozed) {
            out.append(.restartDaemon(name: d.name, memoryMB: d.memoryMB))
        }
        if let (t, lastResort) = killTarget(in: candidates, totalRAMMB: totalRAMMB,
                                            ceilingMB: ceilingMB, snoozed: snoozed) {
            out.append(.kill(t, lastResort: lastResort))
        }
        return out
    }
}

/// Free space on the disk that holds the swap files, in MB.
func swapDiskFreeMB() -> Int? {
    for path in ["/System/Volumes/VM", "/"] {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
           let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value {
            return Int(free / 1_048_576)
        }
    }
    return nil
}

/// The memory footprint of each known daemon, in MB. `ps` RSS is wrong for
/// a leaking daemon: under pressure the kernel compresses and swaps out its
/// idle pages, so RSS shows 20 GB while the footprint is 54 GB. DevPulse
/// cannot read a root process's footprint itself (EPERM), but `top` can.
/// Takes about 1.5 s: call off main.
func daemonFootprintsMB() -> [String: Int] {
    let pids = PressurePlanner.daemonRemedies.keys.flatMap { name -> [String] in
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", name]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        killAfter(p, seconds: 5)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    guard !pids.isEmpty else { return [:] }

    let top = Process()
    let pipe = Pipe()
    top.executableURL = URL(fileURLWithPath: "/usr/bin/top")
    top.arguments = ["-l", "1", "-stats", "pid,command,mem"] + pids.flatMap { ["-pid", $0] }
    top.standardOutput = pipe
    top.standardError = FileHandle.nullDevice
    guard (try? top.run()) != nil else { return [:] }
    killAfter(top, seconds: 15)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    top.waitUntilExit()
    return PressurePlanner.parseDaemonFootprints(String(decoding: data, as: UTF8.self))
}

// MARK: - Memory Trend (leak detection)
//
// Samples per-process memory over time and finds steady growth. A process
// that grows for hours is a leak: tell the user long before it causes
// critical pressure, instead of killing something else when it does.

struct MemoryTrend {
    struct Sample: Equatable {
        let time: TimeInterval
        let mb: Int
    }

    struct Leak: Equatable {
        let name: String
        let currentMB: Int
        let mbPerHour: Int
    }

    /// How long samples are kept.
    var retention: TimeInterval = 24 * 3600
    private(set) var samples: [String: [Sample]] = [:]

    mutating func record(name: String, mb: Int, at time: TimeInterval) {
        var list = samples[name, default: []]
        list.append(Sample(time: time, mb: mb))
        list.removeAll { time - $0.time > retention }
        samples[name] = list
    }

    /// Drop names that were not sampled in the last `retention`.
    mutating func prune(now: TimeInterval) {
        samples = samples.filter { _, list in
            guard let last = list.last else { return false }
            return now - last.time <= retention
        }
    }

    /// Least-squares slope in MB per hour over the samples in `window`.
    /// Nil until there are at least 6 samples that span at least 1 hour.
    func growthMBPerHour(_ name: String, window: TimeInterval = 6 * 3600, now: TimeInterval) -> Double? {
        let list = (samples[name] ?? []).filter { now - $0.time <= window }
        guard list.count >= 6, let first = list.first, let last = list.last,
              last.time - first.time >= 3600 else { return nil }
        let n = Double(list.count)
        let xs = list.map { ($0.time - first.time) / 3600 }
        let ys = list.map { Double($0.mb) }
        let mx = xs.reduce(0, +) / n
        let my = ys.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (x, y) in zip(xs, ys) {
            num += (x - mx) * (y - my)
            den += (x - mx) * (x - mx)
        }
        return den > 0 ? num / den : nil
    }

    /// Processes that are large and still growing fast.
    func leaks(now: TimeInterval, minMB: Int = 2048, minMBPerHour: Double = 200) -> [Leak] {
        samples.compactMap { name, list in
            guard let current = list.last?.mb, current >= minMB,
                  let slope = growthMBPerHour(name, now: now), slope >= minMBPerHour else { return nil }
            return Leak(name: name, currentMB: current, mbPerHour: Int(slope))
        }
        .sorted { $0.mbPerHour > $1.mbPerHour }
    }
}
