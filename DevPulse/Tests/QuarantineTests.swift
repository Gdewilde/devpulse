import XCTest
@testable import DevPulse

final class QuarantineRulesTests: XCTestCase {
    private let home = "/Users/t"

    private func why(_ p: String, busy: [String] = []) -> String? {
        QuarantineRules.refusal(path: p, home: home, workingFolders: busy)
    }

    func testAllowed() {
        XCTAssertNil(why("/Users/t/Apps/old-project"))
        XCTAssertNil(why("/Users/t/Downloads/big.dmg"))
        XCTAssertNil(why("/Users/t/.claude.json.tmp.123.abc"))
        XCTAssertNil(why("/Users/t/.codex/sessions/2026/10/01/x.jsonl"))
    }

    func testRefused() {
        XCTAssertNotNil(why("/Users/t"))
        XCTAssertNotNil(why("/Users"))
        XCTAssertNotNil(why("/"))
        XCTAssertNotNil(why("/etc/hosts"))
        XCTAssertNotNil(why("relative/path"))
        XCTAssertNotNil(why("/Users/t/Apps/../Documents"))
        for top in ["Desktop", "Documents", "Downloads", "Library", "Apps", ".ssh", ".claude", ".codex", ".git-ai"] {
            XCTAssertNotNil(why("/Users/t/\(top)"), top)
        }
        XCTAssertNotNil(why("/Users/t/.claude/.credentials.json"))
        XCTAssertNotNil(why("/Users/t/.claude/settings.json"))
        XCTAssertNotNil(why("/Users/t/.claude.json"))
        XCTAssertNotNil(why("/Users/t/Apps/x/server.pem"))
        XCTAssertNotNil(why("/Users/t/backup/.ssh/config"))
        XCTAssertNotNil(why("/Users/t/Library/Keychains/login.keychain-db"))
        XCTAssertNotNil(why("/Users/t/.devpulse-quarantine/x"))
    }

    func testFolderInUse() {
        XCTAssertNotNil(why("/Users/t/Apps/web", busy: ["/Users/t/Apps/web"]))
        XCTAssertNotNil(why("/Users/t/Apps/web", busy: ["/Users/t/Apps/web/packages/api"]))
        XCTAssertNil(why("/Users/t/Apps/web", busy: ["/Users/t/Apps/web-2"]))
    }

    func testUnknownWorkingFoldersCountAsInUse() {
        XCTAssertNotNil(QuarantineRules.refusal(path: "/Users/t/Apps/web", home: home, workingFolders: nil))
    }

    /// macOS ignores case: another spelling is the same file.
    func testRefusedInAnyCase() {
        for p in ["documents", "APPS", ".SSH", ".SSH/k", "backup/.Ssh/config", "x/SETTINGS.JSON", "x/ID_RSA", "x/server.PEM",
                  "library/keychains/login.keychain-db"] {
            XCTAssertNotNil(why("/Users/t/\(p)"), p)
        }
        XCTAssertNotNil(why("/Users/t/Apps/Web", busy: ["/Users/t/Apps/web/api"]))
    }

    func testExpired() {
        let now = Date()
        let old = QuarantineEntry(id: "a", movedAt: now.addingTimeInterval(-8 * 86400), usesMB: 1, items: [])
        let new = QuarantineEntry(id: "b", movedAt: now.addingTimeInterval(-6 * 86400), usesMB: 1, items: [])
        XCTAssertEqual(QuarantineRules.expired([new, old], now: now).map(\.id), ["a"])
        XCTAssertEqual(QuarantineRules.expired([new, old], now: now, days: 0).map(\.id), ["a", "b"])
    }
}

