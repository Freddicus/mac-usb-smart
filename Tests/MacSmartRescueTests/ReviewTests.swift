import Foundation
import Testing
@testable import MacSmartRescue

// Cases that a code review came up with. In most of them, files would have been left out without a word.

private func folder() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}
private func search(_ s: ByteSource, byContent: Bool = true, direct: Bool = false, cancelled: @escaping () -> Bool = { false }) -> (Rescue, [RescueItem], Rescue.Summary) {
    let r = Rescue(s, direct: direct)
    var items: [RescueItem] = []
    let sum = r.search(byContent: byContent, cancelled: cancelled) { items += $0 }
    return (r, items, sum)
}
private let someone = CopyMap.Device(name: "a", kind: "b", key: nil)

// MARK: By content

@Test func anOldPhotoDoesntHideWhatWasWrittenOverIt() {
    var b = [UInt8](repeating: 0, count: 2 << 20)
    let raw = photo(4, type: "public.tiff"), new = photo(5)
    b.replaceSubrange(4096..<4096 + raw.count, with: raw)
    b.replaceSubrange(102_400..<102_400 + new.count, with: new)
    #expect(102_400 + new.count < 4096 + raw.count)
    let (_, items, _) = search(Bytes(b))
    #expect(items.filter { $0.size == UInt64(new.count) }.map(\.state) == [.complete])
    #expect(items.contains { $0.name.hasSuffix(".tif") || $0.name.hasSuffix(".tiff") })
}

@Test func twoFilesWithTheSameStartAreTwo() {
    var b = [UInt8](repeating: 0, count: 4 << 20)
    let one = photo(4, type: "public.tiff")
    var two = one
    for i in 120_000..<121_000 { two[i] ^= 1 }
    for (i, f) in [one, two, one].enumerated() { b.replaceSubrange((i + 1) << 20..<(i + 1) << 20 + f.count, with: f) }
    let (_, items, _) = search(Bytes(b))
    // The third is the first one again.
    #expect(items.count == 2)
}

@Test func aDeletedNameIsntGivenToAnotherFile() {
    var v = MadeFAT(bits: 32)
    let one = photo(1), two = photo(2)
    v.put(v.at(1000), one)
    v.put(v.at(3000), two)
    v.put(v.root, MadeFAT.deleted(MadeFAT.entry("MOVIE.MP4", cluster: 1000, size: 5 << 20)))
    let (_, items, _) = search(Bytes(v.b))
    #expect(!items.contains { $0.name.hasSuffix("MP4") && $0.state == .complete })
    let whole: [Int] = items.filter { $0.unnamed && $0.state == .complete }.map { Int($0.size) }
    #expect(whole.sorted() == [one.count, two.count].sorted())
}

@Test func readDirectlyAFileFoundTwiceIsOneFile() throws {
    var v = MadeFAT(bits: 32)
    let one = photo(1)
    v.store(one, in: Array(1000..<1000 + (one.count + 511) / 512))
    v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("ONE.JPG", cluster: 1000, size: one.count), in: [5])
    v.store(MadeFAT.dots(6, 5), in: [6])
    v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 5))
    for i in 0..<v.data { v.b[i] = 0 }
    let (_, items, sum) = search(Bytes(v.b), direct: true)
    #expect(sum.lostStart && items.map(\.name) == ["ONE.JPG"])
}

@Test func aWrongEndingIsNoDamage() {
    // A PNG that somebody called .jpg, on a volume without its start.
    var v = MadeFAT(bits: 32)
    let one = photo(1, type: "public.png")
    v.store(one, in: Array(1000..<1000 + (one.count + 511) / 512))
    v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("ONE.JPG", cluster: 1000, size: one.count), in: [5])
    v.store(MadeFAT.dots(6, 5), in: [6])
    v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 5))
    for i in 0..<v.data { v.b[i] = 0 }
    let (_, items, _) = search(Bytes(v.b))
    #expect(items.map(\.name) == ["ONE.JPG"] && items.map(\.state) == [.complete])
}

// MARK: Folders

