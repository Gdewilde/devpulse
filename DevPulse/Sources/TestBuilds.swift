import Foundation

// MARK: - Idle test builds
//
// A test helper can keep whole site builds in <worktree>/.cache/test-builds.
// It removes old builds only when a test runs in that same worktree, so an
// idle worktree keeps them. On 24 Dec 2026, 26 idle folders held 210 GB and
// the disk had 27 GB free. DevPulse lists these folders, and deletes them
// only after a yes (a button, or --test-builds).

/// One .cache/test-builds folder that can be emptied.
struct TestBuildFolder: Equatable {
    /// The worktree or project folder.
    let project: String
    let path: String
    let sizeMB: Int
    let modified: Date
}

enum TestBuildRules {
    static let subpath = ".cache/test-builds"
    /// The helper uses a build for 2 hours and removes it after 3. Twice
    /// that is idle.
    static let idleHours = 6.0

    /// Names the helper writes: <key>, <key>-<time>-<pid>, <key>.built,
    /// <key>.lock, and the temporary names <key>….tmp|w|stale-<pid>.
    static func isBuildEntry(_ name: String) -> Bool {
        name.range(of: #"^[0-9a-f]{24}(-[0-9]+-[0-9]+)?(\.built|\.lock)?(\.(tmp|w|stale)-[0-9]+)?$"#,
                   options: .regularExpression) != nil
    }

    /// Nil when the folder can be emptied, or why it stays.
    /// `busyPaths`: working folders and open files; nil when unknown.
    static func reasonToKeep(project: String, entries: [String], latest: Date?, busyPaths: [String]?, now: Date) -> String? {
        if entries.isEmpty { return "empty" }
        if let other = entries.first(where: { !isBuildEntry($0) }) { return "has a file that is not a build (\(other))" }
        guard let latest else { return "no date" }
        if now.timeIntervalSince(latest) < idleHours * 3600 { return "changed in the last \(Int(idleHours)) hours" }
        guard let busyPaths else { return "cannot see which processes run" }
        if busyPaths.contains(where: { WorktreeRules.isInside($0, project) }) { return "a process works in it" }
        return nil
    }
}

enum TestBuilds {
    /// Project folders to look in: ~/Apps, agent worktrees inside a repo,
    /// and Orca workspaces.
    static func projects(home: String) -> [String] {
        func children(_ dir: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).map { "\(dir)/\($0)" }
        }
        let apps = children("\(home)/Apps")
        return apps + apps.flatMap { children("\($0)/.claude/worktrees") }
            + children("\(home)/orca/workspaces").flatMap(children)
    }

    /// Working folders and open files of this user's processes. Nil when
    /// lsof gives nothing.
    static func busyPaths() -> [String]? {
        let out = runTool("/usr/sbin/lsof", ["-n", "-P", "-u", NSUserName(), "-Fn"])
        let list = out.split(separator: "\n").compactMap { $0.hasPrefix("n/") ? WorktreeScanner.unescapeLsof(String($0.dropFirst())) : nil }
        return list.isEmpty ? nil : list
    }

    /// Nil when the folder can be emptied, or why it stays.
    static func reasonToKeep(project: String, busyPaths: [String]?, now: Date) -> String? {
        let path = "\(project)/\(TestBuildRules.subpath)"
        // A link in the path could lead to another place.
        for p in [project, "\(project)/.cache", path] {
            var st = stat()
            guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return "not a folder" }
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else { return "cannot read it" }
        if let why = TestBuildRules.reasonToKeep(project: project, entries: entries, latest: latestChange(path),
                                                 busyPaths: busyPaths, now: now) { return why }
        // In a repo, git must ignore the folder. A leftover folder has no git.
        if FileManager.default.fileExists(atPath: "\(project)/.git"),
           WorktreeScanner.git(["check-ignore", "-q", TestBuildRules.subpath], in: project).status != 0 {
            return "git does not ignore it"
        }
        return nil
    }

    /// Folders that can be emptied, largest first. Slow: call off main.
    static func scan(home: String = NSHomeDirectory(), now: Date = Date(), busy: () -> [String]? = busyPaths) -> [TestBuildFolder] {
        let candidates = projects(home: home).filter {
            FileManager.default.fileExists(atPath: "\($0)/\(TestBuildRules.subpath)")
        }
        guard !candidates.isEmpty else { return [] }
        let inUse = busy()
        let idle = candidates.filter { reasonToKeep(project: $0, busyPaths: inUse, now: now) == nil }

        // A folder can hold 1 million files: measure 4 at a time.
        var found: [TestBuildFolder] = []
        let lock = NSLock()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        for project in idle {
            queue.addOperation {
                let path = "\(project)/\(TestBuildRules.subpath)"
                guard let modified = latestChange(path) else { return }
                let f = TestBuildFolder(project: project, path: path, sizeMB: directorySizeMB(path), modified: modified)
                lock.lock(); found.append(f); lock.unlock()
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return found.sorted { ($0.sizeMB, $1.path) > ($1.sizeMB, $0.path) }
    }

    /// Empty the folders. Each one is checked again just before it goes.
    /// The test-builds folder itself stays.
    static func clean(projects: [String], now: Date = Date(), busy: () -> [String]? = busyPaths) -> CleanupResult {
        var freed = 0, emptied = 0
        var kept: [String] = []
        for project in projects {
            let name = (project as NSString).lastPathComponent
            if let why = reasonToKeep(project: project, busyPaths: busy(), now: now) {
                kept.append("\(name): \(why)")
                continue
            }
            let path = "\(project)/\(TestBuildRules.subpath)"
            let before = directorySizeMB(path)
            for entry in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where TestBuildRules.isBuildEntry(entry) {
                // The helper makes builds read-only. A folder must be
                // writable before its files can go. find does not follow links.
                let p = "\(path)/\(entry)"
                _ = runTool("/usr/bin/find", [p, "-type", "d", "!", "-perm", "-u+w", "-exec", "/bin/chmod", "u+w", "{}", "+"])
                _ = runTool("/bin/rm", ["-rf", p])
            }
            freed += max(0, before - directorySizeMB(path))
            if (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true { emptied += 1 }
            else { kept.append("\(name): some builds did not go") }
        }
        var detail = "Emptied \(emptied) of \(projects.count) folders"
        if !kept.isEmpty { detail += ". Kept: \(kept.joined(separator: "; "))" }
        return CleanupResult(action: "Idle test builds", freedMB: freed, detail: detail, success: emptied > 0)
    }
}
