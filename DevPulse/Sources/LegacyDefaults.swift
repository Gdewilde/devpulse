import Foundation
import ServiceManagement

// MARK: - Legacy bundle ID migration

/// DevPulse used two bundle IDs. Release builds (CI, v1.2.0 to v1.7.0) use
/// `com.devpulse.app`. Local builds from `build.sh` and the v1.0.0 DMG used
/// `com.gj.devpulse`. This copies preferences from the old domain one time,
/// so a user of an old build keeps the settings.
enum LegacyDefaults {
    static let legacyDomain = "com.gj.devpulse"
    static let migratedFlagKey = "migratedFromLegacyBundleID"

    /// Keys that the migration never copies. A kill permission must come from
    /// the user in this app, not from an old build.
    static let excludedKeys: Set<String> = ["autoKillZombies", "guardrailAutoKill"]

    /// Copies each key from `legacy` into `current` when `current` has no value
    /// for that key. Runs one time per domain. Returns the copied keys.
    @discardableResult
    static func migrate(from legacy: [String: Any]?, into current: UserDefaults) -> [String] {
        guard !current.bool(forKey: migratedFlagKey) else { return [] }
        current.set(true, forKey: migratedFlagKey)
        guard let legacy else { return [] }

        var copied: [String] = []
        for (key, value) in legacy.sorted(by: { $0.key < $1.key }) {
            if excludedKeys.contains(key) { continue }
            if key.hasPrefix("NS") || key.hasPrefix("Apple") { continue }
            // Call this before `register(defaults:)`, so only stored values count.
            if current.object(forKey: key) != nil { continue }
            current.set(value, forKey: key)
            copied.append(key)
        }
        return copied
    }

    static let currentDomain = "com.devpulse.app"

    /// Migrates from the legacy domain on disk. Runs only in the app bundle
    /// with the current ID (not in tests, not in the CLI).
    static func migrateIfNeeded(_ current: UserDefaults = .standard) {
        guard Bundle.main.bundleIdentifier == currentDomain else { return }
        let copied = migrate(from: current.persistentDomain(forName: legacyDomain), into: current)
        // A login item belongs to one bundle ID. Register it again for this ID.
        if copied.contains("launchAtLogin"), current.bool(forKey: "launchAtLogin") {
            try? SMAppService.mainApp.register()
        }
    }
}
