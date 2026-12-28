// ext2, ext3 and ext4, as Linux computers and Raspberry Pi cards use them. Unlike the FAT readers this one
// doesn't list everything at once: such a card can hold a million files, so each folder is read when somebody
// opens it. Written from the documented format; nothing is ever written to it.

import Foundation

public final class LinuxVolume: @unchecked Sendable {
    public enum Kind: String, Codable, Sendable { case folder, file, link, other }

    /// One line of a folder.
    public struct Entry: Identifiable, Equatable, Sendable {
        /// Where the line is. The same file can have several.
        public var id: UInt64
        public var name: String
        public var kind: Kind
        public var size: UInt64
        public var modified: Date?
        /// Where a link points, if it says so itself.
        public var target: String?
        public var isEncrypted = false
        /// What is known about it couldn't be read, or makes no sense.
        public var isDamaged = false
        var inode: UInt32
        public var isHidden: Bool { name.hasPrefix(".") }
        /// Going by its name.
        public var fileKind: FileKind { FileType.kind(ofName: name) }
    }
    public struct Listing: Equatable, Sendable {
        public var entries: [Entry] = []
        /// Part of the folder, or what is known about something in it, couldn't be read, or makes no sense.
        public var isCut = false
        public init(entries: [Entry] = [], isCut: Bool = false) { self.entries = entries; self.isCut = isCut }
    }

    public let span: Span
    public let label: String?
    /// It wasn't shut down properly, and that many blocks come from its journal.
    public private(set) var replayed = 0
    /// It has changes that macsmart can't apply, because they are kept in a way or a place that it doesn't read.
    public private(set) var hasOldState = false
    /// Its superblock is gone, and a spare one took its place. If the device was formatted as something else since,
    /// all of this is old, and nobody can tell.
    public let isFromSpare: Bool
    public static let root = Entry(id: 0, name: "", kind: .folder, size: 0, modified: nil, inode: 2)

    private let source: ByteSource
    private let layout: Layout
    private var tables: [Group] = []
    /// Blocks whose newest contents are in the journal, and where.
    private var moved: [UInt64: UInt64] = [:]
    /// Of those, the ones whose first four bytes the journal had to change.
    private var escaped = Set<UInt64>()

    private let lock = NSLock()
    private var cache: [UInt64: [UInt8]] = [:]
    private static let chunk: UInt64 = 1 << 16, mostChunks = 1024

    static let deepest = 64, mostEntries = 4_000_000, largestFolder = 1 << 30
    /// No file on a volume of such a size, but a sparse file can claim anything.
    private static let largestFile: UInt64 = 1 << 44

    // MARK: Superblock

    struct Layout: Equatable {
        var block: UInt64, blocks: UInt64, first: UInt64
        var perGroup: UInt64, inodesPerGroup: UInt32, inodes: UInt32, inodeSize: Int
        var descriptor: Int
        var compatible, incompatible, readOnly: UInt32
        var firstMeta: UInt64, journal: UInt32
        var label: String?
        var groups: Int { Int((blocks - first + perGroup - 1) / perGroup) }
        func has(_ i: UInt32) -> Bool { incompatible & i != 0 }

        /// From the 1024 bytes of a superblock. nil if it can't be one.
        init?(_ b: [UInt8]) {
            guard b.count >= 1024, b.le16(56) == 0xEF53, b.le32(24) <= 6 else { return nil }
            block = 1024 << UInt64(b.le32(24))
            incompatible = b.le32(96)
            compatible = b.le32(92)
            readOnly = b.le32(100)
            let is64 = incompatible & 0x80 != 0
            blocks = UInt64(b.le32(4)) | (is64 ? UInt64(b.le32(336)) << 32 : 0)
            first = UInt64(b.le32(20))
            perGroup = UInt64(b.le32(32))
            inodesPerGroup = b.le32(40)
            inodes = b.le32(0)
            inodeSize = b.le32(76) == 0 ? 128 : b.le16(88)
            descriptor = is64 ? max(32, b.le16(254)) : 32
            firstMeta = incompatible & 0x10 != 0 ? UInt64(b.le32(260)) : .max
            journal = compatible & 4 != 0 ? b.le32(224) : 0
            let name = b[120..<136].prefix { $0 != 0 }
            label = name.isEmpty ? nil : String(decoding: name, as: UTF8.self)
            // No place in it may be too high to count with.
            guard blocks > first, blocks <= (1 << 60) / block, first <= 1, perGroup >= 8, perGroup <= block * 8 << 4, inodesPerGroup > 0, inodes >= 11,
                  inodeSize >= 128, inodeSize & (inodeSize - 1) == 0, UInt64(inodeSize) <= block, descriptor <= 1024, descriptor & (descriptor - 1) == 0,
                  (blocks - first) / perGroup < 1 << 26, UInt64(inodesPerGroup) * UInt64((blocks - first + perGroup - 1) / perGroup) >= UInt64(inodes) else { return nil }
        }

