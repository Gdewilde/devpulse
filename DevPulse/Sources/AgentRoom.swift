import Foundation

// MARK: - Agent room
//
// The popover counts free memory in agent sessions, not in GB: "Room for
// about 12 more agent sessions". It also picks the one action that frees the
// most memory now, for the button under the verdict.

enum AgentRoom {
    typealias Session = PressurePlanner.AgentSessionUsage

    /// Size of a new session when no session runs now.
    static let fallbackSessionMB = 600
    /// A session is never counted as smaller than this.
    static let minSessionMB = 300
    /// The verdict says "20 or more" above this.
    static let maxCount = 20

    /// The memory one more session will probably use: the median of the
    /// sessions that run now. The median, because one session with a heavy
    /// job would make the mean too large.
    static func sessionSizeMB(_ sessions: [Session]) -> Int {
        let sizes = sessions.map(\.memoryMB).sorted()
        guard !sizes.isEmpty else { return fallbackSessionMB }
        return max(minSessionMB, sizes[sizes.count / 2])
    }

    /// RAM to keep free so that macOS does not swap more: 10% of RAM, or
    /// 15% when swap is already in use.
    static func reserveMB(totalMB: Int, swapMB: Int) -> Int {
        totalMB * (swapMB >= 1024 ? 15 : 10) / 100
    }

    static func sessionsThatFit(freeMB: Int, totalMB: Int, swapMB: Int, sessions: [Session]) -> Int {
        let room = max(0, freeMB - reserveMB(totalMB: totalMB, swapMB: swapMB))
        return room / sessionSizeMB(sessions)
    }

    static func roomText(count n: Int) -> String {
        switch n {
        case 0: return "No room for another agent session."
        case 1: return "Room for one more agent session."
        case maxCount...: return "Room for \(maxCount) or more agent sessions."
        default: return "Room for about \(n) more agent sessions."
        }
    }

    // MARK: Relief

    /// One action that frees memory, and how much.
    enum Relief: Equatable {
        case pauseJob(pids: [Int32], label: String, mb: Int)
        case endSessions([Session], mb: Int)
        case unloadModel(name: String, mb: Int)
        case suspendTabs(count: Int, mb: Int)

        var mb: Int {
            switch self {
            case .pauseJob(_, _, let mb), .endSessions(_, let mb), .unloadModel(_, let mb),
                 .suspendTabs(_, let mb): return mb
            }
        }

        /// "Pause python splat.py to free 4.1 GB"
        var title: String {
            switch self {
            case .pauseJob(_, let label, let mb):
                return "Pause \(label) to free \(formatMB(mb))"
            case .endSessions(let sessions, let mb):
                let n = sessions.count
                return "End \(n) idle agent session\(n == 1 ? "" : "s") to free \(formatMB(mb))"
            case .unloadModel(let name, let mb):
                return "Unload \(name) to free \(formatMB(mb))"
            case .suspendTabs(let n, let mb):
                return "Suspend \(n) idle tab\(n == 1 ? "" : "s") to free about \(formatMB(mb))"
            }
        }
    }

    /// Show the button only when memory is really short: macOS reports
    /// raised pressure, or there is room for fewer than 3 more sessions.
    /// Swap alone is not enough, because RAM can be free at the same time.
    static func needsRelief(pressure: MemoryPressureLevel, roomCount: Int) -> Bool {
        pressure != .normal || roomCount < 3
    }

    /// Actions under this size are not worth a button.
    static let minReliefMB = 500

