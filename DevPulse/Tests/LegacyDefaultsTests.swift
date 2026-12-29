import XCTest
@testable import DevPulse

final class LegacyDefaultsTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var registered: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        // `register(defaults:)` applies to every UserDefaults object in the process.
        // Without this, a test that loads Preferences first changes these results.
        registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.registrationDomain)
        suiteName = "devpulse.tests.legacy.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.setVolatileDomain(registered, forName: UserDefaults.registrationDomain)
        super.tearDown()
    }

    func testCopiesLegacyValuesWhenCurrentIsEmpty() {
        let legacy: [String: Any] = ["refreshIntervalSec": 10, "chromeWarnGB": 6.0]
        let copied = LegacyDefaults.migrate(from: legacy, into: defaults)
        XCTAssertEqual(copied, ["chromeWarnGB", "refreshIntervalSec"])
        XCTAssertEqual(defaults.integer(forKey: "refreshIntervalSec"), 10)
        XCTAssertEqual(defaults.double(forKey: "chromeWarnGB"), 6.0)
    }

    func testKeepsCurrentValues() {
        defaults.set(3, forKey: "refreshIntervalSec")
        LegacyDefaults.migrate(from: ["refreshIntervalSec": 10], into: defaults)
        XCTAssertEqual(defaults.integer(forKey: "refreshIntervalSec"), 3)
    }

    func testNeverCopiesKillPermissions() {
        let legacy: [String: Any] = ["autoKillZombies": true, "guardrailAutoKill": true]
        let copied = LegacyDefaults.migrate(from: legacy, into: defaults)
        XCTAssertTrue(copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: "autoKillZombies"))
        XCTAssertNil(defaults.object(forKey: "guardrailAutoKill"))
    }

    func testRunsOneTime() {
        LegacyDefaults.migrate(from: nil, into: defaults)
        let copied = LegacyDefaults.migrate(from: ["refreshIntervalSec": 10], into: defaults)
        XCTAssertTrue(copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: "refreshIntervalSec"))
    }

    func testDoesNotRunInTestHost() {
        // The test host has a different bundle ID, so the app migration must not run.
        XCTAssertNotEqual(Bundle.main.bundleIdentifier, LegacyDefaults.currentDomain)
    }
}