private func names(_ n: Int) -> [UInt8] { (0..<n).flatMap { MadeFAT.entry(String(format: "F%03d.TXT", $0), cluster: 100 + $0, size: 10) } }

@Test func aLiveFolderWinsOverADeletedOneInItsPlace() {
    var v = MadeFAT(bits: 16)
    v.store(MadeFAT.dots(5, 0) + names(20), in: [5, 6])
    for i in 0..<20 { v.set(100 + i, 0xFFFF) }
    v.put(v.root, MadeFAT.deleted(MadeFAT.entry("OLD", folder: true, cluster: 5)) + MadeFAT.entry("NEW", folder: true, cluster: 5))
    #expect(v.files.count == 20 && v.files.allSatisfy { $0.folder == ["NEW"] && !$0.deleted && !$0.guessed })
}

@Test func aFolderIsFollowedUpToABadLink() {
    var v = MadeFAT(bits: 16)
    v.store(MadeFAT.dots(5, 0) + names(60), in: [5, 6, 7, 8])
    v.set(7, 1)
    v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 5))
    #expect(v.files.count == 46)
}

@Test func anExFATFolderIsFollowedUpToABadLink() {
    var v = MadeExFAT()
    let list = (0..<20).flatMap { MadeExFAT.entry("\($0).txt", cluster: 100 + $0, size: 10, onePiece: true) }
    // 10 fit in a cluster, and a bit.
    for (i, c) in [20, 30].enumerated() { v.put(v.at(c), Array(list[(i * 1024)..<min(list.count, (i + 1) * 1024)])) }
    v.set(20, 30); v.set(30, 1)
    v.put(v.at(4), MadeExFAT.entry("DCIM", folder: true, cluster: 20, size: 4096, onePiece: false))
    #expect(v.files.count > 15)
}

@Test func aDeletedFileIsntGivenAnothersPlace() {
    // Its number has lost its upper half: 66,000 became 464, where another photo starts.
    let old = photo(1), new = photo(2)
    var v = MadeFAT(bits: 32)
    v.put(v.at(66_000), old)
    v.store(new, in: Array(464..<464 + (new.count + 511) / 512))
    v.put(v.root, MadeFAT.deleted(MadeFAT.entry("OLD.JPG", cluster: 464, size: old.count)) + MadeFAT.entry("NEW.JPG", cluster: 464, size: new.count))
    #expect(v.files.first { $0.deleted }?.extents.first?.offset == UInt64(v.at(66_000)))
    // Both are deleted: the one near its folder it is.
    v = MadeFAT(bits: 32)
    v.put(v.at(66_000), old)
    v.put(v.at(464), new)
    v.store(MadeFAT.dots(65_900, 0) + MadeFAT.deleted(MadeFAT.entry("OLD.JPG", cluster: 464, size: old.count)), in: [65_900])
    v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 65_900))
    #expect(v.files.first?.extents.first?.offset == UInt64(v.at(66_000)))
}

@Test func aPartitionThatCantBeCountedIsLeftOut() {
    // From sector 0 to the last one a number can name.
    var b = [UInt8](repeating: 0, count: 64 * 512)
    func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
    put(512, Array("EFI PART".utf8))
    put(512 + 72, little(2, 8) + little(4, 4) + little(128, 4))
    put(1024, [UInt8](repeating: 1, count: 32) + little(0, 8) + [UInt8](repeating: 0xFF, count: 8))
    #expect(Partitions.find(Bytes(b)).allSatisfy { $0.span.end <= UInt64(b.count) })
}

// MARK: Films

private func box(_ name: String, _ body: [UInt8]...) -> [UInt8] {
    let b = body.flatMap { $0 }
    return Wire.number(UInt64(b.count + 8), bytes: 4) + Array(name.utf8) + b
}
private func number(_ v: Int, _ n: Int = 4) -> [UInt8] { Wire.number(UInt64(v), bytes: n) }

