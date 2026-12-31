import Foundation

// MARK: - CLI: jobs, pause, resume, budget
//
// Verbs for the agent era: see which agent session started the job that is
// eating the Mac, pause it without losing its work, and give agents an
// admission check to call before they start something heavy.

extension CLI {

    // MARK: jobs

    static func runJobs(json: Bool) -> Int32 {
        let report = getAgentJobs()

        if json {
            func jobJSON(_ j: AgentJob) -> [String: Any] {
                [
                    "pid": j.pid,
                    "name": j.name,
                    "label": j.label,
                    "cpuPercent": j.cpuPercent,
                    "rssMB": j.rssMB,
                    "elapsedSec": j.elapsedSec,
                    "attribution": j.attribution.rawValue,
                    "paused": j.isStopped,
                    "treePids": j.treePids,
                ]
            }
            printJSON([
                "sessionCount": report.sessionCount,
                "sessions": report.sessions.map { s -> [String: Any] in
                    var d: [String: Any] = [
                        "pid": s.pid, "kind": s.kind, "label": s.label,
                        "jobs": s.jobs.map(jobJSON),
                    ]
                    if let cwd = s.cwd { d["cwd"] = cwd }
                    return d
                },
                "detached": report.detached.map(jobJSON),
            ])
            return 0
        }

        if report.isEmpty {
            print("no heavy agent jobs (\(report.sessionCount) agent sessions running; heavy = CPU ≥ 50% or memory ≥ 1 GB)")
            return 0
        }

        for s in report.sessions {
            print("\(s.label)  (pid \(s.pid))")
            for j in s.jobs { print(jobLine(j)) }
        }
        if !report.detached.isEmpty {
            print("detached, parent unknown  (reparented to launchd; no session folder matches)")
            for j in report.detached { print(jobLine(j)) }
        }
        print("")
        print("\(report.sessionCount) agent sessions, \(report.sessions.count) with heavy jobs · pause one: devpulse pause <pid>")
        return 0
    }

    private static func jobLine(_ j: AgentJob) -> String {
        func pad(_ s: String, _ n: Int, left: Bool = false) -> String {
            let t = String(s.prefix(n))
            let fill = String(repeating: " ", count: max(0, n - t.count))
            return left ? fill + t : t + fill
        }
        var line = "  " + pad(String(j.pid), 6, left: true) + "  " + pad(j.label, 28)
            + pad("\(Int(j.cpuPercent.rounded()))%", 7, left: true)
            + pad(j.rssFormatted, 10, left: true) + pad(j.elapsedFormatted, 9, left: true)
        if j.treePids.count > 1 { line += "  +\(j.treePids.count - 1) children" }
        if j.attribution == .folder { line += "  [matched by folder]" }
        if j.isStopped { line += "  [paused]" }
        return line
    }

    // MARK: pause / resume

    /// Resolve `<pid|name>` to root pids. A name matches agent job labels
    /// ("scene-sfm"), process names ("python", case-insensitive) and app
    /// family rows ("Chrome").
    private static func resolveTargets(_ target: String, rows: [PSRow]) -> [Int32] {
        if let pid = Int32(target) { return rows.contains { $0.pid == pid } ? [pid] : [] }
        let needle = target.lowercased()

        let jobs = getAgentJobs(rows: rows).allJobs.filter {
            $0.name.lowercased() == needle || $0.label.lowercased().contains(needle)
        }
        if !jobs.isEmpty { return jobs.map(\.pid) }

        // Roots only: a matching process whose parent also matches is covered
        // by its parent's tree.
        let matching = Set(rows.filter { $0.name.lowercased() == needle }.map(\.pid))
        let byPid = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let roots = matching.filter { !matching.contains(byPid[$0]?.ppid ?? 0) }
        if !roots.isEmpty { return roots.sorted() }

        if let family = getTopProcesses(limit: 50).first(where: { $0.name.lowercased() == needle }) {
            return family.pids
        }
        return []
    }

    static func runPause(flags: [String], json: Bool) -> Int32 {
        guard let target = flags.first(where: { !$0.hasPrefix("--") }) else {
            print("usage: devpulse pause <pid|name>")
            return 64
        }
        let rows = readPSTable()
        let roots = resolveTargets(target, rows: rows)
        guard !roots.isEmpty else {
            print("no process matches \"\(target)\"")
            return 1
        }
        let result = PauseController.pause(roots: roots, label: target, rows: rows)

        if json {
            printJSON([
                "paused": result.stopped.map { ["pid": $0.pid, "name": $0.name] },
                "refused": result.refused.map { ["pid": $0.pid, "name": $0.name, "reason": $0.reason] },
            ])
        } else {
            for s in result.stopped { print("paused   \(s.pid)  \(s.name)") }
            for r in result.refused { print("skipped  \(r.pid)  \(r.name): \(r.reason)") }
            if !result.stopped.isEmpty {
                print("resume with: devpulse resume \(roots.count == 1 ? String(roots[0]) : target)")
            }
        }
        return result.stopped.isEmpty ? 1 : 0
    }

