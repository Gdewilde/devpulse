import Foundation

// MARK: - Clone-aware sizes
//
// `du` counts the blocks a file uses. On APFS a file can share its blocks with
// a clone (`cp -c`, Finder copies, pnpm and uv links), so deleting it can free
// much less than `du` says. Each file also has a private size: the blocks that
// only it holds (ATTR_CMNEXT_PRIVATESIZE, macOS 10.15+). The sum of the private
// sizes is what a delete frees now, at least. It can free more when the clone
// partner is in the same folder: two clones each hold 0 private blocks.
// Time Machine local snapshots also share blocks: a file older than the newest
// snapshot has a private size of 0 (seen on 21 Dec 2026: a 72 MB Homebrew
// download from February). Its space comes back when the snapshots go.
//
// The walk uses getattrlistbulk: one system call for many entries, so it is
// faster than stat on each file. It never follows symlinks, never crosses to
// another volume, and never opens a dataless (iCloud, not downloaded) folder,
// because that downloads it.

struct SpaceUse: Equatable {
    /// Allocated bytes, as `du` counts them.
    var usesBytes: Int64 = 0
    /// Bytes a delete frees at least: the sum of the private sizes.
    var freesBytes: Int64 = 0
    var files = 0
    /// Folders that could not be read (no permission, Full Disk Access).
    var unreadable = 0
    /// iCloud items that are not on this Mac: skipped, they use no space.
    var dataless = 0

    var usesMB: Int { Int(usesBytes / 1_048_576) }
    var freesMB: Int { Int(freesBytes / 1_048_576) }
    /// Space shared with clones or hard links, or held by local snapshots.
    var sharedMB: Int { max(0, usesMB - freesMB) }

    static func + (a: SpaceUse, b: SpaceUse) -> SpaceUse {
        SpaceUse(usesBytes: a.usesBytes + b.usesBytes, freesBytes: a.freesBytes + b.freesBytes,
                 files: a.files + b.files, unreadable: a.unreadable + b.unreadable, dataless: a.dataless + b.dataless)
    }
}

enum FileSizer {
    // sys/attr.h. Written here: not every SDK imports the newer ones.
    private static let attrCmnName: UInt32 = 0x0000_0001
    private static let attrCmnDevID: UInt32 = 0x0000_0002
    private static let attrCmnObjType: UInt32 = 0x0000_0008
    private static let attrCmnFlags: UInt32 = 0x0004_0000
    private static let attrCmnReturnedAttrs: UInt32 = 0x8000_0000
    private static let attrFileLinkCount: UInt32 = 0x0000_0001
    private static let attrFileAllocSize: UInt32 = 0x0000_0004
    private static let attrCmnExtPrivateSize: UInt32 = 0x0000_0008
    private static let fsoptNoFollow: UInt64 = 0x0000_0001
    private static let fsoptPackInvalAttrs: UInt64 = 0x0000_0008
    private static let fsoptAttrCmnExtended: UInt64 = 0x0000_0020
    private static let sfDataless: UInt32 = 0x4000_0000
    private static let vReg: UInt32 = 1
    private static let vDir: UInt32 = 2

    /// The space a file or folder uses and frees. Blocks; call off main.
    static func measure(_ path: String) -> SpaceUse {
        var st = stat()
        guard lstat(path, &st) == 0 else { return SpaceUse() }
        if (st.st_mode & S_IFMT) != S_IFDIR {
            return measureOne(path, st: st)
        }
        if st.st_flags & sfDataless != 0 { return SpaceUse(dataless: 1) }
        var total = SpaceUse()
        var stack = [path]
        while let dir = stack.popLast() {
            walk(dir, device: Int32(st.st_dev), into: &total, subdirs: &stack)
        }
        return total
    }

    /// One file (or symlink): getattrlist on the path itself.
    private static func measureOne(_ path: String, st: stat) -> SpaceUse {
        if st.st_flags & sfDataless != 0 { return SpaceUse(dataless: 1) }
        let uses = Int64(st.st_blocks) * 512
        var frees = uses
        if st.st_nlink > 1 { frees = 0 }
        else if let p = privateSize(path) { frees = min(p, uses) }
        return SpaceUse(usesBytes: uses, freesBytes: frees, files: 1)
    }

    private static func privateSize(_ path: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.forkattr = attrCmnExtPrivateSize
        var buf = [UInt8](repeating: 0, count: 64)
        let rc = buf.withUnsafeMutableBytes { raw in
            getattrlist(path, &list, raw.baseAddress, raw.count,
                        UInt32(fsoptNoFollow | fsoptAttrCmnExtended))
        }
        guard rc == 0 else { return nil }
        return buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
    }

    private static func walk(_ dir: String, device: Int32, into total: inout SpaceUse, subdirs: inout [String]) {
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { total.unreadable += 1; return }
        defer { close(fd) }

        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrCmnReturnedAttrs | attrCmnName | attrCmnDevID | attrCmnObjType | attrCmnFlags
        list.fileattr = attrFileLinkCount | attrFileAllocSize
        list.forkattr = attrCmnExtPrivateSize
        let options = fsoptNoFollow | fsoptPackInvalAttrs | fsoptAttrCmnExtended

        let size = 128 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buf.deallocate() }

        while true {
            let count = getattrlistbulk(fd, &list, buf, size, options)
            if count < 0 { total.unreadable += 1; return }
            if count == 0 { return }
            var entry = buf
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                // Fixed layout (all attributes packed, FSOPT_PACK_INVAL_ATTRS):
                // length 4, returned attrs 20, name ref 8, devid 4, objtype 4,
                // flags 4, link count 4, alloc size 8, private size 8.
                var p = entry + 4
                let returned = p.loadUnaligned(as: attribute_set_t.self)
                p += MemoryLayout<attribute_set_t>.size
                let nameRef = p
                let nameOffset = Int(nameRef.loadUnaligned(as: Int32.self))
                p += 8
                let dev = p.loadUnaligned(as: Int32.self); p += 4
                let type = p.loadUnaligned(as: UInt32.self); p += 4
                let flags = p.loadUnaligned(as: UInt32.self); p += 4
                let links = p.loadUnaligned(as: UInt32.self); p += 4
                let alloc = p.loadUnaligned(as: Int64.self); p += 8
                let priv = p.loadUnaligned(as: Int64.self)

                let name = String(cString: (nameRef + nameOffset).assumingMemoryBound(to: CChar.self))
                if flags & sfDataless != 0 { total.dataless += 1; continue }
                if type == vDir {
                    // Another volume mounted inside: not this disk.
                    if dev == device { subdirs.append(dir + "/" + name) }
                    continue
                }
                let uses = max(0, alloc)
                var frees: Int64
                if type == vReg && links > 1 {
                    frees = 0 // another hard link keeps the data
                } else if returned.forkattr & attrCmnExtPrivateSize != 0 {
                    frees = min(max(0, priv), uses)
                } else {
                    frees = uses // volume without the attribute (not APFS)
                }
                if type != vReg && type != vDir { frees = min(frees, uses) }
                total.usesBytes += uses
                total.freesBytes += frees
                total.files += 1
            }
        }
    }
}
