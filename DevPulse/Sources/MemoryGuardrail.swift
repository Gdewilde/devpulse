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
//   3. Ask before kill  — when pressure goes CRITICAL and the guardrail is
//                        armed, PressurePlanner finds the cause (a bloated
//                        system daemon, or an app big enough to matter) and
//                        DevPulse ASKS. It never kills without a yes. Agent
//                        jobs are still paused automatically: a pause keeps
//                        the work. They continue by themselves when the
//                        pressure is normal again (AutoResume).
//   4. See leaks early  — samples memory every 5 minutes and flags a process
//                        that keeps growing, hours before it causes pressure.

final class MemoryGuardrail {
    weak var appState: AppState?
    private let prefs: Preferences
    private var pressureSource: DispatchSourceMemoryPressure?
    private var backstopTimer: Timer?
    private var trendTimer: Timer?
    private var lastKill: Date = .distantPast
    private var lastWarn: Date = .distantPast

    /// All state changes run on this queue: the pressure source and the
    /// timers would otherwise race on `lastKill`, `snoozed` and `trend`.
    private let workQueue = DispatchQueue(label: "devpulse.guardrail", qos: .userInitiated)
    /// Process names the user said "Not Now" to, until the given date.
    private var snoozed: [String: Date] = [:]
    private var trend = MemoryTrend()
    private var autoResume = AutoResume()
    private var lastLeakNotice: [String: Date] = [:]

