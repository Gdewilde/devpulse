import XCTest
@testable import DevPulse

final class ChurnWatchTests: XCTestCase {
    let home = "/Users/x"

    func g(_ p: String) -> String? { ChurnRules.group(for: home + p, home: home) }

    func testGroups() {
        XCTAssertEqual(g("/Apps/unify/src/a/b"), "~/Apps/unify")
        XCTAssertEqual(g("/Apps/unify/node_modules/.pnpm/x"), "~/Apps/unify/node_modules")
        XCTAssertEqual(g("/Apps/unify/packages/api/.next/cache"), "~/Apps/unify/packages/api/.next")
        XCTAssertEqual(g("/Apps/unify/.claude/worktrees/agent-1/src"), "~/Apps/unify/.claude/worktrees/agent-1")
        XCTAssertEqual(g("/Apps/unify/.claude/worktrees/agent-1/node_modules/a"), "~/Apps/unify/.claude/worktrees/agent-1/node_modules")
        XCTAssertEqual(g("/orca/workspaces/unify/task-2/src"), "~/orca/workspaces/unify")
        XCTAssertEqual(g("/Library/Caches/Google/Chrome/Default"), "~/Library/Caches/Google")
        XCTAssertEqual(g("/Library/Application Support/Google/Chrome/Default"), "~/Library/Application Support/Google")
        XCTAssertEqual(g("/.cache/foo/bar"), "~/.cache/foo")
        XCTAssertEqual(g("/Apps"), "~/Apps")
        XCTAssertEqual(g(""), "~")
    }

    func testIgnoresOwnFilesAndOtherPlaces() {
        XCTAssertNil(g("/Library/Application Support/DevPulse/churn.json"))
        XCTAssertNil(ChurnRules.group(for: "/private/tmp/x", home: home))
        XCTAssertNil(ChurnRules.group(for: "/Users/xy/Apps", home: home))
    }

    func testTopAndGrowth() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let hours = [
            ChurnHour(start: t0, counts: ["~/a": 10, "~/b": 5], fseventsdMB: 10),
            ChurnHour(start: t0.addingTimeInterval(3600), counts: ["~/b": 900, "~/c": 1], fseventsdMB: 2000),
            ChurnHour(start: t0.addingTimeInterval(7200), counts: ["~/a": 1], fseventsdMB: 2100),
        ]
        let top = ChurnRules.top(hours, limit: 2)
        XCTAssertEqual(top.map(\.group), ["~/b", "~/a"])
        XCTAssertEqual(top.first?.count, 905)
        let growth = ChurnRules.growthHours(hours)
        XCTAssertEqual(growth.count, 1, "100 MB is under the 256 MB limit")
        XCTAssertEqual(growth.first?.growthMB, 1990)
        XCTAssertEqual(growth.first?.hour.start, t0.addingTimeInterval(3600))
    }

    func testDescribe() {
        XCTAssertEqual(ChurnRules.describe("~/Apps/x/node_modules"), "package installs")
        XCTAssertEqual(ChurnRules.describe("~/Apps/x/.next"), "a dev server or build")
        XCTAssertEqual(ChurnRules.describe("~/Apps/x/.claude/worktrees/a"), "an agent worktree")
        XCTAssertNil(ChurnRules.describe("~/Apps/x"))
    }

    func testHourStart() {
        let d = Date(timeIntervalSince1970: 3600 * 10 + 1234)
        XCTAssertEqual(ChurnRules.hourStart(d).timeIntervalSince1970, 36000)
    }
}
