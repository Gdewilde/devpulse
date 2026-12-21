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
        g = f; g.envDiffers = true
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

    func testEnvFilesMustMatchTheMainCheckout() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let main = base.appendingPathComponent("main"), wt = base.appendingPathComponent("wt")
        for d in [main, wt] { try fm.createDirectory(at: d.appendingPathComponent("app"), withIntermediateDirectories: true) }
        try "A=1".write(to: main.appendingPathComponent("app/.env.local"), atomically: true, encoding: .utf8)
        try "A=1".write(to: wt.appendingPathComponent("app/.env.local"), atomically: true, encoding: .utf8)
        XCTAssertFalse(WorktreeScanner.envFilesDiffer(worktree: wt.path, main: main.path))
        try "A=2".write(to: wt.appendingPathComponent("app/.env.local"), atomically: true, encoding: .utf8)
        XCTAssertTrue(WorktreeScanner.envFilesDiffer(worktree: wt.path, main: main.path))
        try "B=1".write(to: wt.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try fm.removeItem(at: wt.appendingPathComponent("app/.env.local"))
        XCTAssertTrue(WorktreeScanner.envFilesDiffer(worktree: wt.path, main: main.path), "missing in main")
    }
}
