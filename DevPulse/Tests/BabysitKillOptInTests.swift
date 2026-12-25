import XCTest
@testable import DevPulse

/// GJ's rule (11 Dec 2026): DevPulse never kills a process without the user's yes.
/// `babysit` and `ai --auto-clean` share `zombieCleanupPlan`; it kills only on opt-in.
final class BabysitKillOptInTests: XCTestCase {

    private let zombies = [
        ZombieGroup(project: "a", pids: [101, 102], totalMB: 300, count: 2,
                    sampleArgs: "node watch", kind: .staleWatcher),
        ZombieGroup(project: "b", pids: [201], totalMB: 200, count: 1,
                    sampleArgs: "tsserver", kind: .staleLSP),
    ]

    func testNoOptInMeansNoKillButAReport() {
        let plan = CLI.zombieCleanupPlan(zombies, killAllowed: false)
        XCTAssertFalse(plan.kill)
        XCTAssertEqual(plan.procCount, 3)
        XCTAssertEqual(plan.totalMB, 500)
        XCTAssertNotNil(plan.action)
        XCTAssertTrue(plan.action!.contains("not killed"))
        XCTAssertFalse(plan.action!.hasPrefix("killed"))
    }

    func testOptInKillsAllZombiePids() {
        let plan = CLI.zombieCleanupPlan(zombies, killAllowed: true)
        XCTAssertTrue(plan.kill)
        XCTAssertEqual(plan.pids, [101, 102, 201])
        XCTAssertTrue(plan.action!.hasPrefix("killed 3 zombie procs"))
    }

    func testNoZombiesMeansNoKillAndNoAction() {
        let plan = CLI.zombieCleanupPlan([], killAllowed: true)
        XCTAssertFalse(plan.kill)
        XCTAssertNil(plan.action)
        XCTAssertEqual(plan.procCount, 0)
    }
}