    /// The action that frees the most memory. Only safe actions: a heavy
    /// agent job is paused (it can continue later), a session is ended only
    /// when it is idle (its conversation can be resumed), and an idle model
    /// is unloaded (it loads again on the next request).
    static func bestRelief(
        jobs: [AgentJob],
        sessions: [Session],
        idleModels: [(name: String, mb: Int)],
        idleTabs: (count: Int, mb: Int)? = nil,
        totalRAMMB: Int
    ) -> Relief? {
        var options: [Relief] = []
        if let t = idleTabs, t.count > 0 {
            options.append(.suspendTabs(count: t.count, mb: t.mb))
        }
        if let job = jobs.filter({ !$0.isStopped }).max(by: { $0.rssMB < $1.rssMB }) {
            options.append(.pauseJob(pids: job.treePids, label: job.label, mb: job.rssMB))
        }
        let idle = PressurePlanner.idleSessionsToEnd(
            sessions, reliefMB: PressurePlanner.minimumReliefMB(totalRAMMB: totalRAMMB))
        if !idle.isEmpty {
            options.append(.endSessions(idle, mb: idle.reduce(0) { $0 + $1.memoryMB }))
        }
        if let model = idleModels.max(by: { $0.mb < $1.mb }) {
            options.append(.unloadModel(name: model.name, mb: model.mb))
        }
        return options.filter { $0.mb >= minReliefMB }.max { $0.mb < $1.mb }
    }

    // MARK: Ending sessions

    /// The confirm dialog names each session, so you see what ends.
    static func endConfirmText(_ sessions: [Session]) -> (title: String, message: String) {
        let lines = sessions.map { s -> String in
            let where_ = s.name == nil ? "" : " (\(folder(s)))"
            return "• \(Self.title(s))\(where_): \(activity(s)), \(formatMB(s.memoryMB))"
        }
        let heading = sessions.count == 1
            ? "End the agent session \u{201C}\(Self.title(sessions[0]))\u{201D}?"
            : "End \(sessions.count) idle agent sessions?"
        var message = lines.joined(separator: "\n")
        if sessions.contains(where: { activity($0) == "working" || activity($0) == "asks you" }) {
            message += "\n\nThis session is not idle. Its current task stops."
        }
        message += "\n\nThe conversations are saved: claude --resume opens them again. Other sessions keep running."
        return (heading, message)
    }

    /// The sessions to end now, read again just before the dialog. A
    /// session that is gone is left out. With `idleOnly`, a session that
    /// started to work again is left out too.
    static func stillToEnd(_ chosen: [Session], now fresh: [Session], idleOnly: Bool) -> [Session] {
        let byPid = Dictionary(fresh.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return chosen.compactMap { byPid[$0.pid] }.filter { !idleOnly || !PressurePlanner.isBusy($0) }
    }

    // MARK: Session rows

    /// Sessions that wait for you first, then working ones, then the ones
    /// with an unknown status, then idle ones. The largest first in each.
    static func ordered(_ sessions: [Session]) -> [Session] {
        func rank(_ s: Session) -> Int {
            switch activity(s) {
            case "asks you": return 0
            case "working": return 1
            case "running": return 2
            default: return 3
            }
        }
        return sessions.sorted { a, b in
            let (ra, rb) = (rank(a), rank(b))
            if ra != rb { return ra < rb }
            return a.memoryMB != b.memoryMB ? a.memoryMB > b.memoryMB : a.pid < b.pid
        }
    }

    /// The folder of a session. getAgentSessionUsage gives "folder" or
    /// "folder, flags"; "session" is the flag text when there are no flags.
    /// The name Claude Code gave the session, or else its folder.
    static func title(_ s: Session) -> String { s.name ?? folder(s) }

    static func folder(_ s: Session) -> String {
        let parts = s.label.components(separatedBy: ", ")
        if parts.count == 2, parts[1] == "session" { return parts[0] }
        return s.label
    }

    /// "working", "asks you", "idle 3 h", or "running" when the idle time
    /// is unknown.
    static func activity(_ s: Session) -> String {
        if s.status == "waiting" { return "asks you" }
        if s.cpuPercent >= PressurePlanner.busyCPUPercent { return "working" }
        guard let idle = s.idleSec else { return "running" }
        return idle < PressurePlanner.busyIdleSec ? "working" : "idle \(PressurePlanner.idleText(idle))"
    }
}
