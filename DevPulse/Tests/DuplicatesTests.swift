import XCTest
@testable import DevPulse

final class DuplicatesTests: XCTestCase {
    private var dir: String!

    override func setUpWithError() throws {
        let made = NSTemporaryDirectory() + "dupes-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: made + "/a", withIntermediateDirectories: true)
        dir = String(cString: realpath(made, nil)) // /var is /private/var
        try FileManager.default.createDirectory(atPath: dir + "/b", withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: dir) }

    private func bytes(_ mb: Int, seed: UInt8) -> Data {
        var d = [UInt8](repeating: seed, count: mb * 1_048_576)
        for i in stride(from: 0, to: d.count, by: 997) { d[i] = UInt8((i / 997) % 251) ^ seed }
        return Data(d)
    }

    @discardableResult
    private func write(_ rel: String, _ data: Data, age: TimeInterval = 3600) throws -> String {
        let p = dir + "/" + rel
        try data.write(to: URL(fileURLWithPath: p))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: p)
        return p
    }

    func testFindsCopiesNotLookalikes() throws {
        let data = bytes(3, seed: 7)
        let keep = try write("a/rec.mov", data, age: 7200)
        let copy = try write("b/rec copy.mov", data)
        var other = data; other[1_500_000] ^= 0xFF // same size, same edges, one byte differs
        try write("b/other.mov", other)
        let groups = Duplicates.find(roots: [dir], minMB: 1)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].keep, keep) // the oldest
        XCTAssertEqual(groups[0].copies, [copy])
        XCTAssertEqual(groups[0].savesMB, 3)
        XCTAssertFalse(groups[0].hash.isEmpty)
    }

    func testCloneKeepsContentNameAndDates() throws {
        let data = bytes(2, seed: 3)
        let keep = try write("a/x.bin", data, age: 9000)
        let copy = try write("b/x.bin", data, age: 5000)
        chmod(copy, 0o600)
        setxattr(copy, "com.example.tag", "blue", 4, 0, 0)
        let g = try XCTUnwrap(Duplicates.find(roots: [dir], minMB: 1).first)
        let f = try XCTUnwrap(g.copyFacts.first)
        XCTAssertEqual(Duplicates.replaceWithClone(keep: keep, copy: copy, expectedSize: f.size, expectedMtime: f.mtime, expectedHash: g.hash), .cloned)

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), data)
        XCTAssertTrue(Duplicates.sharesBlocks(keep, copy))
        var st = stat(); lstat(copy, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(Double(st.st_mtimespec.tv_sec), f.mtime.timeIntervalSince1970, accuracy: 1)
        var buf = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(getxattr(copy, "com.example.tag", &buf, 8, 0, 0), 4)
        // A second scan sees a clone, not a copy.
        let again = try XCTUnwrap(Duplicates.find(roots: [dir], minMB: 1).first)
        XCTAssertEqual(again.copies, [])
        XCTAssertEqual(again.alreadyClones, [copy])
        // An edit to the clone leaves the original as it was.
        let h = try XCTUnwrap(FileHandle(forWritingAtPath: copy)); try h.write(contentsOf: Data([1, 2, 3])); try h.close()
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: keep)), data)
    }

    func testChangedCopyNotTouched() throws {
        let data = bytes(1, seed: 9)
        let keep = try write("a/y.bin", data, age: 9000)
        let copy = try write("b/y.bin", data, age: 5000)
        let g = try XCTUnwrap(Duplicates.find(roots: [dir], minMB: 1).first)
        let f = try XCTUnwrap(g.copyFacts.first)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copy) // someone touched it
        XCTAssertEqual(Duplicates.replaceWithClone(keep: keep, copy: copy, expectedSize: f.size, expectedMtime: f.mtime, expectedHash: g.hash), .changed)
        XCTAssertFalse(Duplicates.sharesBlocks(keep, copy))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir + "/b").filter { $0.hasPrefix(".devpulse-clone") }
        XCTAssertEqual(leftovers, [])
    }

    func testHardLinksAndSkippedFolders() throws {
        let data = bytes(1, seed: 5)
        let keep = try write("a/z.bin", data)
        XCTAssertEqual(link(keep, dir + "/b/z-link.bin"), 0)
        try FileManager.default.createDirectory(atPath: dir + "/b/node_modules", withIntermediateDirectories: true)
        try write("b/node_modules/z.bin", data)
        XCTAssertTrue(Duplicates.find(roots: [dir], minMB: 1).isEmpty)
    }

    func testSmallFilesIgnored() throws {
        let data = bytes(1, seed: 1)
        try write("a/s.bin", data); try write("b/s.bin", data)
        XCTAssertTrue(Duplicates.find(roots: [dir], minMB: 2).isEmpty)
    }

    func testSkipFolderNames() {
        XCTAssertTrue(DuplicateRules.skipFolder("node_modules"))
        XCTAssertTrue(DuplicateRules.skipFolder("Photos Library.photoslibrary"))
        XCTAssertTrue(DuplicateRules.skipFolder("Xcode.app"))
        XCTAssertFalse(DuplicateRules.skipFolder("Recordings"))
    }
}

final class ReplayKitAndOrcaTests: XCTestCase {
    private func row(_ pid: Int32, _ args: String, cpu: Double) -> PSRow {
        PSRow(pid: pid, ppid: 1, uid: 501, cpuPercent: cpu, rssKB: 1000, elapsedSec: 60, stat: "S", args: args)
    }

