import XCTest
@testable import DevPulse

/// `devpulse budget` decisions from fake samples, and its flag parsing.
final class ResourceBudgetTests: XCTestCase {

    /// The night of the incident: 16 cores, ~11 busy, swap 36 of 38 GB.
    private func sample(
        busy: Double = 11, memMB: Int = 6_000, swapUsed: Int = 36_000, swapTotal: Int = 38_000,
        pressure: MemoryPressureLevel = .normal, idle: Int? = 600
    ) -> BudgetSample {
        BudgetSample(totalCores: 16, busyCores: busy, availableMemMB: memMB,
                     swapUsedMB: swapUsed, swapTotalMB: swapTotal, pressure: pressure, idleSec: idle)
    }

    func testFitsWhenEverythingIsFree() {
        let d = ResourceBudget.evaluate(
            BudgetRequest(cpuCores: 6, memMB: 8192),
            sample(busy: 2, memMB: 20_000, swapUsed: 0)
        )
        XCTAssertTrue(d.fits)
        XCTAssertEqual(d.checks.map(\.name), ["cpu", "memory", "pressure"])
    }

    func testCPUShortfall() {
        let d = ResourceBudget.evaluate(BudgetRequest(cpuCores: 6), sample(busy: 11))
        XCTAssertFalse(d.fits)
        XCTAssertEqual(d.failures.map(\.name), ["cpu"])
        XCTAssertEqual(d.failures.first?.detail, "5.0 of 16 cores free, need 6")
    }

    func testMemoryShortfall() {
        let d = ResourceBudget.evaluate(BudgetRequest(memMB: 8192), sample(busy: 0, memMB: 6_000))
        XCTAssertEqual(d.failures.map(\.name), ["memory"])
    }

    func testSwapPercentAndAbsolute() {
        let pct = ResourceBudget.evaluate(BudgetRequest(swapMax: .percent(80)), sample())
        XCTAssertEqual(pct.failures.map(\.name), ["swap"], "36/38 GB is 95%, over 80%")

        let abs = ResourceBudget.evaluate(BudgetRequest(swapMax: .mb(40_000)), sample())
        XCTAssertTrue(abs.fits)
    }

    func testCriticalPressureBlocksEverything() {
        let d = ResourceBudget.evaluate(BudgetRequest(cpuCores: 1), sample(busy: 0, pressure: .critical))
        XCTAssertFalse(d.fits)
        XCTAssertEqual(d.failures.map(\.name), ["pressure"])
    }

    func testElevatedPressureBlocksOnlyMemoryRequests() {
        XCTAssertTrue(ResourceBudget.evaluate(BudgetRequest(cpuCores: 1), sample(busy: 0, pressure: .warning)).fits)
        let mem = ResourceBudget.evaluate(BudgetRequest(memMB: 1024), sample(memMB: 50_000, pressure: .warning))
        XCTAssertEqual(mem.failures.map(\.name), ["pressure"])
    }

    func testIdle() {
        XCTAssertTrue(ResourceBudget.evaluate(BudgetRequest(idleSec: 300), sample(idle: 600)).fits)
        XCTAssertFalse(ResourceBudget.evaluate(BudgetRequest(idleSec: 300), sample(idle: 10)).fits)
        XCTAssertFalse(ResourceBudget.evaluate(BudgetRequest(idleSec: 300), sample(idle: nil)).fits,
                       "unknown idle time never counts as idle")
    }

    func testNoRequestStillChecksPressure() {
        let d = ResourceBudget.evaluate(BudgetRequest(), sample())
        XCTAssertTrue(d.fits)
        XCTAssertEqual(d.checks.map(\.name), ["pressure"])
    }

    func testFreeCoresNeverNegative() {
        XCTAssertEqual(sample(busy: 17).freeCores, 0)
    }

    func testParseSize() {
        XCTAssertEqual(ResourceBudget.parseSizeMB("8G"), 8192)
        XCTAssertEqual(ResourceBudget.parseSizeMB("8GB"), 8192)
        XCTAssertEqual(ResourceBudget.parseSizeMB("8gib"), 8192)
        XCTAssertEqual(ResourceBudget.parseSizeMB("1.5g"), 1536)
        XCTAssertEqual(ResourceBudget.parseSizeMB("512M"), 512)
        XCTAssertEqual(ResourceBudget.parseSizeMB("4096"), 4096)
        XCTAssertNil(ResourceBudget.parseSizeMB("lots"))
        XCTAssertNil(ResourceBudget.parseSizeMB(""))
    }

    func testParseDuration() {
        XCTAssertEqual(ResourceBudget.parseDurationSec("30s"), 30)
        XCTAssertEqual(ResourceBudget.parseDurationSec("5m"), 300)
        XCTAssertEqual(ResourceBudget.parseDurationSec("2h"), 7200)
        XCTAssertEqual(ResourceBudget.parseDurationSec("90"), 90)
        XCTAssertNil(ResourceBudget.parseDurationSec("soon"))
    }

    func testParseSwapLimit() {
        XCTAssertEqual(ResourceBudget.parseSwapLimit("80%"), .percent(80))
        XCTAssertEqual(ResourceBudget.parseSwapLimit("8G"), .mb(8192))
        XCTAssertNil(ResourceBudget.parseSwapLimit("x%"))
    }
}
