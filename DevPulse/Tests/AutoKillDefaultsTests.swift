import XCTest
@testable import DevPulse

/// DevPulse must never kill a process without the user's yes.
/// Every automatic kill setting must be off in a fresh install.
final class AutoKillDefaultsTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "devpulse-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.register(defaults: Preferences.registeredDefaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testAutoKillZombiesIsOffByDefault() {
        XCTAssertEqual(Preferences.registeredDefaults["autoKillZombies"] as? Bool, false)
        XCTAssertFalse(defaults.bool(forKey: "autoKillZombies"))
    }

    func testGuardrailAutoKillIsOffByDefault() {
        XCTAssertFalse(defaults.bool(forKey: "guardrailAutoKill"))
    }

    func testUserChoiceOnIsKept() {
        // A registered default applies only when the key is unset.
        defaults.set(true, forKey: "autoKillZombies")
        XCTAssertTrue(defaults.bool(forKey: "autoKillZombies"))
    }
}