/// Real moves in a temporary home.
final class QuarantineMoveTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        home = (NSTemporaryDirectory() as NSString).standardizingPath + "/qhome-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: home + "/Apps/old/src", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: home + "/Apps/old/src/a.txt", contents: Data("hello".utf8))
        FileManager.default.createFile(atPath: home + "/.claude.json.tmp.1.ab", contents: Data("{}".utf8))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: home) }

    private func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

    func testNoMoveWhenLsofFails() {
        let r = Quarantine.move([home + "/Apps/old"], home: home, readFolders: { nil })
        XCTAssertNil(r.entry)
        XCTAssertEqual(r.refused.count, 1)
        XCTAssertTrue(exists(home + "/Apps/old/src/a.txt"))
    }

    func testMoveAndUndo() throws {
        let r = Quarantine.move([home + "/Apps/old", home + "/.claude.json.tmp.1.ab"], home: home, workingFolders: [])
        let e = try XCTUnwrap(r.entry)
        XCTAssertTrue(r.refused.isEmpty)
        XCTAssertEqual(e.items.count, 2)
        XCTAssertFalse(exists(home + "/Apps/old"))
        XCTAssertTrue(exists(home + "/.devpulse-quarantine/\(e.id)/items/Apps/old/src/a.txt"))
        XCTAssertEqual(Quarantine.list(home: home).map(\.id), [e.id])

        let u = Quarantine.undo(id: nil, home: home)
        XCTAssertNil(u.error)
        XCTAssertEqual(u.restored.count, 2)
        XCTAssertEqual(try String(contentsOfFile: home + "/Apps/old/src/a.txt"), "hello")
        XCTAssertTrue(exists(home + "/.claude.json.tmp.1.ab"))
        XCTAssertTrue(Quarantine.list(home: home).isEmpty)
    }

    func testUndoKeepsItemWhenPathIsTaken() throws {
        let e = try XCTUnwrap(Quarantine.move([home + "/Apps/old"], home: home, workingFolders: []).entry)
        try FileManager.default.createDirectory(atPath: home + "/Apps/old", withIntermediateDirectories: true)
        let u = Quarantine.undo(id: e.id, home: home)
        XCTAssertTrue(u.restored.isEmpty)
        XCTAssertEqual(u.kept.count, 1)
        XCTAssertEqual(Quarantine.list(home: home).first?.id, e.id) // still there
    }

    func testRefusedItemsDoNotBlockTheOthers() throws {
        let r = Quarantine.move([home + "/Apps", home + "/nope", home + "/Apps/old"], home: home, workingFolders: [])
        XCTAssertEqual(r.entry?.items.map(\.original), [home + "/Apps/old"])
        XCTAssertEqual(r.refused.count, 2)
    }

    func testNestedItemsMovedOnce() throws {
        let r = Quarantine.move([home + "/Apps/old", home + "/Apps/old/src"], home: home, workingFolders: [])
        XCTAssertEqual(r.entry?.items.count, 1)
        XCTAssertEqual(r.refused.count, 1)
    }

    func testBusyFolderNotMoved() {
        let r = Quarantine.move([home + "/Apps/old"], home: home, workingFolders: [home + "/Apps/old/src"])
        XCTAssertNil(r.entry)
        XCTAssertTrue(exists(home + "/Apps/old"))
    }

    func testPurgeAfterSevenDays() throws {
        let past = Date().addingTimeInterval(-8 * 86400)
        _ = try XCTUnwrap(Quarantine.move([home + "/Apps/old"], home: home, now: past, workingFolders: []).entry)
        let fresh = try XCTUnwrap(Quarantine.move([home + "/.claude.json.tmp.1.ab"], home: home, workingFolders: []).entry)
        let gone = Quarantine.purge(home: home)
        XCTAssertEqual(gone.count, 1)
        XCTAssertEqual(Quarantine.list(home: home).map(\.id), [fresh.id])
    }

    func testUndoOnEmptyQuarantine() {
        XCTAssertNotNil(Quarantine.undo(id: nil, home: home).error)
        XCTAssertNotNil(Quarantine.undo(id: "nope", home: home).error)
    }

    /// A symlink or another spelling must not get past the checks.
    func testRefusesThroughSymlinkAndCase() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        fm.createFile(atPath: home + "/.ssh/k", contents: Data("k".utf8))
        try fm.createSymbolicLink(atPath: home + "/keys", withDestinationPath: home + "/.ssh")
        try fm.createSymbolicLink(atPath: home + "/code", withDestinationPath: home + "/Apps")

        XCTAssertNil(Quarantine.move([home + "/keys/k"], home: home, workingFolders: []).entry)
        XCTAssertNil(Quarantine.move([home + "/.SSH"], home: home, workingFolders: []).entry)
        XCTAssertNil(Quarantine.move([home + "/apps"], home: home, workingFolders: []).entry)
        for p in ["/Apps/OLD", "/code/old"] {
            XCTAssertNil(Quarantine.move([home + p], home: home, workingFolders: [home + "/Apps/old/src"]).entry, p)
        }
        XCTAssertTrue(fm.fileExists(atPath: home + "/.ssh/k"))
        XCTAssertTrue(fm.fileExists(atPath: home + "/Apps/old/src/a.txt"))
    }

    /// lsof prints /private/var for a home below /var.
    func testRefusesFolderInUseByRealPath() {
        let r = Quarantine.move([home + "/Apps/old"], home: home, workingFolders: ["/private" + home + "/Apps/old/src"])
        XCTAssertNil(r.entry)
    }

    /// The link itself can go, and undo brings it back.
    func testMovesASymlinkNotItsTarget() throws {
        let fm = FileManager.default
        let link = home + "/link"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: home + "/Apps/old")
        let e = try XCTUnwrap(Quarantine.move([link], home: home, workingFolders: []).entry)
        XCTAssertEqual(e.items.map(\.original), [link])
        XCTAssertTrue(fm.fileExists(atPath: home + "/Apps/old/src/a.txt"))
        _ = Quarantine.undo(id: nil, home: home)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link), home + "/Apps/old")
    }
}