/// `lengths`: how many bytes the length of each unit has. `open`: the size of the last box is left out.
private func film(lengths: Int = 4, open: Bool = false, extra: String? = nil) -> [UInt8] {
    let samples: [[UInt8]] = (0..<8).map { i in
        let unit: [UInt8] = [0x41] + content(i, 299)
        return number(unit.count, lengths) + unit
    }
    let config = box("avcC", [1, 0x42, 0, 30, UInt8(0xFC | lengths - 1), 0xE0, 0])
    let avc1 = box("avc1", [UInt8](repeating: 0, count: 78), config)
    let sizes = joined(number(0), number(0), number(samples.count), samples.flatMap { number($0.count) })
    func moov(_ at: Int) -> [UInt8] {
        let table = box("stbl", box("stsd", number(0), number(1), avc1), box("stsz", sizes), box("stsc", number(0), number(1), number(1), number(samples.count), number(1)),
                        box("stco", number(0), number(1), number(at)))
        return box("moov", box("trak", box("mdia", box("minf", table))))
    }
    let start = box("ftyp", Array("isom".utf8), number(0)) + (extra.map { box($0, number(0, 24)) } ?? []), at = start.count + moov(0).count + 8
    var data = box("mdat", samples.flatMap { $0 })
    if open { data.replaceSubrange(0..<4, with: [0, 0, 0, 0]) }
    return start + moov(at) + data
}

@Test func filmsWithShortLengthsAreWholeToo() {
    for n in [2, 4] { #expect(FileCheck.check(Bytes(film(lengths: n)), .mp4).verdict == .whole, "\(n) bytes") }
    var bad = film(lengths: 2)
    bad[bad.count - 302] = 9
    #expect(FileCheck.check(Bytes(bad), .mp4).verdict == .broken)
}

@Test func aFilmWithoutASizeDoesntTakeAllTheRest() {
    let f = film(open: true), p = photo(6)
    #expect(FileCheck.check(Bytes(f), .mp4, length: UInt64(f.count)) == .init(verdict: .whole, length: UInt64(f.count), date: nil))
    var b = [UInt8](repeating: 0, count: 1 << 20)
    b.replaceSubrange(4096..<4096 + f.count, with: f)
    b.replaceSubrange(500 * 512..<500 * 512 + p.count, with: p)
    let (_, items, _) = search(Bytes(b))
    let sizes: [Int] = items.map { Int($0.size) }
    #expect(sizes == [f.count, p.count] && items.allSatisfy { $0.state == .complete })
}

@Test func aHEICWithoutASizeEndsWhereItsLastPartDoes() {
    // Two parts, 700 and 300 bytes long, the second one counted from a base.
    func start(_ at: Int) -> [UInt8] {
        let one: [UInt8] = joined(number(1, 2), number(0, 2), number(0), number(1, 2), number(at), number(700))
        let two: [UInt8] = joined(number(2, 2), number(0, 2), number(at), number(1, 2), number(700), number(300))
        let iloc = box("iloc", number(0), [0x44, 0x40], number(2, 2), one, two)
        return box("ftyp", Array("heic".utf8), number(0)) + box("meta", number(0), iloc)
    }
    let at = start(0).count + 8
    let file: [UInt8] = start(at) + number(0) + Array("mdat".utf8) + content(1, 1000)
    var b = [UInt8](repeating: 0, count: 1 << 20)
    b.replaceSubrange(4096..<4096 + file.count, with: file)
    let (_, items, _) = search(Bytes(b))
    #expect(items.map { Int($0.size) } == [file.count] && items.map(\.state) == [.notChecked])
}

// MARK: Stopping

@Test func aClipThatWasBeingReadIsntCalledComplete() {
    let t0: UInt64 = 1_800_000_000_000
    var c = MadeCamera()
    func unit(_ first: UInt8, _ n: Int) -> [UInt8] { [0, 0, UInt8(n >> 8), UInt8(n & 255), first] + content(n, n - 1) }
    c.entry(0, kind: 1, start: t0, end: t0 + 660)
    c.fill(0, (0..<10).map { MadeCamera.chunk("h264", time: t0 + UInt64($0) * 66, $0 == 0 ? unit(0x67, 12) + unit(0x68, 5) + unit(0x65, 300) : unit(0x41, 200)) })
    var calls = 0
    let (_, items, sum) = search(PretendDevice(c.bytes), cancelled: { calls += 1; return calls > 5 })
    #expect(items.isEmpty && sum.unfinished)
}

@Test func stoppingGivesUpNothing() {
    // The app ends a read that hangs by hanging up, which looks like a device that went away.
    final class HangsUp: ByteSource {
        var stopped = false
        let size: UInt64 = 8 << 20
        func read(_ offset: UInt64, _ length: Int) -> Reading { stopped = true; return .gone }
    }
    let s = HangsUp(), place: Range<UInt64> = 1 << 20..<2 << 20
    var map = CopyMap(device: someone, size: s.size)
    map.done.insert(0..<s.size)
    map.done.remove(place)
    map.vanished.insert(place)
    map.frontier = s.size
    #expect(Copier.run(from: s, map: &map, tryingAgain: true, write: { _, _ in .ok }, cancelled: { s.stopped }) == .stopped)
    #expect(map.unreadable.isEmpty && map.vanished == SpanSet(place))
}

@Test func afterStoppingAReadThatHangsItGoesOnElsewhere() {
    let MB: UInt64 = 1 << 20, d = PretendDevice(size: 8 << 20)
    d.fatal = [2 * MB..<2 * MB + 512]
    var map = CopyMap(device: someone, size: d.size)
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }, cancelled: { d.isGone }) == .stopped)
    d.replug()
    d.forgetReads()
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }, cancelled: { d.isGone }) == .stopped)
    // All the rest came first.
    #expect(d.reads.first?.offset == 3 * MB && map.done.total == 7 * MB && map.unreadable.isEmpty)
}

