import XCTest
@testable import DevPulse

/// Memory numbers agree with Activity Monitor.
final class FootprintTests: XCTestCase {
    private let gb: UInt64 = 1_073_741_824

    /// Values as `vm_stat` prints them.
    func testUsedIsAppWiredAndCompressed() {
        let s = MemoryStats(totalRAM: 64 * gb, freePages: 405_234, activePages: 1_433_280, inactivePages: 1_369_732,
                            wiredPages: 412_839, compressedPages: 453_997,
                            appPages: MemoryStats.appPages(anonymous: 1_895_784, purgeable: 164_668),
                            pageSize: 16_384, swapUsedMB: 0, swapTotalMB: 0)
        XCTAssertEqual(s.usedGB, 39.64, accuracy: 0.01)
        XCTAssertEqual(s.usedGB + s.freeGB, 64, accuracy: 0.001)
        XCTAssertEqual(MemoryStats.appPages(anonymous: 1, purgeable: 2), 0)
    }

    func testOwnFootprintIsReadableAndLaunchdFallsBackToRSS() {
        XCTAssertGreaterThan(processFootprintKB(getpid()) ?? 0, 1024)
        XCTAssertEqual(processMemoryKB(1, rssKB: 777), 777)
    }

    func testTopTable() {
        let t = SystemFootprints.parse("PID   MEM   COMMAND\n172   4600M+ WindowServer\n580   6656K QuickLookUIServi\n90  2G- Two Words \n")
        XCTAssertEqual(t[172], .init(mb: 4600, command: "WindowServer"))
        XCTAssertEqual(t[90], .init(mb: 2048, command: "Two Words"))
        XCTAssertEqual(SystemFootprints.mb(pid: 580, name: "QuickLookUIService", in: t), 6)
        XCTAssertNil(SystemFootprints.mb(pid: 172, name: "node", in: t), "the pid now belongs to another process")
    }

    func testMapKeepsWiredMemoryInSystem() {
        func p(_ n: String, _ mb: Int) -> ProcessInfo_Memory {
            .init(id: 1, name: n, memoryMB: mb, childCount: 1, pids: [1], appBundleName: nil, breakdown: [])
        }
        let s = MemoryMap.shares(processes: [p("Chrome", 30_000), p("Docker", 10_000), p("WindowServer", 5_000)],
                                 agentJobsMB: 0, ollamaMB: 0, usedMB: 26_000, wiredMB: 6_000)
        XCTAssertEqual(s, [.init(kind: .browsers, mb: 15_000), .init(kind: .dev, mb: 5_000), .init(kind: .system, mb: 6_000)])
    }
}