    // Tunables
    private let killCooldown: TimeInterval = 60      // min seconds between actions or prompts
    private let snoozeAfterNo: TimeInterval = 1800   // "Not Now" keeps a target quiet this long
    /// No answer is not a "no": the user may be away, and the problem grows.
    /// Ask again soon.
    private let snoozeAfterTimeout: TimeInterval = 180
    private let trendInterval: TimeInterval = 300    // leak sampling cadence (s)
    private let leakNoticeCooldown: TimeInterval = 6 * 3600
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
    }

    // MARK: - Lifecycle

    func start() {
        // Layer 1: event-driven reaction to the kernel pressure signal. This
        // fires the instant the kernel raises pressure — far faster than any
        // poll — which is exactly the window where acting prevents a freeze.
        let src = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: workQueue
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
            self?.workQueue.async {
                self?.handlePressure(currentMemoryPressureLevel())
            }
        }

        // Layer 4: leak detection, independent of pressure.
        trendTimer = Timer.scheduledTimer(withTimeInterval: trendInterval, repeats: true) { [weak self] _ in
            self?.workQueue.async { self?.sampleTrend() }
        }
        workQueue.async { [weak self] in self?.sampleTrend() }
        log("Guardrail started")
    }

    func stop() {
        pressureSource?.cancel()
        pressureSource = nil
        backstopTimer?.invalidate()
        backstopTimer = nil
        trendTimer?.invalidate()
        trendTimer = nil
        log("Guardrail stopped")
    }

    // MARK: - Core

    private func handlePressure(_ kernelLevel: MemoryPressureLevel) {
        guard prefs.memoryGuardrailEnabled else { return }
        // Swap that cannot grow is critical, whatever the kernel says:
        // the kernel can still say "warning" with swap and disk almost full,
        // just before macOS shows its "out of application memory" dialog.
        let level: MemoryPressureLevel = swapRoomIsLow() ? .critical : kernelLevel
        resumeWhenNormal(isNormal: !level.isUnderPressure)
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
        // Pauses are automatic (reversible). Kills are only ever offered.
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
            if prefs.guardrailPauseInsteadOfKill, let target = selectTarget(from: pool) {
                if attemptPause(pids: target.pids, label: target.displayName, freedMB: target.memoryMB) { return }
            }

            let notPaused = procs.filter { !Set($0.pids).isSubset(of: paused) }
            if offerRelief(procs: notPaused, ceilingMB: ceilingMB) { return }
        }

        // Otherwise just warn (non-destructive, naming the actual culprit —
        // including soft-protected apps, so a runaway editor isn't hidden).
        warn(level: level, breaches: breaches, top: killable.max(by: { $0.memoryMB < $1.memoryMB }),
             agentJobs: agentJobs)
    }

    /// "python scene-sfm.py (claude · scene-pipeline)"
    private func describe(_ job: AgentJob, in report: AgentJobsReport) -> String {
        if let s = report.sessions.first(where: { $0.jobs.contains(job) }) {
            return "\(job.label) (\(s.label))"
        }
        return "\(job.label) (detached)"
    }

    // MARK: - Resume

    /// Resume the jobs that the guardrail paused, one at a time, when pressure
    /// stays normal. Send one notice for a job that stays paused.
    private func resumeWhenNormal(isNormal: Bool, now: Date = Date()) {
        autoResume.note(isNormal: isNormal, now: now)
        let paused = PauseController.guardrailPauses()
        guard !paused.isEmpty else { return }

        if prefs.guardrailAutoResume {
            let stats = MemoryStats.current()
            let reserve = AgentRoom.reserveMB(totalMB: totalRAMMB, swapMB: Int(stats.swapUsedMB))
            if let p = autoResume.next(paused, freeMB: Int(stats.freeGB * 1024), reserveMB: reserve, now: now) {
                let resumed = PauseController.resume(guardrailPause: p.id)
                autoResume.didResume(p, now: now)
                guard !resumed.isEmpty else { return }
                let minutes = max(1, Int(now.timeIntervalSince(p.pausedAt) / 60))
                log("Resumed \(p.label) after \(minutes) min: memory pressure is normal (pids: \(resumed.map(\.pid)))")
                DispatchQueue.main.async { [weak self] in self?.appState?.lastGuardrailEvent = "Resumed \(p.label)" }
                return
            }
        }
        for p in autoResume.dueNotices(paused, now: now) {
            log("Still paused after 30 min: \(p.label) (\(format(mb: p.mb)))")
            notify(title: "Still paused: \(p.label)",
                   body: "The guardrail paused it more than 30 minutes ago. Resume it from DevPulse or with: devpulse resume all")
        }
    }

    // MARK: - Pause

    /// SIGSTOP a target and its children. Shares the kill cooldown. Returns
    /// false when nothing could be paused (all refused by `PauseSafety`), so
    /// the caller can fall back.
    private func attemptPause(pids: [Int32], label: String, freedMB: Int) -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastKill) >= killCooldown else { return true }
        let result = PauseController.pause(roots: pids, label: label, guardrailMB: freedMB)
        guard !result.stopped.isEmpty else { return false }
        lastKill = now
        OffenderLog.shared.record(name: label, kind: "paused", mb: freedMB)

        let sizeStr = format(mb: freedMB)
        log("CRITICAL pressure — paused \(label) (\(sizeStr), pids: \(result.stopped.map(\.pid)))")
        notify(
            title: "Guardrail paused \(label)",
            body: "Critical memory pressure. Paused (not killed) \(label), \(sizeStr). "
                + (prefs.guardrailAutoResume
                    ? "It continues when memory is normal again. To resume it now: devpulse resume all"
                    : "Resume it from DevPulse or with: devpulse resume all")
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

    // MARK: - Ask, then act

    private func candidate(for proc: ProcessInfo_Memory) -> PressurePlanner.Candidate {
        PressurePlanner.Candidate(
            name: proc.name,
            displayName: proc.displayName,
            memoryMB: proc.memoryMB,
            pids: proc.pids,
            appBundleName: proc.appBundleName,
            canSignal: canSignal(proc.pids),
            hardProtected: isHardProtected(proc),
            softProtected: isSoftProtected(proc)
        )
    }

    /// Replace each known daemon's RSS with its real footprint from `top`,
    /// and add the daemon when it is not in the top list at all.
    private func withDaemonFootprints(_ candidates: [PressurePlanner.Candidate]) -> [PressurePlanner.Candidate] {
        var out = candidates
        for (name, mb) in daemonFootprintsMB() {
            if let i = out.firstIndex(where: { $0.name == name }) {
                let c = out[i]
                out[i] = .init(name: c.name, displayName: c.displayName, memoryMB: max(c.memoryMB, mb),
                               pids: c.pids, appBundleName: c.appBundleName, canSignal: c.canSignal,
                               hardProtected: c.hardProtected, softProtected: c.softProtected)
            } else {
                out.append(.init(name: name, displayName: name, memoryMB: mb, pids: [],
                                 appBundleName: nil, canSignal: false, hardProtected: false, softProtected: false))
            }
        }
        return out
    }

    /// Ask the user what to do at critical pressure. Returns false when the
    /// planner found nothing that would help, so the caller warns instead.
    /// Runs on `workQueue`.
    private func offerRelief(procs: [ProcessInfo_Memory], ceilingMB: Int) -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastKill) >= killCooldown else { return true }
        guard !UserPrompt.shared.isShowing else { return true }
        snoozed = snoozed.filter { $0.value > now }

        let totalMB = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
        // An agent CLI group ("Claude CLI") is never offered whole: only its
        // idle sessions, named one by one.
        var candidates = withDaemonFootprints(procs.map(candidate(for:)))
        if candidates.contains(where: { PressurePlanner.agentKind(forGroup: $0.name) != nil }) {
            candidates = PressurePlanner.replacingAgentGroups(
                candidates, sessions: getAgentSessionUsage(), totalRAMMB: totalMB)
        }
        var plan = PressurePlanner.plan(
            candidates: candidates,
            totalRAMMB: totalMB,
            ceilingMB: ceilingMB,
            snoozed: Set(snoozed.keys)
        )
        guard !plan.isEmpty else { return false }
        // A rule restarts its daemon without a prompt. When the rule is in
        // its cooldown, the daemon leaves the plan and the prompt offers
        // the other items: critical pressure must never get no answer.
        for rec in plan {
            guard case .restartDaemon(let name, let mb) = rec else { continue }
            switch runStandingRestart(name: name, memoryMB: mb, reason: "Critical memory pressure.") {
            case .ran:
                lastKill = now
                return true
            case .cooldown:
                plan.removeAll { if case .restartDaemon(let n, _) = $0 { return n == name }; return false }
            case .noRule:
                break
            }
        }
        guard !plan.isEmpty else { return false }
        lastKill = now

        var lines: [String] = []
        if let s = swapSummary(onlyWhenLow: false) { lines.append(s) }
        var buttons: [String] = []
        for rec in plan {
            switch rec {
            case .restartDaemon(let name, let mb):
                let what = PressurePlanner.daemonRemedies[name]?.what ?? ""
                lines.append("\(name) uses \(format(mb: mb)). \(what) DevPulse cannot stop it, but a restart frees this memory\(DaemonRestartHelper.isInstalled ? "" : ": macOS asks for your password"). launchd starts \(name) again within a minute. Terminals and Claude sessions keep running.")
                buttons.append("Restart \(name)")
            case .kill(let c, _) where !c.agentSessions.isEmpty:
                let kind = PressurePlanner.agentTitle(c.agentSessions[0].kind)
                var line = "\(c.displayName) use \(format(mb: c.memoryMB)) together:"
                for s in c.agentSessions {
                    let idle = s.idleSec.map { ", idle \(PressurePlanner.idleText($0))" } ?? ""
                    line += "\n• \(s.label) (\(format(mb: s.memoryMB))\(idle))"
                }
                line += "\nEnd stops only these sessions, and any job they still run. Their conversations are saved: claude --resume opens them again."
                line += " The other \(c.agentSessionsKept) \(kind) session\(c.agentSessionsKept == 1 ? "" : "s") keep running. DevPulse never offers a session that worked in the last 10 minutes."
                lines.append(line)
                buttons.append("End \(c.displayName)")
            case .kill(let c, let lastResort):
                var line = "\(c.displayName) uses \(format(mb: c.memoryMB))."
                if lastResort { line += " It is an editor or terminal and can hold unsaved work." }
                if c.appBundleName != nil {
                    line += " Quit closes it the normal way first, so it can save its state."
                    buttons.append("Quit \(c.name)")
                } else {
                    line += " Kill ends it. Unsaved work in it is lost."
                    buttons.append("Kill \(c.name)")
                }
                lines.append(line)
            }
        }
        if !plan.contains(where: { if case .kill = $0 { return true }; return false }) {
            lines.append("No app is large enough that closing it would help.")
        }
        lines.append("If you do not answer in 2 minutes, DevPulse does nothing and asks again in \(Int(snoozeAfterTimeout / 60)) minutes.")
        buttons.append("Not Now")

        let names = plan.map { rec -> String in
            switch rec {
            case .restartDaemon(let name, _): return name
            case .kill(let c, _): return c.name
            }
        }
        log("CRITICAL pressure — asked: \(buttons.dropLast().joined(separator: " / "))")
        notify(title: "Critical memory pressure", body: "DevPulse needs your answer before it acts.")

        UserPrompt.shared.ask(
            title: "Critical memory pressure",
            message: lines.joined(separator: "\n\n"),
            buttons: buttons
        ) { [weak self] choice in
            self?.workQueue.async {
                guard let self = self else { return }
                guard let i = choice, i < plan.count else {
                    if choice != nil {
                        for case .restartDaemon(let name, _) in plan {
                            StandingRules.shared.recordAnswer(key: RuleKey.restart(name), yes: false)
                        }
                    }
                    self.snooze(names, answered: choice != nil)
                    return
                }
                if case .restartDaemon(let name, _) = plan[i] {
                    StandingRules.shared.recordAnswer(key: RuleKey.restart(name), yes: true)
                }
                // Off the work queue: a quit waits up to 10 s, a restart
                // waits for the password dialog.
                DispatchQueue.global(qos: .userInitiated).async { self.perform(plan[i]) }
            }
        }
        return true
    }

    /// Carry out what the user chose. Blocks: runs on a global queue.
    private func perform(_ rec: PressurePlanner.Recommendation) {
        switch rec {
        case .restartDaemon(let name, let mb):
            let ok = restartSystemDaemon(name)
            if ok { OffenderLog.shared.record(name: name, kind: "restarted", mb: mb) }
            let msg = ok
                ? "Restarted \(name) (was \(format(mb: mb)))"
                : "Did not restart \(name) (cancelled or failed)"
            log("User chose restart — \(msg)")
            DispatchQueue.main.async { [weak self] in self?.appState?.lastGuardrailEvent = msg }

        case .kill(let c, let lastResort):
            if let bundle = c.appBundleName {
                quitAppThenKill(bundleName: bundle, pids: c.pids)
            } else {
                terminateThenKill(c.pids)
            }
            let freedStr = format(mb: c.memoryMB)
            let suffix = lastResort ? " (last resort)" : ""
            log("User chose kill — ended \(c.displayName)\(suffix) (\(freedStr), pids: \(c.pids))")
            DispatchQueue.main.async { [weak self] in
                self?.appState?.lastGuardrailEvent = "Closed \(c.name) (\(freedStr)) — you approved it"
                self?.appState?.guardrailKills += 1
            }
        }
    }

    // MARK: - Leak detection

    /// Runs on `workQueue` every `trendInterval`.
    private func sampleTrend() {
        guard prefs.memoryGuardrailEnabled else { return }
        let now = Date()
        let t = now.timeIntervalSince1970
        let procs = getTopProcesses(limit: 15)
        let footprints = daemonFootprintsMB()
        if let mb = footprints["fseventsd"] { ChurnWatch.shared.noteFseventsd(mb: mb) }
        ReplayKitWatch.shared.sample(rows: readPSTable(), now: now)
        for p in procs where footprints[p.name] == nil { trend.record(name: p.name, mb: p.memoryMB, at: t) }
        for (name, mb) in footprints { trend.record(name: name, mb: mb, at: t) }
        trend.prune(now: t)
        snoozed = snoozed.filter { $0.value > now }

        var leakingDaemon: (name: String, text: String)?
        for leak in trend.leaks(now: t) {
            if let last = lastLeakNotice[leak.name], now.timeIntervalSince(last) < leakNoticeCooldown { continue }
            lastLeakNotice[leak.name] = now
            let text = "\(leak.name) uses \(format(mb: leak.currentMB)) and grows about \(format(mb: leak.mbPerHour)) per hour."
            log("LEAK: \(text)")
            OffenderLog.shared.record(name: leak.name, kind: "leak", mb: leak.currentMB)
            if let c = ChurnWatch.shared.causeLine(for: leak.name) { log("CAUSE \(leak.name): \(c)") }
            DispatchQueue.main.async { [weak self] in self?.appState?.lastGuardrailEvent = "Leak: \(text)" }

            if PressurePlanner.daemonRemedies[leak.name] != nil {
                if leakingDaemon == nil { leakingDaemon = (leak.name, text) }
            } else {
                notify(title: "\(leak.name) keeps growing", body: "\(text) Restart it when you can.")
            }
        }

        // A known daemon far over its normal size is the cause of the
        // pressure to come. Ask now, at any pressure level.
        // fseventsd can stay at 10 GB or more without growing, so
        // leak detection alone does not find it.
        let daemons = footprints.map { name, mb in
            PressurePlanner.Candidate(name: name, displayName: name, memoryMB: mb, pids: [], appBundleName: nil,
                                      canSignal: false, hardProtected: false, softProtected: false)
        }
        for d in daemons {
            if let r = PressurePlanner.daemonRemedies[d.name], d.memoryMB >= r.thresholdMB {
                OffenderLog.shared.record(name: d.name, kind: "overLimit", mb: d.memoryMB)
            }
        }
        announceRepeatOffenders()
        if let d = PressurePlanner.bloatedDaemon(in: daemons, snoozed: Set(snoozed.keys)) {
            let normal = PressurePlanner.daemonRemedies[d.name].map { format(mb: $0.thresholdMB) } ?? ""
            let text = leakingDaemon?.name == d.name
                ? leakingDaemon!.text
                : "\(d.name) uses \(format(mb: d.memoryMB)). Normally it uses less than \(normal)."
            askDaemonRestart(name: d.name, memoryMB: d.memoryMB, title: "\(d.name) uses \(format(mb: d.memoryMB))", text: text)
        } else if let leak = leakingDaemon, snoozed[leak.name] == nil {
            askDaemonRestart(name: leak.name, memoryMB: footprints[leak.name] ?? 0,
                             title: "\(leak.name) is leaking memory", text: leak.text)
        }
    }

    /// One combined notification for the processes that keep causing
    /// trouble. Each name is in it at most once a day.
    private func announceRepeatOffenders() {
        let names = OffenderLog.shared.newRepeatNotices().filter { $0 != "Disk" }
        guard !names.isEmpty else { return }
        let all = OffenderLog.shared.repeatOffenders()
        let parts = names.compactMap { n in all.first { $0.name == n }.map { "\(n) \($0.episodes)×" } }
        let body = "In \(OffenderRules.repeatDays) days: \(parts.joined(separator: ", ")). See the usual fix with: devpulse offenders"
        log("REPEAT: \(body)")
        notify(title: "Repeat memory offenders", body: body)
    }

    /// Ask to restart a bloated daemon. Runs on `workQueue`.
    private func askDaemonRestart(name: String, memoryMB: Int, title: String, text: String) {
        // With a rule, no prompt: the rule ran, or it ran in the last 30 minutes.
        if runStandingRestart(name: name, memoryMB: memoryMB, reason: text) != .noRule { return }
        guard !UserPrompt.shared.isShowing else { return }
        let key = RuleKey.restart(name)
        let offerAlways = StandingRules.shared.shouldOfferAlways(key: key)
        let what = PressurePlanner.daemonRemedies[name]?.what ?? ""
        var parts = [text, what]
        if let s = swapSummary(onlyWhenLow: true) { parts.append(s) }
        if let r = OffenderLog.shared.repeatLine(for: name) { parts.append(r) }
        if let c = ChurnWatch.shared.causeLine(for: name) { parts.append(c) }
        parts.append("A restart frees this memory before it causes swap and app kills.\(DaemonRestartHelper.isInstalled ? "" : " macOS asks for your password.") launchd starts \(name) again within a minute. Terminals and Claude sessions keep running.")
        if offerAlways { parts.append(alwaysText(name: name)) }
        parts.append("If you do not answer in 2 minutes, DevPulse asks again in \(Int(snoozeAfterTimeout / 60)) minutes.")
        log("Asked: restart \(name) (\(format(mb: memoryMB)))")
        notify(title: title, body: "DevPulse needs your answer before it acts.")

        var buttons = ["Restart \(name)"]
        if offerAlways { buttons.append("Always restart \(name)") }
        buttons.append("Not Now")
        UserPrompt.shared.ask(
            title: title,
            message: parts.joined(separator: "\n\n"),
            buttons: buttons
        ) { [weak self] choice in
            self?.workQueue.async {
                guard let self = self else { return }
                let always = offerAlways && choice == 1
                guard choice == 0 || always else {
                    if choice != nil { StandingRules.shared.recordAnswer(key: key, yes: false) }
                    self.snooze([name], answered: choice != nil)
                    return
                }
                StandingRules.shared.recordAnswer(key: key, yes: true)
                DispatchQueue.global(qos: .userInitiated).async {
                    if always { self.makeRestartRule(name: name) }
                    self.perform(.restartDaemon(name: name, memoryMB: memoryMB))
                }
            }
        }
    }

    // MARK: - Standing rules

    private func alwaysText(name: String) -> String {
        var s = "You chose to restart \(name) the last \(StandingRuleLogic.yesInARow) times. With \"Always\", DevPulse restarts it without asking and sends you a notice."
        if !DaemonRestartHelper.isInstalled {
            s += " macOS asks for your password once, to install the restart helper."
        }
        return s
    }

    /// Install the restart helper when needed, then keep the rule. Blocks.
    private func makeRestartRule(name: String) {
        if !DaemonRestartHelper.isInstalled && !DaemonRestartHelper.install() {
            log("RULE not added: the restart helper was not installed")
            notify(title: "DevPulse did not add the rule",
                   body: "The restart helper was not installed, so DevPulse still asks before it restarts \(name).")
            return
        }
        StandingRules.shared.add(key: RuleKey.restart(name), label: "Restart \(name) when it is too large")
    }

    enum RuleRun { case ran, cooldown, noRule }

    /// Restart `name` without a prompt when the user made a rule for it.
    /// Runs on `workQueue`.
    private func runStandingRestart(name: String, memoryMB: Int, reason: String) -> RuleRun {
        let key = RuleKey.restart(name)
        guard StandingRules.shared.hasRule(key), DaemonRestartHelper.isInstalled,
              !StandingRules.shared.failedRecently(key) else { return .noRule }
        guard StandingRules.shared.claimRun(key: key) != nil else { return .cooldown }
        log("RULE: restart \(name) (\(format(mb: memoryMB))) without a prompt — \(reason)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            // Never a password dialog here: nobody asked for this action now.
            let ok = DaemonRestartHelper.restartWithoutPassword(name)
            if ok {
                OffenderLog.shared.record(name: name, kind: "restarted", mb: memoryMB)
            } else {
                // For 30 minutes the rule steps aside: the next check prompts.
                StandingRules.shared.markFailed(key: key)
            }
            let msg = ok ? "Restarted \(name) (was \(self.format(mb: memoryMB))) by your rule"
                         : "Your rule could not restart \(name)"
            self.log("RULE result — \(msg)")
            let cause = ChurnWatch.shared.causeLine(for: name).map { " " + $0 } ?? ""
            self.log("RULE cause —\(cause)")
            self.notify(title: msg, body: "\(reason) Stop this rule with: devpulse rules --remove \(name)")
            DispatchQueue.main.async { self.appState?.lastGuardrailEvent = msg }
        }
        return .ran
    }

    /// After "Not Now", stay quiet about these names for 30 minutes. After no
    /// answer, ask again in a few minutes and say so. Runs on `workQueue`.
    private func snooze(_ names: [String], answered: Bool) {
        let until = Date().addingTimeInterval(answered ? snoozeAfterNo : snoozeAfterTimeout)
        for n in names { snoozed[n] = until }
        if answered {
            log("User chose Not Now — did nothing")
        } else {
            let minutes = Int(snoozeAfterTimeout / 60)
            log("No answer — did nothing, asks again in \(minutes) minutes")
            notify(title: "DevPulse got no answer",
                   body: "Memory is still low. DevPulse asks again in \(minutes) minutes.")
        }
    }

    // MARK: - Swap room

    private var totalRAMMB: Int { Int(ProcessInfo.processInfo.physicalMemory / 1_048_576) }

    /// Swap is nearly full and the disk has too little room to grow it.
    private func swapRoomIsLow() -> Bool {
        let swap = MemoryStats.getSwapUsage()
        guard let disk = swapDiskFreeMB() else { return false }
        return PressurePlanner.swapRoomIsLow(swapUsedMB: Int(swap.used), swapTotalMB: Int(swap.total),
                                             diskFreeMB: disk, totalRAMMB: totalRAMMB)
    }

    /// "Swap: 64.8 of 66.5 GB used. The disk has only 8.3 GB free ..."
    private func swapSummary(onlyWhenLow: Bool) -> String? {
        let swap = MemoryStats.getSwapUsage()
        let disk = swapDiskFreeMB()
        let low = disk.map {
            PressurePlanner.swapRoomIsLow(swapUsedMB: Int(swap.used), swapTotalMB: Int(swap.total),
                                          diskFreeMB: $0, totalRAMMB: totalRAMMB)
        } ?? false
        if onlyWhenLow && !low { return nil }
        guard swap.used >= 1024 else { return nil }
        var s = String(format: "Swap: %.1f of %.1f GB used.", swap.used / 1024, swap.total / 1024)
        if low, let disk {
            s += " The disk has only \(format(mb: disk)) free, and macOS needs free disk space to grow swap. Free some disk space too."
        }
        return s
    }

    // MARK: - Warn

    private func warn(level: MemoryPressureLevel, breaches: [ProcessInfo_Memory], top: ProcessInfo_Memory?,
                      agentJobs: AgentJobsReport) {
        guard prefs.notifyMemoryPressure else { return }
        let now = Date()
        guard now.timeIntervalSince(lastWarn) >= warnCooldown else { return }
        lastWarn = now

        let culprit = breaches.first ?? top
        if let c = culprit { OffenderLog.shared.record(name: c.displayName, kind: "largest", mb: c.memoryMB) }
        var body = "Memory pressure is \(level.label.lowercased())."
        if let c = culprit {
            body += " Largest: \(c.displayName) at \(c.memoryFormatted)."
            body += prefs.guardrailAutoKill
                ? " DevPulse will ask before it kills anything if pressure goes critical."
                : " Quit it, or let DevPulse offer help in its settings."
        }
        if let s = swapSummary(onlyWhenLow: true) { body += " " + s }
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

    private func log(_ message: String) { appendGuardrailLog(message) }

    private func notify(title: String, body: String) { notifyUser(title: title, body: body) }
}

private let guardrailLogLock = NSLock()

/// Append a line to ~/Library/Application Support/DevPulse/guardrail-log.txt.
/// Shared by the memory guardrail and the disk watch.
func appendGuardrailLog(_ message: String) {
    // Tests must not write to the real log.
    let env = ProcessInfo.processInfo.environment
    if env["DEVPULSE_NO_LOG"] != nil || env["XCTestConfigurationFilePath"] != nil { return }
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        .appendingPathComponent("DevPulse")
    let logPath = dir.appendingPathComponent("guardrail-log.txt")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    guard let data = "[\(timestamp)] \(message)\n".data(using: .utf8) else { return }
    guardrailLogLock.lock()
    defer { guardrailLogLock.unlock() }
    if let handle = try? FileHandle(forWritingTo: logPath) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: logPath, options: .atomic)
    }
}

func notifyUser(title: String, body: String) {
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
