import Foundation

// MARK: - devpulse rules

extension CLI {

    /// `devpulse rules [--remove NAME] [--json]`: the actions DevPulse does
    /// without asking, because the user chose "Always" in a prompt.
    static func runRules(flags: [String], json: Bool) -> Int32 {
        if let i = flags.firstIndex(of: "--remove") {
            guard i + 1 < flags.count else {
                fputs("devpulse: --remove needs a rule name, for example: devpulse rules --remove fseventsd\n", stderr)
                return 2
            }
            let removed = StandingRules.shared.remove(flags[i + 1])
            if json {
                printJSON(["removed": removed.map(\.key)])
            } else if removed.isEmpty {
                print("No rule matches \"\(flags[i + 1])\". See the rules with: devpulse rules")
            } else {
                for r in removed { print("Removed: \(r.label). DevPulse asks again before it does this.") }
            }
            return removed.isEmpty ? 1 : 0
        }

        let rules = StandingRules.shared.rules
        let iso = ISO8601DateFormatter()
        if json {
            printJSON(["rules": rules.map { r -> [String: Any] in
                var d: [String: Any] = ["key": r.key, "label": r.label, "createdAt": iso.string(from: r.createdAt), "runs": r.runs]
                if let l = r.lastRun { d["lastRun"] = iso.string(from: l) }
                return d
            }])
            return 0
        }
        guard !rules.isEmpty else {
            print("No rules. DevPulse asks before every action.")
            print("After you give the same yes \(StandingRuleLogic.yesInARow) times in a row, the prompt offers \"Always\".")
            return 0
        }
        print("DevPulse does these without asking, and sends a notice each time:")
        print("")
        let rel = RelativeDateTimeFormatter()
        for r in rules {
            let last = r.lastRun.map { "last \(rel.localizedString(for: $0, relativeTo: Date()))" } ?? "not run yet"
            print("  \(r.label)  [\(r.key)]  \(r.runs)×, \(last)")
        }
        print("")
        print("Remove a rule with: devpulse rules --remove <name>")
        return 0
    }
}
