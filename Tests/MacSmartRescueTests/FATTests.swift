import Foundation
import Testing
@testable import MacSmartRescue

final class Bytes: ByteSource {
    var bytes: [UInt8]
    var bad: [Range<Int>] = []
    init(_ b: [UInt8]) { bytes = b }
    var size: UInt64 { UInt64(bytes.count) }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        guard offset <= size, UInt64(length) <= size - offset else { return .unreadable }
        let r = Int(offset)..<Int(offset) + length
        return bad.contains { $0.overlaps(r) } ? .unreadable : .data(Array(bytes[r]))
    }
}

func little(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
func content(_ seed: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ seed) >> 1) } }
/// Instead of a long sum, which older compilers give up on.
func joined(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }

/// A small FAT volume, made by the rules.
struct MadeFAT {
    let bits: Int, clusterSize = 512, count: Int, reserved: Int, tableSectors: Int, rootEntries: Int
    var b: [UInt8]
    var firstTable: Int { reserved * 512 }
    var rootAt: Int { (reserved + 2 * tableSectors) * 512 }
    var data: Int { rootAt + rootEntries * 32 }

    init(bits: Int, clusters: Int? = nil) {
        self.bits = bits
        count = clusters ?? (bits == 12 ? 500 : bits == 16 ? 5000 : 70_000)
        reserved = bits == 32 ? 32 : 1
        tableSectors = ((count + 2) * bits / 8 + 511) / 512 + 1
        rootEntries = bits == 32 ? 0 : 64
        b = []
        b = [UInt8](repeating: 0, count: data + count * 512)
        put(0, joined([0xEB, 0x3C, 0x90], Array("MSDOS5.0".utf8), little(512, 2), [1], little(reserved, 2), [2], little(rootEntries, 2)))
        put(21, [0xF8] + little(bits == 32 ? 0 : tableSectors, 2))
        put(32, little(b.count / 512, 4))
        if bits == 32 { put(36, little(tableSectors, 4)); put(44, little(2, 4)) }
        put(510, [0x55, 0xAA])
        if bits == 32 { put(6 * 512, Array(b[0..<512])) }
        set(0, 0x0FFF_FFF8); set(1, 0x0FFF_FFFF)
        if bits == 32 { set(2, 0x0FFF_FFFF) }
    }
    mutating func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
    func at(_ cluster: Int) -> Int { data + (cluster - 2) * 512 }
    mutating func set(_ c: Int, _ v: Int) {
        for t in 0..<2 {
            let base = firstTable + t * tableSectors * 512
            switch bits {
            case 32: put(base + c * 4, little(v, 4))
            case 16: put(base + c * 2, little(v, 2))
            default:
                let i = base + c * 3 / 2, old = Int(b[i]) | Int(b[i + 1]) << 8
                put(i, little(c & 1 == 1 ? old & 0xF | (v & 0xFFF) << 4 : old & 0xF000 | v & 0xFFF, 2))
            }
        }
    }
    /// Puts data into these clusters and links them.
    mutating func store(_ x: [UInt8], in clusters: [Int]) {
        for (i, c) in clusters.enumerated() {
            put(at(c), Array(x[min(x.count, i * 512)..<min(x.count, (i + 1) * 512)]))
            set(c, i + 1 < clusters.count ? clusters[i + 1] : 0x0FFF_FFFF)
        }
    }
    static func entry(_ short: String, folder: Bool = false, cluster: Int, size: Int = 0) -> [UInt8] {
        let parts = short.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let isDot = short == "." || short == ".."
        let name = isDot ? short.padding(toLength: 11, withPad: " ", startingAt: 0)
            : parts[0].padding(toLength: 8, withPad: " ", startingAt: 0) + (parts.count > 1 ? parts[1] : "").padding(toLength: 3, withPad: " ", startingAt: 0)
        // 2016-08-20 14:03:12
        let date = 36 << 9 | 8 << 5 | 20, time = 14 << 11 | 3 << 5 | 6
        return joined(Array(name.utf8), [folder ? 0x10 : 0x20, 0], [UInt8](repeating: 0, count: 7), little(cluster >> 16, 2), little(time, 2), little(date, 2),
                      little(cluster & 0xFFFF, 2), little(size, 4))
    }
    static func long(_ name: String, _ short: String, cluster: Int, size: Int) -> [UInt8] {
        let last = entry(short, cluster: cluster, size: size), sum = FAT.checksum(Array(last[0..<11]))
        var u = Array(name.utf16) + [0]
        while u.count % 13 != 0 { u.append(0xFFFF) }
        if name.utf16.count % 13 == 0 { u = Array(name.utf16) }
        var out: [UInt8] = []
        let n = u.count / 13
        for i in (0..<n).reversed() {
            let p = u[(i * 13)..<(i * 13 + 13)].flatMap { little(Int($0), 2) }
            let order = UInt8(i + 1) | (i == n - 1 ? 0x40 : 0)
            out += joined([order], Array(p[0..<10]), [0x0F, 0, sum], Array(p[10..<22]), [0, 0], Array(p[22..<26]))
        }
        return out + last
    }
    static func dots(_ own: Int, _ parent: Int) -> [UInt8] { entry(".", folder: true, cluster: own) + entry("..", folder: true, cluster: parent) }
    static func deleted(_ e: [UInt8]) -> [UInt8] {
        var e = e
        for i in stride(from: 0, to: e.count, by: 32) { e[i] = 0xE5 }
        return e
    }
    var root: Int { bits == 32 ? at(2) : rootAt }
    var files: [FoundFile] {
        let s = Bytes(b), v = Partitions.find(s)
        return v.count == 1 && v[0].format == .fat ? FAT.files(s, v[0].span) : []
    }
}