@Test func aPlaceInADeadAreaThatMakesItDisappearIsRememberedToo() {
    let MB: UInt64 = 1 << 20, d = PretendDevice(size: Int(64 * MB))
    d.bad = [8 * MB..<40 * MB]
    d.fatal = [22 * MB + 512..<22 * MB + 1024]
    var map = CopyMap(device: someone, size: d.size)
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }) == .gone)
    #expect(map.vanished == SpanSet(22 * MB..<23 * MB))
}

// MARK: The copy

@Test func notesThatCantBeReadArentIgnored() throws {
    let d = try folder(), file = d.appendingPathComponent("a.img")
    defer { try? FileManager.default.removeItem(at: d) }
    try DeviceCopy.create(at: file, device: someone, size: 1 << 20).close()
    chmod(file.path + ".macsmart", 0)
    #expect(throws: DeviceCopy.Problem.self) { try DeviceCopy.open(file) }
}

@Test func aReadThatHangsHoldsUpNothingElse() throws {
    final class Slow: ByteSource {
        let size: UInt64 = 8 << 20, go = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        func read(_ offset: UInt64, _ length: Int) -> Reading {
            if offset >= 4 << 20 { started.signal(); go.wait() }
            return .data([UInt8](repeating: 7, count: length))
        }
    }
    let d = try folder(), slow = Slow()
    defer { try? FileManager.default.removeItem(at: d) }
    let copy = try DeviceCopy.create(at: d.appendingPathComponent("a.img"), device: someone, size: slow.size, live: slow)
    #expect(copy.read(0, 512) == .data([UInt8](repeating: 7, count: 512)))
    let ended = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
    Thread.detachNewThread { _ = copy.read(5 << 20, 512); ended.signal() }
    slow.started.wait()
    Thread.detachNewThread { _ = copy.map; _ = copy.read(0, 512); asked.signal() }
    #expect(asked.wait(timeout: .now() + 2) == .success)
    slow.go.signal()
    #expect(ended.wait(timeout: .now() + 2) == .success && copy.map.done.contains(5 << 20..<(5 << 20) + 512))
}

