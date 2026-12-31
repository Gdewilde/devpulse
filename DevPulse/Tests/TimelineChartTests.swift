import XCTest
@testable import DevPulse

final class TimelineChartTests: XCTestCase {
    func testParsesGuardrailEvents() {
        let log = """
        [2026-12-20T17:08:00Z] WARN (Warning): Memory pressure is warning.
        [2026-12-20T19:00:52Z] CRITICAL pressure — asked: Restart fseventsd / Quit Chrome
        [2026-12-20T19:02:39Z] CRITICAL pressure — paused node build.mjs (1.2 GB, pids: [1])
        [2026-12-20T19:02:52Z] No answer — did nothing, asks again in 3 minutes
        [2026-12-20T19:12:13Z] User chose restart — Restarted fseventsd (was 52.0 GB)
        [2026-12-20T20:00:00Z] DISK Low: 40 GB free of 1858 GB
        [2026-12-20T21:00:00Z] RULE: restart fseventsd (9.0 GB) without a prompt — x
        [2026-12-20T22:00:00Z] User chose clean — Disk cleanup: 3 GB freed
        [2026-12-19T22:00:00Z] LEAK: old line, before the window
        garbage
        """
        let since = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!
        let marks = GuardrailLogEvents.parse(log, since: since)
        XCTAssertEqual(marks.map(\.kind), [.asked, .pause, .restart, .disk, .rule, .clean])
        XCTAssertEqual(marks[2].text, "User chose restart — Restarted fseventsd (was 52.0 GB)")
    }

    func testBuildKeepsPeaksPerBucket() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func pt(_ minsAgo: Double, used: Int, swap: Int, disk: Int?) -> TimelinePoint {
            TimelinePoint(timestamp: now.addingTimeInterval(-minsAgo * 60), usedMB: used, swapMB: swap,
                          compressedMB: 0, topProcess: "", topProcessMB: 0, diskFreeMB: disk)
        }
        // 1_800_000_000 is a multiple of 300, so minute 1 and 2 ago share a bucket.
        let raw = [pt(1, used: 10240, swap: 1024, disk: 50000), pt(2, used: 20480, swap: 0, disk: 40000),
                   pt(30, used: 1024, swap: 0, disk: nil), pt(60 * 25, used: 99999, swap: 0, disk: 1)]
        let d = TimelineChartData.build(points: raw, marks: [], now: now, totalRAMGB: 64)
        XCTAssertEqual(d.points.count, 2, "the 25 h old point is out")
        let last = d.points.last!
        XCTAssertEqual(last.usedGB, 20)
        XCTAssertEqual(last.swapGB, 1)
        XCTAssertEqual(last.diskFreeGB!, 40000.0 / 1024, accuracy: 0.01)
        XCTAssertNil(d.points.first!.diskFreeGB)
        XCTAssertEqual(d.point(near: now)?.usedGB, 20)
    }

    func testDockerRestartIsARestartMark() {
        XCTAssertEqual(GuardrailLogEvents.kind(of: "Docker restart — Docker Desktop quit and started again."), .restart)
    }

    func testGPULoadIsTheBucketAverage() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func pt(_ minsAgo: Double, gpu: Int?) -> TimelinePoint {
            TimelinePoint(timestamp: now.addingTimeInterval(-minsAgo * 60), usedMB: 0, swapMB: 0, compressedMB: 0,
                          topProcess: "", topProcessMB: 0, gpuLoadPercent: gpu)
        }
        let d = TimelineChartData.build(points: [pt(30, gpu: nil), pt(3, gpu: nil), pt(2, gpu: 100), pt(1, gpu: 10)],
                                        marks: [], now: now, totalRAMGB: 64)
        XCTAssertNil(d.points.first!.gpuLoad)
        XCTAssertEqual(d.points.last!.gpuLoad, 55)
    }

    func testGPUPerformanceFromDriverStatistics() {
        let p = GPUPerformance(statistics: ["In use system memory": NSNumber(value: Int64(3_221_225_472)),
                                            "Device Utilization %": NSNumber(value: 93)])
        XCTAssertEqual(p, GPUPerformance(inUseMB: 3072, loadPercent: 93))
        XCTAssertEqual(GPUPerformance(statistics: [:]), GPUPerformance())
        XCTAssertEqual(TimelineStore.average([90, 10, 21]), 40)
        XCTAssertNil(TimelineStore.average([]))
    }

    func testGPUJSONLeavesOutAnUnknownLoad() {
        XCTAssertEqual(CLI.gpuJSON(GPUMemoryInfo(allocatedMB: 1, recommendedMaxMB: 2, loadPercent: 7))["loadPercent"] as? Int, 7)
        XCTAssertNil(CLI.gpuJSON(GPUMemoryInfo(allocatedMB: 1, recommendedMaxMB: 2))["loadPercent"])
    }
}