private func whole(_ f: FoundFile, _ image: [UInt8]) -> [UInt8] { f.extents.flatMap { image[Int($0.offset)..<Int($0.end)] } }

@Test(arguments: [12, 16, 32]) func aHealthyVolume(bits: Int) throws {
    var v = MadeFAT(bits: bits)
    let one = content(1, 1300), two = content(2, 700)
    v.store(one, in: [10, 14, 11])                                    // in pieces, and out of order
    v.store(MadeFAT.dots(5, 0) + MadeFAT.long("Ein längerer Name.jpeg", "EINLNG~1.JPG", cluster: 20, size: two.count), in: [5])
    v.store(two, in: [20, 21])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 10, size: one.count) + MadeFAT.entry("DCIM", folder: true, cluster: 5) + MadeFAT.entry("EMPTY.TXT", cluster: 0))
    let f = v.files
    #expect(f.map(\.name) == ["ONE.TXT", "Ein längerer Name.jpeg", "EMPTY.TXT"])
    #expect(f.map(\.folder) == [[], ["DCIM"], []])
    #expect(whole(f[0], v.b) == one && whole(f[1], v.b) == two && f[2].extents.isEmpty)
    #expect(f.allSatisfy { !$0.deleted && !$0.guessed && !$0.cut })
    let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: try #require(f[0].modified))
    #expect([c.year, c.month, c.day, c.hour, c.minute, c.second] == [2016, 8, 20, 14, 3, 12])
}

@Test func aBadFirstTableIsReplacedByTheSecond() {
    var v = MadeFAT(bits: 32)
    let one = content(1, 1300)
    v.store(one, in: [10, 14, 11])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 10, size: one.count))
    let scrambled = (0..<v.tableSectors * 512).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    v.put(v.firstTable, scrambled)
    #expect(v.files.map { whole($0, v.b) } == [one] && !v.files[0].guessed)
}

@Test func aTableThatCantBeReadIsReplacedToo() {
    var v = MadeFAT(bits: 32)
    let one = content(1, 1300)
    v.store(one, in: [10, 14, 11])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 10, size: one.count))
    let s = Bytes(v.b)
    s.bad = [v.firstTable..<v.firstTable + 512]
    #expect(FAT.files(s, Span(offset: 0, length: s.size)).map { whole($0, v.b) } == [one])
}

@Test func theBackupBootSectorIsUsed() {
    var v = MadeFAT(bits: 32)
    v.store(content(1, 100), in: [10])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 10, size: 100))
    v.put(0, [UInt8](repeating: 0xF6, count: 512))
    #expect(v.files.map(\.name) == ["ONE.TXT"])
}

@Test func aDeletedFileIsFoundWithItsLongName() {
    var v = MadeFAT(bits: 32)
    let photo = [0xFF, 0xD8, 0xFF, 0xE1] + content(3, 1200)
    // Its place is above 65,536, and Windows clears the upper half of that number.
    v.put(v.at(66_000), photo)
    v.put(v.root, MadeFAT.deleted(MadeFAT.long("holiday at the lake.jpg", "HOLIDA~1.JPG", cluster: 66_000 & 0xFFFF, size: photo.count)))
    #expect(v.files.map(\.name) == ["holiday at the lake.jpg"])
    #expect(v.files.first.map { whole($0, v.b) } == photo)
    #expect(v.files.first?.deleted == true && v.files.first?.guessed == true)
}

@Test func aDeletedFileSkipsWhatIsInUse() {
    var v = MadeFAT(bits: 16)
    let old = content(4, 1200), new = content(5, 500)
    v.store(old, in: [30, 32, 33])
    for c in [30, 32, 33] { v.set(c, 0) }
    v.store(new, in: [31])
    v.put(v.root, MadeFAT.deleted(MadeFAT.entry("XLD.TXT", cluster: 30, size: 1200)) + MadeFAT.entry("NEW.TXT", cluster: 31, size: 500))
    #expect(v.files.map(\.name) == ["_LD.TXT", "NEW.TXT"])
    #expect(v.files.first.map { whole($0, v.b) } == old)
}