        /// Whether a group has a spare superblock and table.
        func isSpare(_ g: Int) -> Bool {
            if g <= 1 || readOnly & 1 == 0 { return true }
            return [3, 5, 7].contains { p in var n = p; while n < g { n *= p }; return n == g }
        }
    }

    /// The first superblock, or else one of the spare ones where the usual sizes put them.
    static func layout(_ source: ByteSource, _ span: Span) -> (Layout, isSpare: Bool)? {
        if let l = Layout(source.window(offset: span.offset + 1024, length: 1024).bytes) { return (l, false) }
        guard !isTaken(source, span.offset) else { return nil }
        for (block, at) in [(4096, 32768), (1024, 8193), (2048, 16384)] as [(UInt64, UInt64)] {
            let b = source.window(offset: span.offset + block * at, length: 1024).bytes
            // It says itself which group it belongs to.
            if let l = Layout(b), l.block == block, b.le16(90) == 1 { return (l, true) }
        }
        return nil
    }

    /// Something else is there now, though the spare superblocks of an old file system can outlive it for years.
    private static func isTaken(_ source: ByteSource, _ at: UInt64) -> Bool {
        let b = source.window(offset: at, length: 65_536 + 128).bytes
        // XFS, Btrfs, LVM, F2FS, two kinds of Linux RAID, and swap with small and large pages.
        return b.matches(0, "XFSB") || b.matches(65_600, "_BHRfS_M") || b.matches(512, "LABELONE") || b.le32(1024) == 0xF2F5_2010
            || b.le32(0) == 0xA92B_4EFC || b.le32(4096) == 0xA92B_4EFC || [4096, 16_384, 65_536].contains { b.matches($0 - 10, "SWAPSPACE2") }
    }

    private struct Group { var inodes: UInt64, bitmap: UInt64, isUntouched: Bool }

    public init?(_ source: ByteSource, _ span: Span) {
        guard let (l, isSpare) = LinuxVolume.layout(source, span) else { return nil }
        isFromSpare = isSpare
        self.source = source
        self.span = span
        layout = l
        label = l.label
        tables = readTables()
        if l.has(4) {
            replay()
            if replayed > 0 {
                cache = [:]
                tables = readTables()
            }
        }
        guard let root = inode(2), root.kind == .folder else { return nil }
    }

