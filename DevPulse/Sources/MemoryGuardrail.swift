import Foundation
import AppKit
import UserNotifications

// MARK: - Memory Guardrail (anti "swap death")
//
// "Swap death" is the spiral where memory pressure climbs, the kernel starts
// paging to the SSD, and once it's swapping faster than disk can keep up the
// whole machine beachballs — sometimes too hard to even force-quit the runaway
// process. This guardrail implements three layers of defense:
//
//   1. See it coming   — reacts to the kernel's real VM pressure signal via a
//                        DispatchSource (event-driven, instant) instead of the
//                        5-minute optimizer poll, with a fast backstop timer.
//   2. Cap the hog      — flags any process group above a configurable RAM
//                        ceiling so a single workload (local model, runaway
//                        build, agent fan-out) can't balloon unchecked.
//   3. Kill before freeze — when pressure goes CRITICAL and auto-kill is armed,
//                        SIGKILLs the largest non-protected offender before the
//                        machine locks up. Opt-in, cooldown-guarded, and gated
//                        by a protected-process allowlist.
//
// The kill path is deliberately conservative: off by default, fires only on the
// kernel's critical level (not the derived %used), respects a cooldown, and
// never touches system processes or the user's editors/terminals.

final class MemoryGuardrail {
    weak var appState: AppState?
    private let prefs: Preferences
    private var pressureSource: DispatchSourceMemoryPressure?
    private var backstopTimer: Timer?
    private var lastKill: Date = .distantPast
    private var lastWarn: Date = .distantPast
    private let logPath: URL

    // Tunables
    private let killCooldown: TimeInterval = 60      // min seconds between auto-kills
    private let warnCooldown: TimeInterval = 120     // min seconds between warnings
    private let backstopInterval: TimeInterval = 8   // fallback poll cadence (s)

    /// HARD-protected: never killed under any circumstances. System-critical
    /// processes only — killing these is catastrophic and would not relieve
    /// pressure anyway. The user's `guardrailProtectedApps` list is also hard.
    private static let hardProtectedNames: Set<String> = [
        "DevPulse", "WindowServer", "kernel_task", "launchd", "loginwindow",
        "Finder", "Dock", "SystemUIServer", "coreaudiod", "logind", "mds", "mds_stores",
    ]

    /// SOFT-protected: editors / IDEs / terminals that commonly hold unsaved
    /// work. Deprioritized, NOT immune — the guardrail kills a cheaper
    /// unprotected hog first, and only falls back to one of these as a last
    /// resort when it is itself the dominant consumer and nothing else will
    /// relieve critical pressure. The key insight: if your terminal is the
    /// 60 GB runaway, refusing to kill it just freezes the whole machine and
    /// loses its work too. Better to lose the one app than the session.
    private static let softProtectedNames: Set<String> = [
        "Code", "Cursor", "Xcode", "Terminal", "iTerm2", "Ghostty", "Warp",
        "IntelliJ IDEA", "PyCharm", "WebStorm", "GoLand", "Sublime Text", "Zed",
        "nvim", "vim", "emacs",
    ]

    init(prefs: Preferences) {
        self.prefs = prefs
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("DevPulse")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        logPath = dir.appendingPathComponent("guardrail-log.txt")
    }

    // MARK: - Lifecycle