@Test func aCopyKeepsToItsLimitWhenItIsOpenedAgain() throws {
    let d = try folder(), file = d.appendingPathComponent("a.img"), device = PretendDevice(size: 4 << 20)
    defer { try? FileManager.default.removeItem(at: d) }
    try DeviceCopy.create(at: file, device: someone, size: device.size).close()
    let copy = try DeviceCopy.open(file, live: device, limit: 1 << 20)
    for i in 0..<4 { _ = copy.read(UInt64(i) << 20, 1 << 20) }
    #expect(copy.map.done.total == 1 << 20)
}

// MARK: Saving

@Test func aRecordingThatWasSavedInPartIsNotDone() throws {
    let t0: UInt64 = 1_800_000_000_000, d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    var c = MadeCamera()
    func unit(_ first: UInt8, _ n: Int) -> [UInt8] { [0, 0, UInt8(n >> 8), UInt8(n & 255), first] + content(n, n - 1) }
    c.entry(0, kind: 1, start: t0, end: t0 + 60_000)
    // A pause makes two clips.
    c.fill(0, [0, 66, 8000, 8066].map { MadeCamera.chunk("h264", time: t0 + $0, $0 % 8000 == 0 ? unit(0x67, 12) + unit(0x68, 5) + unit(0x65, 300) : unit(0x41, 200)) })
    let (r, items, sum) = search(PretendDevice(c.bytes), byContent: false, direct: true)
    let first = r.save(items, to: d)
    #expect(items.count == 1 && first.saved.count == 2 && first.cut == 1)
    // Stopped once the first one is there.
    let to = d.appendingPathComponent("second")
    try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
    let out = r.save(items, to: to, cancelled: { (try? FileManager.default.contentsOfDirectory(atPath: to.path))?.contains { $0.hasSuffix(".mp4") } == true })
    #expect(out.saved.count == 1 && out.ended?.item == items[0].id && out.ended?.problem == .stopped)
    // It comes again with the rest, and is counted then.
    #expect(out.cut == 0)
    let json = RescueReport(name: "x", items: items, summary: sum, saved: out).renderJSON()
    #expect(json.contains("\"state\" : \"not read yet\"") && !json.contains("\"state\" : \"complete\""))
}

@Test func theListIsInOrder() {
    func item(_ id: Int, _ folder: [String], _ name: String) -> RescueItem { RescueItem(id: id, kind: .other, name: name, folder: folder, date: nil, size: 1, state: .notChecked, place: .file([])) }
    let items = [item(1, ["b"], "a10"), item(2, ["b"], "a9"), item(3, ["a"], "z")]
    let text = RescueReport(name: "x", items: items, summary: .init(searchedByContent: true)).render(list: true)
    let at = ["a/z", "b/a9", "b/a10"].compactMap { text.range(of: $0)?.lowerBound }
    #expect(at.count == 3 && at == at.sorted())
}

// MARK: The second review

/// A volume in a partition that starts at sector 2048.
private func partitioned(_ volume: [UInt8]) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 2048 * 512) + volume
    b.replaceSubrange(446..<462, with: [0, 0, 0, 0, 12, 0, 0, 0] + little(2048, 4) + little(volume.count / 512, 4))
    b.replaceSubrange(510..<512, with: [0x55, 0xAA])
    return b
}

@Test func whatIsLeftOfAnEarlierFormatDoesntHideAPartition() {
    var v = MadeFAT(bits: 32)
    v.store(content(1, 100), in: [10])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 10, size: 100))
    let clean = partitioned(v.b), offset: UInt64 = 2048 * 512
    // The spare boot sector of a volume that once had the whole device, the marks of a camera's card, and those of a Mac's disk.
    let leftovers: [[(Int, [UInt8])]] = [[(6 * 512, Array(v.b[0..<512]))], [(512, Array("toob".utf8)), (1024, Array("rots".utf8))], [(1024, Array("H+".utf8))]]
    for l in leftovers {
        var b = clean
        for (at, x) in l { b.replaceSubrange(at..<at + x.count, with: x) }
        #expect(Partitions.find(Bytes(b)).map(\.span.offset) == [offset])
        let (_, items, _) = search(Bytes(b), byContent: false)
        #expect(items.map(\.name) == ["ONE.TXT"])
    }
    // Partitioned, but not formatted yet: what was there before can still be read.
    var b = v.b
    b.replaceSubrange(0..<512, with: clean[0..<512])
    #expect(Partitions.find(Bytes(b)) == [FoundVolume(span: Span(offset: 0, length: UInt64(b.count)), format: .fat)])
}

