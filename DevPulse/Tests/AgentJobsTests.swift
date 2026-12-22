import XCTest
@testable import DevPulse

/// Attribution of heavy processes to agent sessions, from a fake `ps` table.
/// Modelled on the incident that motivated it: a Claude Code session started a
/// COLMAP reconstruction (Python, 712% CPU, 8.4 GB) and a splat trainer via a
/// nohup'd queue script that was reparented to launchd.
final class AgentJobsTests: XCTestCase {

    static let user: UInt32 = 501

    // pid ppid uid pcpu rssKB etime stat args
    static let table = """
        1     0    0    0.0    10000 10-00:00:00 Ss  /sbin/launchd
      500     1  501    1.0   200000 1-00:00:00  S   /Applications/Ghostty.app/Contents/MacOS/ghostty
      510   500  501    0.0     3000 1-00:00:00  Ss  /usr/bin/login -flp gj /bin/zsh
      520   510  501    0.0     3000 1-00:00:00  S   -zsh
     1000   520  501   20.0   500000 02:00:00    S+  claude
     1010  1000  501    0.0     1500 12:00       Ss  /bin/zsh -c source /Users/gj/.claude/shell-snapshots/x.sh && python splat-sfm.py
     1020  1010  501  712.0  8800000 11:30       R   /opt/homebrew/Cellar/python@3.12/3.12.9/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python /Users/gj/Apps/splat/scripts/splat-sfm.py --db x
     1021  1020  501    5.0    20000 11:00       S   /opt/homebrew/bin/ffmpeg -i in.mp4 out.mp4
     1030  1000  501    0.5    30000 02:00:00    S   node /Users/gj/.claude/mcp.js
     1040  1010  501    0.0  1500000 05:00       T   /Users/gj/.cargo/bin/brush_app --viewer
     1050  1010  501   80.0   400000 01:00       S   claude -p summarize
     1051  1050  501   60.0   100000 00:50       R   node build.mjs
     2000     1  501    0.0     2000 57:49       S   /bin/zsh ./run-queue.sh
     2010  2000  501    0.0    44000 00:23       S   node scripts/splat.mjs reconstruct
     2020  2010  501  300.0  3000000 00:20       R   /Users/gj/.cargo/bin/brush_app train
     3000   520  501    2.0   300000 3-01:00:00  S   claude --worktree splat-work
     4000     1  501    0.0     2000 01:00:00    S   /bin/bash ./other.sh
     4010  4000  501   95.0   100000 50:00       R   /opt/homebrew/bin/ffmpeg -i a.mov b.mp4
     5000     1    0  400.0  2000000 01:00       R   /usr/local/bin/somedaemon
      576     1  501  108.0  1857376 4-00:44:12  R   /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
      600   520  501   90.0   200000 10:00       R   /opt/homebrew/bin/cargo build
     6000     1  501    0.0     5000 1-00:00:00  S   tmux new -s work
     6010  6000  501    0.0     3000 1-00:00:00  S   /bin/zsh
     6020  6010  501  250.0   900000 10:00       R   python3 train.py
     7000   520  501    3.0   200000 01:00:00    S   node /opt/homebrew/bin/codex
     7010  7000  501   55.0   300000 03:00       R   /opt/homebrew/bin/cargo test
     9999     1  501   70.0  1500000 01:00       R   /Applications/DevPulse.app/Contents/MacOS/DevPulse
    """

    static let cwds: [Int32: String] = [
        1000: "/Users/gj/Apps/unify",
        1050: "/Users/gj/Apps/unify",
        3000: "/Users/gj/Apps/splat",
        2000: "/Users/gj/Apps/splat",
        2020: "/Users/gj/Apps/splat/out",
        4000: "/tmp/elsewhere",
        4010: "/tmp/elsewhere",
        6020: "/Users/gj/Apps/splat",
        7000: "/Users/gj/Apps/rusty",
    ]

    var report: AgentJobsReport!

    override func setUp() {
        let rows = parsePSTable(Self.table)
        report = AgentJobAttribution.attribute(
            rows: rows, cwds: Self.cwds, userUID: Self.user, selfPid: 9999
        )
    }

    private func session(_ pid: Int32) -> AgentSession? {
        report.sessions.first { $0.pid == pid }
    }

    func testParsesEveryRow() {
        XCTAssertEqual(parsePSTable(Self.table).count, 27)
    }

    func testDescendantIsAttributedThroughShell() {
        let s = try! XCTUnwrap(session(1000))
        XCTAssertEqual(s.label, "claude · unify")
        let python = try! XCTUnwrap(s.jobs.first { $0.pid == 1020 })
        XCTAssertEqual(python.label, "python splat-sfm.py")
        XCTAssertEqual(python.attribution, .descendant)
        XCTAssertEqual(python.rssMB, 8593)
        XCTAssertEqual(python.elapsedSec, 690)
        XCTAssertEqual(python.treePids, [1020, 1021], "Pause takes the job's children along")
        // Heaviest first.
        XCTAssertEqual(s.jobs.first?.pid, 1020)
    }

    func testLightChildrenAndShellsAreNotJobs() {
        let pids = Set(report.allJobs.map(\.pid))
        XCTAssertFalse(pids.contains(1021), "ffmpeg at 5% / 20 MB is not heavy")
        XCTAssertFalse(pids.contains(1030), "idle MCP server is not heavy")
        XCTAssertFalse(pids.contains(1010), "shells are plumbing")
    }

