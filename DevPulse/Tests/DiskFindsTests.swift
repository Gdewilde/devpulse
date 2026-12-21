import XCTest
@testable import DevPulse

final class DiskFindsTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func daysAgo(_ d: Double) -> Date { now.addingTimeInterval(-d * 86_400) }

    func testFileKinds() {
        // The files from the cleanup of 21 Dec 2026.
        XCTAssertEqual(DiskFindRules.kind(ofFile: "Screen Recording 2026-09-26 at 16.44.30.mov"), .screenRecording)
        XCTAssertEqual(DiskFindRules.kind(ofFile: ".5d4ca7243744940b797c4ee5a965d4174b6aa372.parts"), .incompleteDownload)
        XCTAssertEqual(DiskFindRules.kind(ofFile: "film.mkv.crdownload"), .incompleteDownload)
        XCTAssertEqual(DiskFindRules.kind(ofFile: "QuickBooksEnterprise24Trial (1).exe"), .installer)
        XCTAssertEqual(DiskFindRules.kind(ofFile: "ChatGPT (2).dmg"), .installer)
        XCTAssertEqual(DiskFindRules.kind(ofFile: "C2149_6.mp4"), .video)
        XCTAssertEqual(DiskFindRules.kind(ofFile: "takeout-20261105T054958Z-1-002.zip"), .archive)
        XCTAssertNil(DiskFindRules.kind(ofFile: "invoice.pdf"))
        XCTAssertNil(DiskFindRules.kind(ofFile: "notes"))
    }

    func testSizeAndAgeLimits() {
        // A 97 GB recording from September: listed.
        XCTAssertTrue(DiskFindRules.isListed(kind: .screenRecording, sizeMB: 97 * 1024, modified: daysAgo(86), now: now))
        // Today's recording: kept, it may be in use.
        XCTAssertFalse(DiskFindRules.isListed(kind: .screenRecording, sizeMB: 9 * 1024, modified: daysAgo(0.2), now: now))
        // An installer of a week: listed; a small one: not.
        XCTAssertTrue(DiskFindRules.isListed(kind: .installer, sizeMB: 800, modified: daysAgo(8), now: now))
        XCTAssertFalse(DiskFindRules.isListed(kind: .installer, sizeMB: 60, modified: daysAgo(80), now: now))
        // An archive can be the only copy: it waits 90 days.
        XCTAssertFalse(DiskFindRules.isListed(kind: .archive, sizeMB: 2048, modified: daysAgo(46), now: now))
        XCTAssertTrue(DiskFindRules.isListed(kind: .archive, sizeMB: 2048, modified: daysAgo(91), now: now))
        // No date: not listed.
        XCTAssertFalse(DiskFindRules.isListed(kind: .video, sizeMB: 9000, modified: nil, now: now))
    }

    func testLeftoverFolders() {
        // wt-menu on 21 Dec 2026: a removed worktree's ignored files.
        XCTAssertTrue(DiskFindRules.looksLeftover(entries: [".cache", "apps", "reports", "vendor"]))
        XCTAssertTrue(DiskFindRules.looksLeftover(entries: [".cache"]))
        // A repo or a worktree.
        XCTAssertFalse(DiskFindRules.looksLeftover(entries: [".git", "src"]))
        // A project without git (a scratch app) is a project.
        XCTAssertFalse(DiskFindRules.looksLeftover(entries: ["package.json", "node_modules", "src"]))
        XCTAssertFalse(DiskFindRules.looksLeftover(entries: ["App.xcodeproj", "Sources"]))
        XCTAssertFalse(DiskFindRules.looksLeftover(entries: ["CLAUDE.md", "agents"]))
    }

    func testNodeVersions() {
        let installed = ["v16.20.2", "v18.20.3", "v20.15.0", "v22.14.0", "v22.23.1", "v22.23.2",
                         "v23.8.0", "v23.9.0", "v24.19.0", "v24.20.0", "v24.22.3"]
        // Default "22.14.0": keep it, and the newest of each major line.
        let removable = DiskFindRules.removableNodeVersions(installed, defaultAlias: "22.14.0\n")
        XCTAssertEqual(removable, ["v22.23.1", "v23.8.0", "v24.19.0", "v24.20.0"])
        // Default "node": the newest overall is kept anyway.
        XCTAssertFalse(DiskFindRules.removableNodeVersions(installed, defaultAlias: "node").contains("v24.22.3"))
        // A partial default keeps the newest match.
        XCTAssertFalse(DiskFindRules.removableNodeVersions(["v20.1.0", "v20.15.0"], defaultAlias: "20").contains("v20.15.0"))
        XCTAssertEqual(DiskFindRules.removableNodeVersions(["v20.1.0", "v20.15.0"], defaultAlias: nil), ["v20.1.0"])
    }

    func testVideoFolder() {
        XCTAssertTrue(DiskFindRules.isVideoFolder(videoMB: 13_900, totalMB: 14_336))
        XCTAssertFalse(DiskFindRules.isVideoFolder(videoMB: 500, totalMB: 18_000))
        XCTAssertFalse(DiskFindRules.isVideoFolder(videoMB: 0, totalMB: 0))
    }

    func testLeftoverScanOnDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dp-left-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        for d in ["wt-old/.cache", "repo/.git", "app"] { try fm.createDirectory(atPath: "\(root)/\(d)", withIntermediateDirectories: true) }
        fm.createFile(atPath: "\(root)/app/package.json", contents: Data())
        let big = "\(root)/wt-old/.cache/blob"
        fm.createFile(atPath: big, contents: Data(count: 2 * 1_048_576))
        let old = daysAgo(5)
        for p in [big, "\(root)/wt-old/.cache", "\(root)/wt-old"] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: p) }
        let finds = scanLeftoverFolders(root: root, now: now, minMB: 1)
        XCTAssertEqual(finds.map(\.name), ["wt-old"])
        XCTAssertEqual(finds.first?.note, "no git, no project file")
        // Changed yesterday: kept, a job may still write to it.
        XCTAssertTrue(scanLeftoverFolders(root: root, now: old.addingTimeInterval(86_400), minMB: 1).isEmpty)
    }
}
