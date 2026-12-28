// What is on a device: its partitions, and what kind of file system each one holds.

import Foundation

public struct FoundVolume: Equatable, Sendable {
    public enum Format: String, Codable, Sendable {
        case fat = "FAT", exFAT = "exFAT", ntfs = "NTFS", apfs = "APFS", hfs = "Mac OS Extended", ext = "Linux ext"
        case camera = "camera recordings"
        case bitLocker = "BitLocker", luks = "LUKS", coreStorage = "Core Storage"
        case unknown
        /// Nothing in it can be made out without the password.
        public var isEncrypted: Bool { self == .bitLocker || self == .luks }
    }
    public var span: Span
    public var format: Format
    public init(span: Span, format: Format) { self.span = span; self.format = format }
}

enum Partitions {
    /// The volumes of a device, or the device itself as the only one.
    static func find(_ source: ByteSource) -> [FoundVolume] {
        var out: [FoundVolume] = []
        for p in table(source) where !out.contains(where: { $0.span.range.overlaps(p.range) }) {
            var f = format(source, p.offset)
            if f == .unknown, LinuxVolume.layout(source, p) != nil { f = .ext }                  // by a spare superblock
            out.append(FoundVolume(span: p, format: f))
        }
        // The device may have been one volume before it was partitioned. That leaves traces outside the first sector.
        var whole = format(source, 0, firstSectorOnly: out.contains { $0.format != .unknown })
        if whole == .unknown, out.isEmpty, LinuxVolume.layout(source, Span(offset: 0, length: source.size)) != nil { whole = .ext }
        // A stick can be one volume without a table. What looks like its table is then part of the boot sector.
        if whole != .unknown || out.isEmpty { return [FoundVolume(span: Span(offset: 0, length: source.size), format: whole)] }
        return out
    }

    private static func table(_ source: ByteSource) -> [Span] {
        let mbr = source.window(offset: 0, length: 512).bytes
        var out: [Span] = []
        func add(_ first: UInt64, _ count: UInt64, block: UInt64 = 512) {
            let (o, a) = first.multipliedReportingOverflow(by: block), (n, b) = count.multipliedReportingOverflow(by: block)
            guard !a, !b, o > 0, o < source.size, n > 0 else { return }
            out.append(Span(offset: o, length: min(n, source.size - o)))
        }
        for block in [512, 4096] {
            for at in [UInt64(block), source.size >= UInt64(block) ? source.size - UInt64(block) : 0] {
                let h = source.window(offset: at, length: 512).bytes
                guard h.matches(0, "EFI PART") else { continue }
                let count = Int(min(h.le32(80), 256)), size = Int(h.le32(84))
                guard size >= 128, size <= 4096, size % 8 == 0 else { continue }
                let (start, overflow) = h.le64(72).multipliedReportingOverflow(by: UInt64(block))
                guard !overflow else { continue }
                let e = source.window(offset: start, length: count * size).bytes
                for i in 0..<count {
                    let p = i * size, first = e.le64(p + 32), last = e.le64(p + 40)
                    if e[p..<p + 16].contains(where: { $0 != 0 }), first > 0, last >= first { add(first, last - first + 1, block: UInt64(block)) }
                }
                if !out.isEmpty { return out }
            }
        }
        guard mbr[510] == 0x55, mbr[511] == 0xAA else { return [] }
        for i in 0..<4 {
            let e = 446 + i * 16, kind = mbr[e + 4]
            guard kind != 0, kind != 0xEE, mbr[e] & 0x7F == 0 else { continue }
            let first = UInt64(mbr.le32(e + 8)), count = UInt64(mbr.le32(e + 12))
            guard kind == 0x05 || kind == 0x0F || kind == 0x85 else { add(first, count); continue }
            // A chain of further tables, one volume in each.
            var link = first, seen = Set<UInt64>()
            while seen.count < 64, seen.insert(link).inserted, link < source.size / 512 {
                let t = source.window(offset: link * 512, length: 512).bytes
                guard t[510] == 0x55, t[511] == 0xAA else { break }
                if t[446 + 4] != 0 { add(link + UInt64(t.le32(446 + 8)), UInt64(t.le32(446 + 12))) }
                guard t[462 + 4] != 0 else { break }
                link = first + UInt64(t.le32(462 + 8))
            }
        }
        return out
    }