    static func runResume(flags: [String], json: Bool) -> Int32 {
        guard let target = flags.first(where: { !$0.hasPrefix("--") }) else {
            print("usage: devpulse resume <pid|name|all>")
            return 64
        }
        let resumed: [(pid: Int32, name: String)]
        if target == "all" {
            resumed = PauseController.resumeAll()
        } else {
            let rows = readPSTable()
            var roots = resolveTargets(target, rows: rows)
            // Also anything DevPulse paused under that name or label.
            let needle = target.lowercased()
            roots += PauseStore.live()
                .filter { $0.name.lowercased() == needle || $0.label.lowercased() == needle }
                .map(\.pid)
            resumed = PauseController.resume(roots: roots, rows: rows)
        }

        if json {
            printJSON(["resumed": resumed.map { ["pid": $0.pid, "name": $0.name] }])
        } else if resumed.isEmpty {
            print("nothing paused matches \"\(target)\"")
        } else {
            for r in resumed { print("resumed  \(r.pid)  \(r.name)") }
        }
        return resumed.isEmpty ? 1 : 0
    }

    // MARK: budget

    /// `--name value` or `--name=value`.
    static func flagValue(_ flags: [String], _ name: String) -> String? {
        if let v = parseStringFlag(flags, name: name), !v.hasPrefix("--") { return v }
        return flags.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    static func runBudget(flags: [String], json: Bool) -> Int32 {
        var req = BudgetRequest()
        var bad: [String] = []

        if let v = flagValue(flags, "--cpu") {
            if let n = Double(v), n > 0 { req.cpuCores = n } else { bad.append("--cpu \(v)") }
        }
        if let v = flagValue(flags, "--mem") {
            if let mb = ResourceBudget.parseSizeMB(v) { req.memMB = mb } else { bad.append("--mem \(v)") }
        }
        if let v = flagValue(flags, "--swap-max") {
            if let l = ResourceBudget.parseSwapLimit(v) { req.swapMax = l } else { bad.append("--swap-max \(v)") }
        }
        if let v = flagValue(flags, "--idle") {
            if let s = ResourceBudget.parseDurationSec(v) { req.idleSec = s } else { bad.append("--idle \(v)") }
        }
        let wait = flags.contains("--wait")
        var timeout: Int? = nil
        if let v = flagValue(flags, "--timeout") {
            if let s = ResourceBudget.parseDurationSec(v) { timeout = s } else { bad.append("--timeout \(v)") }
        }
        var interval = 30
        if let v = flagValue(flags, "--interval") {
            if let s = ResourceBudget.parseDurationSec(v), s >= 1 { interval = s } else { bad.append("--interval \(v)") }
        }
        guard bad.isEmpty else {
            FileHandle.standardError.write("devpulse budget: bad value: \(bad.joined(separator: ", "))\n".data(using: .utf8)!)
            return 64
        }

        var sample = ResourceBudget.sample()
        var decision = ResourceBudget.evaluate(req, sample)
        // Waiting time starts after the first sample (its 1 s CPU window is
        // part of every check, not waiting).
        let start = Date()

        while wait && !decision.fits {
            let waited = Int(Date().timeIntervalSince(start))
            if let timeout, waited >= timeout {
                emitBudget(decision, sample, waitedSec: waited, timedOut: true, json: json)
                return 2
            }
            let why = decision.failures.map(\.detail).joined(separator: "; ")
            FileHandle.standardError.write("waiting (\(formatElapsed(waited))): \(why)\n".data(using: .utf8)!)
            var pause = interval
            if let timeout { pause = max(1, min(pause, timeout - waited)) }
            Thread.sleep(forTimeInterval: TimeInterval(pause))
            sample = ResourceBudget.sample()
            decision = ResourceBudget.evaluate(req, sample)
        }

        emitBudget(decision, sample, waitedSec: Int(Date().timeIntervalSince(start)), timedOut: false, json: json)
        return decision.fits ? 0 : 1
    }

    private static func emitBudget(
        _ d: BudgetDecision, _ s: BudgetSample, waitedSec: Int, timedOut: Bool, json: Bool
    ) {
        if json {
            var sample: [String: Any] = [
                "totalCores": s.totalCores,
                "freeCores": NSDecimalNumber(string: String(format: "%.1f", s.freeCores)),
                "availableMemMB": s.availableMemMB,
                "swapUsedMB": s.swapUsedMB,
                "swapTotalMB": s.swapTotalMB,
                "pressure": s.pressure.label.lowercased(),
            ]
            if let idle = s.idleSec { sample["idleSec"] = idle }
            printJSON([
                "fits": d.fits,
                "timedOut": timedOut,
                "waitedSec": waitedSec,
                "checks": d.checks.map { ["name": $0.name, "ok": $0.ok, "detail": $0.detail] },
                "sample": sample,
            ])
            return
        }
        let verdict = d.fits ? "fits" : (timedOut ? "timed out" : "does not fit")
        print("budget \(verdict)" + (waitedSec > 0 || timedOut ? " after waiting \(formatElapsed(waitedSec))" : ""))
        for c in d.checks {
            print("  \(c.ok ? "ok  " : "FAIL") \(c.name.padding(toLength: 8, withPad: " ", startingAt: 0)) \(c.detail)")
        }
        if !d.fits, !timedOut {
            let jobs = getAgentJobs().allJobs.prefix(3)
            if !jobs.isEmpty {
                print("  heaviest agent jobs: " + jobs.map { "\($0.label) (pid \($0.pid), \(Int($0.cpuPercent))%, \($0.rssFormatted))" }
                    .joined(separator: ", "))
            }
        }
    }
}
