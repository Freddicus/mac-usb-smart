import Foundation
import Testing
@testable import MacSmartRescue

private func folder() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d.resolvingSymlinksInPath()
}
private func tree(_ d: URL) -> [String] {
    (FileManager.default.enumerator(atPath: d.path)?.allObjects as? [String] ?? []).filter { !((try? FileManager.default.attributesOfItem(atPath: d.appendingPathComponent($0).path)[.type] as? FileAttributeType) == .typeDirectory) }.sorted()
}
private func search(_ s: ByteSource, byContent: Bool = true, direct: Bool = false) -> (Rescue, [RescueItem], Rescue.Summary) {
    let r = Rescue(s, direct: direct)
    var items: [RescueItem] = []
    let sum = r.search(byContent: byContent) { items += $0 }
    return (r, items, sum)
}
private func run(_ start: Int, _ bytes: Int) -> [Int] { Array(start..<start + (bytes + 511) / 512) }

/// A FAT32 volume with one of everything.
private struct Mixed {
    var v = MadeFAT(bits: 32)
    let good = photo(1), pieces = photo(2), nameless = photo(3), erased = photo(4), text = content(1, 2000)
    init() {
        v.store(good, in: run(1000, good.count))
        // In two pieces, with something else between them.
        let n = run(0, pieces.count).count
        v.store(pieces, in: Array(3000..<3000 + n / 2) + Array(4000..<4000 + n - n / 2))
        v.put(v.at(6000), nameless)
        v.put(v.at(8000), erased)
        v.store(text, in: run(9000, text.count))
        v.store(MadeFAT.dots(5, 0) + MadeFAT.entry("GOOD.JPG", cluster: 1000, size: good.count) + MadeFAT.entry("PIECES.JPG", cluster: 3000, size: pieces.count)
            + MadeFAT.deleted(MadeFAT.long("erased.jpg", "ERASED.JPG", cluster: 8000, size: erased.count)) + MadeFAT.entry("NOTES.TXT", cluster: 9000, size: text.count), in: [5])
        v.store(MadeFAT.dots(6, 5), in: [6])
        v.put(v.root, MadeFAT.entry("DCIM", folder: true, cluster: 5))
    }
}

@Test func everythingOnAVolumeIsFoundOnce() {
    let m = Mixed()
    let (_, items, sum) = search(Bytes(m.v.b))
    #expect(sum.volumes.map(\.format) == [.fat] && sum.searchedByContent && !sum.unfinished && !sum.lostStart && sum.unread == 0)
    let states = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.state) })
    #expect(states == ["GOOD.JPG": .complete, "PIECES.JPG": .complete, "erased.jpg": .complete, "NOTES.TXT": .notChecked, "2016-08-20 14.03.12.jpg": .complete])
    #expect(items.filter(\.deleted).map(\.name) == ["erased.jpg"] && items.filter(\.unnamed).count == 1)
    #expect(Set(items.map(\.id)).count == items.count)
    #expect(items.first { $0.name == "GOOD.JPG" }?.folder == ["DCIM"])
}

@Test func withoutItsStartNothingIsCalledCompleteThatIsnt() {
    var m = Mixed()
    for i in 0..<m.v.data { m.v.b[i] = 0 }
    let (_, items, sum) = search(Bytes(m.v.b))
    #expect(sum.lostStart)
    // The one in two pieces can't be put together again without the table.
    #expect(items.first { $0.name == "PIECES.JPG" }?.state == .damaged)
    #expect(items.first { $0.name == "GOOD.JPG" }?.state == .complete)
    #expect(items.first { $0.name == "erased.jpg" }?.state == .complete)
    #expect(items.filter { $0.unnamed && $0.state == .complete }.count == 1)
}

@Test func fileAcrossAHoleIsIncomplete() throws {
    let m = Mixed(), d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    // The copy misses 64 KiB in the middle of the first photo.
    let device = PretendDevice(m.v.b), hole = UInt64(m.v.at(1000)) / 65536 * 65536
    device.bad = [hole..<hole + 65536]
    let copy = try DeviceCopy.create(at: d.appendingPathComponent("a.img"), device: .init(name: "a", kind: "b", key: nil), size: device.size)
    #expect(copy.fill(from: device) == .finished)
    let (r, items, sum) = search(copy)
    let hit = items.filter { i in if case .file(let e) = i.place { return e.contains { $0.range.overlaps(hole..<hole + 65536) } }; return false }
    #expect(!hit.isEmpty && hit.allSatisfy { $0.state == .incomplete } && sum.unread == 65536)
    #expect(items.first { $0.name == "erased.jpg" }?.state == .complete)
    let out = r.save(hit, to: d.appendingPathComponent(""))
    #expect(out.saved.allSatisfy { $0.state == .incomplete && $0.url.path.contains("/Damaged/") })
}

