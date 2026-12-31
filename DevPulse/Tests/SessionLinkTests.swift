import XCTest
@testable import DevPulse

final class SessionLinkTests: XCTestCase {
    private func t(_ h: String, _ p: String, _ title: String = "x") -> OrcaTerminal {
        OrcaTerminal(handle: h, worktreePath: p, title: title, lastOutputAt: nil)
    }

    func testParse() {
        let json = """
        {"ok":true,"result":{"terminals":[
          {"handle":"term_a","worktreePath":"/o/ws/a","title":"⠧ Build it | skua","lastOutputAt":1797889678899,"orphaned":false},
          {"handle":"term_b","worktreePath":"/o/ws/b","title":"Old","orphaned":true},
          {"worktreePath":"/o/ws/c"}
        ]}}
        """
        let list = OrcaRules.parseTerminals(Data(json.utf8))
        XCTAssertEqual(list.map(\.handle), ["term_a"])
        XCTAssertEqual(list[0].title, "Build it | skua")
        XCTAssertEqual(list[0].lastOutputAt?.timeIntervalSince1970 ?? 0, 1797889678.899, accuracy: 0.01)
        XCTAssertTrue(OrcaRules.parseTerminals(Data("not json".utf8)).isEmpty)
        XCTAssertTrue(OrcaRules.parseTerminals(Data("{\"ok\":false}".utf8)).isEmpty)
    }

    func testCleanupTerminalsAreUnknownOnError() {
        func p(_ j: String) -> [OrcaTerminal]? { OrcaRules.parseAllTerminals(Data(j.utf8)) }
        XCTAssertNil(p(""))
        XCTAssertNil(p("{\"ok\":false,\"result\":{\"terminals\":[]}}"))
        XCTAssertNil(p("{\"ok\":true,\"result\":{\"terminals\":[],\"truncated\":true}}"))
        XCTAssertEqual(p("{\"ok\":true,\"result\":{\"terminals\":[],\"truncated\":false}}")?.count, 0)
    }

    func testMatchByFolder() {
        let list = [t("a", "/o/ws/web"), t("b", "/o/ws/web-2"), t("c", "/o/ws/web/packages/api")]
        XCTAssertEqual(OrcaRules.match(cwd: "/o/ws/web", in: list)?.handle, "a")
        XCTAssertEqual(OrcaRules.match(cwd: "/o/ws/web/src", in: list)?.handle, "a")
        XCTAssertEqual(OrcaRules.match(cwd: "/o/ws/web-2", in: list)?.handle, "b")
        XCTAssertEqual(OrcaRules.match(cwd: "/o/ws/web/packages/api/x", in: list)?.handle, "c") // deepest
        XCTAssertNil(OrcaRules.match(cwd: "/Users/x/Apps/web", in: list))
    }

    func testTwoTerminalsInOneFolderGiveNoLink() {
        let list = [t("a", "/o/ws/web"), t("b", "/o/ws/web")]
        XCTAssertNil(OrcaRules.match(cwd: "/o/ws/web", in: list))
    }

    func testHandleCheck() {
        XCTAssertTrue(OrcaRules.validHandle("term_383ad810-fe51-4f99-a4c3-e3cd7d26db56"))
        XCTAssertFalse(OrcaRules.validHandle(""))
        XCTAssertFalse(OrcaRules.validHandle("term; rm -rf /"))
        XCTAssertFalse(OrcaRules.validHandle("--json"[...].dropFirst(0) + " x"))
    }

    func testCleanTitle() {
        XCTAssertEqual(OrcaRules.cleanTitle("⠧ Build"), "Build")
        XCTAssertEqual(OrcaRules.cleanTitle("✳ Build"), "Build")
        XCTAssertEqual(OrcaRules.cleanTitle("Build ⠧"), "Build ⠧")
        XCTAssertEqual(OrcaRules.cleanTitle("EF LinkedIn post link"), "EF LinkedIn post link")
    }

    func testPruneAutoIDsAreCatalogIDs() {
        let ids = Set(PruneCatalog.tasks().map(\.id))
        XCTAssertTrue(PruneRules.autoIDs.isSubset(of: ids))
        XCTAssertFalse(PruneRules.autoIDs.contains("docker")) // has its own quick win
    }
}