    private func readTables() -> [Group] {
        let l = layout, each = Int(l.block) / l.descriptor
        var out: [Group] = []
        out.reserveCapacity(l.groups)
        func group(_ b: [UInt8], _ at: Int) -> Group? {
            let wide = l.descriptor >= 64
            let i = UInt64(b.le32(at + 8)) | (wide ? UInt64(b.le32(at + 40)) << 32 : 0), m = UInt64(b.le32(at)) | (wide ? UInt64(b.le32(at + 32)) << 32 : 0)
            guard i > l.first, i < l.blocks, m > l.first, m < l.blocks else { return nil }
            return Group(inodes: i, bitmap: m, isUntouched: b.le16(at + 18) & 2 != 0 && l.readOnly & 0x410 != 0)
        }
        for n in 0..<((l.groups + each - 1) / each) {
            var places: [UInt64] = []
            if UInt64(n) >= l.firstMeta {
                // Each stretch of groups has its own piece of the table, in its first, second and last group.
                for g in [n * each, n * each + 1, n * each + each - 1] { places.append(l.first + UInt64(g) * l.perGroup + (l.isSpare(g) ? 1 : 0)) }
            } else {
                for g in [0, 1, 3] { places.append(l.first + UInt64(g) * l.perGroup + 1 + UInt64(n)) }
            }
            let count = min(each, l.groups - n * each)
            var found = [Group?](repeating: nil, count: count)
            for p in places where found.contains(where: { $0 == nil }) {
                guard let b = bytes(p, 0, Int(l.block)) else { continue }
                for i in 0..<count where found[i] == nil { found[i] = group(b, i * l.descriptor) }
            }
            out += found.map { $0 ?? Group(inodes: 0, bitmap: 0, isUntouched: false) }
        }
        return out
    }

    // MARK: Blocks

    private func place(_ block: UInt64) -> UInt64 { span.offset + block * layout.block }

    /// Part of a block that the file system keeps for itself. nil if it couldn't be read.
    private func bytes(_ block: UInt64, _ at: Int, _ n: Int) -> [UInt8]? {
        guard block < layout.blocks, at >= 0, n >= 0, at + n <= Int(layout.block) else { return nil }
        let real = moved[block] ?? block, from = place(real) + UInt64(at), base = from / LinuxVolume.chunk * LinuxVolume.chunk
        guard from + UInt64(n) <= source.size else { return nil }
        var out: [UInt8]
        // A whole block never reaches past a chunk, unless the partition starts in an odd place.
        if from + UInt64(n) <= base + LinuxVolume.chunk, let c = chunk(base) {
            out = Array(c[Int(from - base)..<Int(from - base) + n])
        } else {
            guard case .data(let d) = source.read(from, n) else { return nil }
            out = d
        }
        if escaped.contains(block) { for (i, v) in LinuxVolume.magic.enumerated() where i >= at && i < at + n { out[i - at] = v } }
        return out
    }

    private func chunk(_ base: UInt64) -> [UInt8]? {
        if let c = lock.withLock({ cache[base] }) { return c }
        guard case .data(let d) = source.read(base, Int(min(LinuxVolume.chunk, source.size - base))) else { return nil }
        lock.withLock {
            if cache.count >= LinuxVolume.mostChunks { cache = [:] }
            cache[base] = d
        }
        return d
    }

    // MARK: Inodes