@Test func aSearchThatLostItsDeviceIsNeverFinished() {
    // It goes away in the folder with the photos.
    var v = MadeFAT(bits: 16)
    v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("TWO.TXT", cluster: 110, size: 10), in: [5])
    v.store(content(1, 10), in: [100])
    v.put(v.root, MadeFAT.entry("ONE.TXT", cluster: 100, size: 10) + MadeFAT.entry("DCIM", folder: true, cluster: 5))
    let d = PretendDevice(v.b)
    d.fatal = [UInt64(v.at(5))..<UInt64(v.at(5)) + 512]
    let (_, _, first) = search(d, byContent: false, direct: true)
    #expect(first.unfinished && !first.searchedByContent)
    // Or while a file that was found by its contents is looked at.
    final class Leaves: ByteSource {
        let b: [UInt8], place: Range<UInt64>
        var isGone = false
        init(_ b: [UInt8], _ place: Range<UInt64>) { self.b = b; self.place = place }
        var size: UInt64 { UInt64(b.count) }
        func read(_ offset: UInt64, _ length: Int) -> Reading {
            if length < 1 << 20, place.contains(offset) { isGone = true }
            return isGone ? .gone : .data(Array(b[Int(offset)..<Int(offset) + length]))
        }
    }
    let p = photo(1)
    var b = [UInt8](repeating: 0, count: 2 << 20)
    b.replaceSubrange(102_400..<102_400 + p.count, with: p)
    let (_, _, second) = search(Leaves(b, 102_400..<102_400 + UInt64(p.count)), direct: true)
    #expect(second.unfinished && !second.searchedByContent)
}

@Test func boxesThatNobodyKnowsAreSkipped() {
    let p = film(extra: "prft"), u = film(extra: "abcd")
    #expect(FileCheck.check(Bytes(p), .mp4) == .init(verdict: .whole, length: UInt64(p.count), date: nil))
    #expect(FileCheck.check(Bytes(p), .mp4, length: UInt64(p.count)).verdict == .whole)
    #expect(FileCheck.check(Bytes(u), .mp4, length: UInt64(u.count)).verdict == .whole)
    // What comes after a film that was found by its contents isn't part of it.
    let after = film() + box("abcd", number(0, 24))
    #expect(FileCheck.check(Bytes(after), .mp4).length == UInt64(film().count))
    // Nor is what fills a file up to its size.
    let filled = film() + [UInt8](repeating: 0, count: 64)
    #expect(FileCheck.check(Bytes(filled), .mp4, length: UInt64(filled.count)).verdict == .whole)
}

