import Foundation

// MARK: - Quarantine with undo
//
// A delete cannot be undone. DevPulse moves an item to
// ~/.devpulse-quarantine/<id>/ first. The move is a rename on the same disk:
// it takes no time and copies nothing. `devpulse undo` moves it back. After
// 7 days DevPulse deletes it for real. An item on another disk is refused:
// a move there would be a copy.

struct QuarantineEntry: Equatable {
    struct Item: Equatable {
        let original: String
        /// Where it is now, in the quarantine.
        let itemPath: String
    }
    let id: String
    let movedAt: Date
    let usesMB: Int
    let items: [Item]

    var title: String {
        items.count == 1 ? items[0].original : "\(items.count) items, first \(items.first?.original ?? "")"
    }
}

enum QuarantineRules {
    static let keepDays = 7

    /// Top-level folders in home that are never moved whole.
    static let protectedHomeChildren: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Applications", "Movies", "Music", "Pictures",
        "Public", "Apps", "Development", ".ssh", ".gnupg", ".claude", ".codex", ".config", ".local",
        ".nvm", ".git-ai", ".grok", ".docker", ".devpulse-quarantine",
    ]
    /// Names that hold secrets or settings: never moved.
    static let protectedNames: Set<String> = [
        ".credentials.json", "auth.json", "credentials.json", "settings.json", "settings.local.json",
        ".claude.json", "config.toml", "id_rsa", "id_ed25519", "known_hosts", "authorized_keys",
    ]

    static func root(home: String) -> String { home + "/.devpulse-quarantine" }

    /// `path` as the disk has it, for the checks below. macOS ignores case and
    /// follows symlinks, so `~/.SSH` and a link into `~/.ssh` are the same
    /// folder as `~/.ssh`. The last part is not followed: a move takes the
    /// link itself. A path below the real home comes back below `home`.
    /// Nil when nothing is there.
    static func diskPath(_ path: String, home: String) -> String? {
        let ns = path as NSString
        guard let parent = realPath(ns.deletingLastPathComponent),
              let name = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.nameKey]).name else { return nil }
        if ns.lastPathComponent.isEmpty || path == "/" { return "/" }
        return belowHome(parent == "/" ? "/" + name : parent + "/" + name, home: home)
    }

    /// `real` (a resolved path) with the real home written as `home`.
    static func belowHome(_ real: String, home: String) -> String {
        guard let h = realPath(home), h != home else { return real }
        if real == h { return home }
        return real.hasPrefix(h + "/") ? home + real.dropFirst(h.count) : real
    }

    private static func realPath(_ path: String) -> String? {
        guard let c = realpath(path, nil) else { return nil }
        defer { free(c) }
        return String(cString: c)
    }

    /// Why `path` cannot go to the quarantine, or nil when it can. Names are
    /// compared without case, as the disk does.
    /// `workingFolders`: the current folders of running processes. Nil when
    /// they are unknown: then every path counts as in use.
    static func refusal(path: String, home: String, workingFolders: [String]?) -> String? {
        guard path.hasPrefix("/"), !path.contains("/../"), !path.hasSuffix("/..") else {
            return "not a full path"
        }
        let p = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        if p == home || home.hasPrefix(p + "/") || p == "/" { return "it holds your home folder" }
        guard p.hasPrefix(home + "/") else { return "outside your home folder" }
        let rel = String(p.dropFirst(home.count + 1))
        let parts = rel.lowercased().split(separator: "/").map(String.init)
        if parts.count == 1, protectedHomeChildren.contains(where: { $0.lowercased() == parts[0] }) { return "a main folder of your home" }
        if parts.first == ".devpulse-quarantine" { return "already in the quarantine" }
        if let last = parts.last, protectedNames.contains(last) || last.hasSuffix(".pem") || last.hasSuffix(".key") {
            return "it holds secrets or settings"
        }
        if parts.contains(".ssh") || parts.contains(".gnupg") || rel.lowercased().hasPrefix("library/keychains") {
            return "it holds keys"
        }
        guard let workingFolders else { return "DevPulse cannot see which folders are in use (lsof gave no answer)" }
        if let busy = workingFolders.first(where: {
            let f = $0.lowercased(), q = p.lowercased()
            return f == q || f.hasPrefix(q + "/")
        }) {
            return "a running process works in it (\(busy))"
        }
        return nil
    }

    /// Entries older than `days`, oldest first.
    static func expired(_ entries: [QuarantineEntry], now: Date, days: Int = keepDays) -> [QuarantineEntry] {
        entries.filter { now.timeIntervalSince($0.movedAt) > Double(days) * 86400 }
            .sorted { $0.movedAt < $1.movedAt }
    }

    static func newID(now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: now) + "-" + String(UInt32.random(in: 0...0xFFFF), radix: 16)
    }
}