@Test func savingKeepsFoldersAndReplacesNothing() throws {
    let m = Mixed(), d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let (r, items, _) = search(Bytes(m.v.b))
    #expect(r.save(items, to: d).ended == nil)
    #expect(tree(d) == ["DCIM/GOOD.JPG", "DCIM/NOTES.TXT", "DCIM/PIECES.JPG", "DCIM/erased.jpg", "Without a Name/2016-08-20 14.03.12.jpg"])
    #expect(try Data(contentsOf: d.appendingPathComponent("DCIM/PIECES.JPG")) == Data(m.pieces))
    #expect(try Data(contentsOf: d.appendingPathComponent("Without a Name/2016-08-20 14.03.12.jpg")) == Data(m.nameless))
    let made = try FileManager.default.attributesOfItem(atPath: d.appendingPathComponent("DCIM/GOOD.JPG").path)[.modificationDate] as? Date
    #expect(made == items.first { $0.name == "GOOD.JPG" }?.date)
    // Again: the first ones stay as they are.
    try Data("mine".utf8).write(to: d.appendingPathComponent("DCIM/GOOD.JPG"))
    let again = r.save(items.filter { $0.name == "GOOD.JPG" }, to: d)
    #expect(again.saved.map(\.url.lastPathComponent) == ["GOOD 2.JPG"])
    #expect(try Data(contentsOf: d.appendingPathComponent("DCIM/GOOD.JPG")) == Data("mine".utf8))
}

@Test func hostileNamesStayInside() throws {
    let d = try folder(), target = d.appendingPathComponent("target")
    defer { try? FileManager.default.removeItem(at: d) }
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let source = Bytes(content(1, 4096)), r = Rescue(source)
    // A link in the way must not be followed.
    try FileManager.default.createSymbolicLink(at: target.appendingPathComponent("link"), withDestinationURL: d)
    let names = ["../../x.txt", "a/b.txt", "", "..", ".", "nul\u{0}l.txt", "c:\\d.txt", String(repeating: "ü", count: 400) + ".jpeg", "new\nline", " "]
    var items: [RescueItem] = []
    for (i, n) in names.enumerated() {
        for path in [[], ["..", ".."], ["link"], ["/etc"], [n, n]] {
            items.append(RescueItem(id: i, kind: .other, name: n, folder: path, date: nil, size: 100, state: .notChecked, place: .file([Span(offset: 0, length: 100)])))
        }
    }
    let out = r.save(items, to: target)
    #expect(out.saved.count == items.count && out.failed.isEmpty)
    #expect(out.saved.allSatisfy { $0.url.standardizedFileURL.path.hasPrefix(target.standardizedFileURL.path + "/") && $0.url.lastPathComponent.precomposedStringWithCanonicalMapping.utf8.count <= 210 })
    #expect(try FileManager.default.contentsOfDirectory(atPath: d.path) == ["target"])
    #expect(Rescue.clean(String(repeating: "ü", count: 400) + ".jpeg").hasSuffix("ü.jpeg"))
}

@Test func aSaveThatFailsNamesTheFile() throws {
    let d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let r = Rescue(Bytes(content(1, 4096)))
    let item = RescueItem(id: 1, kind: .other, name: "a.txt", folder: [], date: nil, size: 100, state: .notChecked, place: .file([Span(offset: 0, length: 100)]))
    let out = r.save([item], to: d.appendingPathComponent("not there"))
    #expect(out.saved.isEmpty && out.failed.map(\.name) == ["a.txt"])
    let stopped = r.save([item], to: d, cancelled: { true })
    #expect(stopped.ended?.problem == .stopped && stopped.ended?.name == "a.txt" && tree(d).isEmpty)
}

@Test func straightFromTheDeviceNothingIsReadTwice() throws {
    let m = Mixed(), d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let device = PretendDevice(m.v.b)
    let cache = try DeviceCopy.create(at: d.appendingPathComponent("a.img"), device: .init(name: "a", kind: "b", key: nil), size: device.size, live: device)
    let (r, items, sum) = search(cache, byContent: false, direct: true)
    #expect(items.map(\.name).sorted() == ["GOOD.JPG", "NOTES.TXT", "PIECES.JPG", "erased.jpg"] && items.allSatisfy { $0.state == .notRead })
    #expect(!sum.searchedByContent && !sum.unfinished)
    let out = r.save(items, to: d.appendingPathComponent(""))
    let states = Dictionary(uniqueKeysWithValues: out.saved.map { s in (s.url.lastPathComponent, s.state) })
    #expect(states == ["GOOD.JPG": .complete, "PIECES.JPG": .complete, "erased.jpg": .complete, "NOTES.TXT": .notChecked])
    var seen = SpanSet()
    for x in device.reads {
        let range = x.offset..<x.offset + UInt64(x.length)
        #expect(!seen.overlaps(range), "read twice at \(x.offset)")
        seen.insert(range)
    }
    // It isn't much, either: far less than all of it.
    #expect(seen.total < device.size / 4)
}

