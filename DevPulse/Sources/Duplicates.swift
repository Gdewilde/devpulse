import CryptoKit
import Foundation

// MARK: - Duplicates to clones
//
// Two copies of a 5 GB recording use 10 GB. On APFS a clone shares the blocks
// of the original until one of them changes, so it uses 0 extra. DevPulse
// finds identical large files and, with --clone, replaces each copy with a
// clone of the first one. Both files stay where they are, with their own
// name, dates and permissions: nothing is lost, and an edit to one does not
// change the other.
//
// The steps for each copy:
//   1. Same size, same first and last 1 MB, then the same SHA-256 of the
//      whole file. Files that already share their blocks are skipped.
//   2. Clone the original next to the copy (a temporary name), give the clone
//      the copy's dates, permissions and flags.
//   3. Check that the copy did not change since step 1, then rename the clone
//      over the copy (one atomic step). A failure leaves the copy as it was.

struct DuplicateGroup: Equatable {
    let sizeBytes: Int64
    /// The file the others become clones of (the oldest).
    let keep: String
    let copies: [String]
    /// Copies that already share all blocks with `keep`.
    let alreadyClones: [String]
    /// SHA-256 of the content, and each copy as it was when hashed.
    var hash: String = ""
    var copyFacts: [FileFacts] = []

    var savesMB: Int { Int(sizeBytes * Int64(copies.count) / 1_048_576) }
}

struct FileFacts: Equatable {
    let path: String
    let size: Int64
    let mtime: Date
    let inode: UInt64
    let links: Int
}

enum DuplicateRules {
    static let minMB = 100
    /// A file changed in the last 10 minutes may still be written.
    static let quietSec: TimeInterval = 600

    /// Folders not to walk: package and build trees (pnpm and Xcode clone
    /// them already), app bundles, photo libraries, version control, caches.
    static let skipNames: Set<String> = [
        "node_modules", ".git", ".pnpm-store", "DerivedData", ".build", "Library", ".Trash",
        ".devpulse-quarantine", ".venv", "venv", "__pycache__", ".next", "target", "Pods",
    ]
    static let skipExtensions: Set<String> = ["app", "photoslibrary", "musiclibrary", "tvlibrary", "fcpbundle", "logicx", "sparsebundle", "bundle"]

    static func skipFolder(_ name: String) -> Bool {
        skipNames.contains(name) || skipExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Size groups that can hold duplicates: 2 or more files, not hard links
    /// of one another.
    static func sizeGroups(_ files: [FileFacts]) -> [[FileFacts]] {
        Dictionary(grouping: files, by: \.size).values
            .map { g in Dictionary(grouping: g, by: \.inode).values.compactMap(\.first) } // one per inode
            .filter { $0.count >= 2 }
            .map { $0.sorted { ($0.mtime, $0.path) < ($1.mtime, $1.path) } }
            .sorted { $0[0].size > $1[0].size }
    }

    /// Default roots: where people keep big personal files. Code folders
    /// (~/Apps) are left out: they hold millions of small files and the big
    /// ones are build output. Name them to scan them.
    static func defaultRoots(home: String) -> [String] {
        ["Desktop", "Downloads", "Documents", "Movies", "Pictures", "Music"].map { home + "/" + $0 }
    }
}

enum Duplicates {
    /// Regular files of at least `minBytes` under `roots`. Never follows
    /// symlinks, never opens iCloud files that are not on the Mac.
    static func collect(roots: [String], minBytes: Int64) -> [FileFacts] {
        var out: [FileFacts] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
                                      .linkCountKey, .isDirectoryKey, .isUbiquitousItemKey]
        for root in roots {
            guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                                         options: [.skipsPackageDescendants]) else { continue }
            // One pool per item: without it each URL and its values stay in
            // memory until the walk ends (2.5 GB on a large tree).
            while let item = autoreleasepool(invoking: { e.nextObject() }) {
                autoreleasepool {
                    guard let url = item as? URL, let v = try? url.resourceValues(forKeys: Set(keys)) else { return }
                    if v.isDirectory == true {
                        if DuplicateRules.skipFolder(url.lastPathComponent) { e.skipDescendants() }
                        return
                    }
                    guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, Int64(size) >= minBytes else { return }
                    // iCloud: only files that are on this Mac. (Asking a file outside
                    // iCloud for its download status throws.)
                    if v.isUbiquitousItem == true,
                       (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus != .current { return }
                    var st = stat()
                    guard lstat(url.path, &st) == 0, st.st_flags & 0x4000_0000 == 0 else { return } // SF_DATALESS
                    out.append(FileFacts(path: url.path, size: Int64(size), mtime: v.contentModificationDate ?? .distantPast,
                                         inode: UInt64(st.st_ino), links: Int(st.st_nlink)))
                }
            }
        }
        return out
    }

