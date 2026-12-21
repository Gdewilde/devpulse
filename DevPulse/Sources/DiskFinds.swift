import Foundation

// MARK: - Disk finds
//
// Cleanup recommendations beyond the caches. On 21 Dec 2026 the disk had 13 GB
// free of 1.8 TB, and the quick wins missed most of the waste:
//   - 251 GB in 34 folders in ~/Apps left behind by removed worktrees: no .git,
//     no project file, only render caches and reports.
//   - a 97 GB and a 17 GB screen recording on the Desktop.
//   - 77 GB in Downloads older than 90 days: videos, installers, a 5 GB
//     download that never finished.
//   - stale folders in /private/tmp, browser downloads of test tools, and 11
//     Node versions under nvm.
//   - after the cleanup the space did not come back: the files sat in the
//     Trash, then in the Time Machine local snapshots.
// DevPulse deletes none of these: each one is a recommendation with the size,
// the path and how to remove it.

/// One file or folder that may be worth deleting.
struct DiskFind: Equatable {
    let path: String
    let sizeMB: Int
    /// Why it is listed: "screen recording", "installer", ….
    let note: String
    let modified: Date?

    var name: String { (path as NSString).lastPathComponent }
}

enum DiskFindRules {
    enum FileKind: String {
        case incompleteDownload = "download that did not finish"
        case installer = "installer"
        case screenRecording = "screen recording"
        case video = "video"
        case archive = "archive"
    }

    static let incompleteExtensions: Set<String> = ["part", "parts", "crdownload", "download", "partial", "opdownload"]
    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "exe", "msi", "iso"]
    static let videoExtensions: Set<String> = ["mov", "mp4", "mkv", "avi", "m4v", "webm", "wmv"]
    static let archiveExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "7z", "rar", "xz"]

    static func kind(ofFile name: String) -> FileKind? {
        let ext = (name as NSString).pathExtension.lowercased()
        if incompleteExtensions.contains(ext) { return .incompleteDownload }
        if installerExtensions.contains(ext) { return .installer }
        if videoExtensions.contains(ext) {
            return name.hasPrefix("Screen Recording") || name.hasPrefix("Screen Shot") ? .screenRecording : .video
        }
        if archiveExtensions.contains(ext) { return .archive }
        return nil
    }

    /// Smallest size and age before a file of this kind is listed. A download
    /// that did not finish or an installer comes back with a new download; a
    /// video or an archive can be the only copy, so it waits longer.
    static func threshold(_ kind: FileKind) -> (minMB: Int, minDays: Int) {
        switch kind {
        case .incompleteDownload: return (100, 1)
        case .installer: return (100, 7)
        case .screenRecording: return (1024, 14)
        case .video: return (1024, 30)
        case .archive: return (1024, 90)
        }
    }

    static func isListed(kind: FileKind, sizeMB: Int, modified: Date?, now: Date) -> Bool {
        let t = threshold(kind)
        guard sizeMB >= t.minMB, let m = modified else { return false }
        return now.timeIntervalSince(m) >= Double(t.minDays) * 86_400
    }

    /// Files that show a folder is a project and not a leftover.
    static let projectFiles: Set<String> = [
        "package.json", "Package.swift", "Cargo.toml", "pyproject.toml", "setup.py", "requirements.txt", "go.mod",
        "Gemfile", "composer.json", "pom.xml", "build.gradle", "build.gradle.kts", "Makefile", "deno.json",
        "README.md", "README", "readme.md", "CLAUDE.md", "AGENTS.md",
    ]

    /// A folder in a dev root with no `.git` and no project file. A removed
    /// worktree leaves this behind when tools wrote ignored files (render
    /// caches, reports) into it after the removal or kept them open.
    static func looksLeftover(entries: [String]) -> Bool {
        guard !entries.contains(".git") else { return false }
        return !entries.contains { projectFiles.contains($0) || $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
    }

    /// Node versions under nvm that can go: all but the default and the
    /// newest of each major line.
    static func removableNodeVersions(_ versions: [String], defaultAlias: String?) -> [String] {
        func parts(_ v: String) -> [Int] {
            v.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 }
        }
        var keep = Set<String>()
        let byMajor = Dictionary(grouping: versions) { parts($0).first ?? 0 }
        for (_, list) in byMajor {
            if let newest = list.max(by: { parts($0).lexicographicallyPrecedes(parts($1)) }) { keep.insert(newest) }
        }
        if let alias = defaultAlias?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            // The alias is a version ("v22.14.0" or "22") or a name ("node",
            // "lts/*"). A partial version keeps the newest match.
            let want = alias.hasPrefix("v") ? alias : "v" + alias
            let matches = versions.filter { $0 == want || $0.hasPrefix(want + ".") }
            if let best = matches.max(by: { parts($0).lexicographicallyPrecedes(parts($1)) }) { keep.insert(best) }
            if alias == "node" || alias.hasPrefix("lts") || alias == "stable",
               let newest = versions.max(by: { parts($0).lexicographicallyPrecedes(parts($1)) }) {
                keep.insert(newest)
            }
        }
        return versions.filter { !keep.contains($0) }.sorted { parts($0).lexicographicallyPrecedes(parts($1)) }
    }

    /// The share of bytes in video files, for a folder in Downloads (a
    /// downloaded series or film).
    static func isVideoFolder(videoMB: Int, totalMB: Int) -> Bool {
        totalMB > 0 && Double(videoMB) / Double(totalMB) >= 0.8
    }
}