@Test func foldersInCirclesEnd() {
    var v = MadeFAT(bits: 16)
    v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("AGAIN", folder: true, cluster: 5) + MadeFAT.entry("B", folder: true, cluster: 6), in: [5])
    v.store(MadeFAT.dots(6, 5) + MadeFAT.entry("UP", folder: true, cluster: 5) + MadeFAT.entry("X.TXT", cluster: 9, size: 10), in: [6])
    v.set(6, 6)                                                                    // a chain in a circle, too
    v.put(v.root, MadeFAT.entry("A", folder: true, cluster: 5))
    #expect(v.files.map { $0.folder + [$0.name] } == [["A", "B", "X.TXT"]])
}

@Test func aFileBeyondTheEndIsCut() {
    var v = MadeFAT(bits: 16)
    v.put(v.root, MadeFAT.entry("BIG.MOV", cluster: 4990, size: 2_000_000_000))
    let f = v.files
    #expect(f.count == 1 && f[0].cut && f[0].guessed && f[0].extents.last!.end <= UInt64(v.b.count))
}

@Test func aVolumeWithoutItsBeginning() throws {
    var v = MadeFAT(bits: 32)
    let one = content(6, 1000), two = content(7, 600)
    v.store(one, in: [40, 41])
    v.store(two, in: [50, 51])
    v.store(MadeFAT.dots(10, 0) + MadeFAT.entry("TRIP", folder: true, cluster: 11) + MadeFAT.entry("ONE.TXT", cluster: 40, size: 1000), in: [10])
    v.store(MadeFAT.dots(11, 10) + MadeFAT.entry("TWO.TXT", cluster: 50, size: 600), in: [11])
    v.store(MadeFAT.dots(14, 9) + MadeFAT.entry("LOST.TXT", cluster: 50, size: 600), in: [14])
    v.put(v.root, MadeFAT.entry("PHOTOS", folder: true, cluster: 10))
    for i in 0..<v.data { v.b[i] = 0 }
    #expect(Partitions.find(Bytes(v.b)).map(\.format) == [.unknown])
    var markers: [FAT.Marker] = []
    v.b.withUnsafeBytes { b in for i in stride(from: 0, to: b.count, by: 512) { if let m = FAT.marker(b, i, offset: UInt64(i)) { markers.append(m) } } }
    #expect(markers.count == 3)
    // A leftover from an older volume must not win.
    markers.append(FAT.Marker(offset: 9_000_000, own: 77, parent: 0))
    let l = try #require(FAT.layout(markers))
    #expect(l.start == UInt64(v.data) && l.size == 512)
    let f = FAT.files(Bytes(v.b), markers: markers, layout: l)
    #expect(Set(f.map { ($0.folder + [$0.name]).joined(separator: "/") }) == ["PHOTOS/ONE.TXT", "PHOTOS/TRIP/TWO.TXT", "Folder 14/LOST.TXT"])
    #expect(whole(f.first { $0.name == "ONE.TXT" }!, v.b) == one && f.allSatisfy(\.guessed))
}

// MARK: exFAT

struct MadeExFAT {
    var b = [UInt8](repeating: 0, count: 2 << 20)
    static let table = 64 * 512, heap = 256 * 512, clusters = 1000
    init() {
        put(3, Array("EXFAT   ".utf8))
        put(72, little(4096, 8) + little(64, 4) + little(16, 4) + little(256, 4) + little(MadeExFAT.clusters, 4) + little(4, 4))
        put(108, [9, 1, 1])                                                        // clusters of 1,024 bytes
        put(510, [0x55, 0xAA])
        put(12 * 512, Array(b[0..<512]))
        set(4, -1)
    }
    mutating func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
    func at(_ c: Int) -> Int { MadeExFAT.heap + (c - 2) * 1024 }
    mutating func set(_ c: Int, _ v: Int) { put(MadeExFAT.table + c * 4, little(v, 4)) }
    static func entry(_ name: String, folder: Bool = false, cluster: Int, size: Int, valid: Int? = nil, onePiece: Bool, deleted: Bool = false) -> [UInt8] {
        var u = Array(name.utf16)
        let live: UInt8 = deleted ? 0 : 0x80, count = u.count
        while u.count % 15 != 0 { u.append(0) }
        let stamp = (36 << 9 | 8 << 5 | 20) << 16 | 14 << 11 | 3 << 5 | 6
        let more = UInt8(1 + u.count / 15), flags: UInt8 = onePiece ? 3 : 1
        var out = joined([0x05 | live, more, 0, 0], little(folder ? 0x10 : 0x20, 2), little(0, 2), little(stamp, 4), little(stamp, 4), [UInt8](repeating: 0, count: 16))
        out += joined([0x40 | live, flags, 0, UInt8(count)], little(0, 4), little(valid ?? size, 8), little(0, 4), little(cluster, 4), little(size, 8))
        for i in stride(from: 0, to: u.count, by: 15) {
            let letters: [UInt8] = u[i..<i + 15].flatMap { little(Int($0), 2) }
            out += joined([0x41 | live, 0], letters)
        }
        return out
    }
    var files: [FoundFile] {
        let s = Bytes(b), v = Partitions.find(s)
        return v.count == 1 && v[0].format == .exFAT ? ExFAT.files(s, v[0].span) : []
    }
}