@Test func aZIPThatWasWrittenAsAStreamIsFoundByItsContents() throws {
    for text in [content(1, 5000), [UInt8]()] {
        let p = Process(), into = Pipe(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.arguments = ["-q", "-", "-"]
        p.standardInput = into
        p.standardOutput = out
        try p.run()
        into.fileHandleForWriting.write(Data(text))
        try into.fileHandleForWriting.close()
        let z = Array(out.fileHandleForReading.readDataToEndOfFile())
        p.waitUntilExit()
        #expect(z.count > 100)
        #expect(FileCheck.check(Bytes(z + content(2, 3000)), .zip) == .init(verdict: .whole, length: UInt64(z.count), date: nil))
    }
}

/// One stored entry whose sizes are in the ZIP64 field, in front and in the list.
@Test func aZIPWithLongSizesIsFoundToo() {
    let data = content(3, 700), crc = Int(CRC32.of(data)), name = Array("a.bin".utf8), none = [UInt8](repeating: 0xFF, count: 4)
    let sizes = little(1, 2) + little(16, 2) + little(700, 8) + little(700, 8)
    let head = joined([0x50, 0x4B, 3, 4], little(45, 2), little(0, 8), little(crc, 4), none, none, little(5, 2), little(20, 2))
    let front = joined(head, name, sizes, data)
    let line = joined([0x50, 0x4B, 1, 2], little(45, 2), little(45, 2), little(0, 8), little(crc, 4), none, none, little(5, 2), little(20, 2))
    let list = joined(line, little(0, 14), name, sizes)
    let end = joined([0x50, 0x4B, 5, 6], little(0, 4), little(1, 2), little(1, 2), little(list.count, 4), little(front.count, 4), little(0, 2))
    let z = front + list + end
    let r = FileCheck.check(Bytes(z + content(2, 3000)), .zip)
    #expect(r == .init(verdict: .whole, length: UInt64(z.count), date: nil))
    // Its list is fine, but what it lists isn't.
    for at in [2, front.count - 100] {
        var bad = z
        bad[at] ^= 0x55
        #expect(FileCheck.check(Bytes(bad), .zip, length: UInt64(z.count)).verdict == .broken, "\(at)")
    }
    // Numbers that make no sense, and none at all.
    var far = z
    far.replaceSubrange(front.count + line.count + 14 + 5 + 4..<front.count + line.count + 14 + 5 + 20, with: [UInt8](repeating: 0xFF, count: 16))
    #expect(FileCheck.check(Bytes(far), .zip, length: UInt64(z.count)).verdict == .broken)
    far[front.count + line.count + 14 + 5] = 2
    #expect(FileCheck.check(Bytes(far), .zip, length: UInt64(z.count)).verdict == .unknown)
}

@Test func whatWasNeverWrittenToAFileIsZeros() throws {
    var v = MadeExFAT()
    let old = content(1, 3072), d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    v.put(v.at(10), old)
    for c in [20, 21, 22] { v.put(v.at(c), Array(old[((c - 20) * 1024)..<((c - 19) * 1024)])) }
    v.set(20, 21); v.set(21, 22); v.set(22, -1)
    v.put(v.at(4), MadeExFAT.entry("one.bin", cluster: 10, size: 3000, valid: 1000, onePiece: true) + MadeExFAT.entry("two.bin", cluster: 20, size: 3000, valid: 1500, onePiece: false)
        + MadeExFAT.entry("none.bin", cluster: 30, size: 2000, valid: 0, onePiece: true))
    func right(_ valid: Int, _ size: Int) -> [UInt8] { Array(old[0..<valid]) + [UInt8](repeating: 0, count: size - valid) }
    let expected = ["one.bin": right(1000, 3000), "two.bin": right(1500, 3000), "none.bin": right(0, 2000)]
    for direct in [false, true] {
        let (r, items, _) = search(Bytes(v.b), byContent: false, direct: direct)
        #expect(items.count == 3)
        let to = d.appendingPathComponent("\(direct)")
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        let out = r.save(items, to: to)
        #expect(out.failed.isEmpty && out.saved.allSatisfy { $0.state == .notChecked })
        for i in items {
            #expect(Array(try Data(contentsOf: to.appendingPathComponent(i.name))) == expected[i.name], "\(i.name)")
            let look = d.appendingPathComponent("look \(direct)")
            try FileManager.default.createDirectory(at: look, withIntermediateDirectories: true)
            #expect(Array(try Data(contentsOf: r.preview(i, in: look, sketch: false))) == expected[i.name], "\(i.name)")
        }
    }
}

@Test(arguments: [12, 16]) func onOldVolumesTheUpperHalfOfTheNumberMeansSomethingElse(bits: Int) {
    var v = MadeFAT(bits: bits)
    let one = content(1, 700)
    v.store(one, in: [100, 101])
    v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("ONE.TXT", cluster: 7 << 16 | 100, size: 700), in: [5])
    v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 3 << 16 | 5))
    #expect(v.files.map { $0.folder + [$0.name] } == [["DCIM", "ONE.TXT"]])
    #expect(v.files.allSatisfy { !$0.cut && !$0.guessed } && v.files.first?.extents == [Span(offset: UInt64(v.at(100)), length: 700)])
}