    func testLoopNeedsThreeBusySamples() {
        XCTAssertFalse(ReplayKitRules.isLoop([90, 90]))
        XCTAssertTrue(ReplayKitRules.isLoop([5, 40, 70, 31]))
        XCTAssertFalse(ReplayKitRules.isLoop([90, 90, 10]))
    }

    func testSuspectIsBusiestCaptureApp() {
        let rows = [row(1, "/usr/libexec/replayd", cpu: 80),
                    row(2, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", cpu: 60),
                    row(3, "/Applications/Google Chrome.app/Contents/Frameworks/x/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)", cpu: 300),
                    row(4, "/Applications/Loom.app/Contents/MacOS/Loom", cpu: 2)]
        let s = ReplayKitRules.suspect(rows: rows)
        XCTAssertTrue(s?.name.hasPrefix("Chrome") ?? false)
        XCTAssertEqual(s?.cpu ?? 0, 60, accuracy: 0.1)
        XCTAssertNil(ReplayKitRules.suspect(rows: [row(4, "/Applications/Loom.app/Contents/MacOS/Loom", cpu: 2)]))
        XCTAssertTrue(ReplayKitRules.fix(for: s?.name).contains("chrome-rescue"))
    }

    private let chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    private func proc(_ pid: Int32, _ ppid: Int32, _ args: String, elapsed: Int = 60) -> PSRow {
        PSRow(pid: pid, ppid: ppid, uid: 501, cpuPercent: 20, rssKB: 1000, elapsedSec: elapsed, stat: "S", args: args)
    }

    func testSecondChromeNamesItsLauncher() {
        let rows = [proc(10, 1, chrome, elapsed: 9000),
                    proc(20, 1, "claude --resume abc"),
                    proc(21, 20, "/bin/zsh /x/run-overnight.sh"),
                    proc(22, 21, "node scripts/bench.mjs --token=secret"),
                    proc(23, 22, chrome + " --no-first-run --headless --user-data-dir=/tmp/p")]
        let c = ReplayKitRules.clash(rows: rows)
        XCTAssertEqual(c?.pid, 23)
        XCTAssertTrue(c?.headless ?? false)
        XCTAssertEqual(c?.launcher, "node scripts/bench.mjs (PID 22, from claude)")
        let d = ReplayKitRules.diagnose(rows: rows)
        XCTAssertTrue(d.cause.contains("scripts/bench.mjs"))
        XCTAssertFalse(d.cause.contains("secret"))
        XCTAssertTrue(d.fix.contains("Playwright"))
    }

    func testAutomatedCopyIsReportedEvenWhenOlder() {
        let rows = [proc(10, 1, chrome, elapsed: 60), proc(11, 1, chrome + " --headless", elapsed: 9000)]
        XCTAssertEqual(ReplayKitRules.clash(rows: rows)?.pid, 11)
        XCTAssertNil(ReplayKitRules.clash(rows: rows)?.launcher)
    }

    func testOneChromeOrAnotherAppIsNoClash() {
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/x/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer) --type=renderer"
        let canary = "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary"
        XCTAssertNil(ReplayKitRules.clash(rows: [proc(10, 1, chrome), proc(11, 10, helper), proc(12, 10, helper), proc(13, 1, canary)]))
    }

    func testIdleOrcaWorktrees() {
        let now = Date()
        let old = now.addingTimeInterval(-20 * 86400), recent = now.addingTimeInterval(-3 * 86400)
        func w(_ p: String, _ last: Date?, archived: Bool = false, pinned: Bool = false, main: Bool = false) -> OrcaWorktree {
            OrcaWorktree(id: "r::" + p, path: p, name: p, lastActivity: last, archived: archived, pinned: pinned, main: main)
        }
        let all = [w("/o/ws/a/old", old), w("/o/ws/a/new", recent), w("/o/ws/a/arch", recent, archived: true),
                   w("/o/ws/a/pin", old, pinned: true), w("/o/ws/a/main", old, main: true), w("/Users/x/Apps/repo", old),
                   w("/o/ws/a/term", old), w("/o/ws/a/busy", old), w("/o/ws/a/unknown", nil)]
        let terms = [OrcaTerminal(handle: "t", worktreePath: "/o/ws/a/term", title: "", lastOutputAt: nil)]
        let idle = OrcaRules.idleWorktrees(all, terminals: terms, workingFolders: ["/o/ws/a/busy/src"], root: "/o/ws", now: now)
        XCTAssertTrue(OrcaRules.idleWorktrees(all, terminals: terms, workingFolders: nil, root: "/o/ws", now: now).isEmpty)
        XCTAssertTrue(OrcaRules.idleWorktrees(all, terminals: nil, workingFolders: [], root: "/o/ws", now: now).isEmpty)
        XCTAssertEqual(idle.map(\.path), ["/o/ws/a/old", "/o/ws/a/arch"])
    }

    func testParseWorktrees() {
        let json = """
        {"ok":true,"result":{"worktrees":[{"id":"r::/o/ws/a","path":"/o/ws/a","displayName":"a","lastActivityAt":1797000000000,
         "isArchived":false,"isPinned":true,"isMainWorktree":false},{"path":"/no/id"}]}}
        """
        let list = OrcaRules.parseWorktrees(Data(json.utf8))
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].id, "r::/o/ws/a")
        XCTAssertTrue(list[0].pinned)
    }
}
