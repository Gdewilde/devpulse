import Foundation

// MARK: - Agent data
//
// Coding agents keep their own data in home. On 21 Dec 2026:
//   - 68 `.claude.json.tmp.*` files: Claude Code writes the new
//     ~/.claude.json to a temp file, then renames it. A crash leaves the temp.
//   - Codex kept 1.7 GB of session logs older than 30 days. Claude Code deletes
//     its own after 30 days (cleanupPeriodDays); Codex and Grok do not.
//   - ~/.git-ai/internal/metrics-db was 46 GB: a queue of 8.3 M usage events
//     with telemetry off, so it never empties.
// DevPulse never touches credentials, settings, plugins, skills, memory, jobs
// or a tool's database. Old logs go to the quarantine, so a move can be undone.

struct AgentFind: Equatable {
    enum Tier: String { case safe, review, report }
    let id: String
    let title: String
    let sizeMB: Int
    let tier: Tier
    let detail: String
    /// What `--clean` moves to the quarantine. Empty for report rows.
    let paths: [String]
    /// Orca worktrees that `--orca` removes with Orca's own command.
    var orcaWorktrees: [OrcaWorktree] = []
}

enum AgentDataRules {
    static let sessionDays = 30
    static let tempMinAgeSec: TimeInterval = 3600
    static let reportMinMB = 5 * 1024

    /// A Claude Code temp file: `.claude.json.tmp.<pid>.<hex>`.
    static func isClaudeTemp(_ name: String) -> Bool {
        name.hasPrefix(".claude.json.tmp.") && name.count > ".claude.json.tmp.".count
    }

    /// A session log file of Codex or Grok, by name.
    static func isSessionLog(_ name: String) -> Bool {
        name.hasSuffix(".jsonl") || name.hasSuffix(".json") || name.hasSuffix(".jsonl.zst")
    }
}

enum AgentData {
    static func scan(home: String = NSHomeDirectory(), now: Date = Date(),
                     sessionDays: Int = AgentDataRules.sessionDays) -> [AgentFind] {
        var out: [AgentFind] = []
        let fm = FileManager.default

        // 1. Claude Code temp files left by a crash. Older than 1 hour: a
        //    write in progress lasts milliseconds.
        let names = (try? fm.contentsOfDirectory(atPath: home)) ?? []
        let temps = names.filter(AgentDataRules.isClaudeTemp).map { home + "/" + $0 }
            .filter { p in (modificationDate(p).map { now.timeIntervalSince($0) > AgentDataRules.tempMinAgeSec } ?? false) }
        if !temps.isEmpty {
            let mb = Int(temps.reduce(Int64(0)) { $0 + FileSizer.measure($1).usesBytes } / 1_048_576)
            out.append(AgentFind(id: "claude-temp", title: "\(temps.count) Claude Code temp files in your home folder",
                                 sizeMB: mb, tier: .safe,
                                 detail: "Copies of ~/.claude.json that a crash left behind. Claude Code does not read them.",
                                 paths: temps))
        }

        // 2. Old session logs of agents that keep them for ever.
        for (id, name, dir) in [("codex-sessions", "Codex", home + "/.codex/sessions"),
                                ("grok-sessions", "Grok", home + "/.grok/sessions")] {
            let old = oldFiles(in: dir, olderThanDays: sessionDays, now: now)
            let mb = Int(old.reduce(Int64(0)) { $0 + FileSizer.measure($1).usesBytes } / 1_048_576)
            guard mb >= 100 else { continue }
            out.append(AgentFind(id: id, title: "\(name) session logs older than \(sessionDays) days (\(old.count) files)",
                                 sizeMB: mb, tier: .review,
                                 detail: "\(name) cannot resume these sessions without them. Claude Code deletes its own after 30 days.",
                                 paths: old))
        }

        // 3. Orca worktrees that nobody used for 14 days (or archived), and
        //    Orca scratch folders older than 7 days. Orca owns them: DevPulse
        //    removes a worktree only with `orca worktree rm`, never rm.
        let orcaRoot = home + "/orca/workspaces"
        if FileManager.default.fileExists(atPath: orcaRoot) {
            let idle = OrcaRules.idleWorktrees(SessionLink.orcaWorktrees(), terminals: SessionLink.orcaTerminals(now: now),
                                               workingFolders: WorktreeScanner.processWorkingFolders() ?? [],
                                               root: orcaRoot, now: now)
            let mb = Int(idle.reduce(Int64(0)) { $0 + FileSizer.measure($1.path).usesBytes } / 1_048_576)
            if !idle.isEmpty && mb >= 100 {
                out.append(AgentFind(id: "orca-worktrees", title: "\(idle.count) Orca worktrees idle for \(OrcaRules.idleDays) days or archived",
                                     sizeMB: mb, tier: .review,
                                     detail: "No terminal, no process in them. Remove them in Orca, or: devpulse agent-files --orca (it runs orca worktree rm, which refuses uncommitted work; branches stay).",
                                     paths: [], orcaWorktrees: idle))
            }
        }
        let scratch = home + "/orca/scratch"
        let oldScratch = ((try? FileManager.default.contentsOfDirectory(atPath: scratch)) ?? [])
            .map { scratch + "/" + $0 }
            .filter { p in latestChange(p).map { now.timeIntervalSince($0) > 7 * 86400 } ?? false }
        let scratchMB = Int(oldScratch.reduce(Int64(0)) { $0 + FileSizer.measure($1).usesBytes } / 1_048_576)
        if scratchMB >= 100 {
            out.append(AgentFind(id: "orca-scratch", title: "\(oldScratch.count) Orca scratch folders older than 7 days",
                                 sizeMB: scratchMB, tier: .report,
                                 detail: "Task folders of finished agent runs (Grace). Check that no task still needs them, then: devpulse quarantine " + (oldScratch.count == 1 ? oldScratch[0] : "~/orca/scratch/<folder>"),
                                 paths: []))
        }

        // 4. Large tool databases: report only. A tool's database is its own.
        let metrics = home + "/.git-ai/internal/metrics-db"
        let mb = FileSizer.measure(metrics).usesMB
        if mb >= AgentDataRules.reportMinMB {
            out.append(AgentFind(id: "git-ai-metrics", title: "git-ai usage queue (~/.git-ai/internal/metrics-db)",
                                 sizeMB: mb, tier: .report,
                                 detail: "git-ai keeps usage events here until it sends them. With telemetry off it does not send them, so the file only grows. DevPulse does not delete a tool's database: report it to git-ai, or stop git-ai and move the file away.",
                                 paths: []))
        }
        return out.sorted { ($0.tier.order, -$0.sizeMB) < ($1.tier.order, -$1.sizeMB) }
    }

    /// Regular files under `dir` not changed in `days`. Symlinks not followed.
    static func oldFiles(in dir: String, olderThanDays days: Int, now: Date) -> [String] {
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: dir),
                                                     includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                                                     options: [.skipsPackageDescendants]) else { return [] }
        var out: [String] = []
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  v.isRegularFile == true, AgentDataRules.isSessionLog(url.lastPathComponent),
                  let m = v.contentModificationDate, m < cutoff else { continue }
            out.append(url.path)
        }
        return out
    }
}

private extension AgentFind.Tier {
    var order: Int { self == .safe ? 0 : self == .review ? 1 : 2 }
}