final class AgentDataTests: XCTestCase {
    func testClaudeTempNames() {
        XCTAssertTrue(AgentDataRules.isClaudeTemp(".claude.json.tmp.66025.40e836547122"))
        XCTAssertFalse(AgentDataRules.isClaudeTemp(".claude.json"))
        XCTAssertFalse(AgentDataRules.isClaudeTemp(".claude.json.tmp."))
        XCTAssertFalse(AgentDataRules.isClaudeTemp(".claude.json.backup"))
    }

    func testScanFindsOldTempsOnly() throws {
        let home = NSTemporaryDirectory() + "ahome-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let old = home + "/.claude.json.tmp.1.aa", new = home + "/.claude.json.tmp.2.bb"
        FileManager.default.createFile(atPath: old, contents: Data("{}".utf8))
        FileManager.default.createFile(atPath: new, contents: Data("{}".utf8))
        FileManager.default.createFile(atPath: home + "/.claude.json", contents: Data("{}".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old)
        let finds = AgentData.scan(home: home)
        XCTAssertEqual(finds.first?.id, "claude-temp")
        XCTAssertEqual(finds.first?.paths, [old])
        XCTAssertEqual(finds.first?.tier, .safe)
    }
}

final class ArtifactCleanTests: XCTestCase {
    private func a(_ path: String, _ mb: Int) -> DevArtifact {
        DevArtifact(id: path, category: "node_modules", path: path, sizeMB: mb, project: nil, daysSinceAccess: 40, isStale: true)
    }

    func testConfirmNamesSizeAndPaths() {
        let t = devArtifactCleanText([a("/Users/t/Apps/x/node_modules", 2048), a("/Users/t/Apps/y/node_modules", 100)])
        XCTAssertEqual(t.title, "Delete 2 folders (2.1 GB)?")
        XCTAssertTrue(t.message.contains("x/node_modules"))
        XCTAssertTrue(t.message.contains("for real"))
    }

    func testFolderInUseKept() {
        let list = [a("/A/web/node_modules", 1), a("/A/api/node_modules", 1)]
        XCTAssertEqual(devArtifactsNotInUse(list, workingFolders: ["/A/web"]).map(\.path), ["/A/api/node_modules"])
        XCTAssertEqual(devArtifactsNotInUse(list, workingFolders: []).count, 2)
        XCTAssertTrue(devArtifactsNotInUse(list, workingFolders: nil).isEmpty)
    }
}
