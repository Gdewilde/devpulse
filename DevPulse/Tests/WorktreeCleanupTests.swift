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
        XCTAssertTrue(WorktreeScanner.isRebuildable("node_modules"))
        XCTAssertTrue(WorktreeScanner.isRebuildable("packages/web/.next"))
        XCTAssertTrue(WorktreeScanner.isRebuildable(".cache/test-builds/x"))
        XCTAssertTrue(WorktreeScanner.isRebuildable("debug.log"))
        XCTAssertTrue(WorktreeScanner.isRebuildable(".yarn/cache"))
        XCTAssertFalse(WorktreeScanner.isRebuildable(".env.local"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("dev.db"))
        XCTAssertFalse(WorktreeScanner.isRebuildable(".dev.vars"))
        XCTAssertFalse(WorktreeScanner.isRebuildable("thoughts"))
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
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t"] + args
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
            p.arguments = ["-C", dir, "-c", "user.email=t@t", "-c", "user.name=t"] + args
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

        let report = WorktreeScanner.scan(root: root.path, withSizes: false)
        func names(_ paths: [String]) -> [String] { paths.map { ($0 as NSString).lastPathComponent }.sorted() }
        XCTAssertEqual(names(report.removable.map(\.path)), ["wt-go", "wt-keep"])

        try "rows".write(toFile: keep + "/dev.db", atomically: true, encoding: .utf8)
        let result = WorktreeCleaner.clean(report)
        XCTAssertEqual(names(result.removed), ["wt-go"])
        XCTAssertEqual(names(result.failed.map(\.path)), ["wt-keep"])
        XCTAssertTrue(fm.fileExists(atPath: keep + "/dev.db"), "the new ignored file is kept")
        XCTAssertFalse(fm.fileExists(atPath: go))
    }
}
