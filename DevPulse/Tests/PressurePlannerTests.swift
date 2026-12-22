import XCTest
@testable import DevPulse

/// What the guardrail offers at critical pressure.
final class PressurePlannerTests: XCTestCase {

    private let ram = 64 * 1024 // 64 GB machine: minimum relief 3.2 GB

    private func c(
        _ name: String, _ mb: Int, app: String? = nil, signal: Bool = true,
        hard: Bool = false, soft: Bool = false
    ) -> PressurePlanner.Candidate {
        .init(name: name, displayName: name, memoryMB: mb, pids: [1000],
              appBundleName: app, canSignal: signal, hardProtected: hard, softProtected: soft)
    }

    /// The 11 Dec 2026 case: fseventsd at 14 GB, Chrome at 3.2 GB.
    /// Killing Chrome does not help. Offer the fseventsd restart only.
    func testBloatedDaemonFirstAndSmallAppNotOffered() {
        let plan = PressurePlanner.plan(
            candidates: [c("fseventsd", 14_500, signal: false), c("Chrome", 3_200, app: "Google Chrome")],
            totalRAMMB: ram
        )
        XCTAssertEqual(plan, [.restartDaemon(name: "fseventsd", memoryMB: 14_500)])
    }

    func testBigAppOfferedWithDaemon() {
        let chrome = c("Chrome", 9_800, app: "Google Chrome")
        let plan = PressurePlanner.plan(
            candidates: [c("fseventsd", 13_000, signal: false), chrome],
            totalRAMMB: ram
        )
        XCTAssertEqual(plan, [.restartDaemon(name: "fseventsd", memoryMB: 13_000), .kill(chrome, lastResort: false)])
    }

    func testNothingOfferedWhenNothingHelps() {
        let plan = PressurePlanner.plan(candidates: [c("node", 900), c("Slack", 1_500)], totalRAMMB: ram)
        XCTAssertTrue(plan.isEmpty)
    }

    func testDaemonUnderThresholdIgnored() {
        XCTAssertNil(PressurePlanner.bloatedDaemon(in: [c("fseventsd", 300, signal: false)]))
    }

    func testUnsignalableAndHardProtectedNeverKillTargets() {
        let t = PressurePlanner.killTarget(
            in: [c("WindowServer", 20_000, signal: false), c("Finder", 10_000, hard: true)],
            totalRAMMB: ram
        )
        XCTAssertNil(t)
    }

    func testEditorOnlyAsLastResort() {
        let code = c("Code", 12_000, soft: true)
        let chrome = c("Chrome", 5_000)
        XCTAssertEqual(PressurePlanner.killTarget(in: [code, chrome], totalRAMMB: ram)?.0, chrome)

        let alone = PressurePlanner.killTarget(in: [code], totalRAMMB: ram)
        XCTAssertEqual(alone?.0, code)
        XCTAssertEqual(alone?.lastResort, true)
    }