    /// Find the groups. Blocks: reads the files.
    static func find(roots: [String], minMB: Int = DuplicateRules.minMB) -> [DuplicateGroup] {
        let files = collect(roots: roots, minBytes: Int64(minMB) * 1_048_576)
        var groups: [DuplicateGroup] = []
        for sameSize in DuplicateRules.sizeGroups(files) {
            // Cheap check first: first and last 1 MB.
            let byEdges = Dictionary(grouping: sameSize) { edgeHash($0.path, size: $0.size) ?? UUID().uuidString }
            for candidates in byEdges.values where candidates.count >= 2 {
                let byFull = Dictionary(grouping: candidates) { fullHash($0.path) ?? UUID().uuidString }
                for (hash, same) in byFull where same.count >= 2 {
                    let sorted = same.sorted { ($0.mtime, $0.path) < ($1.mtime, $1.path) }
                    let keep = sorted[0]
                    var copies: [String] = [], clones: [String] = []
                    for f in sorted.dropFirst() {
                        if sharesBlocks(keep.path, f.path) { clones.append(f.path) } else { copies.append(f.path) }
                    }
                    groups.append(DuplicateGroup(sizeBytes: keep.size, keep: keep.path, copies: copies, alreadyClones: clones,
                                                 hash: hash, copyFacts: sorted.filter { copies.contains($0.path) }))
                }
            }
        }
        return groups.sorted { $0.savesMB > $1.savesMB }
    }

    // MARK: Hashes

    private static func read(_ path: String, offset: Int64, count: Int) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(offset))
        return try? h.read(upToCount: count)
    }

    static func edgeHash(_ path: String, size: Int64) -> String? {
        let mb = 1_048_576
        guard let head = read(path, offset: 0, count: mb),
              let tail = read(path, offset: max(0, size - Int64(mb)), count: mb) else { return nil }
        var h = SHA256()
        h.update(data: head); h.update(data: tail)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fullHash(_ path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        var failed = false, done = false
        while !done && !failed {
            // One pool per chunk: FileHandle data is autoreleased, and without
            // the pool every chunk of the file stays in memory.
            autoreleasepool {
                // nil at the end of the file; an error throws.
                let chunk: Data?
                do { chunk = try h.read(upToCount: 8 * 1_048_576) } catch { failed = true; return }
                guard let chunk, !chunk.isEmpty else { done = true; return }
                sha.update(data: chunk)
            }
        }
        if failed { return nil }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// True when both files start at the same physical block: a clone (or
    /// the same file).
    static func sharesBlocks(_ a: String, _ b: String) -> Bool {
        guard let pa = physicalOffset(a), let pb = physicalOffset(b) else { return false }
        return pa == pb
    }

    private static func physicalOffset(_ path: String) -> Int64? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var l2p = log2phys()
        l2p.l2p_contigbytes = 1
        l2p.l2p_devoffset = 0
        guard fcntl(fd, F_LOG2PHYS_EXT, &l2p) != -1 else { return nil }
        return l2p.l2p_devoffset
    }

    // MARK: Clone

    enum CloneOutcome: Equatable { case cloned, changed, failed(String) }

    /// Replace `copy` with a clone of `keep`. `expected` is what the copy was
    /// when it was hashed; a change since then stops the swap.
    static func replaceWithClone(keep: String, copy: String, expectedSize: Int64, expectedMtime: Date,
                                 expectedHash: String? = nil) -> CloneOutcome {
        var st = stat()
        guard lstat(copy, &st) == 0 else { return .failed("gone") }
        guard Int64(st.st_size) == expectedSize,
              abs(Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 - expectedMtime.timeIntervalSince1970) < 0.001
        else { return .changed }
        if st.st_nlink > 1 { return .failed("it has hard links") }
        if st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 { return .failed("it is locked") }

        let dir = (copy as NSString).deletingLastPathComponent
        let tmp = dir + "/.devpulse-clone-\(UUID().uuidString)"
        guard clonefile(keep, tmp, UInt32(CLONE_NOFOLLOW)) == 0 else {
            return .failed("clone: " + String(cString: strerror(errno)))
        }
        // The clone gets the copy's own owner, mode, flags and dates.
        _ = lchown(tmp, st.st_uid, st.st_gid)
        _ = lchmod(tmp, st.st_mode & 0o7777)
        var times = [timespec(tv_sec: st.st_atimespec.tv_sec, tv_nsec: st.st_atimespec.tv_nsec),
                     timespec(tv_sec: st.st_mtimespec.tv_sec, tv_nsec: st.st_mtimespec.tv_nsec)]
        _ = utimensat(AT_FDCWD, tmp, &times, AT_SYMLINK_NOFOLLOW)
        copyXattrs(from: copy, to: tmp)
        _ = lchflags(tmp, st.st_flags)

        // Last check: the copy is still the same, and the clone has the same bytes.
        var now = stat()
        guard lstat(copy, &now) == 0, now.st_size == st.st_size,
              now.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec, now.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec else {
            unlink(tmp); return .changed
        }
        if let want = expectedHash, fullHash(tmp) != want { unlink(tmp); return .failed("the clone differs") }
        guard rename(tmp, copy) == 0 else {
            let e = String(cString: strerror(errno)); unlink(tmp); return .failed(e)
        }
        return .cloned
    }

    /// The copy's extended attributes (Finder tags, comments, quarantine)
    /// replace the clone's.
    private static func copyXattrs(from src: String, to dst: String) {
        // Drop what clonefile copied from the original.
        let dstNames = xattrNames(dst)
        for n in dstNames { removexattr(dst, n, XATTR_NOFOLLOW) }
        for n in xattrNames(src) {
            let size = getxattr(src, n, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { continue }
            var buf = [UInt8](repeating: 0, count: size)
            guard getxattr(src, n, &buf, size, 0, XATTR_NOFOLLOW) == size else { continue }
            setxattr(dst, n, buf, size, 0, XATTR_NOFOLLOW)
        }
    }

    private static func xattrNames(_ path: String) -> [String] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buf = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buf, size, XATTR_NOFOLLOW) == size else { return [] }
        return buf.split(separator: 0).map { String(cString: Array($0) + [0]) }
    }
}