@Test func exFATFilesInOnePieceAndInSeveral() {
    var v = MadeExFAT()
    let one = content(1, 3000), two = content(2, 2500), three = content(3, 1500)
    v.put(v.at(10), one)
    for (i, c) in [20, 30, 25].enumerated() { v.put(v.at(c), Array(two[(i * 1024)..<min(2500, (i + 1) * 1024)])) }
    v.set(20, 30); v.set(30, 25); v.set(25, -1)
    v.put(v.at(40), three)
    v.put(v.at(5), MadeExFAT.entry("a rather long name for a photo.JPG", cluster: 20, size: 2500, onePiece: false))
    v.put(v.at(4), MadeExFAT.entry("one.mov", cluster: 10, size: 3000, onePiece: true) + MadeExFAT.entry("DCIM", folder: true, cluster: 5, size: 1024, onePiece: true)
        + MadeExFAT.entry("gone.txt", cluster: 40, size: 1500, onePiece: true, deleted: true))
    for broken in [false, true] {
        if broken { v.put(0, [UInt8](repeating: 0, count: 512)) }                    // the copy of the boot sector
        let f = v.files
        #expect(f.map { ($0.folder + [$0.name]).joined(separator: "/") } == ["one.mov", "DCIM/a rather long name for a photo.JPG", "gone.txt"])
        #expect(f.map { whole($0, v.b) } == [one, two, three])
        #expect(f.map(\.deleted) == [false, false, true] && f.map(\.guessed) == [false, false, true])
        #expect(f.first?.modified == Clusters.date(36 << 9 | 8 << 5 | 20, 14 << 11 | 3 << 5 | 6))
    }
}

// MARK: Partitions

@Test func partitionTables() {
    let v = MadeFAT(bits: 16).b
    // MBR, with one volume in an extended partition.
    var disk = [UInt8](repeating: 0, count: 4096 * 512 + v.count + 512)
    func entry(_ kind: UInt8, _ first: Int, _ count: Int) -> [UInt8] { [0, 0, 0, 0, kind, 0, 0, 0] + little(first, 4) + little(count, 4) }
    disk.replaceSubrange(446..<478, with: entry(6, 100, 50) + entry(5, 4000, v.count / 512 + 96))
    disk.replaceSubrange(510..<512, with: [0x55, 0xAA])
    disk.replaceSubrange((4000 * 512 + 446)..<(4000 * 512 + 462), with: entry(6, 96, v.count / 512))
    disk.replaceSubrange((4000 * 512 + 510)..<(4000 * 512 + 512), with: [0x55, 0xAA])
    disk.replaceSubrange((4096 * 512)..<(4096 * 512 + v.count), with: v)
    let found = Partitions.find(Bytes(disk))
    #expect(found.map(\.format) == [.unknown, .fat])
    let starts: [UInt64] = [51200, 4096 * 512]
    #expect(found.map(\.span.offset) == starts)
}

@Test func anythingAtAllIsSurvived() {
    // Noise, and volumes with random damage.
    var seed: UInt64 = 42
    func random() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
    var fat = MadeFAT(bits: 16), ex = MadeExFAT()
    fat.store(MadeFAT.dots(5, 0) + MadeFAT.entry("X.TXT", cluster: 9, size: 10), in: [5])
    fat.put(fat.root, MadeFAT.entry("A", folder: true, cluster: 5) + MadeFAT.entry("B.JPG", cluster: 7, size: 5000))
    ex.put(ex.at(4), MadeExFAT.entry("one.mov", cluster: 10, size: 3000, onePiece: true) + MadeExFAT.entry("DCIM", folder: true, cluster: 5, size: 1024, onePiece: false))
    for round in 0..<300 {
        var b = round % 3 == 0 ? (0..<65536).map { _ in UInt8(random() & 255) } : round % 3 == 1 ? fat.b : ex.b
        for _ in 0..<20 { b[random() % (random() % 2 == 0 ? 700 : min(b.count, 200_000))] = UInt8(random() & 255) }
        let s = Bytes(b)
        for v in Partitions.find(s) { _ = FAT.files(s, v.span); _ = ExFAT.files(s, v.span) }
    }
}