    func testSnoozedTargetsSkipped() {
        let plan = PressurePlanner.plan(
            candidates: [c("fseventsd", 14_000, signal: false), c("Chrome", 9_000)],
            totalRAMMB: ram, snoozed: ["fseventsd", "Chrome"]
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testCeilingBreachPreferred() {
        let big = c("Chrome", 12_000)
        let breach = c("ollama", 9_000)
        // Without a ceiling the largest wins; with an 8 GB ceiling both breach, largest still wins.
        XCTAssertEqual(PressurePlanner.killTarget(in: [big, breach], totalRAMMB: ram)?.0, big)
        let onlyBreach = PressurePlanner.killTarget(in: [c("Chrome", 7_000), breach], totalRAMMB: ram, ceilingMB: 8_192)
        XCTAssertEqual(onlyBreach?.0, breach)
    }

    func testParseTopSizes() {
        XCTAssertEqual(PressurePlanner.parseTopSize("54G"), 55_296)
        XCTAssertEqual(PressurePlanner.parseTopSize("6655M+"), 6_655)
        XCTAssertEqual(PressurePlanner.parseTopSize("2048K-"), 2)
        XCTAssertEqual(PressurePlanner.parseTopSize("12B"), 0)
        XCTAssertNil(PressurePlanner.parseTopSize("MEM"))
    }

    /// The real top output on 11 Dec 2026: footprint 54 GB, RSS only 20 GB.
    func testParseDaemonFootprints() {
        let out = """
        Processes: 812 total, 3 running, 809 sleeping, 4210 threads
        PID    COMMAND          MEM
        309    fseventsd        54G
        1138   mds_stores       1290M+
        6355   WindowServer     5471M
        """
        XCTAssertEqual(PressurePlanner.parseDaemonFootprints(out), ["fseventsd": 55_296, "mds_stores": 1_290])
    }

    func testMinimumReliefFloor() {
        XCTAssertEqual(PressurePlanner.minimumReliefMB(totalRAMMB: 8 * 1024), 1024)
        XCTAssertEqual(PressurePlanner.minimumReliefMB(totalRAMMB: 64 * 1024), 3276)
    }
}

final class MemoryTrendTests: XCTestCase {

    func testSteadyGrowthIsALeak() {
        var t = MemoryTrend()
        // fseventsd: 4 GB growing 500 MB/h, sampled every 5 min for 3 h.
        for i in 0...36 {
            t.record(name: "fseventsd", mb: 4_000 + i * 500 / 12, at: Double(i * 300))
        }
        let now = Double(36 * 300)
        let leaks = t.leaks(now: now)
        XCTAssertEqual(leaks.map(\.name), ["fseventsd"])
        XCTAssertEqual(Double(leaks[0].mbPerHour), 500, accuracy: 10)
    }

    func testFlatOrSmallIsNotALeak() {
        var t = MemoryTrend()
        for i in 0...36 {
            t.record(name: "Chrome", mb: 9_000 + (i % 2 == 0 ? 200 : -200), at: Double(i * 300))
            t.record(name: "node", mb: 300 + i * 20, at: Double(i * 300)) // grows, but stays under 2 GB
        }
        XCTAssertTrue(t.leaks(now: Double(36 * 300)).isEmpty)
    }

    func testNeedsAnHourOfData() {
        var t = MemoryTrend()
        for i in 0..<10 { t.record(name: "x", mb: 3_000 + i * 1_000, at: Double(i * 60)) }
        XCTAssertNil(t.growthMBPerHour("x", now: 540))
    }

    func testOldSamplesDropped() {
        var t = MemoryTrend()
        t.record(name: "x", mb: 100, at: 0)
        t.record(name: "x", mb: 100, at: 25 * 3600)
        XCTAssertEqual(t.samples["x"]?.count, 1)
        t.prune(now: 50 * 3600)
        XCTAssertNil(t.samples["x"])
    }
}

/// Zombie detection must skip launchd services (KeepAlive agents).
final class LaunchdServiceTests: XCTestCase {

    func testParseLaunchctlList() {
        let out = "PID\tStatus\tLabel\n10695\t0\tcom.mindcontrol.dashboard\n-\t0\tcom.mindcontrol.coach\n77345\t-6\tcom.mindcontrol.menubar\n"
        XCTAssertEqual(parseLaunchctlListPids(out), [10695, 77345])
    }

    func testChildOfServiceIsSkipped() {
        let parents: [Int32: (ppid: Int32, name: String)] = [
            10695: (1, "node"), 20000: (10695, "node"), 30000: (1, "node"),
        ]
        XCTAssertTrue(hasAncestor(pid: 10695, in: [10695], parentOf: parents))
        XCTAssertTrue(hasAncestor(pid: 20000, in: [10695], parentOf: parents))
        XCTAssertFalse(hasAncestor(pid: 30000, in: [10695], parentOf: parents))
    }
}

/// The approve-once sudoers rule must allow only the daemon restarts.
final class DaemonRestartHelperTests: XCTestCase {

    func testRuleAllowsOnlyKillallOfKnownDaemons() {
        let rule = DaemonRestartHelper.sudoersContent(user: "gj")
        XCTAssertNotNil(rule)
        XCTAssertTrue(rule!.contains("gj ALL=(root) NOPASSWD: /usr/bin/killall fseventsd, /usr/bin/killall mds, /usr/bin/killall mds_stores\n"))
        XCTAssertFalse(rule!.contains("ALL=(ALL)"))
        XCTAssertTrue(rule!.hasSuffix("\n"))
    }

    func testRejectsUserNamesThatCouldInjectSyntax() {
        XCTAssertNil(DaemonRestartHelper.sudoersContent(user: "gj ALL=(ALL) NOPASSWD: ALL\nx"))
        XCTAssertNil(DaemonRestartHelper.sudoersContent(user: "root,gj"))
        XCTAssertNil(DaemonRestartHelper.sudoersContent(user: ""))
    }
}

/// Swap that cannot grow. Numbers from 20 Dec 2026: 64 GB RAM, 64.8 of 66.5 GB
/// swap used, 8.3 GB free on the disk, kernel pressure only "warning".
final class SwapRoomTests: XCTestCase {
    let ram = 64 * 1024

    func testFullSwapOnFullDiskIsLow() {
        XCTAssertTrue(PressurePlanner.swapRoomIsLow(swapUsedMB: 66_380, swapTotalMB: 68_157, diskFreeMB: 8_500, totalRAMMB: ram))
    }

    func testFullSwapWithDiskSpaceIsNotLow() {
        // macOS adds swap files as needed: high used/total alone is normal.
        XCTAssertFalse(PressurePlanner.swapRoomIsLow(swapUsedMB: 66_380, swapTotalMB: 68_157, diskFreeMB: 200_000, totalRAMMB: ram))
    }

    func testLittleSwapIsNeverLow() {
        XCTAssertFalse(PressurePlanner.swapRoomIsLow(swapUsedMB: 2_000, swapTotalMB: 2_048, diskFreeMB: 1_000, totalRAMMB: ram))
    }

    func testFloorScalesWithRAM() {
        XCTAssertEqual(PressurePlanner.swapRoomFloorMB(totalRAMMB: 16 * 1024), 16 * 1024)
        XCTAssertEqual(PressurePlanner.swapRoomFloorMB(totalRAMMB: 128 * 1024), 32 * 1024)
    }
}

/// One "Kill Claude CLI" answer must never end every agent session again.
final class AgentSessionPlannerTests: XCTestCase {

    private let ram = 64 * 1024

    private func c(_ name: String, _ mb: Int, app: String? = nil) -> PressurePlanner.Candidate {
        .init(name: name, displayName: name, memoryMB: mb, pids: [1000],
              appBundleName: app, canSignal: true, hardProtected: false, softProtected: false)
    }

    private func s(_ pid: Int32, _ mb: Int, cpu: Double = 0, idle: Int? = 3600,
                   kind: String = "claude") -> PressurePlanner.AgentSessionUsage {
        .init(pid: pid, kind: kind, label: "repo\(pid)", pids: [pid, pid + 1000],
              memoryMB: mb, cpuPercent: cpu, idleSec: idle)
    }

    /// The 21 Dec 2026 case: one "Kill Claude CLI" answer ended 20 sessions.
    /// Working sessions are never chosen: high CPU, a recent transcript
    /// write, or an unknown idle time.
    func testWorkingSessionsNeverChosen() {
        let sessions = [s(1, 3_000, cpu: 40), s(2, 2_500, idle: 120), s(3, 2_000, idle: nil), s(4, 300)]
        XCTAssertEqual(PressurePlanner.idleSessionsToEnd(sessions, reliefMB: 3_276).map(\.pid), [4])
    }

    func testLargestIdleFirstUntilEnoughIsFreed() {
        let sessions = [s(1, 1_000), s(2, 2_500), s(3, 1_500), s(4, 900), s(5, 500, cpu: 30)]
        XCTAssertEqual(PressurePlanner.idleSessionsToEnd(sessions, reliefMB: 3_276).map(\.pid), [2, 3])
    }

    func testAtMostFiveAndOneAlwaysKept() {
        let many = (1...9).map { s(Int32($0), 400) }
        XCTAssertEqual(PressurePlanner.idleSessionsToEnd(many, reliefMB: 100_000).count, 5)

        let allIdle = [s(1, 2_000), s(2, 2_000)]
        XCTAssertEqual(PressurePlanner.idleSessionsToEnd(allIdle, reliefMB: 100_000).map(\.pid), [1])
        XCTAssertTrue(PressurePlanner.idleSessionsToEnd([s(1, 5_000)], reliefMB: 1).isEmpty)
    }

    func testAgentGroupReplacedByIdleSessionsOnly() {
        let group = c("Claude CLI", 4_700)
        let chrome = c("Chrome", 20_000, app: "Google Chrome")
        let sessions = [s(1, 2_000), s(2, 1_800), s(3, 900, cpu: 50)]
        let out = PressurePlanner.replacingAgentGroups([chrome, group], sessions: sessions, totalRAMMB: ram)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0], chrome)
        XCTAssertEqual(out[1].agentSessions.map(\.pid), [1, 2])
        XCTAssertEqual(out[1].memoryMB, 3_800)
        XCTAssertEqual(out[1].pids, [1, 1001, 2, 1002])
        XCTAssertEqual(out[1].agentSessionsKept, 1)
        XCTAssertEqual(out[1].displayName, "2 idle Claude Code sessions")
        XCTAssertEqual(out[1].name, "Claude CLI")
    }

    func testAgentGroupDroppedWhenAllSessionsWork() {
        let out = PressurePlanner.replacingAgentGroups(
            [c("Claude CLI", 4_700)], sessions: [s(1, 2_000, cpu: 20), s(2, 2_700, idle: 30)], totalRAMMB: ram)
        XCTAssertTrue(out.isEmpty)
    }

    /// Too little idle memory to help: the planner offers nothing for the
    /// agents, so the prompt does not trade their work for no relief.
    func testSmallIdleSessionsNotOffered() {
        let cands = PressurePlanner.replacingAgentGroups(
            [c("Claude CLI", 4_700)], sessions: [s(1, 600), s(2, 4_100, cpu: 60)], totalRAMMB: ram)
        XCTAssertTrue(PressurePlanner.plan(candidates: cands, totalRAMMB: ram).isEmpty)
    }

    func testOtherAgentKindsGrouped() {
        XCTAssertEqual(PressurePlanner.agentKind(forGroup: "Claude CLI"), "claude")
        XCTAssertEqual(PressurePlanner.agentKind(forGroup: "codex"), "codex")
        XCTAssertNil(PressurePlanner.agentKind(forGroup: "Chrome"))
    }
}
