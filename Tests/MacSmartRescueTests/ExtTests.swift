import Foundation
import Testing
@testable import MacSmartRescue

// ext2, ext3 and ext4. The images are made here by the rules. While the reader was written, it was also
// compared with images from Linux's own mke2fs and debugfs, file by file.

/// Two groups of 1 KB blocks: superblock 1, table 2, bitmaps 3 and 4, inodes from 5. The second group begins at 8193.
struct MadeExt {
    static let size = 1024, blocks = 10_000, second = 8193, perGroup = 64
    var b = [UInt8](repeating: 0, count: blocks * size)
    var used = Set<Int>()

    init(incompatible: Int = 0x42, compatible: Int = 0) {
        var s = [UInt8](repeating: 0, count: 1024)
        func put(_ at: Int, _ v: [UInt8]) { s.replaceSubrange(at..<at + v.count, with: v) }
        put(0, little(2 * MadeExt.perGroup, 4)); put(4, little(MadeExt.blocks, 4)); put(20, little(1, 4)); put(32, little(8192, 4)); put(40, little(MadeExt.perGroup, 4))
        put(56, [0x53, 0xEF]); put(76, little(1, 4)); put(88, little(256, 2))
        put(92, little(compatible, 4)); put(96, little(incompatible, 4)); put(100, little(1, 4)); put(120, Array("made-up".utf8)); put(224, little(8, 4))
        self.put(1, s)
        put(90, little(1, 2))
        self.put(MadeExt.second, s)
        var t: [UInt8] = []
        for start in [1, MadeExt.second] { t += little(start + 2, 4) + little(start + 3, 4) + little(start + 4, 4) + [UInt8](repeating: 0, count: 20) }
        self.put(2, t)
        self.put(MadeExt.second + 1, t)
        for g in [0, MadeExt.second - 1] { for k in 1...20 { used.insert(g + k) } }
        inode(2, mode: 0x41ED, size: 0, map: MadeExt.extents([]))
    }
    mutating func put(_ block: Int, _ x: [UInt8]) {
        b.replaceSubrange(block * MadeExt.size..<block * MadeExt.size + x.count, with: x)
        for k in 0..<max(1, (x.count + 1023) / 1024) { used.insert(block + k) }
    }
    static func at(_ n: Int) -> Int { ((n - 1) / perGroup * 8192 + 5) * 1024 + (n - 1) % perGroup * 256 }
    mutating func inode(_ n: Int, mode: Int, size: Int, flags: Int = 0x80000, map: [UInt8], tail: [UInt8] = []) {
        var i = joined(little(mode, 2), little(0, 2), little(size & 0xFFFF_FFFF, 4), little(0, 8), little(1_600_000_000, 4), [UInt8](repeating: 0, count: 12), little(flags, 4), little(0, 4))
        i += map + [UInt8](repeating: 0, count: 60 - map.count) + [UInt8](repeating: 0, count: 8) + little(size >> 32, 4) + [UInt8](repeating: 0, count: 16) + little(32, 2)
        i += [UInt8](repeating: 0, count: 160 - i.count) + tail
        i += [UInt8](repeating: 0, count: 256 - i.count)
        b.replaceSubrange(MadeExt.at(n)..<MadeExt.at(n) + 256, with: i)
    }
    static func extents(_ e: [(at: Int, block: Int, count: Int)], depth: Int = 0) -> [UInt8] {
        var out: [UInt8] = joined([0x0A, 0xF3], little(e.count, 2), little(4, 2), little(depth, 2), little(0, 4))
        for x in e {
            if depth == 0 { out += joined(little(x.at, 4), little(x.count, 2), little(0, 2), little(x.block, 4)) }
            else { out += joined(little(x.at, 4), little(x.block, 4), little(0, 4)) }
        }
        return out
    }
    static func line(_ n: Int, _ name: String, _ length: Int, kind: Int = 1) -> [UInt8] {
        let x = joined(little(n, 4), little(length, 2), [UInt8(name.utf8.count), UInt8(kind)], Array(name.utf8))
        return x + [UInt8](repeating: 0, count: length - x.count)
    }
    /// One block of a folder.
    static func folder(_ lines: [(Int, String)], block: Int = 1024) -> [UInt8] {
        var out: [UInt8] = []
        for (k, l) in lines.enumerated() { out += line(l.0, l.1, k == lines.count - 1 ? block - out.count : (8 + l.1.utf8.count + 3) / 4 * 4) }
        return out
    }
    mutating func folder(_ n: Int, _ block: Int, _ lines: [(Int, String)]) {
        put(block, MadeExt.folder([(n, "."), (2, "..")] + lines))
        inode(n, mode: 0x41ED, size: 1024, map: MadeExt.extents([(0, block, 1)]))
    }
    /// A file in one piece.
    mutating func file(_ n: Int, _ block: Int, _ x: [UInt8]) {
        put(block, x)
        inode(n, mode: 0x81A4, size: x.count, map: MadeExt.extents([(0, block, (x.count + 1023) / 1024)]))
    }
    /// With maps of what is used.
    var finished: [UInt8] {
        var out = b
        for (at, start) in [(3, 1), (MadeExt.second + 2, MadeExt.second)] {
            for u in used where u >= start && u < start + 8192 { out[at * 1024 + (u - start) / 8] |= 1 << UInt8((u - start) % 8) }
        }
        return out
    }
}

