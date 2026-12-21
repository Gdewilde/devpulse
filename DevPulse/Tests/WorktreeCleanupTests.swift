import XCTest
@testable import DevPulse

final class WorktreeCleanupTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    func idle(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }

    func testParsePorcelain() {
        let text = """
        worktree /r/main
        HEAD aaa
        branch refs/heads/main

        worktree /r/wt-a
        HEAD bbb
        branch refs/heads/feat/a
        locked reason

        worktree /r/wt-b
        HEAD ccc
        detached
        prunable gitdir file points to non-existent location

        """
        let e = WorktreeRules.parsePorcelain(text)
        XCTAssertEqual(e.count, 3)
        XCTAssertEqual(e[0].branch, "main")
        XCTAssertEqual(e[1].branch, "feat/a")
        XCTAssertTrue(e[1].locked)
        XCTAssertTrue(e[2].detached)
        XCTAssertTrue(e[2].prunable)
        XCTAssertNil(e[2].branch)
        XCTAssertEqual(e[2].head, "ccc")
    }

    func testKeepsWhatCanHoldWork() {
        var f = WorktreeFacts()
        f.lastActivity = idle(60)
        f.merged = true
        XCTAssertTrue(WorktreeRules.verdict(f, now: now).isRemovable)

        var g = f; g.dirty = true
        XCTAssertEqual(WorktreeRules.verdict(g, now: now), .keep("has uncommitted changes"))
        g = f; g.inUse = true
        XCTAssertFalse(WorktreeRules.verdict(g, now: now).isRemovable)
        g = f; g.locked = true
        XCTAssertFalse(WorktreeRules.verdict(g, now: now).isRemovable)
        g = f; g.ignoredDiffers = "dev.db"
        XCTAssertFalse(WorktreeRules.verdict(g, now: now).isRemovable)
        g = f; g.detachedUnreachable = true
        XCTAssertFalse(WorktreeRules.verdict(g, now: now).isRemovable)
        g = f; g.managedBy = "Orca"
        XCTAssertEqual(WorktreeRules.verdict(g, now: now), .keep("managed by Orca"))
        g = f; g.isMain = true
        XCTAssertFalse(WorktreeRules.verdict(g, now: now).isRemovable)
    }

    func testIdleTimes() {
        var f = WorktreeFacts()
        f.lastActivity = idle(5)
        XCTAssertFalse(WorktreeRules.verdict(f, now: now).isRemovable, "an open branch needs 14 idle days")
        f.lastActivity = idle(15)
        XCTAssertTrue(WorktreeRules.verdict(f, now: now).isRemovable)

        var m = WorktreeFacts()
        m.upstreamGone = true
        m.lastActivity = idle(1)
        XCTAssertFalse(WorktreeRules.verdict(m, now: now).isRemovable, "a finished branch needs 2 idle days")
        m.lastActivity = idle(3)
        XCTAssertEqual(WorktreeRules.verdict(m, now: now), .remove("branch deleted on the remote, idle 3 days"))
    }

    func testMissingFolderIsPruned() {
        var f = WorktreeFacts()
        f.prunable = true
        XCTAssertEqual(WorktreeRules.verdict(f, now: now), .prune)
    }

    func testDirtyIsCheckedOnlyAfterCheapChecks() {
        var f = WorktreeFacts()
        f.lastActivity = idle(1)
        XCTAssertNotNil(WorktreeRules.verdictBeforeStatus(f, now: now), "skip git status for an active worktree")
        f.lastActivity = idle(30)
        XCTAssertNil(WorktreeRules.verdictBeforeStatus(f, now: now))
    }

    func testIsInsideIsPathAware() {
        XCTAssertTrue(WorktreeRules.isInside("/a/wt", "/a/wt"))
        XCTAssertTrue(WorktreeRules.isInside("/a/wt/src", "/a/wt"))
        XCTAssertFalse(WorktreeRules.isInside("/a/wt-2", "/a/wt"))
    }

    func testOrcaWorktreesAreManaged() {
        XCTAssertEqual(WorktreeRules.manager(of: "/Users/x/orca/workspaces/unify/task-1"), "Orca")
        XCTAssertNil(WorktreeRules.manager(of: "/Users/x/Apps/unify-wt-1"))
    }

    func testLockedWinsOverPrunable() {
        var f = WorktreeFacts()
        f.locked = true
        f.prunable = true
        XCTAssertEqual(WorktreeRules.verdict(f, now: now), .keep("locked"))
    }

    func testRebuildable() {
        XCTAssertTrue(WorktreeScanner.isRebuildable("node_modules/"))
        XCTAssertTrue(WorktreeScanner.isRebuildable("packages/web/.next/"))
        XCTAssertTrue(WorktreeScanner.isRebuildable(".yarn/cache/"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("run.log"), "an agent's log can be the only record")
        XCTAssertFalse(WorktreeScanner.isRebuildable(".cache/"), "a tool can keep a database in .cache")
        XCTAssertFalse(WorktreeScanner.isRebuildable(".env.local"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("dev.db"))
        XCTAssertFalse(WorktreeScanner.isRebuildable(".dev.vars"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("thoughts/"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("tmp/"), "scratch folders hold notes and plans")
        XCTAssertFalse(WorktreeScanner.isRebuildable("deploy/build/prod.env"), "a file is never skipped for a parent folder name")
        XCTAssertFalse(WorktreeScanner.isRebuildable("node_modules"), "a file named like a folder is not a folder")
    }

    func testSameTreeDoesNotCrashOnSocketsOrFifos() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? fm.removeItem(atPath: base) }
        for side in ["a", "b"] {
            try fm.createDirectory(atPath: "\(base)/\(side)/run", withIntermediateDirectories: true)
            XCTAssertEqual(mkfifo("\(base)/\(side)/run/fifo", 0o600), 0)
            try "same".write(toFile: "\(base)/\(side)/run/x.txt", atomically: true, encoding: .utf8)
        }
        var budget = 1 << 20
        XCTAssertFalse(WorktreeScanner.sameTree("\(base)/a/run", "\(base)/b/run", budget: &budget), "a FIFO counts as different")
        try fm.removeItem(atPath: "\(base)/a/run/fifo"); try fm.removeItem(atPath: "\(base)/b/run/fifo")
        budget = 1 << 20
        XCTAssertTrue(WorktreeScanner.sameTree("\(base)/a/run", "\(base)/b/run", budget: &budget))
        budget = 3
        XCTAssertFalse(WorktreeScanner.sameTree("\(base)/a/run", "\(base)/b/run", budget: &budget), "past the budget: keep")
    }

    /// A real repo with a worktree: ignored files other than rebuildable
    /// folders must match the main checkout.
    func testIgnoredFilesMustMatchTheMainCheckout() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        let main = base.appendingPathComponent("main").path, wt = base.appendingPathComponent("wt").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        func write(_ text: String, _ path: String) throws {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        }
        git("init", "-q", in: main)
        try write(".env*\nnode_modules/\n*.db\nnotes/\n", main + "/.gitignore")
        try write("a", main + "/a.txt")
        git("add", ".", in: main)
        git("commit", "-qm", "init", in: main)
        git("worktree", "add", "-q", wt, "-b", "wt", in: main)

        try write("A=1", main + "/.env")
        try write("A=1", wt + "/.env")
        try write("x", wt + "/node_modules/pkg/index.js")
        XCTAssertNil(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), "same .env, node_modules is rebuildable")

        try fm.createSymbolicLink(atPath: wt + "/shared.db", withDestinationPath: "/nonexistent/shared.db")
        XCTAssertNil(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), "a symlink loses no data")

        try write("rows", wt + "/dev.db")
        XCTAssertEqual(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), "dev.db")
        try fm.removeItem(atPath: wt + "/dev.db")

        try write("idea", wt + "/notes/plan.md")
        XCTAssertEqual(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), "notes")
        try write("idea", main + "/notes/plan.md")
        XCTAssertNil(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), "the same folder in main")

        try write("A=2", wt + "/.env")
        XCTAssertEqual(WorktreeScanner.ignoredFileThatDiffers(worktree: wt, main: main), ".env")
    }

    /// Scan, then a file appears, then clean: the recheck keeps the worktree.
    func testCleanChecksAgainBeforeRemoving() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + args
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_DATE"] = "2026-01-01T10:00:00"; env["GIT_COMMITTER_DATE"] = "2026-01-01T10:00:00"
            p.environment = env
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        try "*.db\n".write(toFile: main + "/.gitignore", atomically: true, encoding: .utf8)
        git("add", ".", in: main)
        git("commit", "-qm", "init", in: main)
        let keep = root.appendingPathComponent("wt-keep").path, go = root.appendingPathComponent("wt-go").path
        git("worktree", "add", "-q", keep, "-b", "keep", in: main)
        git("worktree", "add", "-q", go, "-b", "go", in: main)
        let old = Date(timeIntervalSinceNow: -30 * 86400)
        for name in ["wt-keep", "wt-go"] {
            for f in ["HEAD", "index", "logs/HEAD"] {
                try? fm.setAttributes([.modificationDate: old], ofItemAtPath: main + "/.git/worktrees/\(name)/\(f)")
            }
        }

        let report = WorktreeScanner.scan(root: root.path, withSizes: false, cwds: [])
        func names(_ paths: [String]) -> [String] { paths.map { ($0 as NSString).lastPathComponent }.sorted() }
        XCTAssertEqual(names(report.removable.map(\.path)), ["wt-go", "wt-keep"])

        try "rows".write(toFile: keep + "/dev.db", atomically: true, encoding: .utf8)
        let result = WorktreeCleaner.clean(report)
        XCTAssertEqual(names(result.removed), ["wt-go"])
        XCTAssertEqual(names(result.failed.map(\.path)), ["wt-keep"])
        XCTAssertTrue(fm.fileExists(atPath: keep + "/dev.db"), "the new ignored file is kept")
        XCTAssertFalse(fm.fileExists(atPath: go))
    }

    /// Cases where git itself would delete work: untracked files hidden by
    /// config, skip-worktree changes, a worktree nested inside another.
    func testScanKeepsWorkThatGitWouldDelete() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + args
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_DATE"] = "2026-01-01T10:00:00"; env["GIT_COMMITTER_DATE"] = "2026-01-01T10:00:00"
            p.environment = env
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        try "a".write(toFile: main + "/config.txt", atomically: true, encoding: .utf8)
        git("add", ".", in: main)
        git("commit", "-qm", "init", in: main)
        git("config", "status.showUntrackedFiles", "no", in: main)
        let names = ["wt-untracked", "wt-skip", "wt-outer", "wt-clean", "wt-nested", "wt-reflog"]
        for n in names { git("worktree", "add", "-q", root.appendingPathComponent(n).path, "-b", n, in: main) }
        git("worktree", "add", "-q", root.appendingPathComponent("wt-outer/inner").path, "-b", "inner", in: main)
        try "work".write(toFile: root.appendingPathComponent("wt-untracked/new.txt").path, atomically: true, encoding: .utf8)
        let skip = root.appendingPathComponent("wt-skip").path
        git("update-index", "--skip-worktree", "config.txt", in: skip)
        try "local".write(toFile: skip + "/config.txt", atomically: true, encoding: .utf8)
        // A folder named .git that git skips: notes/.git/important.txt.
        let nested = root.appendingPathComponent("wt-nested/notes/.git").path
        try fm.createDirectory(atPath: nested, withIntermediateDirectories: true)
        try "x".write(toFile: nested + "/important.txt", atomically: true, encoding: .utf8)
        // A commit made on a detached HEAD, then left.
        let reflog = root.appendingPathComponent("wt-reflog").path
        git("checkout", "-q", "--detach", in: reflog)
        git("commit", "-q", "--allow-empty", "-m", "lost", in: reflog)
        git("checkout", "-q", "wt-reflog", in: reflog)
        let old = Date(timeIntervalSinceNow: -30 * 86400)
        for n in names + ["inner"] {
            for f in ["HEAD", "index", "logs/HEAD"] {
                try? fm.setAttributes([.modificationDate: old], ofItemAtPath: main + "/.git/worktrees/\(n)/\(f)")
            }
        }

        // No process list: other tools (git fsmonitor daemons) can start in
        // a new worktree for a moment, and that is not what this tests.
        let report = WorktreeScanner.scan(root: root.path, withSizes: false, cwds: [])
        func verdict(_ n: String) -> WorktreeVerdict? { report.items.first { $0.path.hasSuffix("/" + n) }?.verdict }
        XCTAssertEqual(verdict("wt-untracked"), .keep("has uncommitted changes"))
        XCTAssertEqual(verdict("wt-skip"), .keep("has files marked skip-worktree or assume-unchanged"))
        XCTAssertEqual(verdict("wt-outer"), .keep("another worktree is inside it"))
        XCTAssertEqual(verdict("wt-nested"), .keep("has a nested .git folder (another repo inside)"))
        XCTAssertEqual(verdict("wt-reflog"), .keep("has commits in its own reflog that are in no branch"))
        XCTAssertTrue(verdict("wt-clean")?.isRemovable ?? false)
    }

    func testOfflineFolderIsKeptNotPruned() {
        var f = WorktreeFacts()
        f.offline = true
        f.prunable = false
        XCTAssertEqual(WorktreeRules.verdict(f, now: now), .keep("folder not found, and its parent folder neither (an offline disk?)"))
    }

    func testSymlinkedWorktreePathIsKept() {
        var f = WorktreeFacts()
        f.isSymlink = true
        XCTAssertEqual(WorktreeRules.verdict(f, now: now), .keep("the worktree path is a symlink"))
    }

    /// git exits at once, before it reads stdin: no SIGPIPE, no crash.
    func testLargeStdinToAGitThatExitsEarly() {
        let input = (0..<5000).map { _ in String(repeating: "a", count: 40) }.joined(separator: "\n")
        let r = WorktreeScanner.git(["rev-list", "--stdin"], in: "/nonexistent-devpulse-test", input: input)
        XCTAssertNotEqual(r.status, 0)
    }

    func testPorcelainWithNULs() {
        let text = "worktree /a\0HEAD 1\0branch refs/heads/main\0\0worktree /b/evil\nlocked\0HEAD 2\0detached\0\0"
        let e = WorktreeRules.parsePorcelain(text)
        XCTAssertEqual(e.map(\.path), ["/a", "/b/evil\nlocked"])
        XCTAssertFalse(e[1].locked, "a newline in a path is not a line")
        XCTAssertTrue(e[1].detached)
    }

    func testGenericFolderNamesNeedAManifest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? fm.removeItem(atPath: root) }
        try fm.createDirectory(atPath: root + "/web", withIntermediateDirectories: true)
        XCTAssertFalse(WorktreeScanner.isRebuildable("build/", root: root), "no manifest: hand-made files possible")
        XCTAssertFalse(WorktreeScanner.isRebuildable("web/dist/", root: root))
        try "{}".write(toFile: root + "/web/package.json", atomically: true, encoding: .utf8)
        XCTAssertTrue(WorktreeScanner.isRebuildable("web/dist/", root: root))
        XCTAssertFalse(WorktreeScanner.isRebuildable(".venv/", root: root), "no pyproject next to it")
        XCTAssertTrue(WorktreeScanner.isRebuildable("node_modules/", root: root), "a specific name needs no manifest")
    }

    /// Edits that git status misses: core.trustctime=false with the same
    /// size and mtime, a GIT_DIR from the caller, a FIFO as .git.
    func testChangesThatStatHides() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path, wt = root.appendingPathComponent("wt").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        try "hello world\n".write(toFile: main + "/README.md", atomically: true, encoding: .utf8)
        git("add", ".", in: main)
        git("commit", "-qm", "base", in: main)
        git("worktree", "add", "-q", wt, "-b", "wt", in: main)
        XCTAssertFalse(WorktreeScanner.hasContentChanges(wt))

        git("config", "core.trustctime", "false", in: main)
        let file = wt + "/README.md"
        let old = Date(timeIntervalSinceNow: -31 * 86400)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: file)
        git("update-index", "--refresh", in: wt)
        Thread.sleep(forTimeInterval: 1.1)
        let h = FileHandle(forWritingAtPath: file)!
        try h.write(contentsOf: Data("HELLO WORLD\n".utf8)); try h.close()
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: file)
        XCTAssertTrue(WorktreeScanner.hasContentChanges(wt), "same size and mtime, other content")

        setenv("GIT_DIR", main + "/.git", 1)
        defer { unsetenv("GIT_DIR") }
        let top = WorktreeScanner.git(["rev-parse", "--show-toplevel"], in: wt).out.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual((top as NSString).lastPathComponent, "wt", "-C decides, not an inherited GIT_DIR")
        unsetenv("GIT_DIR")

        try fm.removeItem(atPath: wt + "/.git")
        XCTAssertEqual(mkfifo(wt + "/.git", 0o600), 0)
        let start = Date()
        let e = WorktreeEntry(path: wt)
        let d = WorktreeScanner.lastActivity(of: e, repo: main)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "no block on a FIFO")
        XCTAssertLessThan(Date().timeIntervalSince(d), 60, "an odd .git counts as active now")
    }

    /// Second adversarial round: a file named HEAD, a rebase in progress,
    /// a clean filter.
    func testSecondAdversarialRound() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        try "x".write(toFile: main + "/HEAD", atomically: true, encoding: .utf8)
        try "a=1\n".write(toFile: main + "/config.ini", atomically: true, encoding: .utf8)
        git("add", ".", in: main)
        git("commit", "-qm", "base", in: main)

        let a = root.appendingPathComponent("a").path
        git("worktree", "add", "-q", a, "-b", "a", in: main)
        git("checkout", "-q", "--detach", in: a)
        git("commit", "-q", "--allow-empty", "-m", "lost", in: a)
        git("checkout", "-q", "a", in: a)
        XCTAssertTrue(WorktreeScanner.hasReflogOnlyCommits(a), "a file named HEAD must not hide the reflog")

        let b = root.appendingPathComponent("b").path
        git("worktree", "add", "-q", b, "-b", "b", in: main)
        XCTAssertFalse(WorktreeScanner.hasFilteredFiles(b))
        try "config.ini filter=redact\n".write(toFile: main + "/.git/info/attributes", atomically: true, encoding: .utf8)
        XCTAssertTrue(WorktreeScanner.hasFilteredFiles(b))

        let admin = try XCTUnwrap(WorktreeScanner.gitDir(ofWorktree: b))
        XCTAssertTrue(fm.fileExists(atPath: admin + "/HEAD"))
        XCTAssertFalse(WorktreeScanner.hasMountInside(b))
    }

    func testOperationInProgressKeeps() {
        var f = WorktreeFacts()
        f.lastActivity = .distantPast
        f.merged = true
        f.operationInProgress = "a rebase"
        XCTAssertEqual(WorktreeRules.verdict(f, now: now), .keep("a rebase in progress"))
    }

    func testLsofEscapes() {
        XCTAssertEqual(WorktreeScanner.unescapeLsof("/a\\nb"), "/a\nb")
        XCTAssertEqual(WorktreeScanner.unescapeLsof("/a\\tb\\\\c"), "/a\tb\\c")
        XCTAssertEqual(WorktreeScanner.unescapeLsof("/plain path"), "/plain path")
    }

    func testRealCasePathDoesNotBlockOnAFifo() throws {
        let p = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        XCTAssertEqual(mkfifo(p, 0o600), 0)
        defer { unlink(p) }
        XCTAssertNil(WorktreeScanner.realCasePath(p))
        XCTAssertFalse(WorktreeScanner.hasMountInside(p))
    }

    /// Third adversarial round, end to end: files in an empty submodule
    /// folder, a main folder that is a symlink into the worktree, and a
    /// clean that moves the worktree aside first.
    func testThirdAdversarialRound() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + args
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_DATE"] = "2026-01-01T10:00:00"; env["GIT_COMMITTER_DATE"] = "2026-01-01T10:00:00"
            p.environment = env
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        try "*.db\n".write(toFile: main + "/.gitignore", atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: main + "/var", withIntermediateDirectories: true)
        try "".write(toFile: main + "/var/.keep", atomically: true, encoding: .utf8)
        git("add", ".", in: main)
        // A gitlink at libs/sub, with no submodule set up.
        git("update-index", "--add", "--cacheinfo", "160000,1111111111111111111111111111111111111111,libs/sub", in: main)
        git("commit", "-qm", "base", in: main)

        let sub = root.appendingPathComponent("wt-sub").path
        git("worktree", "add", "-q", sub, "-b", "wt-sub", in: main)
        try fm.createDirectory(atPath: sub + "/libs/sub", withIntermediateDirectories: true)
        XCTAssertFalse(WorktreeScanner.hasFilesInSubmoduleFolder(sub), "an empty submodule folder is fine")
        try "notes".write(toFile: sub + "/libs/sub/notes.md", atomically: true, encoding: .utf8)
        XCTAssertTrue(WorktreeScanner.hasFilesInSubmoduleFolder(sub))

        let link = root.appendingPathComponent("wt-link").path
        git("worktree", "add", "-q", link, "-b", "wt-link", in: main)
        try "data".write(toFile: link + "/var/app.db", atomically: true, encoding: .utf8)
        try fm.removeItem(atPath: main + "/var")
        try fm.createSymbolicLink(atPath: main + "/var", withDestinationPath: link + "/var")
        XCTAssertEqual(WorktreeScanner.ignoredFileThatDiffers(worktree: link, main: main), "var/app.db",
                       "the main copy is the same file, inside the worktree")
        try fm.removeItem(atPath: main + "/var")

        // Clean moves aside, checks again, removes; nothing stays at either path.
        let go = root.appendingPathComponent("wt-go").path
        git("worktree", "add", "-q", go, "-b", "wt-go", in: main)
        let old = Date(timeIntervalSinceNow: -30 * 86400)
        for f in ["HEAD", "index", "logs/HEAD"] {
            try? fm.setAttributes([.modificationDate: old], ofItemAtPath: main + "/.git/worktrees/wt-go/\(f)")
        }
        let report = WorktreeScanner.scan(root: root.path, withSizes: false, cwds: [])
        let item = try XCTUnwrap(report.items.first { $0.path.hasSuffix("/wt-go") })
        XCTAssertTrue(item.verdict.isRemovable, "\(item.verdict)")
        let r = WorktreeCleaner.clean(WorktreeReport(items: [item]))
        XCTAssertEqual(r.removed.count, 1, "\(r.failed)")
        XCTAssertFalse(fm.fileExists(atPath: go))
        XCTAssertFalse(fm.fileExists(atPath: go + ".devpulse-removing"))
    }

    /// Fourth adversarial round: the move aside and back.
    func testMoveAsideAndBack() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let main = root.appendingPathComponent("repo").path
        try fm.createDirectory(atPath: main, withIntermediateDirectories: true)
        func git(_ args: String..., in dir: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t", "-c", "gc.auto=0"] + args
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        git("init", "-q", "-b", "main", in: main)
        git("commit", "-q", "--allow-empty", "-m", "base", in: main)
        let w = root.appendingPathComponent("w").path
        git("worktree", "add", "-q", w, "-b", "w", in: main)

        // A folder at the destination: refuse, never move into it.
        try fm.createDirectory(atPath: w + ".devpulse-removing", withIntermediateDirectories: true)
        XCTAssertNotNil(WorktreeCleaner.move(w, to: w + ".devpulse-removing", repo: main, force: false))
        XCTAssertTrue(fm.fileExists(atPath: w + "/.git"))
        try fm.removeItem(atPath: w + ".devpulse-removing")

        // Left aside by a run that was stopped: --clean moves it back.
        WorktreeCleaner.setMarker(w, original: w)
        XCTAssertNil(WorktreeCleaner.move(w, to: w + ".devpulse-removing", repo: main, force: false))
        XCTAssertEqual(WorktreeCleaner.asideMarker(w + ".devpulse-removing"), w)
        // A lock taken since then is the user's: no move, a note.
        git("worktree", "lock", w + ".devpulse-removing", in: main)
        XCTAssertEqual(WorktreeCleaner.restoreLeftAside(repo: main).count, 1)
        XCTAssertTrue(fm.fileExists(atPath: w + ".devpulse-removing/.git"), "a user's lock is respected")
        git("worktree", "unlock", w + ".devpulse-removing", in: main)
        let notes = WorktreeCleaner.restoreLeftAside(repo: main)
        XCTAssertEqual(notes.count, 1, "\(notes)")
        XCTAssertTrue(fm.fileExists(atPath: w + "/.git"))
        XCTAssertNil(WorktreeCleaner.asideMarker(w), "the marker is gone after the move back")

        // A marker at the original path (moved back by hand): dropped, no move.
        WorktreeCleaner.setMarker(w, original: w)
        XCTAssertTrue(WorktreeCleaner.restoreLeftAside(repo: main).isEmpty)
        XCTAssertNil(WorktreeCleaner.asideMarker(w))
        // A marker on a worktree the user moved elsewhere: dropped, no move.
        WorktreeCleaner.setMarker(w, original: w)
        let elsewhere = root.appendingPathComponent("w-mine").path
        git("worktree", "move", w, elsewhere, in: main)
        XCTAssertTrue(WorktreeCleaner.restoreLeftAside(repo: main).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: elsewhere + "/.git"))
        XCTAssertNil(WorktreeCleaner.asideMarker(elsewhere))

        // A relative marker does not count.
        WorktreeCleaner.setMarker(w, original: "w")
        XCTAssertNil(WorktreeCleaner.asideMarker(w))
        WorktreeCleaner.setMarker(w, original: nil)

        // A removal that stopped half way: it stays aside, with a note.
        let w2 = root.appendingPathComponent("w2").path
        try "x".write(toFile: main + "/f.txt", atomically: true, encoding: .utf8)
        git("add", "f.txt", in: main); git("commit", "-qm", "f", in: main)
        git("worktree", "add", "-q", w2, "-b", "w2", in: main)
        WorktreeCleaner.setMarker(w2, original: w2)
        XCTAssertNil(WorktreeCleaner.move(w2, to: w2 + ".devpulse-removing", repo: main, force: false))
        try fm.removeItem(atPath: w2 + ".devpulse-removing/f.txt")
        let half = WorktreeCleaner.restoreLeftAside(repo: main)
        XCTAssertEqual(half.count, 1); XCTAssertTrue(half[0].contains("half way"), half[0])
        XCTAssertTrue(fm.fileExists(atPath: w2 + ".devpulse-removing/.git"))

        // A user's own worktree with that name, no marker: left alone.
        let mine = root.appendingPathComponent("x.devpulse-removing").path
        git("worktree", "add", "-q", mine, "-b", "x", in: main)
        XCTAssertEqual(WorktreeCleaner.restoreLeftAside(repo: main).count, 1, "only the half-removed note")
        XCTAssertTrue(fm.fileExists(atPath: mine + "/.git"))
    }
}
