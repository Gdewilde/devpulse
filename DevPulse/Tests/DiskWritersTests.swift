import XCTest
@testable import DevPulse

final class DiskWritersTests: XCTestCase {
    private func r(_ name: String, start: UInt64, _ bytes: UInt64) -> WriteReading { .init(name: name, start: start, bytes: bytes) }

    func testWrittenBetweenSamples() {
        let before: [Int32: WriteReading] = [1: r("git", start: 10, 100), 2: r("old", start: 10, 900), 4: r("back", start: 10, 50)]
        let after: [Int32: WriteReading] = [
            1: r("git", start: 10, 150),
            2: r("git", start: 60, 30),        // the pid has a new process
            3: r("unknown", start: 20, 5_000), // old, but not read before: its share is unknown
            4: r("back", start: 10, 40),       // a counter never goes back
        ]
        XCTAssertEqual(DiskWriterRules.written(from: before, lastAt: 50, to: after), ["git": 80])
    }

    func testLastHour() {
        let d = DiskWriters(), t = Date(timeIntervalSince1970: 1_000_000)
        d.add(["a": 1], at: t)
        d.add(["a": 2], at: t.addingTimeInterval(200))
        d.add(["a": 4, "b": 9], at: t.addingTimeInterval(400))
        XCTAssertEqual(d.lastHour(now: t.addingTimeInterval(500)), ["a": 7, "b": 9])
        XCTAssertEqual(d.lastHour(now: t.addingTimeInterval(3700)), ["a": 4, "b": 9])
        XCTAssertEqual(DiskWriterRules.top(["a": 7, "b": 9], limit: 1).first?.name, "b")
    }

    func testProgramNames() {
        XCTAssertEqual(DiskWriterRules.programName(args: "/Applications/Notion.app/Contents/Frameworks/Notion Helper.app/Contents/MacOS/Notion Helper --type=x"), "Notion")
        XCTAssertEqual(DiskWriterRules.programName(args: "claude --resume"), "Claude CLI")
        XCTAssertEqual(DiskWriterRules.programName(args: "node /Users/x/Apps/shop/server.js"), "node (shop)")
        let python = "/Library/Frameworks/Python.framework/Resources/Python.app/Contents/MacOS/Python"
        XCTAssertEqual(DiskWriterRules.programName(args: python + " tools/w.py one two"), "Python (w.py)")
        XCTAssertEqual(DiskWriterRules.programName(args: python + " -m http.server"), "Python")
        XCTAssertEqual(DiskWriterRules.programName(args: "/opt/homebrew/bin/git-ai bg run"), "git-ai")
    }

    /// Writes a real file and finds it in this process's counter.
    func testReadsTheRealCounter() throws {
        let row = PSRow(pid: getpid(), ppid: 1, uid: getuid(), cpuPercent: 0, rssKB: 0, elapsedSec: 0, stat: "S", args: "xctest")
        let before = DiskWriters.read(rows: [row])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((0..<8_388_608).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        let h = try FileHandle(forUpdating: url)
        _ = fcntl(h.fileDescriptor, F_FULLFSYNC)
        try h.close()
        let written = DiskWriterRules.written(from: before, lastAt: 0, to: DiskWriters.read(rows: [row]))
        XCTAssertGreaterThanOrEqual(written["xctest"] ?? 0, 8_000_000)
    }
}