enum Quarantine {
    struct MoveResult {
        let entry: QuarantineEntry?
        /// Paths not moved, with the reason.
        let refused: [(path: String, why: String)]
    }

    static let recordName = "devpulse-quarantine.json"

    /// Move `paths` to the quarantine as one entry (one undo). Each item keeps
    /// its path below home inside the entry. Blocks (it measures the items).
    static func move(_ paths: [String], home: String = NSHomeDirectory(), now: Date = Date(),
                     workingFolders: [String]? = nil,
                     readFolders: () -> [String]? = WorktreeScanner.processWorkingFolders) -> MoveResult {
        let fm = FileManager.default
        // lsof gives real paths.
        let folders = (workingFolders ?? readFolders())?.map { QuarantineRules.belowHome($0, home: home) }
        let root = QuarantineRules.root(home: home)
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        var rst = stat()
        guard stat(root, &rst) == 0 else {
            return MoveResult(entry: nil, refused: paths.map { ($0, "cannot make \(root)") })
        }

        var refused: [(String, String)] = []
        var todo: [(original: String, item: String, bytes: Int64)] = []
        let id = QuarantineRules.newID(now: now)
        let dir = root + "/" + id
        for path in paths {
            let typed = (path as NSString).standardizingPath
            var st = stat()
            guard lstat(typed, &st) == 0, let p = QuarantineRules.diskPath(typed, home: home) else {
                refused.append((typed, "not found")); continue
            }
            if let why = QuarantineRules.refusal(path: p, home: home, workingFolders: folders) {
                refused.append((p, why)); continue
            }
            guard st.st_dev == rst.st_dev else { refused.append((p, "on another disk: a move there would copy it")); continue }
            if todo.contains(where: { p.hasPrefix($0.original + "/") || $0.original.hasPrefix(p + "/") }) {
                refused.append((p, "inside another item of this move")); continue
            }
            let rel = String(p.dropFirst(home.count + 1))
            todo.append((p, dir + "/items/" + rel, FileSizer.measure(p).usesBytes))
        }
        guard !todo.isEmpty else { return MoveResult(entry: nil, refused: refused) }

        do { try fm.createDirectory(atPath: dir + "/items", withIntermediateDirectories: true) }
        catch { return MoveResult(entry: nil, refused: refused + todo.map { ($0.original, "cannot make \(dir)") }) }
        // The record first: a crash after a move still knows where it came from.
        let planned = QuarantineEntry(id: id, movedAt: now, usesMB: Int(todo.reduce(Int64(0)) { $0 + $1.bytes } / 1_048_576),
                                      items: todo.map { .init(original: $0.original, itemPath: $0.item) })
        guard writeMeta(planned, dir: dir) else {
            try? fm.removeItem(atPath: dir)
            return MoveResult(entry: nil, refused: refused + todo.map { ($0.original, "cannot write the record") })
        }
        var moved: [QuarantineEntry.Item] = []
        var bytes: Int64 = 0
        for t in todo {
            try? fm.createDirectory(atPath: (t.item as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if rename(t.original, t.item) == 0 {
                moved.append(.init(original: t.original, itemPath: t.item)); bytes += t.bytes
            } else {
                refused.append((t.original, String(cString: strerror(errno))))
            }
        }
        guard !moved.isEmpty else { try? fm.removeItem(atPath: dir); return MoveResult(entry: nil, refused: refused) }
        let mb = Int(bytes / 1_048_576)
        let entry = QuarantineEntry(id: id, movedAt: now, usesMB: mb, items: moved)
        _ = writeMeta(entry, dir: dir)
        appendGuardrailLog("Quarantine \(id): \(entry.title) (\(formatMB(mb))). Undo: devpulse undo \(id)")
        return MoveResult(entry: entry, refused: refused)
    }

    struct UndoResult {
        let entry: QuarantineEntry?
        let restored: [String]
        /// Items left in the quarantine, with the reason.
        let kept: [(path: String, why: String)]
        let error: String?
    }

    /// Move an entry back. Nil id: the newest. An item whose old path is
    /// taken stays in the quarantine.
    static func undo(id: String?, home: String = NSHomeDirectory()) -> UndoResult {
        let all = list(home: home)
        guard let e = id.map({ i in all.first { $0.id == i } }) ?? all.last else {
            return UndoResult(entry: nil, restored: [], kept: [],
                              error: id == nil ? "the quarantine is empty" : "no entry \(id!)")
        }
        let fm = FileManager.default
        var restored: [String] = []
        var kept: [(String, String)] = []
        for item in e.items {
            var st = stat()
            if lstat(item.original, &st) == 0 { kept.append((item.original, "something is there now")); continue }
            try? fm.createDirectory(atPath: (item.original as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if rename(item.itemPath, item.original) == 0 { restored.append(item.original) }
            else { kept.append((item.original, String(cString: strerror(errno)))) }
        }
        let dir = QuarantineRules.root(home: home) + "/" + e.id
        if kept.isEmpty { try? fm.removeItem(atPath: dir) }
        else {
            let left = e.items.filter { i in !restored.contains(i.original) }
            _ = writeMeta(QuarantineEntry(id: e.id, movedAt: e.movedAt, usesMB: e.usesMB, items: left), dir: dir)
        }
        appendGuardrailLog("Undo \(e.id): \(restored.count) item(s) back, \(kept.count) kept")
        return UndoResult(entry: e, restored: restored, kept: kept, error: nil)
    }

    /// All entries, oldest first.
    static func list(home: String = NSHomeDirectory()) -> [QuarantineEntry] {
        let root = QuarantineRules.root(home: home)
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return ids.compactMap { readMeta(dir: root + "/" + $0, id: $0) }.sorted { $0.movedAt < $1.movedAt }
    }

    /// Delete the entries older than `days`. Returns them.
    @discardableResult
    static func purge(days: Int = QuarantineRules.keepDays, home: String = NSHomeDirectory(), now: Date = Date()) -> [QuarantineEntry] {
        let root = QuarantineRules.root(home: home)
        let gone = QuarantineRules.expired(list(home: home), now: now, days: days)
        var done: [QuarantineEntry] = []
        for e in gone where (try? FileManager.default.removeItem(atPath: root + "/" + e.id)) != nil {
            done.append(e)
        }
        // Folders without a readable record (a crash before the first write).
        let known = Set(list(home: home).map(\.id))
        for id in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] where !known.contains(id) {
            let path = root + "/" + id
            if let m = modificationDate(path), now.timeIntervalSince(m) > Double(days) * 86400 {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        if !done.isEmpty {
            appendGuardrailLog("Quarantine: deleted \(done.count) entr\(done.count == 1 ? "y" : "ies") older than \(days) days, \(formatMB(done.reduce(0) { $0 + $1.usesMB }))")
        }
        return done
    }

    // MARK: Record

    private static func writeMeta(_ e: QuarantineEntry, dir: String) -> Bool {
        let d: [String: Any] = [
            "movedAt": ISO8601DateFormatter().string(from: e.movedAt), "usesMB": e.usesMB,
            "items": e.items.map { ["original": $0.original, "path": String($0.itemPath.dropFirst(dir.count + 1))] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: dir + "/" + recordName), options: .atomic)) != nil
    }

    private static func readMeta(dir: String, id: String) -> QuarantineEntry? {
        guard let data = FileManager.default.contents(atPath: dir + "/" + recordName),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = d["items"] as? [[String: String]],
              let at = (d["movedAt"] as? String).flatMap({ ISO8601DateFormatter().date(from: $0) }) else { return nil }
        // Only items that are really here: a crash can stop a move half way.
        let items: [QuarantineEntry.Item] = raw.compactMap { r in
            guard let o = r["original"], let rel = r["path"], !rel.contains("..") else { return nil }
            var st = stat()
            return lstat(dir + "/" + rel, &st) == 0 ? .init(original: o, itemPath: dir + "/" + rel) : nil
        }
        guard !items.isEmpty else { return nil }
        return QuarantineEntry(id: id, movedAt: at, usesMB: d["usesMB"] as? Int ?? 0, items: items)
    }
}
