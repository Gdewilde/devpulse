import XCTest
@testable import DevPulse

/// A Claude Code session in Ghostty is found by its name in the tab title.
final class GhosttyLinkTests: XCTestCase {

    private let list = """
    AAAA0000-0000-0000-0000-000000000011\t/Users/x/apps/notes\t✳ Update the docs
    AAAA0000-0000-0000-0000-000000000012\t/Users/x/apps/devpulse\t◑ Add a search page
    AAAA0000-0000-0000-0000-000000000013\t/Users/x/apps/planner\t✳ File cleanup
    AAAA0000-0000-0000-0000-000000000014\t/Users/x/Apps/tidy\t✳ File cleanup
    AAAA0000-0000-0000-0000-000000000001\t/Users/x/apps/x\t✳ Same name
    AAAA0000-0000-0000-0000-000000000002\t/Users/x/apps/x\t✳ Same name
    not-a-uuid; do shell script "x"\t/tmp\t✳ Evil
    AAAA0000-0000-0000-0000-000000000015\t/Users/x/apps/planner\tclaude-sessions

    """

    func testParseKeepsOnlyValidIDs() {
        let t = GhosttyRules.parse(list)
        XCTAssertEqual(t.count, 7)
        XCTAssertFalse(t.contains { $0.title.contains("Evil") })
        XCTAssertEqual(t[1], GhosttyTerminal(id: "AAAA0000-0000-0000-0000-000000000012",
                                             cwd: "/Users/x/apps/devpulse", title: "◑ Add a search page"))
    }

    func testStatusSignsAreDropped() {
        XCTAssertEqual(GhosttyRules.cleanTitle("✳ File cleanup"), "File cleanup")
        XCTAssertEqual(GhosttyRules.cleanTitle("◑ Pasted image"), "Pasted image")
        XCTAssertEqual(GhosttyRules.cleanTitle("⠋ Working"), "Working")
        XCTAssertEqual(GhosttyRules.cleanTitle("Shop#123 limits"), "Shop#123 limits")
    }

    func testMatchByNameThenFolder() {
        let t = GhosttyRules.parse(list)
        // A working session: its title has a spinner, the name has none.
        XCTAssertEqual(GhosttyRules.match(name: "Add a search page", cwd: nil, in: t)?.id,
                       "AAAA0000-0000-0000-0000-000000000012")
        // Two tabs named "File cleanup": the folder decides (case is ignored, as on APFS).
        XCTAssertEqual(GhosttyRules.match(name: "File cleanup", cwd: "/Users/x/Apps/planner", in: t)?.id,
                       "AAAA0000-0000-0000-0000-000000000013")
        // No folder to decide: no link.
        XCTAssertNil(GhosttyRules.match(name: "File cleanup", cwd: nil, in: t))
        // Same name and same folder: no link, a wrong tab is worse than none.
        XCTAssertNil(GhosttyRules.match(name: "Same name", cwd: "/Users/x/apps/x", in: t))
        XCTAssertNil(GhosttyRules.match(name: "Not open", cwd: nil, in: t))
        XCTAssertNil(GhosttyRules.match(name: "", cwd: nil, in: t))
    }

    func testOnlyUUIDsGoIntoAScript() {
        XCTAssertTrue(GhosttyRules.validID("AAAA0000-0000-0000-0000-000000000011"))
        XCTAssertFalse(GhosttyRules.validID("x\" & do shell script \"rm"))
        XCTAssertFalse(GhosttyRules.validID(""))
    }
}