// MARK: - Scans (slow: call off main)

/// Sizes of the direct children of `dir`, from one `du` call.
func childSizesMB(_ dir: String) -> [(path: String, mb: Int)] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let out = runTool("/usr/bin/du", ["-k", "-d", "1", dir])
    return out.split(separator: "\n").compactMap { line in
        let cols = line.split(separator: "\t", maxSplits: 1)
        guard cols.count == 2, let kb = Int(cols[0]) else { return nil }
        let path = String(cols[1])
        guard path != dir, path != dir + "/" else { return nil }
        return (path, kb / 1024)
    }
}

func modificationDate(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}

/// The newest change of a folder and its direct children.
func latestChange(_ path: String) -> Date? {
    var latest = modificationDate(path)
    for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
        if let d = modificationDate("\(path)/\(name)"), d > (latest ?? .distantPast) { latest = d }
    }
    return latest
}

/// Large old files on the Desktop and in Downloads: recordings, videos,
/// installers, archives and downloads that did not finish.
func scanPersonalFiles(home: String = NSHomeDirectory(), now: Date = Date()) -> [DiskFind] {
    var finds: [DiskFind] = []
    let fm = FileManager.default
    for dir in ["\(home)/Desktop", "\(home)/Downloads"] {
        for (path, mb) in childSizesMB(dir) where mb >= 100 {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let name = (path as NSString).lastPathComponent
            if !isDir.boolValue {
                if let kind = DiskFindRules.kind(ofFile: name),
                   DiskFindRules.isListed(kind: kind, sizeMB: mb, modified: modificationDate(path), now: now) {
                    finds.append(DiskFind(path: path, sizeMB: mb, note: kind.rawValue, modified: modificationDate(path)))
                }
                continue
            }
            // A folder: a download that did not finish (Firefox ".parts"), or
            // a folder of video (a series or film).
            guard mb >= 1024 else { continue }
            let changed = latestChange(path)
            if DiskFindRules.kind(ofFile: name) == .incompleteDownload {
                if DiskFindRules.isListed(kind: .incompleteDownload, sizeMB: mb, modified: changed, now: now) {
                    finds.append(DiskFind(path: path, sizeMB: mb, note: DiskFindRules.FileKind.incompleteDownload.rawValue, modified: changed))
                }
                continue
            }
            guard DiskFindRules.isListed(kind: .video, sizeMB: mb, modified: changed, now: now) else { continue }
            if DiskFindRules.isVideoFolder(videoMB: videoMB(in: path), totalMB: mb) {
                finds.append(DiskFind(path: path, sizeMB: mb, note: "folder of video", modified: changed))
            }
        }
    }
    return finds.sorted { $0.sizeMB > $1.sizeMB }
}