    private struct Inode {
        var raw: [UInt8]
        /// Of the inode itself, on the device.
        var place: UInt64
        var kind: Kind
        var size: UInt64
        var flags: UInt32 { raw.le32(32) }
        var modified: Date? {
            let low = Int64(Int32(bitPattern: raw.le32(16))), more = raw.count >= 256 && raw.le16(128) >= 12 ? Int64(raw.le32(136) & 3) << 32 : 0
            return low + more == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(low + more))
        }
    }

    private func inode(_ n: UInt32) -> Inode? {
        guard n > 0, n <= layout.inodes else { return nil }
        let g = Int((n - 1) / layout.inodesPerGroup), i = UInt64((n - 1) % layout.inodesPerGroup) * UInt64(layout.inodeSize)
        guard g < tables.count, tables[g].inodes > 0 else { return nil }
        let block = tables[g].inodes + i / layout.block, at = Int(i % layout.block)
        guard let raw = bytes(block, at, layout.inodeSize) else { return nil }
        let kind: Kind
        switch raw.le16(0) >> 12 {
        case 4: kind = .folder
        case 8: kind = .file
        case 10: kind = .link
        case 1, 2, 6, 12: kind = .other
        default: return nil
        }
        let size = UInt64(raw.le32(4)) | (kind == .file || kind == .folder ? UInt64(raw.le32(108)) << 32 : 0)
        return Inode(raw: raw, place: place(moved[block] ?? block) + UInt64(at), kind: kind, size: size)
    }

    /// Blocks of a file in a row. `block` 0: nothing was ever written there, and it reads as zeros.
    private struct Run { var at: UInt64, block: UInt64, count: UInt64 }

    /// In the order of the file, without holes. nil if part of the map is missing or makes no sense.
    private func runs(_ i: Inode) -> [Run]? {
        guard i.size <= LinuxVolume.largestFile else { return nil }
        let needed = (i.size + layout.block - 1) / layout.block
        var out: [Run] = [], nodes = 0, good = true
        func add(_ at: UInt64, _ block: UInt64, _ count: UInt64) {
            guard at < needed else { return }                      // set aside after the end
            let n = min(count, needed - at)
            guard block < layout.blocks, n <= layout.blocks - block, out.last.map({ $0.at + $0.count <= at }) ?? true, out.count < 10_000_000 else { good = false; return }
            if let l = out.last, l.at + l.count == at, l.block > 0 ? l.block + l.count == block : block == 0 { out[out.count - 1].count += n } else { out.append(Run(at: at, block: block, count: n)) }
        }
        if i.flags & 0x80000 != 0 {
            func node(_ b: [UInt8], _ base: Int, _ depth: Int) {
                nodes += 1
                guard good, b.le16(base) == 0xF30A, b.le16(base + 6) == depth, nodes < 1_000_000, b.has(base + 12, b.le16(base + 2) * 12) else { good = false; return }
                for k in 0..<b.le16(base + 2) where good {
                    let e = base + 12 + k * 12
                    if depth == 0 {
                        let length = b.le16(e + 4), start = UInt64(b.le32(e + 8)) | UInt64(b.le16(e + 6)) << 32
                        // Set aside, but never written.
                        let empty = length > 32768
                        guard length > 0, start > 0 else { good = false; return }
                        add(UInt64(b.le32(e)), empty ? 0 : start, UInt64(empty ? length - 32768 : length))
                    } else {
                        guard let next = bytes(UInt64(b.le32(e + 4)) | UInt64(b.le16(e + 8)) << 32, 0, Int(layout.block)) else { good = false; return }
                        node(next, 0, depth - 1)
                    }
                }
            }
            let depth = i.raw.le16(46)
            guard depth <= 5 else { return nil }
            node(i.raw, 40, depth)
        } else {
            let each = layout.block / 4
            func block(_ n: UInt32, _ at: UInt64, _ level: Int) {
                guard good, n > 0, at < needed else { return }
                guard level > 0 else { return add(at, UInt64(n), 1) }
                nodes += 1
                guard nodes < 1_000_000, let b = bytes(UInt64(n), 0, Int(layout.block)) else { good = false; return }
                var width: UInt64 = 1
                for _ in 1..<level { width *= each }
                for k in 0..<Int(each) {
                    let start = at + UInt64(k) * width
                    guard good, start < needed else { return }
                    block(b.le32(k * 4), start, level - 1)
                }
            }
            for k in 0..<12 { block(i.raw.le32(40 + k * 4), UInt64(k), 0) }
            block(i.raw.le32(88), 12, 1)
            block(i.raw.le32(92), 12 + each, 2)
            block(i.raw.le32(96), 12 + each + each * each, 3)
        }
        return good ? out : nil
    }

    /// Small files and folders are kept in the inode itself: 60 bytes in place of the map, the rest behind it.
    private func inside(_ i: Inode) -> [Range<Int>]? {
        guard i.flags & 0x1000_0000 != 0 else { return nil }
        let first = 40..<40 + Int(min(60, i.size))
        guard i.size > 60 else { return [first] }
        let start = 128 + i.raw.le16(128), left = Int(min(i.size - 60, 1 << 16))
        guard i.raw.le32(start) == 0xEA02_0000 else { return [first] }
        var e = start + 4
        while i.raw.has(e, 16), i.raw.le32(e) != 0 {
            let length = Int(i.raw[e])
            if i.raw[e + 1] == 7, i.raw.matches(e + 16, "data"), length == 4 {
                let at = start + 4 + i.raw.le16(e + 2), n = min(left, Int(i.raw.le32(e + 8)))
                return i.raw.has(at, n) ? [first, at..<at + n] : [first]
            }
            e += (16 + length + 3) / 4 * 4
        }
        return [first]
    }

    // MARK: Folders

    public func list(_ folder: Entry, cancelled: () -> Bool = { false }) -> Listing {
        var out = Listing()
        guard folder.kind == .folder, let i = inode(folder.inode), i.kind == .folder else { return Listing(isCut: true) }
        let hidden = i.flags & 0x800 != 0

        /// The lines in one block. false: it makes no sense from some place on.
        func lines(_ b: [UInt8], from start: Int, place: UInt64) -> Bool {
            var at = start
            while at + 8 <= b.count {
                let n = b.le32(at), length = Int(b[at + 6]), raw = b.le16(at + 4)
                let step = raw == 65535 || raw == 0 && b.count == 65536 ? 65536 : raw
                guard step >= 8, step % 4 == 0, at + step <= b.count else { return false }
                defer { at += step }
                guard n > 0 else { continue }
                guard length > 0, length + 8 <= step, n <= layout.inodes else { return false }
                let name = b[at + 8..<at + 8 + length]
                if name.elementsEqual([0x2E]) || name.elementsEqual([0x2E, 0x2E]) { continue }
                guard out.entries.count < LinuxVolume.mostEntries else { return false }
                let e = entry(n, name, id: place + UInt64(at), hidden: hidden)
                if e.isDamaged { out.isCut = true }
                out.entries.append(e)
            }
            return true
        }
        if let parts = inside(i) {
            // First comes the number of the folder above.
            for (k, p) in parts.enumerated() where !lines(Array(i.raw[p]), from: k == 0 ? 4 : 0, place: i.place + UInt64(p.lowerBound)) { out.isCut = true }
            return out
        }
        guard i.size <= LinuxVolume.largestFolder, let all = runs(i) else { return Listing(isCut: true) }
        for r in all where r.block > 0 {
            for k in 0..<r.count {
                if cancelled() { out.isCut = true; return out }
                guard let b = bytes(r.block + k, 0, Int(layout.block)), lines(b, from: 0, place: place(r.block + k)) else { out.isCut = true; continue }
            }
        }
        return out
    }

    private func entry(_ n: UInt32, _ name: ArraySlice<UInt8>, id: UInt64, hidden: Bool) -> Entry {
        var e = Entry(id: id, name: hidden ? "Encrypted name" : String(decoding: name, as: UTF8.self), kind: .other, size: 0, modified: nil, isEncrypted: hidden, inode: n)
        guard let i = inode(n) else { e.isDamaged = true; return e }
        e.kind = i.kind
        e.modified = i.modified
        e.isEncrypted = hidden || i.flags & 0x800 != 0
        if i.kind == .file {
            e.size = i.size
            // Sizes get added up, so nonsense must not get far.
            if i.size > LinuxVolume.largestFile { e.isDamaged = true; e.size = layout.block }
        }
        if i.kind == .link, !e.isEncrypted, i.size > 0, i.size < 4096 {
            // Short ones are where the map would be.
            if i.size < 60, i.flags & 0x80000 == 0 { e.target = String(decoding: i.raw[40..<40 + Int(i.size)], as: UTF8.self) }
            else if let r = runs(i)?.first, r.block > 0, let b = bytes(r.block, 0, min(Int(i.size), Int(layout.block))) { e.target = String(decoding: b, as: UTF8.self) }
        }
        return e
    }

    /// The folder or file at this place. Doesn't follow links.
    public func find(_ path: [String]) -> Entry? {
        var at = LinuxVolume.root
        for name in path {
            guard let next = list(at).entries.first(where: { $0.name == name }) else { return nil }
            at = next
        }
        return at
    }

    /// Where people keep their own things: the only home folder, or all of them, or the top.
    public func home() -> [Entry] {
        guard let all = find(["home"]), all.kind == .folder else { return [] }
        let own = list(all).entries.filter { $0.kind == .folder && $0.name != "lost+found" }
        return own.count == 1 ? [all, own[0]] : own.isEmpty ? [] : [all]
    }

    // MARK: Files

    /// Where the contents of a file are.
    func file(_ e: Entry, in folder: [String]) -> FoundFile {
        var f = FoundFile(folder: folder, name: e.name, size: e.size, modified: e.modified, deleted: false, extents: [], guessed: false, cut: true)
        guard e.kind == .file, !e.isDamaged, let i = inode(e.inode), i.kind == .file else { return f }
        if let parts = inside(i) {
            f.extents = parts.map { Span(offset: i.place + UInt64($0.lowerBound), length: UInt64($0.count)) }
            f.cut = f.extents.reduce(0) { $0 + $1.length } < i.size
            return f
        }
        guard let all = runs(i) else { return f }
        f.cut = false
        var at: UInt64 = 0, lost = false
        func add(_ s: Span) {
            guard s.length > 0 else { return }
            if let l = f.extents.last, l.end == s.offset, !s.isHole { f.extents[f.extents.count - 1].length += s.length }
            else if let l = f.extents.last, l.isHole, s.isHole { f.extents[f.extents.count - 1].length += s.length }
            else { f.extents.append(s) }
        }
        for r in all {
            if r.at * layout.block > at { add(.hole(r.at * layout.block - at)); at = r.at * layout.block }
            let n = min(r.count * layout.block, i.size - at)
            defer { at += n }
            guard r.block > 0 else { add(.hole(n)); continue }
            guard moved.isEmpty else {
                // With all changes in the journal, also those of files, some of the newest blocks are there.
                var left = n
                for k in 0..<r.count where left > 0 {
                    let b = r.block + k, m = min(left, layout.block)
                    if escaped.contains(b) { lost = true }
                    add(Span(offset: place(moved[b] ?? b), length: m))
                    left -= m
                }
                continue
            }
            add(Span(offset: place(r.block), length: n))
        }
        if at < i.size { add(.hole(i.size - at)) }
        if lost { f.cut = true }
        // The image ends before the file system does. What comes later in the file must stay in its place.
        if f.extents.contains(where: { !$0.isHole && $0.end > source.size }) {
            f.cut = true
            let whole = f.extents
            f.extents = []
            for s in whole {
                let there = s.isHole ? 0 : s.offset < source.size ? min(s.length, source.size - s.offset) : 0
                add(Span(offset: s.offset, length: there))
                if s.length > there { add(.hole(s.length - there)) }
            }
            if f.extents.allSatisfy(\.isHole) { f.extents = [] }
        }
        return f
    }

    /// What the file system calls used. Deleted files can only be outside of it.
    func used(cancelled: () -> Bool) -> SpanSet {
        var out = SpanSet(), from: UInt64?
        func end(_ block: UInt64) { if let f = from { out.insert(place(f)..<min(place(block), max(place(f), source.size))); from = nil } }
        if layout.first > 0 { out.insert(span.offset..<place(1)) }
        for (g, t) in tables.enumerated() {
            if cancelled() { break }
            let start = layout.first + UInt64(g) * layout.perGroup, count = min(layout.perGroup, layout.blocks - start)
            // Bits of a bigger unit than a block, or no map: then all of it has to be looked at.
            guard layout.readOnly & 0x200 == 0, count <= layout.block * 8, !t.isUntouched, t.bitmap > 0, let map = bytes(t.bitmap, 0, Int(layout.block)) else { end(start); continue }
            for b in 0..<Int(count) {
                if map[b >> 3] >> (b & 7) & 1 == 1 { if from == nil { from = start + UInt64(b) } } else if from != nil { end(start + UInt64(b)) }
            }
        }
        end(layout.blocks)
        return out
    }

    // MARK: Journal

    private static let magic: [UInt8] = [0xC0, 0x3B, 0x39, 0x98]

    /// Finds the newest contents of blocks that were still waiting in the journal when the power went.
    private func replay() {
        guard layout.journal > 0, let i = inode(layout.journal), i.kind == .file, let runs = runs(i) else { hasOldState = true; return }
        let size = layout.block, total = i.size / size
        func at(_ n: UInt64) -> UInt64? {
            var low = 0, high = runs.count - 1
            while low < high { let mid = (low + high + 1) / 2; if runs[mid].at <= n { low = mid } else { high = mid - 1 } }
            guard high >= 0, runs[low].at <= n, n - runs[low].at < runs[low].count, runs[low].block > 0 else { return nil }
            return runs[low].block + n - runs[low].at
        }
        func block(_ n: UInt64) -> [UInt8]? {
            guard let b = at(n), case .data(let d) = source.read(place(b), Int(size)) else { return nil }
            return d
        }
        guard let head = block(0), head.matches(0, LinuxVolume.magic), [3, 4].contains(head.be32(4)), UInt64(head.be32(12)) == size else { hasOldState = true; return }
        let features = head.be32(4) == 4 ? head.be32(40) : 0, first = UInt64(head.be32(20))
        var end = min(UInt64(head.be32(16)), total)
        if features & 0x20 != 0 {
            // Small changes that are kept apart, in a form that we don't read.
            hasOldState = true
            let apart = UInt64(head.be32(84))
            end -= min(end, apart == 0 ? 256 : apart)
        }
        let is64 = features & 2 != 0, v3 = features & 0x10 != 0, checked = features & 0x18 != 0
        var n = UInt64(head.be32(28)), sequence = head.be32(24), steps: UInt64 = 0
        guard n > 0 else { return }                                     // empty
        guard first > 0, first < end, n >= first, n < end else { hasOldState = true; return }
        func next(_ n: UInt64) -> UInt64 { n + 1 >= end ? first : n + 1 }

        var writes: [(target: UInt64, from: UInt64, escaped: Bool, sequence: UInt32)] = []
        var takenBack: [UInt64: UInt32] = [:]
        var open: [(target: UInt64, from: UInt64, escaped: Bool, sequence: UInt32)] = [], openBack: [UInt64] = []
        scan: while steps < end {
            // Not the end of it: what comes after this is missing.
            guard let b = block(n) else { hasOldState = true; break }
            guard b.matches(0, LinuxVolume.magic), b.be32(8) == sequence else { break }
            steps += 1
            switch b.be32(4) {
            case 1:
                var t = 12, m = next(n)
                let width = v3 ? 16 : 8 + (features & 8 != 0 ? 2 : 0) + (is64 ? 4 : 0), limit = Int(size) - (checked ? 4 : 0)
                while t + width <= limit {
                    let flags = v3 ? b.be32(t + 4) : UInt32(b.be16(t + 6))
                    var target = UInt64(b.be32(t))
                    if is64 { target |= UInt64(b.be32(t + 8)) << 32 }
                    guard let from = at(m), steps < end else { hasOldState = true; break scan }
                    if target < layout.blocks { open.append((target, from, flags & 1 != 0, sequence)) }
                    m = next(m)
                    steps += 1
                    t += width + (flags & 2 == 0 ? 16 : 0)
                    if flags & 8 != 0 { break }
                }
                n = m
                continue scan
            case 5:
                let width = is64 ? 8 : 4, last = min(Int(b.be32(12)), Int(size))
                for t in stride(from: 16, to: last - width + 1, by: width) { openBack.append(b.be(t, width)) }
            case 2:
                // Only now it counts.
                writes += open
                for r in openBack { takenBack[r] = sequence }
                open = []
                openBack = []
                sequence &+= 1
            default: break scan
            }
            n = next(n)
        }
        for w in writes {
            if let r = takenBack[w.target], Int32(bitPattern: r &- w.sequence) >= 0 { continue }
            moved[w.target] = w.from
            if w.escaped { escaped.insert(w.target) } else { escaped.remove(w.target) }
        }
        replayed = moved.count
    }
}

extension Span {
    private static let nowhere: UInt64 = 1 << 62
    /// A stretch of a file that was never written. It is nowhere on the device, and reads as zeros.
    static func hole(_ length: UInt64) -> Span { Span(offset: nowhere, length: length) }
    var isHole: Bool { offset >= Span.nowhere }
}
