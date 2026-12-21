import XCTest
@testable import DevPulse

/// The room for more agent sessions, and the action under the verdict.
final class AgentRoomTests: XCTestCase {

    private let ram = 64 * 1024

    private func s(_ pid: Int32, _ mb: Int, cpu: Double = 0, idle: Int? = 3600,
                   label: String = "repo, session") -> AgentRoom.Session {
        .init(pid: pid, kind: "claude", label: label, pids: [pid, pid + 1000],
              memoryMB: mb, cpuPercent: cpu, idleSec: idle)
    }

    private func job(_ pid: Int32, _ mb: Int, stopped: Bool = false) -> AgentJob {
        AgentJob(pid: pid, name: "python", label: "python splat.py", cpuPercent: 90, rssMB: mb,
                 elapsedSec: 60, attribution: .descendant, treePids: [pid], isStopped: stopped)
    }

    func testSessionSizeIsTheMedianWithAFloor() {
        XCTAssertEqual(AgentRoom.sessionSizeMB([]), AgentRoom.fallbackSessionMB)
        XCTAssertEqual(AgentRoom.sessionSizeMB([s(1, 400), s(2, 800), s(3, 9_000)]), 800)
        XCTAssertEqual(AgentRoom.sessionSizeMB([s(1, 100), s(2, 120)]), AgentRoom.minSessionMB)
    }

    /// 20 GB free on 64 GB with swap in use: 15% (9.6 GB) is kept back.
    func testRoomKeepsAReserve() {
        let sessions = [s(1, 1_000), s(2, 1_000)]
        XCTAssertEqual(AgentRoom.sessionsThatFit(freeMB: 20 * 1024, totalMB: ram, swapMB: 23 * 1024, sessions: sessions), 10)
        XCTAssertEqual(AgentRoom.sessionsThatFit(freeMB: 20 * 1024, totalMB: ram, swapMB: 0, sessions: sessions), 13)
        XCTAssertEqual(AgentRoom.sessionsThatFit(freeMB: 5 * 1024, totalMB: ram, swapMB: 0, sessions: sessions), 0)
    }

    func testRoomText() {
        XCTAssertEqual(AgentRoom.roomText(count: 0), "No room for another agent session.")
        XCTAssertEqual(AgentRoom.roomText(count: 1), "Room for one more agent session.")
        XCTAssertEqual(AgentRoom.roomText(count: 7), "Room for about 7 more agent sessions.")
        XCTAssertEqual(AgentRoom.roomText(count: 40), "Room for 20 or more agent sessions.")
    }

    func testBestReliefPicksTheLargest() {
        let r = AgentRoom.bestRelief(jobs: [job(10, 4_000)], sessions: [s(1, 600), s(2, 600), s(3, 600)],
                                     idleModels: [(name: "llama3.1:8b", mb: 8_700)], totalRAMMB: ram)
        XCTAssertEqual(r, .unloadModel(name: "llama3.1:8b", mb: 8_700))
    }

    func testPausedJobIsNotOfferedAgain() {
        let r = AgentRoom.bestRelief(jobs: [job(10, 4_000, stopped: true)], sessions: [],
                                     idleModels: [], totalRAMMB: ram)
        XCTAssertNil(r)
    }

    /// Working sessions are never ended, and one session always keeps running.
    func testOnlyIdleSessionsAreEnded() {
        let sessions = [s(1, 900, cpu: 40), s(2, 800), s(3, 700, idle: 60), s(4, 600)]
        let r = AgentRoom.bestRelief(jobs: [], sessions: sessions, idleModels: [], totalRAMMB: ram)
        XCTAssertEqual(r, .endSessions([sessions[1], sessions[3]], mb: 1_400))
        XCTAssertEqual(r?.title, "End 2 idle agent sessions to free 1.4 GB")
    }

    func testSmallReliefIsNotOffered() {
        let r = AgentRoom.bestRelief(jobs: [job(10, 300)], sessions: [], idleModels: [], totalRAMMB: ram)
        XCTAssertNil(r)
    }

    func testRowsPutWorkingSessionsFirst() {
        let rows = AgentRoom.ordered([s(1, 2_000), s(2, 500, cpu: 30), s(3, 900)])
        XCTAssertEqual(rows.map(\.pid), [2, 1, 3])
    }

