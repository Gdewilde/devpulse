import Foundation

// MARK: - Worktree cleanup
//
// Agents make a git worktree for each task and seldom remove it. On 20 Dec
// 2026 ~/Apps had 371 worktrees, each a full checkout, most with their own
// node_modules, and the disk was full. Every file write in them also goes
// through fseventsd, which grew to 52 GB.
//
// `git worktree remove` keeps the branch and its commits: only the checkout
// folder goes. So the work that can be lost is only what is not in a commit:
// changed or new files (git status), and ignored files such as .env. A
// worktree is removed only when all of these are true:
//   - not the main checkout, not locked, not managed by Orca
//   - no process has its working folder in it
//   - git status is clean (no changed or untracked files)
//   - HEAD is on a branch, or its commit is in some branch or remote
//   - each ignored .env file is the same as the one in the main checkout
//   - no activity for 2 days (branch merged, or deleted on the remote) or
//     for 14 days (other branches)
// The remove itself is `git worktree remove` without --force, so git
// refuses again when it finds changed files.

struct WorktreeFacts: Equatable {
    var isMain = false
    var locked = false
    var prunable = false
    var managedBy: String?
    var inUse = false
    var dirty = false
    var detachedUnreachable = false
    var envDiffers = false
    var merged = false
    var upstreamGone = false
    var lastActivity: Date = .distantPast
}

enum WorktreeVerdict: Equatable {
    case remove(String)
    case prune
    case keep(String)

    var isRemovable: Bool {
        if case .remove = self { return true }
        return false
    }
}

enum WorktreeRules {
    static let finishedIdleDays = 2.0
    static let idleDays = 14.0

    /// Cheap checks first: callers skip git status when this says keep.
    static func verdictBeforeStatus(_ f: WorktreeFacts, now: Date) -> WorktreeVerdict? {
        if f.isMain { return .keep("main checkout") }
        if f.prunable { return .prune }
        if f.locked { return .keep("locked") }
        if let m = f.managedBy { return .keep("managed by \(m)") }
        if f.inUse { return .keep("a process works in it") }
        let idle = now.timeIntervalSince(f.lastActivity) / 86400
        let finished = f.merged || f.upstreamGone
        let needed = finished ? finishedIdleDays : idleDays
        if idle < needed {
            return .keep(finished ? "finished, but active in the last \(Int(needed)) days"
                                  : "active in the last \(Int(needed)) days")
        }
        return nil
    }

    static func verdict(_ f: WorktreeFacts, now: Date) -> WorktreeVerdict {
        if let v = verdictBeforeStatus(f, now: now) { return v }
        if f.dirty { return .keep("has uncommitted changes") }
        if f.detachedUnreachable { return .keep("detached HEAD with commits in no branch") }
        if f.envDiffers { return .keep("has a .env file that differs from the main checkout") }
        let days = Int(now.timeIntervalSince(f.lastActivity) / 86400)
        if f.merged { return .remove("merged, idle \(days) days") }
        if f.upstreamGone { return .remove("branch deleted on the remote, idle \(days) days") }
        return .remove("idle \(days) days, all work committed")
    }

    /// `git worktree list --porcelain` → entries.
    static func parsePorcelain(_ text: String) -> [WorktreeEntry] {
        var out: [WorktreeEntry] = []
        var cur: WorktreeEntry?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("worktree ") {
                if let c = cur { out.append(c) }
                cur = WorktreeEntry(path: String(line.dropFirst(9)))
            } else if line.hasPrefix("HEAD ") {
                cur?.head = String(line.dropFirst(5))
            } else if line.hasPrefix("branch ") {
                cur?.branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "")
            } else if line == "detached" {
                cur?.detached = true
            } else if line.hasPrefix("locked") {
                cur?.locked = true
            } else if line.hasPrefix("prunable") {
                cur?.prunable = true
            } else if line == "bare" {
                cur?.bare = true
            }
        }
        if let c = cur { out.append(c) }
        return out
    }

    /// Orca keeps its own list of the worktrees it made: removing one behind
    /// its back breaks that list.
    static func manager(of path: String) -> String? {
        path.contains("/orca/workspaces/") ? "Orca" : nil
    }

    /// True when `cwd` is `path` or inside it.
    static func isInside(_ cwd: String, _ path: String) -> Bool {
        cwd == path || cwd.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}

struct WorktreeEntry: Equatable {
    let path: String
    var head = ""
    var branch: String?
    var detached = false
    var locked = false
    var prunable = false
    var bare = false
}

struct WorktreeReport {
    struct Item {
        let repo: String          // main checkout path
        let path: String
        let branch: String?
        let verdict: WorktreeVerdict
        var sizeMB: Int?
    }
    var items: [Item]

    var removable: [Item] { items.filter { $0.verdict.isRemovable } }
    var prunableRepos: Set<String> { Set(items.filter { $0.verdict == .prune }.map(\.repo)) }
    var removableMB: Int { removable.reduce(0) { $0 + ($1.sizeMB ?? 0) } }
}

