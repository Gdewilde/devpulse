import XCTest
@testable import DevPulse

final class DiskRulesTests: XCTestCase {
    let total = 1_858 * 1024  // 1.8 TB

    func testLevels() {
        // 20 Dec 2026: 8.3 GB free of 1.8 TB.
        XCTAssertEqual(DiskRules.level(freeMB: 8_500, totalMB: total), .critical)
        XCTAssertEqual(DiskRules.level(freeMB: 60 * 1024, totalMB: total), .low)    // under 5% (93 GB)
        XCTAssertEqual(DiskRules.level(freeMB: 458 * 1024, totalMB: total), .ok)
        // Small disk: the GB floors apply.
        XCTAssertEqual(DiskRules.level(freeMB: 40 * 1024, totalMB: 256 * 1024), .low)
    }

    func testFastFallIsLowEarly() {
        // 200 GB free, but used space grows 40 GB per hour: full in 5 hours.
        XCTAssertEqual(DiskRules.effectiveLevel(freeMB: 200 * 1024, totalMB: total, usedGrowthMBPerHour: 40 * 1024), .low)
        XCTAssertEqual(DiskRules.effectiveLevel(freeMB: 200 * 1024, totalMB: total, usedGrowthMBPerHour: 1024), .ok)
        XCTAssertNil(DiskRules.hoursUntilFull(freeMB: 1024, usedGrowthMBPerHour: 100))
    }
}

final class OffenderRulesTests: XCTestCase {
    func testNormalize() {
        XCTAssertEqual(OffenderRules.normalize("Chrome (113)"), "Chrome")
        XCTAssertEqual(OffenderRules.normalize("node build.mjs (codex · skua)"), "node build.mjs")
        XCTAssertEqual(OffenderRules.normalize("fseventsd"), "fseventsd")
    }

    func testEpisodesMergeEventsWithinAnHour() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func e(_ name: String, _ minutesAgo: Double, _ mb: Int = 1000) -> OffenderEvent {
            OffenderEvent(name: name, kind: "largest", mb: mb, at: now.addingTimeInterval(-minutesAgo * 60))
        }
        let events = [
            e("fseventsd", 10, 52_000), e("fseventsd", 40), e("fseventsd", 90),  // 10+40 merge; 90 is 50 min before 40: merge
            e("fseventsd", 300), e("fseventsd", 3000),                               // 2 more episodes
            e("Chrome", 5), e("Chrome", 8 * 24 * 60),                                // second is older than 7 days
        ]
        let list = OffenderRules.summarize(events, days: 7, now: now)
        XCTAssertEqual(list.first?.name, "fseventsd")
        XCTAssertEqual(list.first?.episodes, 3)
        XCTAssertEqual(list.first?.peakMB, 52_000)
        XCTAssertEqual(list.first(where: { $0.name == "Chrome" })?.episodes, 1)
    }

    func testParsesGuardrailLogLines() {
        let warn = OffenderRules.parseLogLine("[2026-12-20T17:34:43Z] WARN (Elevated): Memory pressure is elevated. Largest: Chrome (85) at 13.4 GB. DevPulse will ask before it kills anything.")
        XCTAssertEqual(warn?.name, "Chrome")
        XCTAssertEqual(warn?.kind, "largest")
        XCTAssertEqual(warn?.mb, Int(13.4 * 1024))

        let asked = OffenderRules.parseLogLine("[2026-12-20T19:12:08Z] Asked: restart fseventsd (52.0 GB)")
        XCTAssertEqual(asked?.name, "fseventsd")
        XCTAssertEqual(asked?.kind, "overLimit")

        let paused = OffenderRules.parseLogLine("[2026-12-20T19:02:39Z] CRITICAL pressure — paused node build.mjs (codex · skua) (1.0 GB, pids: [15416])")
        XCTAssertEqual(paused?.name, "node build.mjs")

        XCTAssertNil(OffenderRules.parseLogLine("[2026-12-20T19:12:05Z] Guardrail started"))
    }

    func testRecordMergesWithinTenMinutes() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = OffenderLog(directory: dir)
        let t = Date()
        log.record(name: "Chrome (12)", kind: "largest", mb: 1, at: t)
        log.record(name: "Chrome (13)", kind: "largest", mb: 1, at: t.addingTimeInterval(120))
        log.record(name: "Chrome", kind: "largest", mb: 1, at: t.addingTimeInterval(2 * 3600))
        XCTAssertEqual(log.offenders(now: t.addingTimeInterval(2 * 3600)).first?.episodes, 2)
    }

    func testRepeatNoticeIsNotSentAgainAfterARestart() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let log = OffenderLog(directory: dir)
        for h in [9.0, 5, 1] { log.record(name: "fseventsd", kind: "overLimit", mb: 9000, at: now.addingTimeInterval(-h * 3600)) }
        XCTAssertEqual(log.newRepeatNotices(now: now), ["fseventsd"])
        XCTAssertEqual(log.newRepeatNotices(now: now), [])
        let restarted = OffenderLog(directory: dir)
        XCTAssertEqual(restarted.newRepeatNotices(now: now), [], "the date is kept on disk")
        XCTAssertEqual(restarted.newRepeatNotices(now: now.addingTimeInterval(86400 + 60)), ["fseventsd"])
    }

    func testEarlyNotice() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(DiskRules.shouldNoticeEarly(level: .ok, hoursUntilFull: 9, lastNotice: nil, now: now))
        XCTAssertFalse(DiskRules.shouldNoticeEarly(level: .ok, hoursUntilFull: 20, lastNotice: nil, now: now))
        XCTAssertFalse(DiskRules.shouldNoticeEarly(level: .ok, hoursUntilFull: nil, lastNotice: nil, now: now))
        XCTAssertFalse(DiskRules.shouldNoticeEarly(level: .low, hoursUntilFull: 5, lastNotice: nil, now: now), "the prompt handles low")
        XCTAssertFalse(DiskRules.shouldNoticeEarly(level: .ok, hoursUntilFull: 9, lastNotice: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(DiskRules.shouldNoticeEarly(level: .ok, hoursUntilFull: 9, lastNotice: now.addingTimeInterval(-7 * 3600), now: now))
    }
}