@Test func aDeviceThatGoesEndsTheSaving() throws {
    let m = Mixed(), d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    let device = PretendDevice(m.v.b), at = UInt64(m.v.at(4000)) / 65536 * 65536
    let cache = try DeviceCopy.create(at: d.appendingPathComponent("a.img"), device: .init(name: "a", kind: "b", key: nil), size: device.size, live: device)
    let (r, items, _) = search(cache, byContent: false, direct: true)
    device.fatal = [at..<at + 65536]
    let out = r.save(items, to: d.appendingPathComponent("")) 
    #expect(out.ended?.problem == .gone && out.ended?.name == "PIECES.JPG")
    #expect(!tree(d).contains { $0.hasSuffix("partial") })
}

@Test func aCameraCard() throws {
    let t0: UInt64 = 1_800_000_000_000, d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    var c = MadeCamera()
    func unit(_ first: UInt8, _ n: Int) -> [UInt8] { [0, 0, UInt8(n >> 8), UInt8(n & 255), first] + content(n, n - 1) }
    for (slot, kind) in [(0, UInt8(1)), (1, 2)] {
        let t = t0 + UInt64(slot) * 60_000
        c.entry(slot, kind: kind, start: t, end: t + 9000)
        // A pause of more than two seconds makes two clips.
        c.fill(slot, [0, 66, 132, 8000, 8066].map { MadeCamera.chunk("h264", time: t + $0, ($0 % 8000 == 0 ? unit(0x67, 12) + unit(0x68, 5) + unit(0x65, 300) : unit(0x41, 200))) })
    }
    let copied = search(PretendDevice(c.bytes))
    #expect(copied.2.volumes.map(\.format) == [.camera])
    #expect(copied.1.map(\.state) == [.complete, .complete, .complete, .complete] && copied.1.map(\.lowResolution) == [false, false, true, true])
    // Straight from the card only the index is read, so there is one item for each slot.
    let direct = search(PretendDevice(c.bytes), byContent: false, direct: true)
    #expect(direct.1.map(\.state) == [.notRead, .notRead] && direct.1.map(\.seconds) == [9, 9])
    let out = direct.0.save(direct.1, to: d)
    #expect(out.saved.count == 4 && out.saved.allSatisfy { $0.state == .complete } && out.failed.isEmpty)
    #expect(tree(d).filter { $0.hasPrefix("Low Resolution/") }.count == 2 && tree(d).count == 4)
}