    func testStoppedJobIsReportedAsPaused() {
        let viewer = try! XCTUnwrap(report.allJobs.first { $0.pid == 1040 }, "an idle 1.4 GB viewer window is heavy by RSS")
        XCTAssertTrue(viewer.isStopped)
    }

    func testNestedAgentOwnsItsOwnJobs() {
        // claude -p (1050) runs under claude (1000)'s shell: its job belongs
        // to the nearest agent, and the nested agent itself is never a job.
        let nested = try! XCTUnwrap(session(1050))
        XCTAssertEqual(nested.jobs.map(\.pid), [1051])
        XCTAssertFalse(report.allJobs.contains { $0.pid == 1050 })
    }

    func testReparentedJobMatchedBySessionFolder() {
        let s = try! XCTUnwrap(session(3000))
        XCTAssertEqual(s.label, "claude · splat")
        let brush = try! XCTUnwrap(s.jobs.first { $0.pid == 2020 })
        XCTAssertEqual(brush.attribution, .folder)
        XCTAssertEqual(brush.label, "brush_app")
    }

    func testReparentedJobWithNoMatchingFolderIsDetached() {
        let ffmpeg = try! XCTUnwrap(report.detached.first { $0.pid == 4010 })
        XCTAssertEqual(ffmpeg.attribution, .detached)
        XCTAssertEqual(report.detached.map(\.pid), [4010])
    }

    func testNonAgentWorkIsNotBlamedOnAgents() {
        let pids = Set(report.allJobs.map(\.pid))
        XCTAssertFalse(pids.contains(5000), "root-owned daemon")
        XCTAssertFalse(pids.contains(576), "GUI app")
        XCTAssertFalse(pids.contains(600), "cargo started from the user's terminal")
        XCTAssertFalse(pids.contains(6020), "job inside the user's tmux, even in a session's folder")
        XCTAssertFalse(pids.contains(9999), "DevPulse itself")
    }

    func testAgentLaunchedThroughNode() {
        let codex = try! XCTUnwrap(session(7000))
        XCTAssertEqual(codex.kind, "codex")
        XCTAssertEqual(codex.label, "codex · rusty")
        XCTAssertEqual(codex.jobs.map(\.pid), [7010])
    }

    func testSessionCountIncludesIdleSessions() {
        XCTAssertEqual(report.sessionCount, 4)  // 1000, 1050, 3000, 7000
        XCTAssertEqual(Set(report.sessions.map(\.pid)), [1000, 1050, 3000, 7000])
    }

    func testFolderMatchIsPathAware() {
        XCTAssertTrue(AgentJobAttribution.isInside("/Users/gj/Apps/splat", "/Users/gj/Apps/splat"))
        XCTAssertTrue(AgentJobAttribution.isInside("/Users/gj/Apps/splat/out", "/Users/gj/Apps/splat"))
        XCTAssertFalse(AgentJobAttribution.isInside("/Users/gj/Apps/splat-old", "/Users/gj/Apps/splat"))
        XCTAssertFalse(AgentJobAttribution.isInside("/tmp", "/"), "a session at / matches nothing")
    }

    func testDeepestSessionFolderWins() {
        let rows = parsePSTable("""
            100   1  501  1.0  100000 01:00 S claude
            200   1  501  1.0  100000 01:00 S claude
            300   1  501 90.0  100000 01:00 R /usr/local/bin/colmap mapper
            """)
        let r = AgentJobAttribution.attribute(
            rows: rows,
            cwds: [100: "/Users/gj/Apps", 200: "/Users/gj/Apps/splat", 300: "/Users/gj/Apps/splat/sfm"],
            userUID: 501, selfPid: 1
        )
        XCTAssertEqual(r.sessions.map(\.pid), [200])
    }

    func testElapsedParsing() {
        XCTAssertEqual(parseElapsed("00:23"), 23)
        XCTAssertEqual(parseElapsed("57:49"), 57 * 60 + 49)
        XCTAssertEqual(parseElapsed("02:08:13"), 2 * 3600 + 8 * 60 + 13)
        XCTAssertEqual(parseElapsed("04-00:44:30"), 4 * 86_400 + 44 * 60 + 30)
    }

    func testProcessNameFromBundlePaths() {
        XCTAssertEqual(processName(fromArgs: "/Applications/Google Chrome.app/Contents/Frameworks/x/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer) --type=renderer"),
                       "Google Chrome Helper (Renderer)")
        XCTAssertEqual(processName(fromArgs: "/opt/homebrew/Frameworks/Python.app/Contents/MacOS/Python /x/y.py"), "Python")
        XCTAssertEqual(processName(fromArgs: "claude --resume"), "claude")
        XCTAssertEqual(processName(fromArgs: "/bin/zsh -c ls"), "zsh")
    }

    /// `ps` pads the stat column, so the args field came with leading spaces.
    /// "  /System/..." did not match the system-path filter, and Finder,
    /// WindowServer and replayd were listed as detached agent jobs.
    func testArgsHaveNoLeadingSpaces() {
        let rows = parsePSTable("14317     1   501  72.0  21392       33:58 R    /usr/libexec/replayd\n")
        XCTAssertEqual(rows.first?.args, "/usr/libexec/replayd")
        let report = AgentJobAttribution.attribute(rows: rows, cwds: [:], userUID: 501, selfPid: 2)
        XCTAssertTrue(report.detached.isEmpty)
    }
}