private func open(_ m: MadeExt) throws -> (Bytes, LinuxVolume) {
    let s = Bytes(m.finished), v = Partitions.find(s)
    #expect(v.map(\.format) == [.ext])
    return (s, try #require(LinuxVolume(s, v[0].span)))
}
private func names(_ v: LinuxVolume, _ path: String...) -> [String] { v.find(path).map { v.list($0).entries.map(\.name) } ?? [] }
private func whole(_ s: Bytes, _ v: LinuxVolume, _ path: String...) throws -> [UInt8]? {
    let e = try #require(v.find(path)), f = v.file(e, in: [])
    guard !f.cut, case .data(let d) = ExtentSource(s, f.extents, zeros: f.zeros).read(0, Int(f.size)) else { return nil }
    return d
}

@Test func foldersAndFilesOfALinuxVolume() throws {
    var m = MadeExt()
    let one = content(3, 2500), two = content(9, 700)
    m.file(12, 200, one)
    m.file(70, 9000, two)                                                 // in the second group
    m.folder(20, 101, [(70, "zwölf.txt")])
    m.inode(21, mode: 0xA1FF, size: 9, flags: 0, map: Array("../target".utf8))
    m.inode(22, mode: 0x21B6, size: 0, flags: 0, map: [])
    m.folder(2, 100, [(12, "one.bin"), (20, "home"), (21, "link"), (22, "null"), (12, "again.bin")])
    let (s, v) = try open(m)
    #expect(v.label == "made-up" && v.replayed == 0 && !v.hasOldState)
    let top = v.list(LinuxVolume.root)
    #expect(top.entries.map(\.name) == ["one.bin", "home", "link", "null", "again.bin"] && !top.isCut)
    #expect(top.entries.map(\.kind) == [.file, .folder, .link, .other, .file])
    #expect(Set(top.entries.map(\.id)).count == 5)
    #expect(top.entries[2].target == "../target")
    #expect(top.entries[0].modified == Date(timeIntervalSince1970: 1_600_000_000))
    #expect(try whole(s, v, "one.bin") == one)
    #expect(try whole(s, v, "home", "zwölf.txt") == two)
    #expect(v.find(["home", "none"]) == nil && v.find(["one.bin", "x"]) == nil)
    #expect(v.home().map(\.name) == ["home"] || v.home().isEmpty)
}

@Test func anOldFileIsFoundThroughItsBlockMap() throws {
    var m = MadeExt(incompatible: 2)
    // 12 blocks directly, then 256 through one more, then those of the double map. A zero is a hole.
    let n = 12 + 256 + 3
    var x: [UInt8] = []
    for k in 0..<n { let b = k == 5 || k == 270 ? [UInt8](repeating: 0, count: 1024) : content(k, 1024); if k != 5, k != 270 { m.put(300 + k * 2, b) }; x += b }
    func number(_ k: Int) -> Int { k == 5 || k == 270 ? 0 : 300 + k * 2 }
    m.put(1000, (12..<268).flatMap { little(number($0), 4) })
    m.put(1001, little(1002, 4))
    m.put(1002, (268..<n).flatMap { little(number($0), 4) })
    m.inode(12, mode: 0x81A4, size: x.count, flags: 0, map: (0..<12).flatMap { little(number($0), 4) } + little(1000, 4) + little(1001, 4) + little(0, 4))
    m.folder(2, 100, [(12, "old")])
    let (s, v) = try open(m)
    #expect(try whole(s, v, "old") == x)
}

@Test func holesAndPlacesSetAsideAreZeros() throws {
    var m = MadeExt()
    let x = content(1, 1024), y = content(2, 1000)
    m.put(400, x); m.put(500, [UInt8](repeating: 0xEE, count: 2048)); m.put(600, y)
    // A tree with one level: a piece, a hole, a piece that was set aside and never written, and one more.
    m.put(700, MadeExt.extents([(0, 400, 1), (3, 500, 32768 + 2)]))
    m.put(701, MadeExt.extents([(5, 600, 1), (6, 900, 4)]))               // the last is behind the end
    m.inode(12, mode: 0x81A4, size: 5 * 1024 + 1000, map: MadeExt.extents([(0, 700, 0), (5, 701, 0)], depth: 1))
    m.folder(2, 100, [(12, "sparse")])
    let (s, v) = try open(m)
    let gap = [UInt8](repeating: 0, count: 4096), all: [UInt8] = joined(x, gap, y)
    #expect(try whole(s, v, "sparse") == all)
    // Saved, it has the same contents.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-ext-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let r = Rescue(s, direct: true), entry = try #require(v.find(["sparse"]))
    let item = try #require(r.item(entry, on: v, in: ["a"]))
    let saved = r.save([item], to: dir)
    #expect(saved.saved.map(\.state) == [.notChecked])
    #expect(try Data(contentsOf: dir.appendingPathComponent("a/sparse")) == Data(all))
    let look = try r.preview(item, in: dir, sketch: false)
    #expect(try Data(contentsOf: look) == Data(all))
}

@Test func smallFilesAndFoldersLiveInTheInode() throws {
    var m = MadeExt(incompatible: 0x8042)
    let x = content(7, 85)
    // The name of the attribute that has the rest, at the end of the inode.
    let head: [UInt8] = joined(little(0xEA02_0000, 4), [4, 7], little(40, 2), little(0, 4), little(25, 4), little(0, 4))
    let tail: [UInt8] = joined(head, Array("data".utf8), little(0, 4), [UInt8](repeating: 0, count: 16), Array(x[60...]))
    m.inode(12, mode: 0x81A4, size: 85, flags: 0x1000_0000, map: Array(x[..<60]), tail: tail)
    m.inode(13, mode: 0x41ED, size: 60, flags: 0x1000_0000, map: little(2, 4) + MadeExt.folder([(12, "inside")], block: 56))
    m.folder(2, 100, [(13, "small")])
    let (s, v) = try open(m)
    #expect(names(v, "small") == ["inside"])
    #expect(try whole(s, v, "small", "inside") == x)
}

/// Puts blocks of a journal behind its superblock, at 2000.
private func journal(_ m: inout MadeExt, _ log: [[UInt8]], sequence: Int = 7) {
    func big(_ v: Int) -> [UInt8] { little(v, 4).reversed() }
    let magic: [UInt8] = [0xC0, 0x3B, 0x39, 0x98]
    m.put(2000, joined(magic, big(4), big(0), big(1024), big(64), big(1), big(sequence), big(1)))
    for (k, l) in log.enumerated() { m.put(2001 + k, l) }
    m.inode(8, mode: 0x8180, size: 64 * 1024, map: MadeExt.extents([(0, 2000, 64)]))
}
private func step(_ kind: Int, _ sequence: Int, _ rest: [UInt8] = []) -> [UInt8] {
    joined([0xC0, 0x3B, 0x39, 0x98], little(kind, 4).reversed(), little(sequence, 4).reversed(), rest)
}
private func tag(_ block: Int, _ flags: Int) -> [UInt8] {
    joined(little(block, 4).reversed(), [0, 0], little(flags, 2).reversed()) + (flags & 2 == 0 ? [UInt8](repeating: 0, count: 16) : [])
}

@Test func finishedChangesInTheJournalCount() throws {
    var m = MadeExt(incompatible: 0x46, compatible: 4)
    m.file(12, 200, content(1, 100))
    m.folder(2, 100, [(12, "old name")])
    func top(_ name: String) -> [UInt8] { MadeExt.folder([(2, "."), (2, ".."), (12, name)]) }
    let before = m
    // Two finished changes of one block, and one that the power cut off.
    journal(&m, [step(1, 7, tag(100, 8)), top("first"), step(2, 7), step(1, 8, tag(150, 0) + tag(100, 2 | 8)), content(0, 1024), top("second"), step(2, 8), step(1, 9, tag(100, 8)), top("third")])
    var (_, v) = try open(m)
    #expect(names(v) == ["second"] && v.replayed == 2)

    // A block that was given up later must keep what is in its place: it may be part of a file by now.
    m = before
    journal(&m, [step(1, 7, tag(100, 8)), top("first"), step(2, 7), step(5, 8, joined(little(20, 4).reversed(), little(100, 4).reversed())), step(2, 8)])
    (_, v) = try open(m)
    #expect(names(v) == ["old name"])

    // Written again after that, it counts again.
    m = before
    journal(&m, [step(5, 7, joined(little(20, 4).reversed(), little(100, 4).reversed())), step(2, 7), step(1, 8, tag(100, 8)), top("new"), step(2, 8)])
    (_, v) = try open(m)
    #expect(names(v) == ["new"])
}

@Test func aBlockThatLooksLikeTheJournalsOwnIsPutRight() throws {
    var m = MadeExt(incompatible: 0x46, compatible: 4)
    // The first line is for inode 0x98393BC0, which there isn't, so only the four bytes tell.
    var b = [UInt8](repeating: 0, count: 1024)
    b.replaceSubrange(4..<8, with: little(1024, 2) + [1, 1])
    m.folder(2, 100, [])
    journal(&m, [step(1, 7, tag(100, 8 | 1)), b, step(2, 7)])
    let (_, v) = try open(m)
    #expect(v.list(LinuxVolume.root).isCut)
}

@Test func aSpareSuperblockWillDo() throws {
    var m = MadeExt()
    m.file(12, 200, content(4, 999))
    m.folder(2, 100, [(12, "still here")])
    // What Linux keeps at 8193 has its own number in it.
    var b = m.finished
    b.replaceSubrange(0..<3 * 1024, with: [UInt8](repeating: 0, count: 3 * 1024))
    let s = Bytes(b), found = Partitions.find(s)
    #expect(found.map(\.format) == [.ext])
    let v = try #require(LinuxVolume(s, found[0].span))
    #expect(names(v) == ["still here"])
    #expect(try whole(s, v, "still here") == content(4, 999))
}

@Test func whatCannotBeReadIsSaid() throws {
    var m = MadeExt()
    m.file(12, 200, content(4, 999))
    m.folder(20, 101, [(12, "lost")])
    m.put(102, MadeExt.folder([(2, "."), (2, ".."), (12, "a"), (20, "b"), (99_999, "nonsense")]))
    m.inode(2, mode: 0x41ED, size: 1024, map: MadeExt.extents([(0, 102, 1)]))
    m.inode(13, mode: 0x81A4, size: 5000, map: MadeExt.extents([(0, 1_000_000, 5)]))
    let s = Bytes(m.finished)
    s.bad = [101 * 1024..<102 * 1024]
    let v = try #require(LinuxVolume(s, Span(offset: 0, length: s.size)))
    let top = v.list(LinuxVolume.root)
    #expect(top.entries.map(\.name) == ["a", "b"] && top.isCut)
    #expect(v.list(top.entries[1]) == .init(isCut: true))
    let r = Rescue(s, direct: true), all = r.collect([LinuxVolume.root], on: v)
    #expect(all.items.map(\.name) == ["a"] && all.cut == ["", "b"])
    // A map that leads nowhere must not give an empty file that passes for the real one.
    var e = top.entries[0]
    e.inode = 13
    e.size = 5000
    let item = try #require(r.item(e, on: v, in: []))
    #expect(item.state == .incomplete)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-ext-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let result = r.save([item], to: dir)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    #expect(result.saved.isEmpty && result.failed.map(\.problem) == [.nowhere])
}

@Test func foldersInARingEnd() throws {
    var m = MadeExt()
    m.folder(20, 101, [(21, "b"), (12, "f")])
    m.folder(21, 102, [(20, "a"), (2, "top")])
    m.file(12, 200, content(4, 10))
    m.folder(2, 100, [(20, "a")])
    let (s, v) = try open(m)
    let all = Rescue(s, direct: true).collect([LinuxVolume.root], on: v)
    #expect(all.items.map { $0.folder + [$0.name] } == [["a", "f"]])
    #expect(all.cut.count == 2)
}

@Test func encryptedFoldersAreLeftAlone() throws {
    var m = MadeExt()
    m.folder(20, 101, [(12, "scrambled")])
    m.file(12, 200, content(4, 10))
    m.inode(20, mode: 0x41ED, size: 1024, flags: 0x80800, map: MadeExt.extents([(0, 101, 1)]))
    m.folder(2, 100, [(20, "vault")])
    let (s, v) = try open(m)
    #expect(names(v, "vault") == ["Encrypted name"])
    let all = Rescue(s, direct: true).collect([LinuxVolume.root], on: v)
    #expect(all.items.isEmpty && all.encrypted == 1)
}

@Test func onlyTheFreeSpaceIsSearchedByContent() throws {
    var m = MadeExt()
    let gif = joined(Array("GIF89a".utf8), little(1, 2), little(1, 2), [0, 0, 0, 0x2C], little(0, 8), [0, 2, 200], content(1, 200), [0, 0x3B])
    m.file(12, 200, gif)
    m.folder(2, 100, [(12, "kept.gif")])
    m.put(3000, gif + content(0, 0))
    m.put(4000, gif)
    m.used.remove(3000)                                                   // deleted
    let s = Bytes(m.finished), r = Rescue(s)
    #expect(!r.usuallyByContent)
    var found: [RescueItem] = []
    let quick = r.search(byContent: false) { found += $0 }
    #expect(found.isEmpty && quick.linux == 1 && !quick.searchedByContent)
    let sum = r.search(byContent: true) { found += $0 }
    #expect(sum.searchedByContent)
    #expect(found.count == 1)
    if case .file(let e)? = found.first?.place { #expect(e.first?.offset == UInt64(3000 * 1024)) }
}

@Test func anythingAtAllIsSurvivedInALinuxVolume() throws {
    var m = MadeExt(incompatible: 0x46, compatible: 4)
    m.file(12, 200, content(4, 3000))
    m.folder(20, 101, [(12, "x")])
    m.folder(2, 100, [(20, "home"), (12, "y")])
    journal(&m, [step(1, 7, tag(100, 8)), MadeExt.folder([(2, "."), (2, ".."), (20, "home"), (12, "z")]), step(2, 7)])
    let good = m.finished
    var random = SystemRandomNumberGenerator()
    let places = [1024..<2048, 2048..<2112, MadeExt.at(2)..<MadeExt.at(2) + 160, MadeExt.at(8)..<MadeExt.at(8) + 160, MadeExt.at(12)..<MadeExt.at(12) + 160, 100 * 1024..<100 * 1024 + 64, 101 * 1024..<101 * 1024 + 64, 2000 * 1024..<2004 * 1024]
    for _ in 0..<1500 {
        var b = good
        for _ in 0..<Int.random(in: 1...6, using: &random) { b[places.randomElement(using: &random)!.randomElement(using: &random)!] = [0, 1, 0x7F, 0xFF, UInt8.random(in: 0...255, using: &random)].randomElement(using: &random)! }
        let s = Bytes(b)
        guard let v = LinuxVolume(s, Span(offset: 0, length: s.size)) else { continue }
        let all = Rescue(s, direct: true).collect([LinuxVolume.root], on: v)
        for i in all.items { if case .file(let e) = i.place { #expect(e.allSatisfy { $0.isHole || $0.end <= s.size }) } }
        _ = v.used { false }
    }
}

@Test func aJournalOfAbsurdSizeIsLeftAlone() throws {
    var m = MadeExt(incompatible: 0x46, compatible: 4)
    m.file(12, 200, content(1, 100))
    m.folder(2, 100, [(12, "still here")])
    m.inode(8, mode: 0x8180, size: -1, map: MadeExt.extents([(0, 2000, 64)]))
    let (_, v) = try open(m)
    #expect(names(v) == ["still here"] && v.hasOldState)
}

@Test func aGapInTheJournalIsSaid() throws {
    var m = MadeExt(incompatible: 0x46, compatible: 4)
    m.file(12, 200, content(1, 100))
    m.folder(2, 100, [(12, "old name")])
    func top(_ name: String) -> [UInt8] { MadeExt.folder([(2, "."), (2, ".."), (12, name)]) }
    journal(&m, [step(1, 7, tag(100, 8)), top("first"), step(2, 7), step(1, 8, tag(100, 8)), top("second"), step(2, 8)])
    // The second change can't be read, and then the first one either.
    let cases: [(Int, String)] = [(2004, "first"), (2001, "old name")]
    for (bad, name) in cases {
        let s = Bytes(m.finished)
        s.bad = [bad * 1024..<(bad + 1) * 1024]
        let v = try #require(LinuxVolume(s, Span(offset: 0, length: s.size)))
        #expect(names(v) == [name] && v.hasOldState, "\(name)")
    }
    let (_, v) = try open(m)
    #expect(names(v) == ["second"] && !v.hasOldState)
}

@Test func aFileBeyondTheEndOfAnImageKeepsItsPlaces() throws {
    var m = MadeExt()
    let a = content(1, 1024), b = content(2, 2048), c = content(3, 1024)
    m.put(200, a); m.put(9400, b); m.put(300, c)
    m.inode(12, mode: 0x81A4, size: 4096, map: MadeExt.extents([(0, 200, 1), (1, 9400, 2), (3, 300, 1)]))
    m.inode(13, mode: 0x81A4, size: 2048, map: MadeExt.extents([(0, 9500, 2)]))
    m.folder(2, 100, [(12, "video"), (13, "gone")])
    // The disk was full in the middle of the second piece.
    let s = Bytes(Array(m.finished[..<(9401 * 1024)])), v = try #require(LinuxVolume(s, Span(offset: 0, length: s.size))), r = Rescue(s)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-ext-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let items = r.collect([LinuxVolume.root], on: v).items, result = r.save(items, to: dir)
    #expect(items.map(\.state) == [.incomplete, .incomplete])
    #expect(result.saved.map(\.state) == [.incomplete] && result.failed.map(\.name) == ["gone"])
    let half = Array(b[..<1024]), gap = [UInt8](repeating: 0, count: 1024), all: [UInt8] = joined(a, half, gap, c)
    #expect(try Data(contentsOf: dir.appendingPathComponent("Damaged/video")) == Data(all))
    // That is damage on the card, and no trouble with writing.
    #expect(RescueReport(name: "", items: items, summary: .init(linux: 1, searchedByContent: true), saved: result).exitCode == 4)
    let lost = Rescue.SaveResult(failed: [(item: 1, name: "gone", problem: .nowhere)])
    #expect(RescueReport(name: "", items: [], summary: .init(searchedByContent: true), saved: lost).exitCode == 4)
}

@Test func aFolderWithLinesThatCannotBeReadIsNotWhole() throws {
    var m = MadeExt()
    m.file(12, 200, content(4, 999))
    m.file(70, 9000, content(5, 999))
    m.folder(2, 100, [(12, "a"), (70, "b")])
    let s = Bytes(m.finished), at = MadeExt.at(70)
    s.bad = [at..<at + 256]
    let v = try #require(LinuxVolume(s, Span(offset: 0, length: s.size))), l = v.list(LinuxVolume.root)
    #expect(l.entries.map(\.isDamaged) == [false, true] && l.isCut)
}

@Test func whatIsLeftOfAnOldLinuxVolumeDoesNotPassForACurrentOne() throws {
    var m = MadeExt()
    let gif = joined(Array("GIF89a".utf8), little(1, 2), little(1, 2), [0, 0, 0, 0x2C], little(0, 8), [0, 2, 200], content(1, 200), [0, 0x3B])
    m.folder(2, 100, [])
    m.put(4000, gif)                                                      // the old map calls it used
    var b = m.finished
    b.replaceSubrange(0..<3 * 1024, with: [UInt8](repeating: 0, count: 3 * 1024))
    // Formatted as something else since.
    let others: [(Int, String)] = [(0, "XFSB"), (65_600, "_BHRfS_M"), (4086, "SWAPSPACE2"), (512, "LABELONE")]
    for (at, name) in others {
        let magic = Array(name.utf8)
        var c = b
        c.replaceSubrange(at..<at + magic.count, with: magic)
        #expect(Partitions.find(Bytes(c)).map(\.format) == [.unknown], "\(at)")
    }
    // Nobody can tell whether the spare one is still true, so all of it is searched.
    let r = Rescue(Bytes(b))
    #expect(r.linux.map(\.isFromSpare) == [true] && r.usuallyByContent)
    var found: [RescueItem] = []
    let sum = r.search(byContent: true) { found += $0 }
    #expect(found.count == 1 && sum.isFromSpare && !sum.lostStart)
    #expect(LinuxReport.top(r.linux[0], number: nil, saving: false).contains("spare"))
    let (_, v) = try open(m)
    #expect(!v.isFromSpare)
}