// MARK: - Scan

enum WorktreeScanner {
    /// Main repos directly under `root` (a .git folder, not a .git file).
    static func mainRepos(in root: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        // A symlink to a repo (coverage-explorer -> hq) is the same repo:
        // keep each real path once.
        var seen = Set<String>()
        return names.sorted().compactMap { name in
            var isDir: ObjCBool = false
            let path = URL(fileURLWithPath: "\(root)/\(name)").resolvingSymlinksInPath().path
            guard fm.fileExists(atPath: "\(path)/.git", isDirectory: &isDir), isDir.boolValue,
                  seen.insert(path).inserted else { return nil }
            return path
        }
    }

    private static let cacheLock = NSLock()
    private static var cache: (report: WorktreeReport, at: Date)?

    /// The last scan of ~/Apps when it is younger than `maxAge`, else a new
    /// one. Blocks while it scans.
    static func cached(maxAge: TimeInterval) -> WorktreeReport {
        cacheLock.lock()
        if let c = cache, Date().timeIntervalSince(c.at) < maxAge { cacheLock.unlock(); return c.report }
        cacheLock.unlock()
        let r = scan()
        cacheLock.lock(); cache = (r, Date()); cacheLock.unlock()
        return r
    }

    /// Forget the cached scan (after a removal).
    static func invalidateCache() {
        cacheLock.lock(); cache = nil; cacheLock.unlock()
    }

    /// Scan every worktree of every main repo under ~/Apps. Slow: git status
    /// runs in each worktree that passes the cheap checks. Blocks.
    static func scan(root: String = NSHomeDirectory() + "/Apps", withSizes: Bool = true,
                     now: Date = Date()) -> WorktreeReport {
        let cwds = processWorkingFolders()
        var items: [WorktreeReport.Item] = []
        let lock = NSLock()

        for repo in mainRepos(in: root) {
            let entries = WorktreeRules.parsePorcelain(git(["worktree", "list", "--porcelain"], in: repo).out)
            guard entries.count > 1 else { continue }
            let defaultRef = defaultBranchRef(repo)
            let gone = goneBranches(repo)

            DispatchQueue.concurrentPerform(iterations: entries.count) { i in
                let e = entries[i]
                let v = verdict(for: e, isMain: i == 0, repo: repo, defaultRef: defaultRef,
                                gone: gone, cwds: cwds, now: now)
                lock.lock()
                items.append(.init(repo: repo, path: e.path, branch: e.branch, verdict: v, sizeMB: nil))
                lock.unlock()
            }
        }
        items.sort { ($0.repo, $0.path) < ($1.repo, $1.path) }

        if withSizes {
            let idx = items.indices.filter { items[$0].verdict.isRemovable }
            var sizes = [Int](repeating: 0, count: idx.count)
            DispatchQueue.concurrentPerform(iterations: idx.count) { k in
                let mb = directorySizeMB(items[idx[k]].path)
                lock.lock(); sizes[k] = mb; lock.unlock()
            }
            for (k, i) in idx.enumerated() { items[i].sizeMB = sizes[k] }
        }
        return WorktreeReport(items: items)
    }

    private static func verdict(for e: WorktreeEntry, isMain: Bool, repo: String, defaultRef: String?,
                                gone: Set<String>, cwds: [String], now: Date) -> WorktreeVerdict {
        var f = WorktreeFacts()
        f.isMain = isMain || e.bare
        f.locked = e.locked
        f.prunable = e.prunable || !FileManager.default.fileExists(atPath: e.path)
        f.managedBy = WorktreeRules.manager(of: e.path)
        f.inUse = cwds.contains { WorktreeRules.isInside($0, e.path) }
        if let b = e.branch { f.upstreamGone = gone.contains(b) }
        if let d = defaultRef, !e.head.isEmpty {
            f.merged = git(["merge-base", "--is-ancestor", e.head, d], in: repo).status == 0
        }
        if !f.isMain && !f.prunable { f.lastActivity = lastActivity(of: e, repo: repo) }
        if let v = WorktreeRules.verdictBeforeStatus(f, now: now) { return v }

        // The slow checks, only for worktrees that may go.
        f.dirty = !git(["--no-optional-locks", "status", "--porcelain"], in: e.path).out
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if e.detached || e.branch == nil {
            let refs = git(["branch", "-a", "--contains", e.head], in: repo).out
            f.detachedUnreachable = refs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        f.envDiffers = envFilesDiffer(worktree: e.path, main: repo)
        return WorktreeRules.verdict(f, now: now)
    }

    /// The newest of: the HEAD commit, and the worktree's own git files
    /// (HEAD, index, logs/HEAD), which change on checkout, commit and add.
    static func lastActivity(of e: WorktreeEntry, repo: String) -> Date {
        var dates: [Date] = []
        if let t = Double(git(["log", "-1", "--format=%ct", e.head], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines)) {
            dates.append(Date(timeIntervalSince1970: t))
        }
        let gitFile = "\(e.path)/.git"
        if let text = try? String(contentsOfFile: gitFile, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir: ") }) {
            let gitdir = String(line.dropFirst(8))
            for f in ["HEAD", "index", "logs/HEAD"] {
                if let d = (try? FileManager.default.attributesOfItem(atPath: "\(gitdir)/\(f)"))?[.modificationDate] as? Date {
                    dates.append(d)
                }
            }
        }
        return dates.max() ?? .distantPast
    }

    /// "refs/remotes/origin/main", or nil when the repo has no origin HEAD.
    static func defaultBranchRef(_ repo: String) -> String? {
        let r = git(["symbolic-ref", "refs/remotes/origin/HEAD"], in: repo)
        if r.status == 0 { return r.out.trimmingCharacters(in: .whitespacesAndNewlines) }
        for name in ["main", "master"] where git(["rev-parse", "--verify", "-q", "refs/remotes/origin/\(name)"], in: repo).status == 0 {
            return "refs/remotes/origin/\(name)"
        }
        return nil
    }

    /// Local branches whose upstream is gone on the remote.
    static func goneBranches(_ repo: String) -> Set<String> {
        let out = git(["for-each-ref", "--format=%(refname:short)\t%(upstream:track)", "refs/heads"], in: repo).out
        return Set(out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            return parts.count == 2 && parts[1].contains("gone") ? String(parts[0]) : nil
        })
    }