/// MB in video files under `path`, 4 levels deep at most.
private func videoMB(in path: String) -> Int {
    guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey],
                                                 options: [.skipsPackageDescendants]) else { return 0 }
    var bytes: Int64 = 0
    for case let url as URL in e {
        if e.level > 4 { e.skipDescendants(); continue }
        if DiskFindRules.videoExtensions.contains(url.pathExtension.lowercased()),
           let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            bytes += Int64(size)
        }
    }
    return Int(bytes / 1_048_576)
}

/// Folders in a dev root that look left behind: no `.git` and no project
/// file, or a `.git` file whose worktree data is gone. Listed when 1 GB or
/// more and not changed in 2 days.
func scanLeftoverFolders(root: String = NSHomeDirectory() + "/Apps", now: Date = Date(), minMB: Int = 1024) -> [DiskFind] {
    let fm = FileManager.default
    var finds: [DiskFind] = []
    for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !name.hasPrefix(".") {
        let path = "\(root)/\(name)"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
              (try? fm.destinationOfSymbolicLink(atPath: path)) == nil else { continue }
        let entries = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        var note: String?
        if DiskFindRules.looksLeftover(entries: entries) {
            note = "no git, no project file"
        } else if entries.contains(".git"), let gitdir = brokenGitFile("\(path)/.git") {
            note = "worktree data gone (\((gitdir as NSString).lastPathComponent))"
        }
        guard let note else { continue }
        let changed = latestChange(path)
        guard let changed, now.timeIntervalSince(changed) >= 2 * 86_400 else { continue }
        let mb = directorySizeMB(path)
        if mb >= minMB { finds.append(DiskFind(path: path, sizeMB: mb, note: note, modified: changed)) }
    }
    return finds.sorted { $0.sizeMB > $1.sizeMB }
}

/// For a `.git` file ("gitdir: …") whose folder is gone: the gitdir path.
private func brokenGitFile(_ path: String) -> String? {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
          let text = try? String(contentsOfFile: path, encoding: .utf8),
          text.hasPrefix("gitdir: ") else { return nil }
    let gitdir = text.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines)
    return FileManager.default.fileExists(atPath: gitdir) ? nil : gitdir
}

/// The user's folders in /private/tmp of 1 GB or more, not changed in 2 days.
func scanStaleTmp(now: Date = Date()) -> [DiskFind] {
    let fm = FileManager.default
    let uid = getuid()
    var finds: [DiskFind] = []
    for (path, mb) in childSizesMB("/private/tmp") where mb >= 1024 {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == uid,
              let changed = latestChange(path), now.timeIntervalSince(changed) >= 2 * 86_400 else { continue }
        finds.append(DiskFind(path: path, sizeMB: mb, note: "not changed in \(Int(now.timeIntervalSince(changed) / 86_400)) days", modified: changed))
    }
    return finds.sorted { $0.sizeMB > $1.sizeMB }
}

/// Browsers that test tools download (Puppeteer, Playwright, Cypress).
func scanToolDownloads(home: String = NSHomeDirectory()) -> [DiskFind] {
    [
        ("\(home)/.cache/puppeteer", "Puppeteer browsers: npx puppeteer browsers install"),
        ("\(home)/Library/Caches/ms-playwright", "Playwright browsers: npx playwright install"),
        ("\(home)/Library/Caches/Cypress", "Cypress app: npx cypress install"),
    ].compactMap { path, note in
        let mb = directorySizeMB(path)
        return mb >= 200 ? DiskFind(path: path, sizeMB: mb, note: note, modified: modificationDate(path)) : nil
    }.sorted { $0.sizeMB > $1.sizeMB }
}

/// Node versions under nvm that can go, except a version a running process uses.
func scanOldNodeVersions(home: String = NSHomeDirectory()) -> [DiskFind] {
    let root = "\(home)/.nvm/versions/node"
    let versions = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasPrefix("v") }
    guard versions.count > 1 else { return [] }
    let alias = try? String(contentsOfFile: "\(home)/.nvm/alias/default", encoding: .utf8)
    let running = runTool("/bin/ps", ["-axo", "command="])
    return DiskFindRules.removableNodeVersions(versions, defaultAlias: alias).compactMap { v in
        let path = "\(root)/\(v)"
        guard !running.contains(path + "/") else { return nil }
        return DiskFind(path: path, sizeMB: directorySizeMB(path), note: "nvm uninstall \(v)", modified: modificationDate(path))
    }
}
