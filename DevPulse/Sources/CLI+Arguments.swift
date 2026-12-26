import Foundation

// MARK: - Argument check for the commands that delete, move or stop

extension CLI {

    /// What a command that changes files or processes accepts.
    struct ArgumentRule {
        /// Flags with no value.
        var switches: Set<String> = []
        /// Flags with a whole number, 0 or more.
        var numbers: Set<String> = []
        /// Flags with a text value.
        var texts: Set<String> = []
        /// How many words that are not flags the command takes.
        var maxWords = 0
        let usage: String
    }

    /// `servers` checks its own arguments.
    static let argumentRules: [String: ArgumentRule] = [
        "clean": ArgumentRule(switches: ["--dry-run", "--kill"], usage: "clean [--dry-run] [--kill] [--json]"),
        "zombies": ArgumentRule(switches: ["--kill"], numbers: ["--min-mb"], usage: "zombies [--kill] [--min-mb N] [--json]"),
        "disk": ArgumentRule(switches: ["--clean", "--node-modules", "--test-builds"],
                             usage: "disk [--clean [--node-modules] [--test-builds]] [--json]"),
        "prune": ArgumentRule(switches: ["--clean"], texts: ["--only"], usage: "prune [--clean] [--only a,b] [--json]"),
        "quarantine": ArgumentRule(switches: ["--list", "--purge"], numbers: ["--days"], maxWords: .max,
                                   usage: "quarantine <path>… | --list | --purge [--days N] [--json]"),
        "undo": ArgumentRule(maxWords: 1, usage: "undo [id] [--json]"),
        "agent-files": ArgumentRule(switches: ["--clean", "--old-sessions", "--orca"], numbers: ["--days"],
                                    usage: "agent-files [--clean] [--old-sessions] [--orca] [--days N] [--json]"),
        "worktrees": ArgumentRule(switches: ["--clean", "--all", "--thin-snapshots"], texts: ["--root"],
                                  usage: "worktrees [--clean] [--all] [--thin-snapshots] [--root DIR] [--json]"),
        "dupes": ArgumentRule(switches: ["--clone"], numbers: ["--min-mb"], maxWords: .max,
                              usage: "dupes [path…] [--min-mb N] [--clone] [--json]"),
    ]

    /// Why `cmd` must not run with these flags, or nil. These commands act on
    /// everything they find, so an ignored argument (`clean --dryrun`,
    /// `worktrees --clean ~/work`) would do more than the user asked for.
    static func argumentProblem(_ cmd: String, _ flags: [String]) -> String? {
        guard let rule = argumentRules[cmd] else { return nil }
        var seen: Set<String> = []
        var words = 0
        var i = 0
        while i < flags.count {
            let f = flags[i]
            i += 1
            guard f.hasPrefix("-") else {
                words += 1
                if words > rule.maxWords { return "unexpected argument \"\(f)\"" }
                continue
            }
            guard f == "--json" || rule.switches.contains(f) || rule.numbers.contains(f) || rule.texts.contains(f) else {
                return "unknown argument \"\(f)\""
            }
            guard seen.insert(f).inserted else { return "\(f) is there twice" }
            if rule.numbers.contains(f) {
                guard i < flags.count, let n = Int(flags[i]), n >= 0 else { return "\(f) needs a whole number" }
                i += 1
            } else if rule.texts.contains(f) {
                guard i < flags.count, !flags[i].isEmpty, !flags[i].hasPrefix("-") else { return "\(f) needs a value" }
                i += 1
            }
        }
        if cmd == "quarantine", words > 0, seen.contains("--purge") { return "--purge takes no path" }
        return nil
    }

    /// The exit code if the command must not run: 0 after `--help`, 2 after a
    /// wrong argument. nil means run it.
    static func stopForArguments(_ cmd: String, _ flags: [String]) -> Int32? {
        guard let rule = argumentRules[cmd] else { return nil }
        if flags.contains("--help") || flags.contains("-h") {
            print("Usage: devpulse \(rule.usage)")
            return 0
        }
        guard let problem = argumentProblem(cmd, flags) else { return nil }
        fputs("devpulse: \(problem). Nothing was changed. Usage: devpulse \(rule.usage)\n", stderr)
        return 2
    }
}