    static func format(_ source: ByteSource, _ at: UInt64, firstSectorOnly: Bool = false) -> FoundVolume.Format {
        var b = source.window(offset: at, length: 8192).bytes
        if firstSectorOnly { b.replaceSubrange(512..., with: [UInt8](repeating: 0, count: b.count - 512)) }
        if b.matches(512, "toob"), b.matches(1024, "rots") { return .camera }
        if b.matches(3, "-FVE-FS-") { return .bitLocker }
        if b.matches(0, "LUKS"), b[4] == 0xBA, b[5] == 0xBE { return .luks }
        if ExFAT.Layout(b, offset: at, size: source.size) != nil || ExFAT.Layout(Array(b[(12 * 512)...]), offset: at, size: source.size) != nil { return .exFAT }
        if b.matches(3, "NTFS    ") { return .ntfs }
        if FAT.Layout(b, offset: at, size: source.size) != nil || FAT.Layout(Array(b[(6 * 512)...]), offset: at, size: source.size) != nil { return .fat }
        if b.matches(32, "NXSB") { return .apfs }
        if b.matches(1024, "H+") || b.matches(1024, "HX") { return .hfs }
        if b.matches(1080, [0x53, 0xEF]), b.le32(1024) > 0, b.le32(1048) <= 6 { return .ext }
        if b.matches(88, "CS"), b.le32(8) == 1 || b.le16(8) == 1 { return .coreStorage }
        return .unknown
    }
}

/// A file or what is left of one, found through a file system.
public struct FoundFile: Equatable, Sendable {
    /// The folders it is in, outermost first.
    public var folder: [String]
    public var name: String
    public var size: UInt64
    public var modified: Date?
    public var deleted: Bool
    /// Where its bytes are, in order. Together they are as long as the file, unless `cut`.
    public var extents: [Span]
    /// The file system no longer says where all of it is. It was taken to be in one piece from its start.
    public var guessed: Bool
    /// Its place reaches past the end of the device or the copy.
    public var cut: Bool
    /// That many bytes at its end were never written, and count as zeros whatever is in their place.
    public var zeros: UInt64 = 0
}

/// What FAT and exFAT have in common: clusters, chains of them, and limits for when it's all nonsense.
struct Clusters {
    var source: ByteSource
    /// Where cluster 2 is, the first one.
    var start: UInt64
    var size: UInt64
    /// The highest cluster number.
    var last: UInt32
    static let mostFiles = 1_000_000, deepest = 64, mostFolders = 200_000

    func offset(_ c: UInt32) -> UInt64 { start + UInt64(c - 2) * size }
    func exists(_ c: UInt32) -> Bool { c >= 2 && c <= last }

    /// The spans of a list of clusters, neighbours joined, and no longer than `length`.
    func extents(_ list: [UInt32], length: UInt64) -> (spans: [Span], cut: Bool) {
        var out: [Span] = [], left = length
        for c in list where left > 0 {
            let n = min(size, left), at = offset(c)
            guard at + n <= source.size else { return (out, true) }
            if let l = out.last, l.end == at { out[out.count - 1].length += n } else { out.append(Span(offset: at, length: n)) }
            left -= n
        }
        return (out, left > 0)
    }

    /// In one piece from `first`.
    func run(_ first: UInt32, length: UInt64) -> (spans: [Span], cut: Bool) {
        guard length > 0, exists(first) else { return ([], length > 0) }
        let at = offset(first), room = min(source.size, offset(last) + size)
        guard at < room else { return ([], true) }
        let n = min(length, room - at)
        return ([Span(offset: at, length: n)], n < length)
    }

    static func date(_ date: Int, _ time: Int) -> Date? {
        var c = DateComponents()
        c.year = 1980 + (date >> 9); c.month = date >> 5 & 15; c.day = date & 31
        c.hour = time >> 11; c.minute = time >> 5 & 63; c.second = (time & 31) * 2
        guard let m = c.month, let d = c.day, (1...12).contains(m), (1...31).contains(d), c.hour! < 24, c.minute! < 60 else { return nil }
        return Calendar(identifier: .gregorian).date(from: c)
    }
}
