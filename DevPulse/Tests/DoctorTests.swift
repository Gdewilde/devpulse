import XCTest
@testable import DevPulse

final class DoctorTests: XCTestCase {
    func testStaleSwap() {
        XCTAssertTrue(DoctorRules.isStaleSwap(swapUsedGB: 29, freeGB: 34, totalGB: 64), "21 Dec 2026: 29 GB swap, 53% free")
        XCTAssertFalse(DoctorRules.isStaleSwap(swapUsedGB: 29, freeGB: 6, totalGB: 64), "swap in use under real pressure")
        XCTAssertFalse(DoctorRules.isStaleSwap(swapUsedGB: 2, freeGB: 40, totalGB: 64), "a little swap is normal")
    }

    func testParseSnapshotDates() {
        let text = "Snapshot dates for disk /:\n2026-12-20-200105\n2026-12-21-052229\n"
        let d = DoctorRules.parseSnapshotDates(text)
        XCTAssertEqual(d.count, 2)
        XCTAssertEqual(Calendar.current.component(.hour, from: d[0]), 20)
    }
}