    /// Ignored .env files (up to 4 folders deep, not in node_modules) that
    /// are missing from the main checkout or have other content there.
    static func envFilesDiffer(worktree: String, main: String) -> Bool {
        let fm = FileManager.default
        // Relative paths, so that a symlink in the base path (/var ->
        // /private/var) does not change them.
        guard let en = fm.enumerator(atPath: worktree) else { return false }
        let skip: Set<String> = ["node_modules", ".git", ".next", "dist", "build", ".turbo", ".pnpm-store", "vendor", ".venv"]
        while let rel = en.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            let isDir = (en.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory
            if isDir {
                if skip.contains(name) || en.level >= 4 { en.skipDescendants() }
                continue
            }
            guard name.hasPrefix(".env") else { continue }
            guard let a = fm.contents(atPath: worktree + "/" + rel) else { continue }
            if fm.contents(atPath: main + "/" + rel) != a { return true }
        }
        return false
    }

    /// The working folder of every process of this user.
    static func processWorkingFolders() -> [String] {
        let out = runTool("/usr/sbin/lsof", ["-a", "-u", NSUserName(), "-d", "cwd", "-Fn"])
        return out.split(separator: "\n").compactMap { $0.hasPrefix("n") ? String($0.dropFirst()) : nil }
    }

    @discardableResult
    static func git(_ args: [String], in dir: String, timeout: Double = 60) -> (status: Int32, out: String) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", dir] + args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        guard (try? p.run()) != nil else { return (-1, "") }
        terminateAfter(p, seconds: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

// MARK: - Remove

struct WorktreeRemoval {
    var removed: [String] = []
    var failed: [(path: String, reason: String)] = []
    var freedMB = 0
}

enum WorktreeCleaner {
    /// Remove the removable worktrees in `report`, and prune the repos with
    /// missing ones. Checks each one again just before: a process may have
    /// started in it since the scan. Blocks.
    static func clean(_ report: WorktreeReport, progress: ((String) -> Void)? = nil) -> WorktreeRemoval {
        var result = WorktreeRemoval()
        let cwds = WorktreeScanner.processWorkingFolders()
        for item in report.removable {
            if cwds.contains(where: { WorktreeRules.isInside($0, item.path) }) {
                result.failed.append((item.path, "a process works in it now"))
                continue
            }
            let r = WorktreeScanner.git(["worktree", "remove", item.path], in: item.repo, timeout: 600)
            if r.status == 0 {
                result.removed.append(item.path)
                result.freedMB += item.sizeMB ?? 0
                progress?("removed \(item.path)")
            } else {
                result.failed.append((item.path, "git refused (changed or untracked files)"))
                progress?("kept \(item.path): git refused")
            }
        }
        for repo in Set(report.items.map(\.repo)) where report.prunableRepos.contains(repo) || !result.removed.isEmpty {
            WorktreeScanner.git(["worktree", "prune"], in: repo)
        }
        WorktreeScanner.invalidateCache()
        if !result.removed.isEmpty {
            appendGuardrailLog("Worktrees removed: \(result.removed.count) (\(formatMB(result.freedMB)))")
        }
        return result
    }
}

// MARK: - Time Machine local snapshots

/// Ask macOS to thin the local snapshots, so that deleted files free their
/// space. The backups on the backup disk stay. Tries without a password
/// first. Blocks.
@discardableResult
func thinLocalSnapshots() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
    p.arguments = ["thinlocalsnapshots", "/", "999999999999", "4"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil {
        p.waitUntilExit()
        if p.terminationStatus == 0 { return true }
    }
    return runAsAdmin("/usr/bin/tmutil thinlocalsnapshots / 999999999999 4")
}
