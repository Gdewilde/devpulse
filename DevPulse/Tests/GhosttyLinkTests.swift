import XCTest
@testable import DevPulse

/// A Claude Code session in Ghostty is found by its name in the tab title.
final class GhosttyLinkTests: XCTestCase {

    private let list = """
    70B3211B-EF02-4446-98FB-9075E19080E6\t/Users/gj/apps/hq\t✳ Link request processing status
    165F9505-6F94-4A49-A583-B116F1DC074C\t/Users/gj/apps/devpulse\t◑ Cross-repo Claude Code sessions
    CC72CB5B-7C39-4D29-8087-3B3ABE1FC147\t/Users/gj/apps/mindcontrol\t✳ File cleanup
    82BE9663-C02C-4821-B52F-E100362BDAA0\t/Users/gj/Apps/cleanup-tool\t✳ File cleanup
    AAAA0000-0000-0000-0000-000000000001\t/Users/gj/apps/x\t✳ Same name
    AAAA0000-0000-0000-0000-000000000002\t/Users/gj/apps/x\t✳ Same name
    not-a-uuid; do shell script "x"\t/tmp\t✳ Evil
    372033B9-DB9C-4D30-AC9E-D512C74E80A8\t/Users/gj/apps/mindcontrol\tclaude-sessions

    """

    func testParseKeepsOnlyValidIDs() {
        let t = GhosttyRules.parse(list)
        XCTAssertEqual(t.count, 7)
        XCTAssertFalse(t.contains { $0.title.contains("Evil") })
        XCTAssertEqual(t[1], GhosttyTerminal(id: "165F9505-6F94-4A49-A583-B116F1DC074C",
                                             cwd: "/Users/gj/apps/devpulse", title: "◑ Cross-repo Claude Code sessions"))
    }

    func testStatusSignsAreDropped() {
        XCTAssertEqual(GhosttyRules.cleanTitle("✳ File cleanup"), "File cleanup")
        XCTAssertEqual(GhosttyRules.cleanTitle("◑ Pasted image"), "Pasted image")
        XCTAssertEqual(GhosttyRules.cleanTitle("⠋ Working"), "Working")
        XCTAssertEqual(GhosttyRules.cleanTitle("Unify#13143 limits"), "Unify#13143 limits")
    }

    func testMatchByNameThenFolder() {
        let t = GhosttyRules.parse(list)
        // A working session: its title has a spinner, the name has none.
        XCTAssertEqual(GhosttyRules.match(name: "Cross-repo Claude Code sessions", cwd: nil, in: t)?.id,
                       "165F9505-6F94-4A49-A583-B116F1DC074C")
        // Two tabs named "File cleanup": the folder decides (case is ignored, as on APFS).
        XCTAssertEqual(GhosttyRules.match(name: "File cleanup", cwd: "/Users/gj/Apps/mindcontrol", in: t)?.id,
                       "CC72CB5B-7C39-4D29-8087-3B3ABE1FC147")
        // No folder to decide: no link.
        XCTAssertNil(GhosttyRules.match(name: "File cleanup", cwd: nil, in: t))
        // Same name and same folder: no link, a wrong tab is worse than none.
        XCTAssertNil(GhosttyRules.match(name: "Same name", cwd: "/Users/gj/apps/x", in: t))
        XCTAssertNil(GhosttyRules.match(name: "Not open", cwd: nil, in: t))
        XCTAssertNil(GhosttyRules.match(name: "", cwd: nil, in: t))
    }

    func testOnlyUUIDsGoIntoAScript() {
        XCTAssertTrue(GhosttyRules.validID("70B3211B-EF02-4446-98FB-9075E19080E6"))
        XCTAssertFalse(GhosttyRules.validID("x\" & do shell script \"rm"))
        XCTAssertFalse(GhosttyRules.validID(""))
    }
}