    func testFolderAndActivity() {
        XCTAssertEqual(AgentRoom.folder(s(1, 1, label: "devpulse, session")), "devpulse")
        XCTAssertEqual(AgentRoom.folder(s(1, 1, label: "devpulse, wt-1")), "devpulse, wt-1")
        XCTAssertEqual(AgentRoom.activity(s(1, 1, cpu: 20)), "working")
        XCTAssertEqual(AgentRoom.activity(s(1, 1, idle: 7_200)), "idle 2 h")
        XCTAssertEqual(AgentRoom.activity(s(1, 1, idle: nil)), "running")
    }

    func testWaitingSessionComesFirstAndAsks() {
        var waiting = s(5, 300, idle: 0)
        waiting.status = "waiting"
        waiting.name = "Fix login"
        let rows = AgentRoom.ordered([s(1, 2_000), s(2, 500, cpu: 30), waiting])
        XCTAssertEqual(rows.map(\.pid), [5, 2, 1])
        XCTAssertEqual(AgentRoom.activity(waiting), "asks you")
        XCTAssertEqual(AgentRoom.title(waiting), "Fix login")
        XCTAssertEqual(AgentRoom.title(s(1, 1, label: "devpulse, session")), "devpulse")
    }

    func testParseClaudeSessionRecord() {
        let json = #"{"pid":24466,"sessionId":"x","cwd":"/a","name":"Akai provider","status":"idle","statusUpdatedAt":1797880413723}"#
        let r = parseClaudeSessionRecord(Data(json.utf8), pid: 24466)
        XCTAssertEqual(r?.name, "Akai provider")
        XCTAssertEqual(r?.status, "idle")
        XCTAssertEqual(r?.statusSince, Date(timeIntervalSince1970: 1797880413.723))
        // A record that names another pid is not used.
        XCTAssertNil(parseClaudeSessionRecord(Data(json.utf8), pid: 1))
        XCTAssertNil(parseClaudeSessionRecord(Data("{}".utf8), pid: 24466))
    }

    /// Swap alone with free RAM shows no button (21 Dec 2026: 23 GB swap,
    /// 20 GB free, room for 20 or more sessions).
    func testReliefOnlyWhenMemoryIsShort() {
        XCTAssertFalse(AgentRoom.needsRelief(pressure: .normal, roomCount: 20))
        XCTAssertTrue(AgentRoom.needsRelief(pressure: .normal, roomCount: 2))
        XCTAssertTrue(AgentRoom.needsRelief(pressure: .warning, roomCount: 20))
        XCTAssertTrue(AgentRoom.needsRelief(pressure: .critical, roomCount: 20))
    }

    func testUnknownStatusSortsAfterWorking() {
        let codex = AgentRoom.Session(pid: 9, kind: "codex", label: "skua", pids: [9],
                                      memoryMB: 5_000, cpuPercent: 0, idleSec: nil)
        let rows = AgentRoom.ordered([s(1, 2_000), codex, s(2, 500, cpu: 30)])
        XCTAssertEqual(rows.map(\.pid), [2, 9, 1])
    }

    /// 21 Dec 2026: the dialog said "Kill 5 idle agent sessions? This ends
    /// 35 processes" and did not say which. It must name each session.
    func testConfirmNamesEachSession() {
        var a = s(1, 600, idle: 7_200, label: "gtm-pilot, session")
        a.name = "Akai integrations provider"
        let b = s(2, 450, idle: 3_600, label: "hq, session")
        let t = AgentRoom.endConfirmText([a, b])
        XCTAssertEqual(t.title, "End 2 idle agent sessions?")
        XCTAssertTrue(t.message.contains("• Akai integrations provider (gtm-pilot): idle 2 h, 600 MB"))
        XCTAssertTrue(t.message.contains("• hq: idle 1 h, 450 MB"))
        XCTAssertTrue(t.message.contains("claude --resume"))
        XCTAssertFalse(t.message.contains("not idle"))
    }

    func testConfirmWarnsForAWorkingSession() {
        let t = AgentRoom.endConfirmText([s(1, 600, cpu: 40, label: "hq, session")])
        XCTAssertEqual(t.title, "End the agent session \u{201C}hq\u{201D}?")
        XCTAssertTrue(t.message.contains("not idle"))
    }

    /// Between the click and the dialog a session can start to work or end.
    func testStillToEndChecksAgain() {
        let chosen = [s(1, 600), s(2, 600), s(3, 600)]
        let fresh = [s(1, 600), s(2, 600, cpu: 30)]  // 2 works again, 3 is gone
        XCTAssertEqual(AgentRoom.stillToEnd(chosen, now: fresh, idleOnly: true).map(\.pid), [1])
        XCTAssertEqual(AgentRoom.stillToEnd(chosen, now: fresh, idleOnly: false).map(\.pid), [1, 2])
    }
}
