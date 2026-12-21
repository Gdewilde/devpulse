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

    func testFolderGrowth() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ min: Double, _ mb: Int) -> FolderSize { FolderSize(time: now.addingTimeInterval(-min * 60), mb: mb) }
        let sizes: [String: [FolderSize]] = [
            "~/Apps/wt-a/.cache": [at(300, 1000), at(60, 10_000), at(30, 13_000), at(0, 16_000)],
            "~/Apps/wt-b/.cache": [at(60, 5000), at(0, 5500)],            // grew less than 1 GB
            "~/Apps/wt-c/.cache": [at(10, 1000), at(0, 9000)],            // samples too close
            "~/Apps/wt-d/.cache": [at(60, 9000), at(0, 2000)],            // shrank
        ]
        let g = ChurnRules.growth(sizes, hours: 2, now: now)
        XCTAssertEqual(g.map(\.group), ["~/Apps/wt-a/.cache"])
        XCTAssertEqual(g.first?.growthMB, 6000, "from the oldest sample in the window, not the 5 h old one")
        XCTAssertEqual(g.first?.mb, 16_000)
        XCTAssertEqual(g.first?.hours ?? 0, 1, accuracy: 0.01)

        let all = ChurnRules.growth(sizes, hours: 2, now: now, minGrowthMB: Int.min)
        XCTAssertEqual(all.last?.group, "~/Apps/wt-d/.cache")
        XCTAssertEqual(all.last?.growthMB, -7000)
    }

    func testFoldersToMeasure() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hour = ChurnHour(start: ChurnRules.hourStart(now), counts: [
            "~/Apps/wt-a/.cache": 50_000, "~/Apps/wt-b/node_modules": 3000, "~/Apps/quiet": 10, "~": 99_999,
        ], fseventsdMB: nil)
        let sizes: [String: [FolderSize]] = [
            "~/Apps/wt-a/.cache": [FolderSize(time: now.addingTimeInterval(-1800), mb: 9000)],
            "~/Apps/old": [FolderSize(time: now.addingTimeInterval(-7 * 3600), mb: 99_000)],   // not followed after 6 h
            "~/Apps/wt-z/.cache": [FolderSize(time: now.addingTimeInterval(-3600), mb: 20_000)],
        ]
        let earlier = ChurnHour(start: ChurnRules.hourStart(now.addingTimeInterval(-3 * 3600)), counts: [
            "~/Apps/wt-z/.cache": 9000,
        ], fseventsdMB: nil)
        XCTAssertEqual(ChurnRules.foldersToMeasure(recentHours: [earlier, hour], sizes: sizes, now: now),
                       ["~/Apps/wt-a/.cache", "~/Apps/wt-b/node_modules", "~/Apps/wt-z/.cache"])
        XCTAssertEqual(ChurnRules.foldersToMeasure(recentHours: [hour], sizes: sizes, now: now),
                       ["~/Apps/wt-a/.cache", "~/Apps/wt-b/node_modules"], "wt-z was not busy lately: no more du")
        XCTAssertEqual(ChurnRules.foldersToMeasure(recentHours: [earlier, hour], sizes: sizes, now: now, limit: 1), ["~/Apps/wt-a/.cache"])
    }
}