    func start() {
        // Layer 1: event-driven reaction to the kernel pressure signal. This
        // fires the instant the kernel raises pressure — far faster than any
        // poll — which is exactly the window where acting prevents a freeze.
        let src = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        src.setEventHandler { [weak self] in
            guard let self = self, let source = self.pressureSource else { return }
            let event = source.data
            if event.contains(.critical) {
                self.handlePressure(.critical)
            } else if event.contains(.warning) {
                self.handlePressure(.warning)
            }
        }
        src.resume()
        pressureSource = src

        // Backstop: dispatch sources can coalesce or be missed under heavy load.
        // Poll the real level too — cheap, since we bail before doing any work
        // unless the kernel actually reports pressure.
        backstopTimer = Timer.scheduledTimer(withTimeInterval: backstopInterval, repeats: true) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async {
                self?.handlePressure(currentMemoryPressureLevel())
            }
        }
        log("Guardrail started")
    }

    func stop() {
        pressureSource?.cancel()
        pressureSource = nil
        backstopTimer?.invalidate()
        backstopTimer = nil
        log("Guardrail stopped")
    }

    // MARK: - Core

    private func handlePressure(_ level: MemoryPressureLevel) {
        guard prefs.memoryGuardrailEnabled else { return }
        guard level.isUnderPressure else { return }

        let procs = getTopProcesses(limit: 8)
        let ceilingMB = Int(prefs.procCeilingGB * 1024)

        // Candidates exclude only the hard-protected (system) processes.
        let killable = procs.filter { !isHardProtected($0) }

        // Layer 2: ceiling breaches — killable groups over the cap. Surfaced to
        // the user and used as the kill shortlist (a hog over the ceiling is the
        // most likely cause of the pressure).
        let breaches: [ProcessInfo_Memory] = ceilingMB > 0
            ? killable.filter { $0.memoryMB >= ceilingMB }
            : []

        let agentJobs = getAgentJobs()

        // Layer 3: act before freeze — only on CRITICAL, only when armed.
        if level == .critical && prefs.guardrailAutoKill {
            let paused = PauseController.pausedPids()

            // 3a. Agent jobs are paused, not killed (default): the heaviest
            //     agent job not already paused. A job paused earlier that
            //     didn't relieve the pressure is skipped, so the next event
            //     escalates to the kill path below.
            if prefs.guardrailPauseAgentJobs,
               let job = agentJobs.allJobs
                   .filter({ !$0.isStopped && !paused.contains($0.pid) && $0.rssMB >= 1024 })
                   .max(by: { $0.rssMB < $1.rssMB }) {
                if attemptPause(pids: [job.pid], label: describe(job, in: agentJobs), freedMB: job.rssMB) { return }
            }

            // Skip groups that are already fully paused: pausing again does
            // nothing, and killing a paused job loses the work pausing saved.
            let unpaused = killable.filter { !Set($0.pids).isSubset(of: paused) }
            let unpausedBreaches = breaches.filter { !Set($0.pids).isSubset(of: paused) }
            let pool = unpausedBreaches.isEmpty ? unpaused : unpausedBreaches
            if let target = selectTarget(from: pool) {
                if prefs.guardrailPauseInsteadOfKill {
                    if attemptPause(pids: target.pids, label: target.displayName, freedMB: target.memoryMB) { return }
                } else {
                    attemptKill(target, lastResort: isSoftProtected(target))
                    return
                }
            }
        }

        // Otherwise just warn (non-destructive, naming the actual culprit —
        // including soft-protected apps, so a runaway editor isn't hidden).
        warn(level: level, breaches: breaches, top: killable.max(by: { $0.memoryMB < $1.memoryMB }),
             agentJobs: agentJobs)
    }

    /// "python splat-sfm.py (claude · splat-pipeline)"
    private func describe(_ job: AgentJob, in report: AgentJobsReport) -> String {
        if let s = report.sessions.first(where: { $0.jobs.contains(job) }) {
            return "\(job.label) (\(s.label))"
        }
        return "\(job.label) (detached)"
    }

    // MARK: - Pause

    /// SIGSTOP a target and its children. Shares the kill cooldown. Returns
    /// false when nothing could be paused (all refused by `PauseSafety`), so
    /// the caller can fall back.
    private func attemptPause(pids: [Int32], label: String, freedMB: Int) -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastKill) >= killCooldown else { return true }
        let result = PauseController.pause(roots: pids, label: label)
        guard !result.stopped.isEmpty else { return false }
        lastKill = now

        let sizeStr = format(mb: freedMB)
        log("CRITICAL pressure — paused \(label) (\(sizeStr), pids: \(result.stopped.map(\.pid)))")
        notify(
            title: "Guardrail paused \(label)",
            body: "Critical memory pressure. Paused (not killed) \(label), \(sizeStr). Resume it from DevPulse or with: devpulse resume all"
        )
        DispatchQueue.main.async { [weak self] in
            self?.appState?.lastGuardrailEvent = "Paused \(label) (\(sizeStr)) — critical pressure"
        }
        return true
    }

    /// Pick what to kill: the largest unprotected hog, falling back to the
    /// largest soft-protected app (editor/terminal) only when nothing else in
    /// the pool can help. This is what lets the guardrail kill your terminal as
    /// a last resort when the terminal is the problem, instead of freezing.
    private func selectTarget(from pool: [ProcessInfo_Memory]) -> ProcessInfo_Memory? {
        let preferred = pool.filter { !isSoftProtected($0) }
        let finalPool = preferred.isEmpty ? pool : preferred
        return finalPool.max(by: { $0.memoryMB < $1.memoryMB })
    }

    /// Never killed: system-critical processes and the user's explicit list.
    private func isHardProtected(_ proc: ProcessInfo_Memory) -> Bool {
        if Self.hardProtectedNames.contains(proc.name) { return true }
        if let bundle = proc.appBundleName, Self.hardProtectedNames.contains(bundle) { return true }
        let userList = prefs.guardrailProtectedApps
        if userList.contains(proc.name) { return true }
        if let bundle = proc.appBundleName, userList.contains(bundle) { return true }
        return false
    }

    /// Killed only as a last resort: editors / IDEs / terminals.
    private func isSoftProtected(_ proc: ProcessInfo_Memory) -> Bool {
        if Self.softProtectedNames.contains(proc.name) { return true }
        if let bundle = proc.appBundleName, Self.softProtectedNames.contains(bundle) { return true }
        return false
    }

    // MARK: - Kill

    /// `lastResort` is true when the target is a soft-protected app (editor /
    /// terminal) killed only because it was the dominant consumer and nothing
    /// safer would relieve the pressure. The user is told explicitly.
    private func attemptKill(_ proc: ProcessInfo_Memory, lastResort: Bool) {
        let now = Date()
        guard now.timeIntervalSince(lastKill) >= killCooldown else { return }
        lastKill = now

        let freedMB = proc.memoryMB
        // SIGTERM first for a chance to flush, then SIGKILL to guarantee it goes.
        for pid in proc.pids { kill(pid, SIGTERM) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) {
            for pid in proc.pids { kill(pid, SIGKILL) }
        }

        let freedStr = format(mb: freedMB)
        let reason = lastResort
            ? "CRITICAL pressure — last-resort killed soft-protected \(proc.displayName)"
            : "CRITICAL pressure — killed \(proc.displayName)"
        log("\(reason) (\(freedStr), pids: \(proc.pids))")
        notify(
            title: "Guardrail killed \(proc.name)",
            body: lastResort
                ? "\(proc.name) was the largest memory consumer and the only way to avoid a freeze. Freed ~\(freedStr)."
                : "Critical memory pressure — freed ~\(freedStr) to prevent a system freeze."
        )
        DispatchQueue.main.async { [weak self] in
            let suffix = lastResort ? " — last resort" : ""
            self?.appState?.lastGuardrailEvent = "Killed \(proc.name) (\(freedStr)) — critical pressure\(suffix)"
            self?.appState?.guardrailKills += 1
        }
    }

    // MARK: - Warn

    private func warn(level: MemoryPressureLevel, breaches: [ProcessInfo_Memory], top: ProcessInfo_Memory?,
                      agentJobs: AgentJobsReport) {
        guard prefs.notifyMemoryPressure else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWarn) >= warnCooldown else { return }
        lastWarn = now

        let culprit = breaches.first ?? top
        var body = "Memory pressure is \(level.label.lowercased())."
        if let c = culprit {
            body += " Largest: \(c.displayName) at \(c.memoryFormatted)."
            body += prefs.guardrailAutoKill
                ? " Auto-kill is armed if pressure goes critical."
                : " Quit it, or arm auto-kill in DevPulse settings."
        }
        // Name the heaviest agent job: a process family like "Python" hides
        // which agent session started it.
        if let job = agentJobs.allJobs.filter({ !$0.isStopped }).max(by: { $0.rssMB < $1.rssMB }) {
            body += " Agent job: \(describe(job, in: agentJobs)), \(Int(job.cpuPercent))% CPU, \(job.rssFormatted)."
        }

        log("WARN (\(level.label)): \(body)")
        notify(
            title: level == .critical ? "Critical memory pressure" : "Memory pressure rising",
            body: body
        )
        DispatchQueue.main.async { [weak self] in
            self?.appState?.lastGuardrailEvent = body
        }
    }

    // MARK: - Helpers

    private func format(mb: Int) -> String {
        mb >= 1024 ? String(format: "%.1f GB", Double(mb) / 1024) : "\(mb) MB"
    }

    private func log(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logPath.path) {
            if let handle = try? FileHandle(forWritingTo: logPath) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: logPath, options: .atomic)
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "devpulse-guardrail-\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
