import XCTest
@testable import DevPulse

final class AutoResumeTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    private func job(_ id: String, _ mb: Int, key: String? = nil, paused: TimeInterval = 0) -> GuardrailPause {
        .init(id: id, jobKey: key ?? id, label: id, mb: mb, pausedAt: at(paused))
    }
    private func next(_ a: AutoResume, _ jobs: [GuardrailPause], free: Int = 30_000, _ s: TimeInterval) -> String? {
        a.next(jobs, freeMB: free, reserveMB: 6_000, now: at(s))?.id
    }

    func testWaitsForTwoNormalMinutes() {
        var a = AutoResume()
        let jobs = [job("a", 1000)]
        XCTAssertNil(next(a, jobs, 500), "pressure was never normal")
        a.note(isNormal: true, now: at(10))
        a.note(isNormal: true, now: at(100))
        XCTAssertNil(next(a, jobs, 129))
        XCTAssertEqual(next(a, jobs, 130), "a")
        a.note(isNormal: false, now: at(131))
        a.note(isNormal: true, now: at(140))
        XCTAssertNil(next(a, jobs, 200), "the wait starts again after pressure")
    }

    func testSmallestFirstOneAtATimeAndOnlyWhenItFits() {
        var a = AutoResume()
        a.note(isNormal: true, now: t0)
        let big = job("big", 8000), small = job("small", 1000)
        XCTAssertEqual(next(a, [big, small], 120), "small")
        a.didResume(small, now: at(120))
        XCTAssertNil(next(a, [big], 179))
        XCTAssertNil(next(a, [big], free: 13_000, 180), "8 GB does not fit in 13 GB with a 6 GB reserve")
        XCTAssertEqual(next(a, [big], 180), "big")
    }

    func testWaitsLongerForAJobThatIsPausedAgain() {
        var a = AutoResume()
        a.note(isNormal: true, now: t0)
        a.didResume(job("1", 10, key: "k"), now: at(120))
        let again = job("2", 10, key: "k", paused: 200)
        XCTAssertNil(next(a, [again], 439))
        XCTAssertEqual(next(a, [again], 440), "2")
        for _ in 0..<9 { a.didResume(again, now: at(500)) }
        XCTAssertEqual(a.wait(for: "k"), 1800)
    }

    func testOneNoticeAfterThirtyMinutes() {
        var a = AutoResume()
        let jobs = [job("a", 1)]
        XCTAssertEqual(a.dueNotices(jobs, now: at(1799)), [])
        XCTAssertEqual(a.dueNotices(jobs, now: at(1800)), jobs)
        XCTAssertEqual(a.dueNotices(jobs, now: at(9000)), [])
    }

    private func entry(_ pid: Int32, _ id: String?, start: UInt64 = 5) -> PausedEntry {
        .init(pid: pid, name: "n", startTime: start, label: "l", pausedAt: t0, guardrailPause: id, memoryMB: id == nil ? nil : 7)
    }

    func testTheUsersPauseStaysTheUsers() {
        let user = entry(2, nil)
        XCTAssertEqual(PauseController.merge([user], stillStopped: [2], adding: [entry(1, "g"), entry(2, "g")]), [user, entry(1, "g")])
        XCTAssertEqual(PauseController.merge([user], stillStopped: [], adding: [entry(2, "g")]), [entry(2, "g")],
                       "someone resumed it before, so the old pause is over")
        XCTAssertEqual(PauseController.merge([entry(2, "g")], stillStopped: [2], adding: [user]), [user],
                       "the user paused it too: now it is the user's")
        XCTAssertEqual(GuardrailPause.groups([user, entry(1, "g"), entry(3, "g")]).map(\.jobKey), ["1-5"])
    }

    /// Real processes: the guardrail's pause ends, the user's pause stays.
    func testResumesOnlyWhatTheGuardrailStopped() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("paused-\(UUID().uuidString).json")
        PauseStore.testPath = file
        var procs: [Process] = []
        defer {
            for p in procs { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
            PauseStore.testPath = nil
            try? FileManager.default.removeItem(at: file)
        }
        for _ in 0..<2 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["60"]
            try p.run()
            procs.append(p)
        }
        let guardrail = procs[0].processIdentifier, user = procs[1].processIdentifier
        func stopped(_ pid: Int32, _ want: Bool) -> Bool {
            for _ in 0..<100 {
                if processStartAndStopped(pid)?.stopped == want { return true }
                usleep(50_000)
            }
            return false
        }
        XCTAssertEqual(PauseController.pause(roots: [user], label: "user").stopped.map(\.pid), [user])
        XCTAssertTrue(stopped(user, true))
        XCTAssertEqual(PauseController.pause(roots: [guardrail, user], label: "job", guardrailMB: 1500).stopped.count, 2)
        XCTAssertTrue(stopped(guardrail, true))

        let pauses = PauseController.guardrailPauses()
        XCTAssertEqual(pauses.map(\.mb), [1500])
        XCTAssertEqual(PauseController.resume(guardrailPause: try XCTUnwrap(pauses.first).id).map(\.pid), [guardrail])
        XCTAssertTrue(stopped(guardrail, false))
        XCTAssertTrue(stopped(user, true))
        XCTAssertEqual(PauseController.guardrailPauses(), [])
        XCTAssertEqual(PauseStore.live().map(\.pid), [user])
    }

    /// Files from before this change have no guardrail fields.
    func testOldFileBelongsToTheUser() throws {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let old = #"[{"label":"x","name":"node","pausedAt":"2026-12-29T01:01:20Z","pid":80862,"startTime":1798505959}]"#
        let entries = try dec.decode([PausedEntry].self, from: Data(old.utf8))
        XCTAssertNil(entries[0].guardrailPause)
        XCTAssertEqual(GuardrailPause.groups(entries), [])
    }
}
