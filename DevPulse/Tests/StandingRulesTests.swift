import XCTest
@testable import DevPulse

final class StandingRulesTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let key = RuleKey.restart("fseventsd")

    func answers(_ yes: [Bool], key: String? = nil, daysAgo: Double = 1) -> [RuleAnswer] {
        yes.enumerated().map { i, y in
            RuleAnswer(key: key ?? self.key, yes: y, at: now.addingTimeInterval(-daysAgo * 86400 + Double(i) * 60))
        }
    }

    func testOffersAlwaysAfterThreeYesInARow() {
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([true, true]), now: now))
        XCTAssertTrue(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([true, true, true]), now: now))
        XCTAssertTrue(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([false, true, true, true]), now: now))
    }

    func testANoResetsTheCount() {
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([true, true, true, false]), now: now))
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([true, true, false, true]), now: now))
    }

    func testOldAnswersDoNotCount() {
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: key, answers: answers([true, true, true], daysAgo: 40), now: now))
    }

    func testOtherKeysDoNotCount() {
        let mixed = answers([true, true], key: key) + answers([true], key: RuleKey.restart("mds_stores"))
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: key, answers: mixed, now: now))
    }

    func testKillsNeverBecomeRules() {
        let quit = "quit:Google Chrome"
        XCTAssertFalse(RuleKey.canBeRule(quit))
        XCTAssertFalse(StandingRuleLogic.shouldOfferAlways(key: quit, answers: answers([true, true, true], key: quit), now: now))
        XCTAssertTrue(RuleKey.canBeRule(RuleKey.diskCleanSafe))
    }

    func testCooldown() {
        var r = StandingRule(key: key, label: "x", createdAt: now, lastRun: nil, runs: 0)
        XCTAssertTrue(StandingRuleLogic.canRun(r, now: now))
        r.lastRun = now.addingTimeInterval(-600)
        XCTAssertFalse(StandingRuleLogic.canRun(r, now: now))
        r.lastRun = now.addingTimeInterval(-StandingRuleLogic.cooldown)
        XCTAssertTrue(StandingRuleLogic.canRun(r, now: now))
    }

    func testParsesYesFromTheGuardrailLog() {
        let a = StandingRuleLogic.parseLogAnswer("[2026-12-20T19:12:13Z] User chose restart — Restarted fseventsd (was 52.0 GB)")
        XCTAssertEqual(a?.key, "restart:fseventsd")
        XCTAssertEqual(a?.yes, true)
        XCTAssertNil(StandingRuleLogic.parseLogAnswer("[2026-12-20T19:12:13Z] User chose Not Now — did nothing"))
    }

    func testStoreAddClaimRemove() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StandingRules(directory: dir)
        for i in 0..<3 { store.recordAnswer(key: key, yes: true, at: now.addingTimeInterval(Double(i))) }
        XCTAssertTrue(store.shouldOfferAlways(key: key, now: now))

        store.add(key: key, label: "Restart fseventsd", at: now)
        store.add(key: "quit:Chrome", label: "never", at: now)
        XCTAssertEqual(store.rules.map(\.key), [key])
        XCTAssertFalse(store.shouldOfferAlways(key: key, now: now), "no offer when the rule exists")

        XCTAssertNotNil(store.claimRun(key: key, now: now))
        XCTAssertNil(store.claimRun(key: key, now: now.addingTimeInterval(60)), "cooldown")

        // A new instance reads the same file.
        let again = StandingRules(directory: dir)
        XCTAssertEqual(again.rules.first?.runs, 1)

        XCTAssertEqual(again.remove("fseventsd").map(\.key), [key])
        XCTAssertTrue(again.rules.isEmpty)
        XCTAssertFalse(again.shouldOfferAlways(key: key, now: now), "removing a rule starts the count again")
    }

    /// The CLI removes a rule from another process: the app must see it,
    /// and must not write the rule back.
    func testRemovalByAnotherProcessIsSeen() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = StandingRules(directory: dir)
        app.add(key: key, label: "Restart fseventsd", at: now)
        XCTAssertTrue(app.hasRule(key))

        Thread.sleep(forTimeInterval: 0.05)
        let cli = StandingRules(directory: dir)
        XCTAssertEqual(cli.remove("fseventsd").count, 1)

        XCTAssertFalse(app.hasRule(key), "the app reads the changed file")
        app.recordAnswer(key: RuleKey.diskCleanSafe, yes: true, at: now)
        XCTAssertTrue(StandingRules(directory: dir).rules.isEmpty, "the app's next save does not bring the rule back")
    }

    func testAFailedRunStepsAsideFor30Minutes() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = StandingRules(directory: dir)
        rules.add(key: key, label: "Restart fseventsd", at: now)
        XCTAssertNotNil(rules.claimRun(key: key, now: now))
        rules.markFailed(key: key, at: now)
        XCTAssertTrue(rules.failedRecently(key, now: now.addingTimeInterval(60)))
        XCTAssertFalse(rules.failedRecently(key, now: now.addingTimeInterval(31 * 60)))
        XCTAssertNotNil(rules.claimRun(key: key, now: now.addingTimeInterval(60)), "no cooldown from the failed run")
    }
}