@Test func theSearchSurvivesAnything() {
    var seed: UInt64 = 99
    func random() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
    let m = Mixed(), end = m.v.at(9100)
    for _ in 0..<6 {
        var b = Array(m.v.b[0..<end])
        for _ in 0..<400 { b[random() % b.count] = UInt8(random() & 255) }
        for _ in 0..<40 { b[m.v.at(2) + random() % 2560] = UInt8(random() & 255) }
        let (_, items, _) = search(Bytes(b))
        // Whatever is called complete must be one of the photos as they were, or hold together by itself.
        for i in items where i.state == .complete && i.kind == .photo {
            if case .file(let e) = i.place { #expect({ if case .whole = JPEGCheck.check(e.flatMap { b[Int($0.offset)..<Int($0.end)] }) { return true }; return false }()) }
        }
    }
}

@Test func recordingsThatTheIndexListsButAreGoneAreMentioned() throws {
    // As on a card that holds less than it claims: the index is fine, and what came later is empty.
    let t0: UInt64 = 1_800_000_000_000, d = try folder()
    defer { try? FileManager.default.removeItem(at: d) }
    var c = MadeCamera()
    func unit(_ first: UInt8, _ n: Int) -> [UInt8] { [0, 0, UInt8(n >> 8), UInt8(n & 255), first] + content(n, n - 1) }
    func frames(_ t: UInt64, _ at: [UInt64]) -> [[UInt8]] { at.map { MadeCamera.chunk("h264", time: t + $0, $0 == 0 ? unit(0x67, 12) + unit(0x68, 5) + unit(0x65, 300) : unit(0x41, 200)) } }
    c.entry(0, kind: 1, start: t0, end: t0 + 132)
    c.fill(0, frames(t0, [0, 66, 132]))
    c.entry(1, kind: 1, start: t0 + 10_000, end: t0 + 60_000)                    // stops after a second
    c.fill(1, frames(t0 + 10_000, [0, 500, 1000]))
    c.entry(2, kind: 1, start: t0 + 70_000, end: t0 + 90_000)                    // empty
    c.entry(3, kind: 1, start: 0, end: 0)                                        // empty, and never had a time
    let (r, items, sum) = search(PretendDevice(c.bytes))
    #expect(items.count == 2 && items.allSatisfy { $0.state == .complete })
    #expect(sum.emptyRecordings == [Date(timeIntervalSince1970: 1_800_000_070)] && sum.cutRecordings == 1)
    let report = RescueReport(name: "x", items: items, summary: sum)
    #expect(report.hasDamage && report.exitCode == 4 && report.render(list: false).contains("1 more recording"))
    _ = r
    // A copy that was stopped early says that part of it is missing, not that the card is empty there.
    let copy = try DeviceCopy.create(at: d.appendingPathComponent("a.img"), device: .init(name: "a", kind: "b", key: nil), size: UInt64(c.bytes.count))
    let place = UInt64(4 * MadeCamera.slotSize)
    let short = PretendDevice(c.bytes)
    short.bad = [place..<place + UInt64(MadeCamera.slotSize)]
    _ = copy.fill(from: short)
    let partial = search(copy)
    #expect(partial.2.emptyRecordings.isEmpty && partial.2.unread > 0)
    try FileManager.default.removeItem(at: d.appendingPathComponent("a.img"))
    try FileManager.default.removeItem(at: d.appendingPathComponent("a.img.macsmart"))
    // Straight from the card it shows when they are saved.
    let direct = search(PretendDevice(c.bytes), byContent: false, direct: true)
    let out = direct.0.save(direct.1, to: d)
    #expect(out.saved.count == 2 && out.failed.map(\.problem) == [.nothingThere, .nothingThere])
    #expect(RescueReport(name: "x", items: direct.1, summary: direct.2, saved: out).exitCode == 4)
}

@Test func theReportSaysWhatIsMissing() {
    let good = RescueItem(id: 1, kind: .photo, name: "a\u{1B}[31m.jpg", folder: ["x"], date: nil, size: 1000, state: .complete, place: .file([]))
    var bad = good
    bad.id = 2; bad.state = .damaged
    var sum = Rescue.Summary(volumes: [FoundVolume(span: Span(offset: 0, length: 9), format: .fat)], searchedByContent: true)
    func report(_ i: [RescueItem], _ s: Rescue.Summary, _ saved: Rescue.SaveResult? = nil) -> RescueReport { RescueReport(name: "card", items: i, summary: s, saved: saved) }
    #expect(report([good], sum).exitCode == 0 && report([good, bad], sum).exitCode == 4 && report([], sum).exitCode == 0)
    #expect(report([], sum).render(list: true).contains("No files were found.\n"))
    // A name can't send codes to the terminal.
    #expect(!report([good], sum).render(list: true).contains("\u{1B}"))
    sum.unread = 512
    #expect(report([good], sum).exitCode == 4 && report([], sum).render(list: true).contains("Don't erase it"))
    sum = Rescue.Summary(searchedByContent: false)
    #expect(report([], sum).exitCode == 5 && report([], sum).render(list: true).contains("Don't erase it"))
    sum = Rescue.Summary(searchedByContent: true, unfinished: true)
    #expect(report([good], sum).exitCode == 5)
    sum = Rescue.Summary(searchedByContent: true)
    #expect(report([good], sum, .init(ended: (1, "a", .stopped))).exitCode == 130)
    #expect(report([good], sum, .init(ended: (1, "a", .diskFull))).exitCode == 5)
    #expect(report([good], sum, .init(failed: [(1, "a", .tooLarge)])).exitCode == 1)
    // What was found out while saving counts.
    var unknown = good
    unknown.state = .notRead
    let saved = Rescue.SaveResult(saved: [.init(item: 1, url: URL(fileURLWithPath: "/x/a.jpg"), state: .damaged)])
    #expect(report([unknown], sum, saved).exitCode == 4 && report([unknown], sum, saved).renderJSON().contains("\"state\" : \"damaged\""))
    sum.volumes = [FoundVolume(span: Span(offset: 0, length: 9), format: .bitLocker)]
    #expect(report([], sum).render(list: true).contains("encrypted"))
}
