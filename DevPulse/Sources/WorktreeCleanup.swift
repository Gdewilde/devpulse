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
// changed or new files (git status), and ignored files (git status does not
// show them, and `git worktree remove` deletes them without a warning). A
// worktree is removed only when all of these are true:
//   - not the main checkout, not locked, not managed by Orca
//   - no process has its working folder in it
//   - git status is clean (no changed or untracked files)
//   - HEAD is on a branch, or its commit is in some branch or remote
//   - each ignored file is rebuildable (node_modules, .next, dist...)
//     or the same as the one in the main checkout (.env, a local database)
//   - no activity for 2 days (branch merged, or deleted on the remote) or
//     for 14 days (other branches)
// The remove itself is `git worktree remove` without --force. Do not count
// on git to refuse: with status.showUntrackedFiles=no it deletes untracked
// files, and it never sees changes behind skip-worktree. So DevPulse checks
// all of these itself, and again just before each removal.

struct WorktreeFacts: Equatable {
    var isMain = false
    var locked = false
    var prunable = false
    var managedBy: String?
    var inUse = false
    var dirty = false
    /// Tracked files marked skip-worktree or assume-unchanged: git status
    /// does not show their local changes.
    var hiddenChanges = false
    /// Another registered worktree (or nested repo) is inside this folder.
    var containsWorktree = false
    /// A folder named .git below the top: git status and ls-files skip
    /// it, but git worktree remove deletes it.
    var nestedGit = false
    /// Commits in the worktree's own reflog that are in no branch, or
    /// refs under refs/worktree or refs/bisect.
    var reflogOnlyCommits = false
    /// The folder is missing and its parent folder too: an offline disk.
    var offline = false
    /// Tracked files whose content differs from HEAD, found by reading
    /// every file (not by stat data, which fsmonitor and trustctime=false
    /// can hide).
    var contentChanged = false
    /// Files git cannot delete (immutable flag, or a folder without write
    /// permission): git worktree remove would leave half a folder.
    var undeletable = false
    /// A rebase, merge, cherry-pick, revert or bisect in progress, or an
    /// index.lock: work that lives only in the worktree's git data.
    var operationInProgress: String?
    /// At <path>.devpulse-removing: an earlier run stopped half way.
    var leftAside = false
    /// The .git file is missing or not a small regular file.
    var badGitFile = false
    /// A submodule folder that holds files but no .git: git status does
    /// not look inside it, and git worktree remove deletes them.
    var filesInSubmoduleFolder = false
    /// git -C in the folder works on another folder (per-worktree
    /// core.worktree): every check would look at the wrong files.
    var otherWorkTree = false
    /// A mounted volume inside the folder: git would delete its files.
    var mountInside = false
    /// Tracked files with a clean filter: the content check sees only the
    /// filtered content, so an edit can hide.
    var filtered = false
    /// The worktree path is a symlink: find does not look inside it, and
    /// git worktree remove deletes the contents of its target.
    var isSymlink = false
    var detachedUnreachable = false
    /// An ignored file that is not rebuildable and is missing from the main
    /// checkout or differs there (a .env, a local database, notes).
    var ignoredDiffers: String?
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
        if f.leftAside { return .keep("left aside by an interrupted DevPulse run; --clean moves it back") }
        if f.locked { return .keep("locked") }
        if f.offline { return .keep("folder not found, and its parent folder neither (an offline disk?)") }
        if f.isSymlink { return .keep("the worktree path is a symlink") }
        if f.prunable { return .prune }
        if let m = f.managedBy { return .keep("managed by \(m)") }
        if f.inUse { return .keep("a process works in it") }
        if f.badGitFile { return .keep("its .git file is missing or not a normal file") }
        if f.containsWorktree { return .keep("another worktree is inside it") }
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
        if f.hiddenChanges { return .keep("has files marked skip-worktree or assume-unchanged") }
        if let op = f.operationInProgress { return .keep("\(op) in progress") }
        if f.mountInside { return .keep("a disk is mounted inside it") }
        if f.otherWorkTree { return .keep("git works on another folder from here (core.worktree)") }
        if f.filesInSubmoduleFolder { return .keep("has files in a submodule folder that is not set up") }
        if f.contentChanged { return .keep("has tracked files that differ from the last commit") }
        if f.filtered { return .keep("has tracked files with a clean filter (the content check cannot see past it)") }
        if f.nestedGit { return .keep("has a nested .git folder (another repo inside)") }
        if f.undeletable { return .keep("has files that cannot be deleted (locked flag or no write permission)") }
        if f.reflogOnlyCommits { return .keep("has commits in its own reflog that are in no branch") }
        if f.detachedUnreachable { return .keep("detached HEAD with commits in no branch") }
        if let path = f.ignoredDiffers { return .keep("has ignored files that are not in the main checkout (\(path))") }
        let days = Int(now.timeIntervalSince(f.lastActivity) / 86400)
        if f.merged { return .remove("merged, idle \(days) days") }
        if f.upstreamGone { return .remove("branch deleted on the remote, idle \(days) days") }
        return .remove("idle \(days) days, all work committed")
    }

    /// `git worktree list --porcelain` → entries.
    static func parsePorcelain(_ text: String) -> [WorktreeEntry] {
        var out: [WorktreeEntry] = []
        var cur: WorktreeEntry?
        // -z output (NUL after each line) keeps a newline in a path from
        // making a fake line; plain output still parses for older callers.
        let sep: Character = text.contains("\0") ? "\0" : "\n"
        for raw in text.split(separator: sep, omittingEmptySubsequences: false) {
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
    /// `cwds`: the working folders of all processes; nil reads them with
    /// lsof (tests pass their own list).
    static func scan(root: String = NSHomeDirectory() + "/Apps", withSizes: Bool = true,
                     now: Date = Date(), cwds given: [String]? = nil) -> WorktreeReport {
        let cwds = given ?? processWorkingFolders()
        var items: [WorktreeReport.Item] = []
        let lock = NSLock()

        for repo in mainRepos(in: root) {
            let entries = WorktreeRules.parsePorcelain(git(["worktree", "list", "--porcelain", "-z"], in: repo).out)
            guard entries.count > 1 else { continue }
            let allPaths = entries.map(\.path)
            let defaultRef = defaultBranchRef(repo)
            let gone = goneBranches(repo)

            DispatchQueue.concurrentPerform(iterations: entries.count) { i in
                let e = entries[i]
                let v = verdict(for: e, isMain: i == 0, repo: repo, defaultRef: defaultRef,
                                gone: gone, cwds: cwds, otherWorktrees: allPaths, now: now)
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

    /// The verdict for one worktree. `cwds` nil means the process list is
    /// unknown: then every worktree counts as in use.
    static func verdict(for e: WorktreeEntry, isMain: Bool, repo: String, defaultRef: String?,
                        gone: Set<String>, cwds: [String]?, otherWorktrees: [String] = [], now: Date,
                        movedByThisRun: Bool = false) -> WorktreeVerdict {
        var f = WorktreeFacts()
        f.isMain = isMain || e.bare
        f.leftAside = !movedByThisRun && WorktreeCleaner.asideMarker(e.path).map {
            WorktreeCleaner.samePath(e.path, $0 + WorktreeCleaner.asideSuffix)
        } ?? false
        f.locked = e.locked
        let fm = FileManager.default
        if !fm.fileExists(atPath: e.path) {
            // Prune only when the parent folder is there: else the disk may
            // be offline, and prune would delete the worktree's git data.
            let parent = (e.path as NSString).deletingLastPathComponent
            if fm.isReadableFile(atPath: parent) { f.prunable = true } else { f.offline = true }
        } else {
            f.prunable = e.prunable
            var st = stat()
            f.isSymlink = lstat(e.path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
        }
        f.managedBy = WorktreeRules.manager(of: e.path)
        // lsof gives the real path; git keeps the path as it was given
        // (a renamed case, a symlink). Compare with both.
        let realPath = realCasePath(e.path) ?? URL(fileURLWithPath: e.path).resolvingSymlinksInPath().path
        f.inUse = cwds.map { list in list.contains { WorktreeRules.isInside($0, e.path) || WorktreeRules.isInside($0, realPath) } } ?? true
        f.containsWorktree = otherWorktrees.contains { $0 != e.path && WorktreeRules.isInside($0, e.path) }
        if let b = e.branch { f.upstreamGone = gone.contains(b) }
        if let d = defaultRef, !e.head.isEmpty {
            f.merged = git(["merge-base", "--is-ancestor", e.head, d], in: repo).status == 0
        }
        if !f.isMain && !f.prunable && !f.offline {
            f.badGitFile = gitDir(ofWorktree: e.path) == nil
            f.lastActivity = lastActivity(of: e, repo: repo)
        }
        if let v = WorktreeRules.verdictBeforeStatus(f, now: now) { return v }

        // The slow checks, only for worktrees that may go.
        if let admin = gitDir(ofWorktree: e.path) {
            let fm = FileManager.default
            let ops: [(String, String)] = [("rebase-merge", "a rebase"), ("rebase-apply", "a rebase"), ("MERGE_HEAD", "a merge"),
                                           ("CHERRY_PICK_HEAD", "a cherry-pick"), ("REVERT_HEAD", "a revert"),
                                           ("sequencer", "a cherry-pick or revert"), ("BISECT_LOG", "a bisect"),
                                           ("index.lock", "a git command (index.lock)")]
            f.operationInProgress = ops.first { fm.fileExists(atPath: admin + "/" + $0.0) }?.1
        } else {
            f.operationInProgress = "an unknown git state (no readable .git file)"
        }
        f.mountInside = hasMountInside(e.path)
        let top = git(["rev-parse", "--show-toplevel"], in: e.path)
        let topReal = realCasePath(top.out.trimmingCharacters(in: .newlines))
        f.otherWorkTree = top.status != 0 || topReal == nil || topReal != realCasePath(e.path)
        f.filesInSubmoduleFolder = hasFilesInSubmoduleFolder(e.path)
        // A git status that fails or times out counts as dirty: keep it.
        // Explicit flags: the user's config can hide untracked files.
        // A folder git cannot read gives only a warning on stderr: dirty.
        let st = gitWithErrors(["--no-optional-locks", "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], in: e.path)
        f.dirty = st.status != 0 || !st.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || st.err.contains("could not open directory")
        if !f.dirty {
            // `git ls-files -v`: lowercase = assume-unchanged, S = skip-worktree.
            let ls = git(["ls-files", "-v"], in: e.path)
            f.hiddenChanges = ls.status != 0 || ls.out.split(separator: "\n").contains { line in
                guard let c = line.first else { return false }
                return c.isLowercase || c == "S"
            }
        }
        if !f.dirty && !f.hiddenChanges {
            f.contentChanged = hasContentChanges(e.path)
            if !f.contentChanged { f.filtered = hasFilteredFiles(e.path) }
        }
        if !f.dirty && !f.hiddenChanges && !f.contentChanged {
            f.nestedGit = hasNestedGit(e.path)
            f.undeletable = hasUndeletableFiles(e.path)
            f.reflogOnlyCommits = hasReflogOnlyCommits(e.path)
        }
        if e.detached || e.branch == nil {
            let refs = git(["branch", "-a", "--contains", e.head], in: repo).out
            f.detachedUnreachable = refs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        f.ignoredDiffers = ignoredFileThatDiffers(worktree: e.path, main: repo)
        return WorktreeRules.verdict(f, now: now)
    }

    /// Any entry named .git (any case) below the top of `path`. True when
    /// find fails or takes more than 2 minutes.
    static func hasNestedGit(_ path: String) -> Bool {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/find")
        p.arguments = [path, "-mindepth", "2", "-iname", ".git", "-print", "-quit"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return true }
        killAfter(p, seconds: 120)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationReason == .exit else { return true }
        // find exits 1 when a folder cannot be read: keep, to be safe.
        return p.terminationStatus != 0 || !data.isEmpty
    }

    /// Compare every tracked file with HEAD by content: a fresh index from
    /// HEAD (in a temporary file), refreshed by reading each file. True on
    /// any difference, or when git fails.
    static func hasContentChanges(_ path: String) -> Bool {
        let idx = FileManager.default.temporaryDirectory.appendingPathComponent("devpulse-index-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: idx) }
        let env = ["GIT_INDEX_FILE": idx]
        guard gitWithErrors(["read-tree", "HEAD"], in: path, extraEnv: env).status == 0 else { return true }
        _ = gitWithErrors(["update-index", "-q", "--really-refresh"], in: path, timeout: 300, extraEnv: env)
        let d = gitWithErrors(["diff-files", "--name-only"], in: path, timeout: 300, extraEnv: env)
        return d.status != 0 || !d.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The worktree's own git folder, from its .git file (only a small
    /// regular file is read; a relative gitdir line is resolved).
    static func gitDir(ofWorktree path: String) -> String? {
        let gitFile = path + "/.git"
        var st = stat()
        guard lstat(gitFile, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 4096,
              let text = try? String(contentsOfFile: gitFile, encoding: .utf8),
              let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir: ") }) else { return nil }
        var dir = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
        if !dir.hasPrefix("/") { dir = path + "/" + dir }
        return dir
    }

    /// A mounted file system at or below `path` (other than the one it is on).
    static func hasMountInside(_ path: String) -> Bool {
        // getfsstat with our own buffer: getmntinfo shares one static
        // buffer, and the scan runs on many threads.
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return true }
        let cap = Int(count) + 8
        let buf = UnsafeMutablePointer<statfs>.allocate(capacity: cap)
        defer { buf.deallocate() }
        let n = getfsstat(buf, Int32(cap * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard n > 0 else { return true }
        let real = realCasePath(path) ?? path
        for i in 0..<Int(n) {
            let on = withUnsafePointer(to: buf[i].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if on != "/" && (WorktreeRules.isInside(on, path) || WorktreeRules.isInside(on, real)) { return true }
        }
        return false
    }

    /// The path as the file system stores it (real case, no symlinks).
    static func realCasePath(_ path: String) -> String? {
        // Only a folder: open() on a FIFO blocks for ever.
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_DIRECTORY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1 else { return nil }
        return String(cString: buf)
    }

    /// A gitlink (submodule) folder that has entries but no .git. True when
    /// git fails.
    static func hasFilesInSubmoduleFolder(_ path: String) -> Bool {
        let staged = git(["ls-files", "-s", "-z"], in: path)
        guard staged.status == 0 else { return true }
        let fm = FileManager.default
        for rec in staged.out.split(separator: "\0") where rec.hasPrefix("160000 ") {
            guard let tab = rec.firstIndex(of: "\t") else { continue }
            let dir = path + "/" + rec[rec.index(after: tab)...]
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            if !names.isEmpty && !names.contains(".git") { return true }
        }
        return false
    }

    /// Any tracked file with a filter or ident attribute. True when git fails.
    static func hasFilteredFiles(_ path: String) -> Bool {
        let files = git(["ls-files", "-z"], in: path)
        guard files.status == 0 else { return true }
        if files.out.isEmpty { return false }
        // ident too: its clean step collapses "$Id: ... $", so an edit there hides.
        let attrs = git(["check-attr", "-z", "--stdin", "filter", "ident"], in: path, input: files.out)
        guard attrs.status == 0 else { return true }
        // -z output: path NUL attribute NUL value NUL
        let parts = attrs.out.split(separator: "\0", omittingEmptySubsequences: false)
        var i = 2
        while i < parts.count {
            if parts[i] != "unspecified" && parts[i] != "unset" { return true }
            i += 3
        }
        return false
    }

    /// Any file with an immutable flag, or a folder without write
    /// permission. True when find fails or takes more than 2 minutes.
    static func hasUndeletableFiles(_ path: String) -> Bool {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/find")
        p.arguments = [path, "(", "-flags", "+uchg", "-o", "-flags", "+schg", "-o", "-flags", "+uappnd", "-o", "-flags", "+sappnd",
                       "-o", "-acl", "-o", "-type", "d", "!", "-perm", "-u+w", ")", "-print", "-quit"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return true }
        killAfter(p, seconds: 120)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationReason == .exit else { return true }
        return p.terminationStatus != 0 || !data.isEmpty
    }

    /// The worktree's own git folder in the main repo (.git/worktrees/X),
    /// found by its gitdir file.
    static func adminDir(for path: String, repo: String) -> String? {
        let base = repo + "/.git/worktrees"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base) else { return nil }
        for n in names {
            let file = "\(base)/\(n)/gitdir"
            var st = stat()
            guard lstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 4096 else { continue }
            let gd = (try? String(contentsOfFile: file, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if gd == path + "/.git" { return "\(base)/\(n)" }
        }
        return nil
    }

    /// Commits in the worktree's own HEAD reflog that no branch, remote
    /// or tag holds (made on a detached HEAD, then left), and refs that
    /// live only in this worktree. True when git fails.
    static func hasReflogOnlyCommits(_ path: String, extra: [String] = []) -> Bool {
        func git(_ args: [String], in dir: String, input: String? = nil) -> (status: Int32, out: String) {
            WorktreeScanner.git(extra + args, in: dir, input: input)
        }
        let own = git(["for-each-ref", "--format=%(refname)", "refs/worktree", "refs/bisect"], in: path)
        guard own.status == 0 else { return true }
        if !own.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        // "--": a file named HEAD must not make the argument ambiguous.
        // No reflog gives status 0 and no output; any failure keeps it.
        let log = git(["rev-list", "--walk-reflogs", "HEAD", "--"], in: path)
        guard log.status == 0 else { return true }
        var shas = Set(log.out.split(separator: "\n").map(String.init).filter { $0.count >= 40 })
        // ORIG_HEAD (after a reset or rebase) can hold the only pointer to
        // a commit when the reflog is off.
        let orig = git(["rev-parse", "--verify", "-q", "ORIG_HEAD"], in: path).out.trimmingCharacters(in: .whitespacesAndNewlines)
        if orig.count >= 40 { shas.insert(orig) }
        guard !shas.isEmpty else { return false }
        let left = git(["rev-list", "--stdin", "--not", "--branches", "--remotes", "--tags"], in: path,
                       input: shas.joined(separator: "\n") + "\n")
        return left.status != 0 || !left.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The newest of: the HEAD commit, and the worktree's own git files
    /// (HEAD, index, logs/HEAD), which change on checkout, commit and add.
    static func lastActivity(of e: WorktreeEntry, repo: String) -> Date {
        var dates: [Date] = []
        if let t = Double(git(["log", "-1", "--format=%ct", e.head], in: repo).out.trimmingCharacters(in: .whitespacesAndNewlines)) {
            dates.append(Date(timeIntervalSince1970: t))
        }
        let gitFile = "\(e.path)/.git"
        // Read the .git file only when it is a small regular file: a FIFO
        // there would block for ever. Anything else: treat as active now.
        var st = stat()
        guard lstat(gitFile, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 4096 else { return Date() }
        if let text = try? String(contentsOfFile: gitFile, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir: ") }) {
            var gitdir = String(line.dropFirst(8))
            if !gitdir.hasPrefix("/") { gitdir = e.path + "/" + gitdir }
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

    /// Names of whole ignored folders that tools make again: removing them
    /// loses nothing. Only for a folder entry, by its own name: a file is
    /// never skipped because of the name of a folder above it.
    static let rebuildableFolders: Set<String> = [
        "node_modules", ".next", ".nuxt", ".svelte-kit", ".turbo", "dist", "build", "target",
        ".venv", "venv", "__pycache__", "coverage", ".pnpm-store", ".parcel-cache", ".expo",
        "DerivedData", ".gradle", "Pods", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".esbuild", ".angular", ".docusaurus", "storybook-static", "test-results",
        "playwright-report",
    ]
    /// Exact relative paths that are rebuildable (Yarn's own state).
    static let rebuildablePaths: Set<String> = [
        ".yarn/cache", ".yarn/install-state.gz", ".yarn/unplugged", ".yarn/build-state.yml",
    ]

    /// Generic folder names that people also use for their own files:
    /// rebuildable only next to a manifest of a tool that makes them.
    static let manifestFor: [String: [String]] = [
        "build": ["package.json", "pyproject.toml", "setup.py", "build.gradle", "build.gradle.kts", "Package.swift", "CMakeLists.txt"],
        "dist": ["package.json", "pyproject.toml", "setup.py"],
        "target": ["Cargo.toml", "pom.xml"],
        "coverage": ["package.json"],
        "venv": ["pyproject.toml", "requirements.txt", "setup.py"],
        ".venv": ["pyproject.toml", "requirements.txt", "setup.py"],
    ]

    /// `entry` as git ls-files --directory prints it: a folder ends in "/".
    /// `root`: the worktree, to look for the manifest of a generic name.
    static func isRebuildable(_ entry: String, root: String? = nil) -> Bool {
        let isFolder = entry.hasSuffix("/")
        let rel = isFolder ? String(entry.dropLast()) : entry
        if rebuildablePaths.contains(rel) { return true }
        let name = (rel as NSString).lastPathComponent
        if isFolder, let manifests = manifestFor[name] {
            guard let root else { return false }
            let dir = root + "/" + (rel as NSString).deletingLastPathComponent
            return manifests.contains { FileManager.default.fileExists(atPath: dir + "/" + $0) }
        }
        if isFolder { return rebuildableFolders.contains(name) }
        return name == ".DS_Store" || name == ".eslintcache" || name == "next-env.d.ts"
            || name.hasSuffix(".tsbuildinfo") || name.hasSuffix(".pyc")
    }

    /// The first ignored file or folder in `worktree` that is not
    /// rebuildable and is missing from `main` or has other content there.
    /// Nil when there is none. Reads at most `budgetBytes`: past that the
    /// entry counts as different (keep).
    static func ignoredFileThatDiffers(worktree: String, main: String, budgetBytes: Int = 256 << 20) -> String? {
        // --directory: a folder that is ignored as a whole is one entry.
        let r = git(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], in: worktree)
        guard r.status == 0 else { return "(cannot list ignored files)" }
        var budget = budgetBytes
        for raw in r.out.split(separator: "\0") {
            let entry = String(raw)
            if entry.isEmpty || isRebuildable(entry, root: worktree) { continue }
            let rel = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            // A symlink: git deletes the link, never what it points to.
            var st = stat()
            if lstat(worktree + "/" + rel, &st) == 0, st.st_mode & S_IFMT == S_IFLNK { continue }
            // The main copy must not live inside the worktree (via a symlink).
            let mainReal = URL(fileURLWithPath: main + "/" + rel).resolvingSymlinksInPath().path
            let wtReal = URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path
            if WorktreeRules.isInside(mainReal, wtReal) { return rel }
            if !sameTree(worktree + "/" + rel, main + "/" + rel, budget: &budget) { return rel }
        }
        return nil
    }

    /// True when `a` and `b` have the same type and content, folders
    /// compared in full. Uses lstat: symlinks compare by target. Sockets,
    /// FIFOs and devices count as different (FileManager.contentsEqual
    /// throws an exception on them that Swift cannot catch).
    static func sameTree(_ a: String, _ b: String, budget: inout Int) -> Bool {
        var sa = stat(), sb = stat()
        guard lstat(a, &sa) == 0, lstat(b, &sb) == 0 else { return false }
        // The same file (a symlinked folder in main points into the
        // worktree): main holds no copy of its own.
        if sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino { return false }
        let ta = sa.st_mode & S_IFMT, tb = sb.st_mode & S_IFMT
        guard ta == tb else { return false }
        let fm = FileManager.default
        switch ta {
        case S_IFLNK:
            return (try? fm.destinationOfSymbolicLink(atPath: a)) == (try? fm.destinationOfSymbolicLink(atPath: b))
        case S_IFREG:
            guard sa.st_size == sb.st_size else { return false }
            budget -= Int(sa.st_size) * 2
            guard budget >= 0 else { return false }
            return filesEqual(a, b)
        case S_IFDIR:
            guard let la = try? fm.contentsOfDirectory(atPath: a).filter({ $0 != ".DS_Store" }).sorted(),
                  let lb = try? fm.contentsOfDirectory(atPath: b).filter({ $0 != ".DS_Store" }).sorted(),
                  la == lb else { return false }
            for name in la {
                budget -= 4096
                guard budget >= 0, sameTree(a + "/" + name, b + "/" + name, budget: &budget) else { return false }
            }
            return true
        default:
            return false
        }
    }

    private static func filesEqual(_ a: String, _ b: String) -> Bool {
        guard let ha = FileHandle(forReadingAtPath: a), let hb = FileHandle(forReadingAtPath: b) else { return false }
        defer { try? ha.close(); try? hb.close() }
        do {
            while true {
                let da = try ha.read(upToCount: 1 << 20) ?? Data()
                let db = try hb.read(upToCount: 1 << 20) ?? Data()
                if da != db { return false }
                if da.isEmpty { return true }
            }
        } catch {
            return false  // a read error: not known to be equal
        }
    }

    /// lsof -F prints a newline, tab or backslash in a name as \n, \t, \\.
    static func unescapeLsof(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = "", it = s.makeIterator()
        while let c = it.next() {
            guard c == "\\", let n = it.next() else { out.append(c); continue }
            switch n {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "r": out.append("\r")
            case "\\": out.append("\\")
            default: out.append(c); out.append(n)
            }
        }
        return out
    }

    /// The working folder of every process of this user. Nil when lsof
    /// gives nothing: then DevPulse cannot know which worktrees are in use.
    static func processWorkingFolders() -> [String]? {
        let out = runTool("/usr/sbin/lsof", ["-a", "-u", NSUserName(), "-d", "cwd", "-Fn"])
        let list = out.split(separator: "\n").compactMap { $0.hasPrefix("n") ? unescapeLsof(String($0.dropFirst())) : nil }
        return list.isEmpty ? nil : list
    }

    @discardableResult
    static func git(_ args: [String], in dir: String, timeout: Double = 60, input: String? = nil) -> (status: Int32, out: String) {
        let r = gitWithErrors(args, in: dir, timeout: timeout, input: input)
        return (r.status, r.out)
    }

    /// git with stdout and stderr. stderr goes to a temporary file, so that
    /// neither pipe can fill up and block git.
    static func gitWithErrors(_ args: [String], in dir: String, timeout: Double = 60,
                              input: String? = nil, extraEnv: [String: String] = [:]) -> (status: Int32, out: String, err: String) {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        // Read real file content: no fsmonitor, no untracked cache, and full
        // stat checks. These settings can hide changes from git status.
        p.arguments = ["-C", dir, "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                       "-c", "core.trustctime=true", "-c", "core.checkStat=default", "-c", "core.ignoreStat=false"] + args
        p.standardOutput = pipe
        let errURL = FileManager.default.temporaryDirectory.appendingPathComponent("devpulse-git-\(UUID().uuidString).err")
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let errHandle = FileHandle(forWritingAtPath: errURL.path)
        p.standardError = errHandle ?? FileHandle.nullDevice
        defer { try? errHandle?.close(); try? FileManager.default.removeItem(at: errURL) }
        // stdin from a file, not a pipe: when git exits before it reads
        // all of a pipe, the write gets SIGPIPE and stops the app.
        var inURL: URL?
        var inHandle: FileHandle?
        if let input {
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("devpulse-git-\(UUID().uuidString).in")
            guard (try? Data(input.utf8).write(to: u)) != nil, let h = FileHandle(forReadingAtPath: u.path) else { return (-1, "", "") }
            p.standardInput = h
            inURL = u
            inHandle = h
        }
        defer {
            try? inHandle?.close()
            if let inURL { try? FileManager.default.removeItem(at: inURL) }
        }
        // No GIT_DIR, GIT_INDEX_FILE or other GIT_* from the caller (a git
        // hook or alias): -C must decide which repo git reads.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        for (k, v) in extraEnv { env[k] = v }
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        guard (try? p.run()) != nil else { return (-1, "", "") }
        terminateAfter(p, seconds: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        return (p.terminationStatus, String(decoding: data, as: UTF8.self), err)
    }
}

// MARK: - Remove

struct WorktreeRemoval {
    var removed: [String] = []
    var failed: [(path: String, reason: String)] = []
    var freedMB = 0
    /// Another clean held the lock: nothing was tried.
    var busy = false
}

/// The signal that came while a worktree was aside (see holdSignals).
nonisolated(unsafe) var devpulsePendingSignal: Int32 = 0

enum WorktreeCleaner {
    static let asideSuffix = ".devpulse-removing"
    static let markerName = "devpulse-aside"

    /// The original path, when DevPulse moved this worktree aside: a marker
    /// file in its git folder holds it. Nil for any other worktree, also
    /// one that a user named *.devpulse-removing.
    static func asideMarker(_ path: String) -> String? {
        guard let admin = WorktreeScanner.gitDir(ofWorktree: path) else { return nil }
        let file = admin + "/" + markerName
        var st = stat()
        guard lstat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size < 4096 else { return nil }
        guard let text = (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .newlines),
              text.hasPrefix("/") else { return nil }
        return text
    }

    @discardableResult
    static func setMarker(_ path: String, original: String?) -> Bool {
        guard let admin = WorktreeScanner.gitDir(ofWorktree: path) else { return false }
        let file = admin + "/" + markerName
        if let original { return (try? original.write(toFile: file, atomically: true, encoding: .utf8)) != nil }
        try? FileManager.default.removeItem(atPath: file)
        return true
    }

    /// Tracked files missing from the folder: git started to delete it.
    static func lostTrackedFiles(_ path: String) -> Bool {
        let r = WorktreeScanner.git(["ls-files", "--deleted"], in: path)
        return r.status != 0 || !r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func lastLine(_ text: String) -> String {
        text.split(separator: "\n").last.map { String($0).replacingOccurrences(of: "fatal: ", with: "") } ?? "no reason given"
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        a == b || URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    /// git worktree move, made safe: nothing may be at `dest` (git would
    /// move the worktree into a folder there), and afterwards git must list
    /// the worktree at `dest`. When git fails after its rename (it renames
    /// first, then writes its own data), the folder is renamed back.
    /// Returns nil on success, else the reason.
    static func move(_ src: String, to dest: String, repo: String, force: Bool) -> String? {
        var st = stat()
        if lstat(dest, &st) == 0 { return "\(dest) already exists" }
        let args = ["worktree", "move"] + (force ? ["-f", "-f"] : []) + [src, dest]
        let r = WorktreeScanner.gitWithErrors(args, in: repo, timeout: 120)
        let fm = FileManager.default
        if r.status != 0 {
            if !fm.fileExists(atPath: src) && fm.fileExists(atPath: dest) && rename(dest, src) != 0 {
                return "git failed half way (\(lastLine(r.err))); the folder is at \(dest)"
            }
            return lastLine(r.err)
        }
        let list = WorktreeRules.parsePorcelain(WorktreeScanner.git(["worktree", "list", "--porcelain", "-z"], in: repo).out)
        guard list.contains(where: { samePath($0.path, dest) }) else { return "git does not list it at \(dest) after the move" }
        return nil
    }

    /// Undo DevPulse's own move (also for a worktree locked in the
    /// meantime: -f -f). Returns the text for the report.
    static func moveBack(_ aside: String, to path: String, repo: String, why: String) -> String {
        if let err = move(aside, to: path, repo: repo, force: true) {
            // The marker stays: the next --clean moves it back.
            appendGuardrailLog("Worktree left aside: \(aside) (\(err))")
            return "\(why). It could not move back (\(err)): it is at \(aside). The next devpulse worktrees --clean moves it back, or: git -C \(repo) worktree move \(aside) \(path)"
        }
        setMarker(path, original: nil)
        return why
    }

    /// Only the CLI holds signals: handlers are process-wide, and the app
    /// can run two cleans on different threads.
    static var holdsSignals = false

    /// Hold SIGINT, SIGTERM and SIGHUP while one worktree is aside. A
    /// signal in that time is kept, and acts at the release.
    static func holdSignals() -> [Int32: sig_t?] {
        guard holdsSignals else { return [:] }
        var old: [Int32: sig_t?] = [:]
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] { old[sig] = signal(sig) { s in devpulsePendingSignal = s } }
        return old
    }

    static func releaseSignals(_ old: [Int32: sig_t?]) {
        for (sig, h) in old { signal(sig, h ?? SIG_DFL) }
        if devpulsePendingSignal != 0 { raise(devpulsePendingSignal) }
    }

    /// One clean at a time, across the app and the CLI. Nil when another
    /// clean runs.
    static func takeCleanLock() -> Int32? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("DevPulse")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("worktree-clean.lock").path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    /// Worktrees left at <path>.devpulse-removing by a run that was stopped
    /// (SIGKILL, a crash): move each back when its old path is free.
    static func restoreLeftAside(repo: String) -> [String] {
        let list = WorktreeRules.parsePorcelain(WorktreeScanner.git(["worktree", "list", "--porcelain", "-z"], in: repo).out)
        var notes: [String] = []
        for e in list {
            guard let original = asideMarker(e.path) else { continue }
            // Act only on a worktree exactly where DevPulse put it. Back at
            // its place, or moved on by the user: drop the marker only.
            guard e.path == original + asideSuffix || samePath(e.path, original + asideSuffix) else {
                setMarker(e.path, original: nil)
                continue
            }
            // Removal stopped half way: never put a broken checkout back.
            if lostTrackedFiles(e.path) {
                notes.append("\(e.path): a removal stopped half way (tracked files are gone). Look at it by hand; it stays there")
                continue
            }
            // No -f -f here: a lock now is the user's, not DevPulse's.
            if let err = move(e.path, to: original, repo: repo, force: false) {
                notes.append("\(e.path) was left aside by an earlier run and could not move back (\(err))")
            } else {
                setMarker(original, original: nil)
                notes.append("moved \(e.path) back to \(original)")
                appendGuardrailLog("Worktree moved back after an interrupted run: \(original)")
            }
        }
        return notes
    }

    static func adminDirGone(_ path: String, repo: String) -> Bool {
        FileManager.default.fileExists(atPath: path) && WorktreeScanner.adminDir(for: path, repo: repo) == nil
    }

    /// Remove the removable worktrees in `report`, and prune the repos with
    /// missing ones. Checks each one again just before: a process may have
    /// started in it since the scan. Blocks.
    static func clean(_ report: WorktreeReport, progress: ((String) -> Void)? = nil) -> WorktreeRemoval {
        var result = WorktreeRemoval()
        guard let lockFD = takeCleanLock() else {
            result.failed = report.removable.map { ($0.path, "another worktree clean runs now") }
            result.busy = true
            progress?("Another worktree clean runs now (the app or a terminal). Try again when it is done.")
            return result
        }
        defer { flock(lockFD, LOCK_UN); close(lockFD) }
        // The scan can be an hour old: check each worktree again, all the
        // checks, just before it goes.
        let byRepo = Dictionary(grouping: report.removable, by: \.repo)
        for repo in Set(report.items.map(\.repo)) {
            for note in restoreLeftAside(repo: repo) { progress?(note) }
        }
        for (repo, items) in byRepo {
            let entries = WorktreeRules.parsePorcelain(WorktreeScanner.git(["worktree", "list", "--porcelain", "-z"], in: repo).out)
            let defaultRef = WorktreeScanner.defaultBranchRef(repo)
            let gone = WorktreeScanner.goneBranches(repo)
            for item in items {
                guard let i = entries.firstIndex(where: { $0.path == item.path }) else {
                    result.failed.append((item.path, "no longer a worktree"))
                    continue
                }
                // A fresh process list for each one: a removal can take minutes.
                let now = WorktreeScanner.verdict(for: entries[i], isMain: i == 0, repo: repo, defaultRef: defaultRef,
                                                  gone: gone, cwds: WorktreeScanner.processWorkingFolders(),
                                                  otherWorktrees: entries.map(\.path), now: Date())
                guard now.isRemovable else {
                    if case .keep(let why) = now { result.failed.append((item.path, why)) }
                    progress?("kept \(item.path): changed since the scan")
                    continue
                }
                // The checks take minutes; a tool can write in the meantime.
                // So first move the worktree aside: a tool that writes to the
                // old path then gets an error, not a silent loss. Then check
                // it again in its new place, and remove it only then.
                let aside = item.path + WorktreeCleaner.asideSuffix
                // Signals wait until the worktree is removed or back in place.
                let held = WorktreeCleaner.holdSignals()
                defer { WorktreeCleaner.releaseSignals(held) }
                guard WorktreeCleaner.setMarker(item.path, original: item.path) else {
                    result.failed.append((item.path, "could not write DevPulse's marker in its git folder"))
                    continue
                }
                if let err = WorktreeCleaner.move(item.path, to: aside, repo: repo, force: false) {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: aside) && !fm.fileExists(atPath: item.path) {
                        // git moved it, then something failed: move it back.
                        let text = WorktreeCleaner.moveBack(aside, to: item.path, repo: repo, why: "move aside failed: \(err)")
                        result.failed.append((item.path, text))
                        continue
                    }
                    WorktreeCleaner.setMarker(item.path, original: nil)
                    result.failed.append((item.path, "not moved aside: \(err)"))
                    progress?("kept \(item.path): not moved aside: \(err)")
                    continue
                }
                let moved = WorktreeRules.parsePorcelain(WorktreeScanner.git(["worktree", "list", "--porcelain", "-z"], in: repo).out)
                let again: WorktreeVerdict = moved.firstIndex(where: { WorktreeCleaner.samePath($0.path, aside) }).map { j in
                    WorktreeScanner.verdict(for: moved[j], isMain: j == 0, repo: repo, defaultRef: defaultRef, gone: gone,
                                            cwds: WorktreeScanner.processWorkingFolders(), otherWorktrees: moved.map(\.path), now: Date(),
                                            movedByThisRun: true)
                } ?? .keep("not found after the move")
                guard again.isRemovable else {
                    let why: String = { if case .keep(let w) = again { return w }; return "changed" }()
                    let text = WorktreeCleaner.moveBack(aside, to: item.path, repo: repo, why: why)
                    result.failed.append((item.path, text))
                    progress?("kept \(item.path): \(text)")
                    continue
                }
                let r = WorktreeScanner.gitWithErrors(["worktree", "remove", aside], in: repo, timeout: 600)
                if r.status == 0 {
                    result.removed.append(item.path)
                    result.freedMB += item.sizeMB ?? 0
                    progress?("removed \(item.path)")
                } else if adminDirGone(aside, repo: repo) {
                    // git 2.39 deletes its own data even when the folder
                    // delete fails: the rest of the folder stays, orphaned.
                    result.failed.append((item.path, "git deleted part of the folder, then stopped: look at \(aside) by hand"))
                    appendGuardrailLog("Worktree removal stopped half way: \(aside)")
                    progress?("half removed \(item.path)")
                } else if WorktreeCleaner.lostTrackedFiles(aside) {
                    // git stopped half way (a timeout): files are gone. Do not
                    // move a broken checkout back as if it were kept.
                    result.failed.append((item.path, "git stopped half way (\(WorktreeCleaner.lastLine(r.err))): look at \(aside) by hand"))
                    appendGuardrailLog("Worktree removal stopped half way: \(aside)")
                    progress?("half removed \(item.path)")
                } else {
                    let why = "git refused: " + WorktreeCleaner.lastLine(r.err)
                    let text = WorktreeCleaner.moveBack(aside, to: item.path, repo: repo, why: why)
                    result.failed.append((item.path, text))
                    progress?("kept \(item.path): \(text)")
                }
            }
        }
        // No git worktree prune, ever: it acts on every missing worktree of
        // a repo (offline disks too), and deletes commits that only a
        // deleted worktree's git data holds. "prune" items are only shown.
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
func thinLocalSnapshots(allowPassword: Bool = true) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
    p.arguments = ["thinlocalsnapshots", "/", "999999999999", "4"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil {
        killAfter(p, seconds: 300)
        p.waitUntilExit()
        if p.terminationStatus == 0 { return true }
    }
    // The password dialog only after a click, never from a background check.
    return allowPassword && runAsAdmin("/usr/bin/tmutil thinlocalsnapshots / 999999999999 4")
}
