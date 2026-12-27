import AppCore
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue
import Testing
@testable import macsmartApp

// A rescue from the click to the files, with a stand-in for the helper and the card.

/// A card's bytes. Reading certain places makes it fail or disappear.
private final class Card: ByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: [UInt8]
    private var fatal: Range<UInt64>?, bad: Range<UInt64>?, gone = false, slow = false
    private(set) var reads: [Range<UInt64>] = []
    init(_ b: [UInt8]) { bytes = b }
    var size: UInt64 { UInt64(bytes.count) }
    func set(fatal: Range<UInt64>? = nil, bad: Range<UInt64>? = nil, slow: Bool = false) { lock.withLock { self.fatal = fatal; self.bad = bad; self.slow = slow } }
    func replug() { lock.withLock { gone = false } }
    var count: Int { lock.withLock { reads.count } }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        // Two seconds for all of it: time enough to stop it, even on a busy Mac.
        for _ in 0..<25 where lock.withLock({ slow }) { Thread.sleep(forTimeInterval: 0.01) }
        return lock.withLock {
            let r = offset..<offset + UInt64(length)
            reads.append(r)
            if let f = fatal, f.overlaps(r) { gone = true }
            if gone { return .gone }
            if let b = bad, b.overlaps(r) { return .unreadable }
            return .data(Array(bytes[Int(offset)..<Int(offset) + length]))
        }
    }

    /// Text files without a file system would not be found, so these are PNG pictures: a start, chunks and an end.
    static func picture(_ seed: UInt8) -> [UInt8] {
        func chunk(_ type: String, _ d: [UInt8]) -> [UInt8] {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in Array(type.utf8) + d { crc ^= UInt32(b); for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 } }
            crc = ~crc
            func be(_ v: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) } }
            return be(UInt32(d.count)) + Array(type.utf8) + d + be(crc)
        }
        return [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + chunk("IHDR", [0, 0, 0, 8, 0, 0, 0, 8, 8, 0, 0, 0, 0])
            + chunk("IDAT", (0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 31) &+ seed }) + chunk("IEND", [])
    }
    /// 8 MiB, with a picture in each.
    static func full() -> Card {
        var b = [UInt8](repeating: 0, count: 8 << 20)
        for i in 0..<8 { let p = picture(UInt8(i)); b.replaceSubrange((i << 20) + 4096..<(i << 20) + 4096 + p.count, with: p) }
        return Card(b)
    }
    /// The same pictures, in a FAT16 volume whose clusters are single sectors.
    static func withNames() -> Card {
        var b = [UInt8](repeating: 0, count: 8 << 20)
        func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
        func number(_ at: Int, _ v: Int) { b[at] = UInt8(v & 255); b[at + 1] = UInt8(v >> 8) }
        put(0, [0xEB, 0x3C, 0x90])
        // Sectors of 512 bytes, one before the table, one table, 512 lines in the root folder, 16,384 sectors, 64 for the table.
        for (at, v) in [(11, 512), (14, 1), (17, 512), (19, 16384), (22, 64)] as [(Int, Int)] { number(at, v) }
        b[13] = 1; b[16] = 1; b[21] = 0xF8
        put(510, [0x55, 0xAA])
        put(512, [0xF8, 0xFF, 0xFF, 0xFF])
        for i in 0..<8 {
            let p: [UInt8] = picture(UInt8(i))
            let first: Int = start(i), last: Int = first + (p.count + 511) / 512 - 1
            put((97 + first - 2) * 512, p)
            for c in first..<last { number(512 + c * 2, c + 1) }
            number(512 + last * 2, 0xFFFF)
            let line: Int = 65 * 512 + i * 32
            put(line, Array("IMG_000\(i)PNG ".utf8))
            number(line + 26, first)
            number(line + 28, p.count)
        }
        return Card(b)
    }
    static func start(_ i: Int) -> Int { 2 + i * 2000 }
    /// Where the picture's bytes are.
    static func place(_ i: Int) -> Range<UInt64> { let at = UInt64((97 + start(i) - 2) * 512); return at..<at + 3000 }
}

@MainActor private final class Bench: DeviceSource, DriveReader {
    let card: Card
    var state = HelperState.ready
    var reply: LinkReply?
    var links = 0, open = 0
    var requests: [UInt16] = []
    var present = true, serial: UInt32? = 77, mounted = false, number = 5
    var changed: (@MainActor () -> Void)?
    /// A stick beside the card, as disk 60.
    var stick: Card?
    var linkStops = 0
    let folder: URL
    let defaults: MemoryDefaults
    var model: AppModel!

    init(_ card: Card = .full()) {
        self.card = card
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-bench-\(UUID().uuidString)")
        defaults = MemoryDefaults()
        let store = ReportStore(directory: folder.appendingPathComponent("Reports"))
        model = AppModel(devices: self, reader: self, store: store, preferences: Preferences(defaults: defaults), usualStore: store)
        model.mountTime = 0
        model.copiesFolder = folder.appendingPathComponent("Copies")
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func groups() -> [DriveGroup] {
        let b = stick.map { AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "STICK-4711", locationID: 6, disks: [DiskInfo(bsdName: "disk60", content: "", isWhole: true, isVirtual: false, sizeBytes: $0.size)], kind: .flashDrive) }
        let a = AdapterInfo(product: "SD card slot", vendorID: 0, productID: 0, serial: "", locationID: 0, disks: [
            DiskInfo(bsdName: "disk\(number)", content: "", isWhole: true, isVirtual: false, sizeBytes: card.size),
            DiskInfo(bsdName: "disk\(number)s1", content: "", isWhole: false, isVirtual: false),
        ], kind: .builtInCard, card: CardInfo(makerID: 3, product: "X", type: "SDHC", made: nil, serial: serial, speedClass: nil, speedMode: nil, locked: false))
        return DriveList.groups(adapters: (present ? [a] : []) + (b.map { [$0] } ?? []), mounted: mounted ? ["disk\(number)s1": MountedVolume(name: "V", path: "/Volumes/V")] : [:])
    }
    func watch(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    func mount(_ disk: String) async -> UInt32? { nil }
    func unmount(_ disk: String) async -> UInt32? { nil }
    func install() async throws {}
    func remove() async throws {}
    func openApprovalSettings() {}
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply { HelperReply(outcome: .stopped) }
    func stop() {}
    func stopLinking() { linkStops += 1 }
    func link(disk: UInt16) async -> LinkReply {
        requests.append(disk)
        if let reply { return reply }
        links += 1
        open += 1
        #expect(open == 1, "the helper does one thing at a time")
        let count = Counter { [weak self] in DispatchQueue.main.async { self?.open -= 1 } }
        return .open(DeviceLink(source: disk == 60 ? stick! : card) { count.once() })
    }

    func replug(as n: Int) { present = false; changed?(); card.replug(); number = n; present = true; changed?() }
    func until(_ what: () -> Bool, _ line: Int = #line) async {
        for _ in 0..<800 where !what() { try? await Task.sleep(nanoseconds: 10_000_000) }
        if !what() { Issue.record("timed out, line \(line)") }
    }
    var rescue: RescueModel { model.rescues.last! }
    var showsRescue: Bool { model.rescues.last.map { model.selection == .rescue($0.id) } ?? false }
    var stickDrive: DriveInfo { model.drives.first { $0.disk == "disk60" }! }
    /// An image of another card, that macsmart didn't make.
    func image(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard case .data(let bytes) = Card.full().read(0, 8 << 20) else { throw CocoaError(.fileReadUnknown) }
        try Data(bytes).write(to: url)
        return url
    }
    func begin(copy: Bool, _ drive: DriveInfo? = nil) {
        model.startRescue(drive ?? model.drives.first { $0.disk != "disk60" }!)
        rescue.wantsCopy = copy
        rescue.start()
    }
    func target() throws -> URL {
        let u = folder.appendingPathComponent("Rescued-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}
/// Like the real link, it can be closed more than once.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var body: (() -> Void)?
    init(_ b: @escaping () -> Void) { body = b }
    func once() { let b: (() -> Void)? = lock.withLock { defer { body = nil }; return body }; b?() }
}
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}
private func files(_ u: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []).sorted() }

@MainActor @Test func onlyWhatIsNotMountedCanBeRescued() async {
    let b = Bench()
    #expect(b.model.canRescue(b.model.drives[0]))
    b.mounted = true
    b.model.refresh()
    #expect(!b.model.canRescue(b.model.drives[0]))
    // What was just plugged in may only need a moment.
    b.present = false; b.model.refresh()
    b.model.mountTime = 60
    b.mounted = false; b.present = true; b.model.refresh()
    #expect(!b.model.canRescue(b.model.drives[0]))
}

@MainActor @Test func aCopyIsMadeAndSearchedAndItsFilesAreSaved() async throws {
    let b = Bench()
    b.begin(copy: true)
    #expect(b.showsRescue && b.model.isBusy)
    await b.until { b.rescue.summary != nil }
    #expect(b.requests == [5] && b.rescue.items.count == 8 && b.rescue.items.allSatisfy { $0.state == .complete })
    #expect(b.rescue.summary?.unread == 0 && b.rescue.phase == .gallery)
    // The device is free again as soon as the copy is there.
    await b.until { b.open == 0 }
    #expect(!b.model.isBusy)
    let reads = b.card.count
    let to = try b.target()
    b.rescue.selected = Set(b.rescue.visible.prefix(3).map(\.id))
    b.rescue.save(b.rescue.selection, to: to)
    await b.until { b.rescue.saved != nil }
    #expect(b.rescue.saved?.result.saved.count == 3 && b.card.count == reads)
    #expect(files(to.appendingPathComponent("Without a Name")).count == 3)
    // The copy stays until the user has no use for it.
    let copy = try #require(b.rescue.copy)
    #expect(b.model.copies.all().map(\.url.path) == [copy.path] && b.model.copies.all()[0].map.isComplete)
    await b.model.closeRescue(b.rescue)
    #expect(b.model.rescues.isEmpty && b.model.selection == .drive(b.model.drives[0].id) && FileManager.default.fileExists(atPath: copy.path))
    var gone: [String] = []
    try b.model.copies.discard(copy) { gone.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) }
    #expect(gone == [copy.lastPathComponent, copy.lastPathComponent + ".macsmart"] && b.model.copies.all().isEmpty)
}

@MainActor @Test func aCardThatDisappearsIsGoneOnWithWhenItIsBack() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    #expect(b.rescue.map?.done.total == 3 << 20)
    // It is still listed, but trying at once would only fail again.
    b.changed?()
    #expect(b.rescue.phase == .paused(.gone) && b.links == 1)
    b.card.set()
    b.replug(as: 9)
    await b.until { b.rescue.summary != nil }
    // The place where it dropped out is left alone until the user wants it.
    #expect(b.requests == [5, 9] && b.rescue.items.count == 7 && b.rescue.summary?.unread == 1 << 20)
    #expect(RescueText.notices(b.rescue.situation!).first?.action == .tryAgain)
    b.rescue.tryAgain(with: try #require(b.rescue.candidate).drive)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary?.unread == 0 && b.rescue.items.count == 8 }
    // Nothing that was read before was read again.
    #expect(b.card.reads.filter { $0.lowerBound < 3 << 20 }.count == 3)
}

@MainActor @Test func withoutASerialNumberTheUserDecides() async {
    let b = Bench()
    b.serial = nil
    b.model.refresh()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    b.card.set()
    b.replug(as: 9)
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(b.links == 1 && b.rescue.candidate?.isCertain == false)
    // Meanwhile, there is what we have.
    b.rescue.showFiles()
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 3 && b.rescue.summary?.unread == 5 << 20)
    let s = b.rescue.situation!
    #expect(RescueText.notices(s).first?.action == .goOn)
    b.rescue.goOn(with: b.rescue.candidate!.drive)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil && b.rescue.items.count == 7 }
    #expect(b.rescue.map?.isSettled == true)
}

@MainActor @Test func anotherCardIsNotTakenForTheSame() async {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    b.card.set()
    b.serial = 78
    b.replug(as: 9)
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(b.links == 1 && b.rescue.candidate == nil && b.rescue.phase == .paused(.gone))
}

@MainActor @Test func aStoppedCopyIsKeptAndGoneOnWithLater() async throws {
    let b = Bench()
    b.card.set(slow: true)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .copying && b.card.count > 1 }
    b.rescue.stop()
    await b.until { b.rescue.phase == .paused(.stopped) }
    await b.model.closeRescue(b.rescue)
    await b.until { b.open == 0 }
    b.card.set()
    let first = b.card.reads.filter { $0.lowerBound == 0 }.count
    b.model.startRescue(b.model.drives[0])
    let earlier = try #require(b.rescue.earlier.first)
    #expect(!earlier.map.isComplete)
    b.rescue.goOn(with: b.model.drives[0], copy: earlier)
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && b.card.reads.filter { $0.lowerBound == 0 }.count == first)
    #expect(b.model.copies.all().count == 1)
}

@MainActor @Test func readDirectlyNothingIsCopiedAndACopyCanStillBeMade() async throws {
    let b = Bench()
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    // There's no file system on it, so without a search there is nothing to show, and it says so.
    #expect(b.rescue.items.isEmpty && b.open == 1 && b.model.isBusy)
    let s = b.rescue.situation!
    #expect(RescueText.nothing(s).title == "No files so far" && RescueText.notices(s).contains { $0.action == .searchAll })
    b.rescue.searchEverything()
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && b.model.copies.all().isEmpty)
    let reads = b.card.count
    let place = b.folder.appendingPathComponent("Elsewhere")
    b.rescue.makeCopy(in: place)
    await b.until { b.rescue.phase == .gallery && !b.rescue.isDirect && b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && files(place).count == 2)
    // All of it had been read by then.
    #expect(b.card.count == reads)
    await b.until { b.open == 0 }
}

@MainActor @Test func aCardThatDisappearsWhileItIsReadDirectlyIsWaitedFor() async throws {
    let b = Bench()
    b.card.set(fatal: (5 << 20)..<(6 << 20))
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    b.rescue.searchEverything()
    await b.until { b.rescue.isLost && b.rescue.summary != nil }
    #expect(b.rescue.summary?.unfinished == true && RescueText.notices(b.rescue.situation!).first?.title == "The memory card stopped responding")
    b.card.set()
    b.replug(as: 6)
    await b.until { !b.rescue.isLost && b.rescue.summary?.unfinished == false }
    #expect(b.rescue.items.count == 8)
}

@MainActor @Test func theRestCanBeSavedWhenTheCardIsBack() async throws {
    let b = Bench(.withNames())
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && b.rescue.items.allSatisfy { $0.state == .notRead })
    b.card.set(fatal: Card.place(3))
    let to = try b.target()
    b.rescue.save(b.rescue.items, to: to)
    await b.until { b.rescue.saved != nil && b.rescue.isLost }
    let left = try #require(b.rescue.saved?.left)
    #expect(left.map(\.name) == (3..<8).map { "IMG_000\($0).PNG" })
    b.card.set()
    b.replug(as: 6)
    await b.until { !b.rescue.isLost && b.rescue.phase == .gallery }
    // It remembers what it didn't get to.
    #expect(b.rescue.saved?.left.map(\.id) == left.map(\.id))
    b.rescue.save(left, to: to)
    await b.until { b.rescue.saved?.result.ended == nil && b.rescue.saved != nil }
    #expect(files(to).count == 8 && b.rescue.items.allSatisfy { $0.state == .complete })
}

@MainActor @Test func stopWorksWhileACopyIsStillBeingPrepared() async throws {
    let b = Bench()
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    let reads = b.card.count
    b.rescue.makeCopy(in: b.folder.appendingPathComponent("Elsewhere"))
    #expect(b.rescue.phase == .connecting)
    b.rescue.stop()
    await b.until { b.rescue.phase == .paused(.stopped) }
    await b.until { b.open == 0 }
    #expect(b.card.count == reads && !b.model.isBusy && !b.rescue.stopping)
    // And from there it goes on.
    b.rescue.goOn(with: try #require(b.rescue.candidate).drive)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8)
}

@MainActor @Test func aCopyOfWhatWasReadCanBeMadeAfterTheCardIsGone() async throws {
    let b = Bench()
    b.card.set(fatal: (5 << 20)..<(6 << 20))
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    b.rescue.searchEverything()
    await b.until { b.rescue.isLost && b.rescue.summary != nil }
    b.rescue.makeCopy(in: b.folder.appendingPathComponent("Elsewhere"))
    await b.until { b.rescue.phase == .paused(.gone) }
    // Nothing holds the helper any more, and the pictures can be shown.
    #expect(!b.model.isBusy && !b.rescue.isLost)
}

@MainActor @Test func aReplugWhileTheCopyIsMadeCounts() async throws {
    let b = Bench()
    b.card.set(fatal: (5 << 20)..<(6 << 20))
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    b.rescue.searchEverything()
    await b.until { b.rescue.isLost && b.rescue.summary != nil }
    b.card.set()
    b.present = false; b.changed?()
    #expect(b.rescue.wasAway)
    b.rescue.makeCopy(in: b.folder.appendingPathComponent("Elsewhere"))
    #expect(b.rescue.phase == .connecting)
    // Back before the copy's file is in its place.
    b.card.replug(); b.number = 6; b.present = true; b.changed?()
    await b.until { b.rescue.phase == .gallery && !b.rescue.isDirect && b.rescue.summary?.unfinished == false }
    #expect(b.links == 2 && b.rescue.items.count == 8)
}

@MainActor @Test func aRefusalLeadsBackToTheChoice() async {
    let b = Bench()
    b.reply = .denied
    b.begin(copy: true)
    await b.until { b.rescue.blocked == .privacy }
    #expect(b.rescue.phase == .choosing && !b.model.isBusy)
    b.reply = .failed("could not open disk5")
    b.rescue.dismissBlocked()
    b.rescue.start()
    await b.until { b.rescue.trouble != nil }
    #expect(b.rescue.trouble?.text == "Could not open disk5" && b.rescue.phase == .choosing)
    b.reply = nil
    b.state = .needsApproval
    b.rescue.start()
    await b.until { b.rescue.blocked == .approval }
    // Another card has that number by now.
    b.state = .ready
    b.rescue.dismissBlocked()
    b.serial = 80
    b.rescue.start()
    await b.until { b.rescue.trouble?.title == "That didn’t work" }
    await b.until { b.open == 0 }
    #expect(b.model.copies.all().isEmpty)
}

@MainActor @Test func anImageCanBeOpenedWithoutADevice() async throws {
    let b = Bench()
    b.present = false
    b.model.refresh()
    let image = b.folder.appendingPathComponent("card.img")
    try FileManager.default.createDirectory(at: b.folder, withIntermediateDirectories: true)
    guard case .data(let all) = Card.full().read(0, 8 << 20) else { return }
    try Data(all).write(to: image)
    b.model.rescue(from: image)
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && !b.rescue.isOurCopy && b.links == 0)
    // Somebody else's file is never thrown away.
    #expect(throws: (any Error).self) { try b.model.copies.discard(image) { _ in Issue.record("must not be touched") } }
    #expect(files(b.folder) == ["card.img"])
}

@MainActor @Test func aPictureIsMadeOutsideOfTheApp() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    let url = try await RescuePreviews(Rescue(DeviceCopy.open(b.rescue.copy!)), folder: b.target()).file(of: b.rescue.items[0])
    #expect(try Data(contentsOf: url) == Data(Card.picture(0)))
}

@Test func emptyIsOnlySaidOfWhatWasSearchedToTheEnd() {
    var sum = Rescue.Summary(searchedByContent: true)
    func s(_ change: (inout RescueText.Situation) -> Void = { _ in }) -> RescueText.Situation { var s = RescueText.Situation(noun: "memory card", summary: sum, isEmpty: true); change(&s); return s }
    #expect(RescueText.nothing(s()).title == "No files found" && RescueText.notices(s()).isEmpty)
    for change in [{ (s: inout RescueText.Situation) in s.isLost = true }, { $0.summary.unread = 512 }, { $0.summary.unfinished = true }, { $0.summary.searchedByContent = false }, { $0.summary.emptyRecordings = [Date()] }] {
        #expect(RescueText.nothing(s(change)).text.contains("don’t erase it"))
        #expect(RescueText.notices(s(change)).first?.isWarning == true)
    }
    sum.unread = 4 << 20
    #expect(RescueText.notices(s { $0.canGoOn = true }).first?.action == .goOn)
    #expect(RescueText.notices(s { $0.isDirect = true }).first?.action == .makeCopy)
}

@Test func aCopyGetsANameOfItsOwn() throws {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: d) }
    let day = Date(timeIntervalSince1970: 1_800_000_000)
    let one = RescueCopies.newURL(in: d, name: "../USB: Stick", size: "8 GB", date: day)
    #expect(one.deletingLastPathComponent().path == d.path && one.lastPathComponent.hasSuffix(" 8 GB, 2027-01-15.img"))
    try Data().write(to: one)
    #expect(RescueCopies.newURL(in: d, name: "../USB: Stick", size: "8 GB", date: day).lastPathComponent.hasSuffix("2027-01-15 2.img"))
    #expect(RescueCopies.fits(10, free: 5_000_000_010) && !RescueCopies.fits(11, free: 5_000_000_010) && !RescueCopies.fits(1, free: nil))
}

@MainActor @Test func aCardThatKeepsDroppingOutIsGivenARestAndTriedAgainOnRequest() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(7 << 20))
    b.begin(copy: true)
    for n in 1...3 as ClosedRange<UInt64> {
        await b.until { b.rescue.phase == .paused(.gone) && b.links == n }
        let advice = RescueText.keepsDroppingOut(b.rescue.map, noun: "memory card")
        #expect((advice != nil) == (n == 3))
        if n == 3 { #expect(advice?.text.contains("3 times between 37% and 87%") == true) }
        b.replug(as: Int(8 + n))
    }
    // After the third replug nothing is left but that area, and it isn't touched by itself.
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    #expect(b.rescue.items.count == 4 && b.rescue.summary?.unread == 4 << 20 && b.rescue.map?.isSettled == true)
    #expect(RescueText.notices(b.rescue.situation!).first?.action == .tryAgain)
    let before = b.card.count
    b.card.set()
    b.rescue.tryAgain(with: try #require(b.rescue.candidate).drive)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil && b.rescue.items.count == 8 }
    #expect(b.rescue.map?.isComplete == true)
    #expect(b.card.reads[before...].allSatisfy { $0.lowerBound >= 3 << 20 && $0.upperBound <= 7 << 20 })
}

@MainActor @Test func aSettledCopyIsUsedWithoutTheCard() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    b.replug(as: 9)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    await b.model.closeRescue(b.rescue)
    await b.until { b.open == 0 }
    b.model.startRescue(b.model.drives[0])
    let earlier = try #require(b.rescue.earlier.first), links = b.links
    #expect(earlier.map.isSettled && !earlier.map.isComplete)
    b.rescue.use(earlier)
    await b.until { b.rescue.summary != nil }
    #expect(b.links == links && b.rescue.items.count == 7)
}

@MainActor @Test func anImageCanBeDroppedOnTheWindow() async throws {
    let b = Bench(), image = b.folder.appendingPathComponent("brought along.img")
    try FileManager.default.createDirectory(at: b.folder, withIntermediateDirectories: true)
    let card = Card.full()
    guard case .data(let bytes) = card.read(0, Int(card.size)) else { return }
    try Data(bytes).write(to: image)
    #expect(!b.model.take(dropped: []))
    #expect(!b.model.take(dropped: [URL(string: "https://example.com/card.img")!]))
    #expect(b.model.rescues.isEmpty)
    #expect(b.model.take(dropped: [image]))
    await b.until { b.model.rescues.last?.summary != nil }
    #expect(b.rescue.items.count == 8 && b.rescue.copy == image && !b.rescue.isOurCopy && b.showsRescue)
}

@Test func aRetryIsOnlyOfferedWhereItDroppedOut() {
    // Plain bad places: nothing dropped out, and nothing is left to try.
    var s = RescueText.Situation(noun: "flash drive", summary: Rescue.Summary(searchedByContent: true))
    s.summary.unread = 65536
    let plain = RescueText.notices(s).first
    #expect(plain?.text.contains("dropped out") == false && plain?.action == nil)
    s.canTryAgain = true; s.canGoOn = true
    #expect(RescueText.notices(s).first?.action == .tryAgain)
}

@MainActor @Test func whileTryingAgainTheAdviceSaysWhatItCosts() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    b.replug(as: 9)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    b.rescue.tryAgain(with: try #require(b.rescue.candidate).drive)
    await b.until { b.rescue.phase == .paused(.gone) }
    #expect(b.rescue.tryingAgain)
    let advice = RescueText.keepsDroppingOut(b.rescue.map, noun: "memory card", tryingAgain: true)
    #expect(advice?.title == "The memory card dropped out again" && advice?.next.contains("another replug") == true && advice?.next.contains("skips more") == false)
    b.rescue.showFiles()
    #expect(!b.rescue.tryingAgain)
}

@MainActor @Test func theCardsOwnRescueIsShownAgain() async throws {
    let b = Bench()
    // Directly, it holds the helper all the time.
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    let open = b.rescue, drive = b.model.drives[0]
    #expect(b.model.openRescue(of: drive) === open)
    b.model.selection = .drive(drive.id)
    b.model.startRescue(drive)
    #expect(b.rescue === open && b.showsRescue)
    // Another card in the same slot isn't this one.
    b.serial = 78
    b.replug(as: 9)
    #expect(b.model.openRescue(of: b.model.drives[0]) == nil)
}

@MainActor @Test func aCopyBelongsToTheCardItWasMadeFrom() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    let copy = b.rescue.copy!
    await b.model.closeRescue(b.rescue)
    b.model.rescue(from: copy)
    await b.until { b.rescue.summary != nil }
    #expect(b.model.openRescue(of: b.model.drives[0]) === b.rescue)
}

@MainActor @Test func severalRescuesCanBeOpen() async throws {
    let b = Bench(), image = try b.image("another stick.img"), junk = b.folder.appendingPathComponent("junk.zip")
    try Data([0x50, 0x4B, 3, 4] + [UInt8](repeating: 0, count: 600)).write(to: junk)
    var complaints = 0
    b.model.complain = { _, _ in complaints += 1 }
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    let card = b.rescue, drive = b.model.drives[0]
    // A stray file changes nothing.
    b.model.rescue(from: junk)
    #expect(complaints == 1 && b.model.rescues.count == 1 && b.model.selection == .rescue(card.id))
    b.model.rescue(from: image)
    await b.until { b.rescue !== card && b.rescue.summary != nil }
    let other = b.rescue
    #expect(!card.isClosed && card.hasDevice && b.model.reading == card.id && b.showsRescue && b.model.selectedRescue === other)
    // The image has no notes about where it is from, so it is not the card's.
    #expect(b.model.openRescue(of: drive) === card)
    // The same file again, also under another name for it, is the same rescue.
    let link = b.folder.appendingPathComponent("link.img")
    try FileManager.default.linkItem(at: image, to: link)
    b.model.selection = .drive(drive.id)
    b.model.rescue(from: link)
    #expect(b.model.rescues.count == 2 && b.model.selection == .rescue(other.id))
    // Closing one leaves the other, and its line to the helper, alone.
    await b.model.closeRescue(other)
    #expect(other.isClosed && b.model.rescues.count == 1 && b.model.rescues[0] === card && card.hasDevice && b.linkStops == 0)
    #expect(b.model.selection == .rescue(card.id))
    await b.model.closeRescues()
    #expect(b.model.rescues.isEmpty && !b.model.isBusy)
}

@MainActor @Test func severalImagesCanBeDroppedAtOnce() async throws {
    let b = Bench(), images = try [b.image("a.img"), b.image("b.img")]
    #expect(b.model.take(dropped: images))
    await b.until { b.model.rescues.count == 2 && b.model.rescues.allSatisfy { $0.summary != nil } }
    #expect(b.model.rescues.map { $0.copy?.lastPathComponent } == ["a.img", "b.img"])
}

@MainActor @Test func onlyOneDeviceIsReadAtATime() async throws {
    let b = Bench()
    b.stick = .full()
    b.model.refresh()
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    let card = b.rescue
    // The choice is there, but it can't begin.
    b.begin(copy: true, b.stickDrive)
    let stick = b.rescue
    #expect(b.model.rescues.count == 2 && stick.phase == .choosing && stick.trouble != nil && b.requests == [5] && b.model.reading == card.id)
    // Another choice takes the place of one that wasn't started.
    b.model.startRescue(b.stickDrive)
    #expect(b.model.rescues.count == 2 && b.rescue !== stick)
    await b.model.closeRescue(card)
    await b.until { b.open == 0 }
    b.rescue.wantsCopy = true
    b.rescue.start()
    await b.until { b.rescue.summary != nil }
    #expect(b.requests == [5, 60] && b.rescue.items.count == 8)
}

@MainActor @Test func aRescueThatWaitsForItsCardWaitsForTheHelperToo() async throws {
    let b = Bench()
    b.stick = .full()
    b.model.refresh()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    let card = b.rescue
    b.stick!.set(slow: true)
    b.begin(copy: true, b.stickDrive)
    await b.until { b.rescue.phase == .copying }
    let stick = b.rescue
    // It's back, but the stick is being read.
    b.replug(as: 9)
    #expect(card.phase == .paused(.gone) && b.requests == [5, 60] && card.trouble == nil)
    // It goes on by itself as soon as the stick is copied.
    b.stick!.set()
    await b.until { card.phase == .gallery && card.summary != nil }
    #expect(b.requests == [5, 60, 9] && card.items.count == 7 && !stick.isClosed && stick.items.count == 8)
}

@MainActor @Test func aCopyIsNeverOpenTwice() async throws {
    let b = Bench()
    // Without a number, only the user can tell whether it's the same card.
    b.serial = nil
    b.model.refresh()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    let copy = b.rescue.copy!, drive = b.model.drives[0]
    await b.model.closeRescue(b.rescue)
    b.model.startRescue(drive)
    let earlier = try #require(b.rescue.earlier.first)
    // Not offered any more once it's open.
    b.model.rescue(from: copy)
    b.model.startRescue(drive)
    let choice = b.rescue
    #expect(b.model.rescues.count == 2 && choice.phase == .choosing && choice.earlier.isEmpty)
    choice.use(earlier)
    choice.goOn(with: drive, copy: earlier)
    #expect(choice.phase == .choosing && b.requests == [5])
}

@MainActor @Test func aNotificationLeadsToItsOwnRescue() async throws {
    let b = Bench(), first = try b.image("a.img"), second = try b.image("b.img")
    b.model.rescue(from: first)
    let a = b.rescue
    b.model.rescue(from: second)
    b.model.show(Subject(drive: nil, rescue: a.id))
    #expect(b.model.selection == .rescue(a.id))
    await b.model.closeRescue(a)
    let now = b.model.selection
    b.model.show(Subject(drive: nil, rescue: a.id))
    #expect(b.model.selection == now)
}

@MainActor @Test func aCopysNotesAreNoImage() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    let copy = b.rescue.copy!, notes = DeviceCopy.mapURL(for: copy)
    await b.model.closeRescue(b.rescue)
    // Both selected in Finder, in either order.
    #expect(b.model.take(dropped: [copy, notes]) && b.model.take(dropped: [notes, copy]))
    await b.until { b.model.rescues.last?.summary != nil }
    #expect(b.model.rescues.count == 1 && b.rescue.copy?.path == copy.path && b.rescue.items.count == 8)
    #expect(throws: DeviceCopy.Problem.self) { try DeviceCopy.open(notes) }
}

@MainActor @Test func stoppingOneRescueLeavesAnothersConnectionAlone() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    b.rescue.searchEverything()
    await b.until { b.rescue.isLost && b.rescue.summary != nil }
    // Turning it into a copy connects to nothing.
    b.rescue.makeCopy(in: b.folder.appendingPathComponent("Elsewhere"))
    #expect(b.rescue.phase == .connecting)
    b.rescue.stop()
    await b.until { b.rescue.phase != .connecting }
    #expect(b.linkStops == 0)
}

@MainActor @Test func quittingStartsNothing() async throws {
    let b = Bench()
    b.stick = .full()
    b.model.refresh()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    let waiting = b.rescue
    b.stick!.set(slow: true)
    b.begin(copy: true, b.stickDrive)
    await b.until { b.rescue.phase == .copying }
    let copying = b.rescue
    b.replug(as: 9)
    #expect(waiting.phase == .paused(.gone))
    // In the order that gives the waiting one its chance.
    b.model.isQuitting = true
    await b.model.closeRescue(copying)
    await b.until { b.open == 0 }
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(waiting.phase == .paused(.gone) && b.requests == [5, 60])
    await b.model.closeRescues()
    #expect(b.model.rescues.isEmpty)
}

@MainActor @Test func startingOverCanKeepTheOldRescueOpen() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    await b.until { b.open == 0 }
    let old = b.rescue, drive = b.model.drives[0], copy = old.copy!
    b.model.selection = .drive(drive.id)
    await b.model.startOver(drive, keepingOpen: true)
    let new = b.rescue
    #expect(b.model.rescues.count == 2 && new !== old && new.phase == .choosing && b.showsRescue && !old.isClosed)
    // Its copy is taken, so it isn't offered.
    #expect(new.earlier.isEmpty)
    new.wantsCopy = true
    new.start()
    await b.until { new.summary != nil }
    #expect(b.requests == [5, 5] && new.items.count == 8 && new.copy != copy && old.items.count == 8)
    // From now on, the card's page leads to the new one.
    #expect(b.model.openRescue(of: drive) === new)
}

@MainActor @Test func startingOverCanCloseTheOldRescue() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    await b.until { b.open == 0 }
    let old = b.rescue, copy = old.copy!
    await b.model.startOver(b.model.drives[0], keepingOpen: false)
    #expect(old.isClosed && b.model.rescues.count == 1 && b.rescue !== old && b.rescue.phase == .choosing && b.showsRescue)
    // Nothing is thrown away: the new one may turn out worse.
    #expect(FileManager.default.fileExists(atPath: copy.path) && b.rescue.earlier.map(\.url.path) == [copy.path])
}

@MainActor @Test func aDirectRescueCanNotStayOpenBesideANewOne() async throws {
    let b = Bench(.withNames())
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    let old = b.rescue
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    #expect(old.isClosed && b.model.rescues.count == 1 && b.model.reading == nil && b.rescue.phase == .choosing)
    await b.until { b.open == 0 }
    b.rescue.wantsCopy = false
    b.rescue.start()
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue.items.count == 8 && b.requests == [5, 5])
}

@MainActor @Test func startingOverCutsNothingOff() async throws {
    let b = Bench()
    b.card.set(slow: true)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .copying }
    let old = b.rescue
    await b.model.startOver(b.model.drives[0], keepingOpen: false)
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    #expect(!old.isClosed && old.phase == .copying && b.model.rescues.count == 1)
    b.card.set()
    await b.until { old.summary != nil }
}

@MainActor @Test func theOldRescueDoesNotTakeTheCardFromTheNewOne() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    let old = b.rescue
    b.card.replug()
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    let new = b.rescue
    new.wantsCopy = true
    new.start()
    await b.until { new.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    // Both wait for it. Only the new one goes on by itself.
    b.replug(as: 9)
    await b.until { new.phase == .gallery && new.summary != nil }
    await b.until { b.open == 0 }
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(old.phase == .paused(.gone) && b.requests == [5, 5, 9])
    // It still can, if the user wants it to.
    old.goOn(with: try #require(old.candidate).drive)
    await b.until { old.phase == .gallery && old.summary != nil }
    #expect(old.items.count == 7)
}

@MainActor @Test func aCardThatCanNotBeToldApartNeedsAYes() async throws {
    let b = Bench()
    b.serial = nil
    b.model.refresh()
    b.card.set(slow: true)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .copying }
    b.rescue.stop()
    await b.until { b.rescue.phase == .paused(.stopped) }
    await b.until { b.open == 0 }
    b.card.set()
    // It may be another card of this size by now, and that must not end up in the first one's copy.
    b.rescue.resume()
    #expect(b.rescue.asksWhetherSame && b.rescue.phase == .paused(.stopped) && b.requests == [5])
    b.rescue.itIsTheSame()
    await b.until { b.rescue.summary != nil }
    #expect(!b.rescue.asksWhetherSame && b.requests == [5, 5] && b.rescue.map?.isComplete == true)
}

@MainActor @Test func aCardWithANumberGoesOnWithoutAQuestion() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    b.replug(as: 9)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    await b.until { b.open == 0 }
    b.card.set()
    b.rescue.resume(tryingAgain: true)
    #expect(!b.rescue.asksWhetherSame && b.rescue.tryingAgain)
    await b.until { b.rescue.phase == .gallery && b.rescue.summary != nil }
    #expect(b.rescue.map?.isComplete == true && b.rescue.items.count == 8)
}

@MainActor @Test func theOldRescueGoesOnWhenTheNewOneIsGivenUp() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    let old = b.rescue
    b.card.replug()
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    #expect(old.isSetAside)
    // While the choice is open, the card is the new one's.
    b.replug(as: 9)
    #expect(old.phase == .paused(.gone) && b.requests == [5])
    await b.model.closeRescue(b.rescue)
    #expect(!old.isSetAside)
    await b.until { old.phase == .gallery && old.summary != nil }
    #expect(b.requests == [5, 9])
}

@MainActor @Test func ofManyRescuesOnlyTheLastOneTakesTheCard() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    func starts(_ r: RescueModel) async {
        await b.until { r.phase == .paused(.gone) }
        await b.until { b.open == 0 }
        b.card.replug()
    }
    b.begin(copy: true)
    let first = b.rescue
    await starts(first)
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    b.rescue.wantsCopy = true
    b.rescue.start()
    let second = b.rescue
    await starts(second)
    // The user goes back to the first one, which drops out in another place, and later begins a third.
    b.card.set(fatal: (5 << 20)..<(5 << 20) + 512)
    first.goOn(with: b.model.drives[0])
    await starts(first)
    #expect(second.isSetAside && !first.isSetAside)
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    b.rescue.wantsCopy = true
    b.rescue.start()
    let third = b.rescue
    #expect(third !== first && third !== second)
    await starts(third)
    let before = b.requests.count
    b.replug(as: 9)
    await b.until { third.phase == .gallery && third.summary != nil }
    await b.until { b.open == 0 }
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(b.requests.count == before + 1 && first.phase == .paused(.gone) && second.phase == .paused(.gone))
}

@MainActor @Test func closingADirectRescueGivesTheCardToTheNewOne() async throws {
    let b = Bench()
    b.card.set(fatal: (3 << 20)..<(3 << 20) + 512)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .paused(.gone) }
    await b.until { b.open == 0 }
    let old = b.rescue
    b.card.replug()
    await b.model.startOver(b.model.drives[0], keepingOpen: true)
    b.replug(as: 9)
    b.rescue.wantsCopy = false
    b.rescue.start()
    await b.until { b.rescue.summary != nil }
    // The old one has waited for the card since, and must not get it in between.
    await b.model.startOver(b.model.drives[0], keepingOpen: false)
    await b.until { b.open == 0 }
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(old.phase == .paused(.gone) && b.rescue.phase == .choosing && b.showsRescue && b.requests == [5, 9])
}

@MainActor @Test func aCopyThatIsBeingMadeIsKeptWhenTheAppQuits() async throws {
    let b = Bench(), to = b.folder.appendingPathComponent("Elsewhere")
    b.begin(copy: false)
    await b.until { b.rescue.summary != nil }
    b.rescue.makeCopy(in: to)
    #expect(b.rescue.phase == .connecting)
    await b.model.closeRescues()
    #expect(b.model.copies.all().count == 1 && files(to).count == 2)
}

@Test func quittingAsksAboutAllThatItEnds() {
    #expect(QuitQuestion.about(nil) == nil && QuitQuestion.about(.read) == nil)
    #expect(QuitQuestion.about(.check)?.title == "Stop the check and quit?" && QuitQuestion.about(.check)?.goOn == "Keep Checking")
    #expect(QuitQuestion.about(nil, saving: true)?.title == "Stop saving and quit?")
    // A read alone needs no question, but files that are being saved do.
    let read = QuitQuestion.about(.read, saving: true)
    #expect(read?.title == "Stop saving and quit?" && read?.goOn == "Keep Saving")
    let both = QuitQuestion.about(.extendedTest, volumes: "Jam Pool", saving: true)
    #expect(both?.title == "Stop the self-test and saving, and quit?" && both?.goOn == "Cancel")
    #expect(both?.text.contains("Jam Pool comes back first") == true && both?.text.contains("saved already") == true)
    #expect(QuitQuestion.about(.check, saving: true, copying: true)?.title == "Stop the check, saving and copying, and quit?")
}

@MainActor @Test func aYesIsOnlyForTheCardThatWasAskedAbout() async throws {
    let b = Bench()
    b.serial = nil
    b.model.refresh()
    b.card.set(slow: true)
    b.begin(copy: true)
    await b.until { b.rescue.phase == .copying }
    b.rescue.stop()
    await b.until { b.rescue.phase == .paused(.stopped) }
    await b.until { b.open == 0 }
    b.card.set()
    b.rescue.resume()
    #expect(b.rescue.asksWhetherSame)
    // Another one just like it, while the question is on screen.
    b.replug(as: 9)
    #expect(!b.rescue.asksWhetherSame)
    b.rescue.itIsTheSame()
    #expect(b.rescue.phase == .paused(.stopped) && b.requests == [5])
    // Asked again, it's about this one.
    b.rescue.resume()
    b.rescue.itIsTheSame()
    await b.until { b.rescue.summary != nil }
    #expect(b.requests == [5, 9])
}

@MainActor @Test func anEarlierCopyThatIsUsedCountsAsTheNewestRescue() async throws {
    let b = Bench()
    b.begin(copy: true)
    await b.until { b.rescue.summary != nil }
    await b.until { b.open == 0 }
    let drive = b.model.drives[0]
    await b.model.closeRescue(b.rescue)
    b.model.startRescue(drive)
    b.rescue.wantsCopy = true
    b.rescue.start()
    await b.until { b.rescue.summary != nil }
    await b.until { b.open == 0 }
    let old = b.rescue
    await b.model.startOver(drive, keepingOpen: true)
    b.rescue.use(try #require(b.rescue.earlier.first))
    await b.until { b.rescue.summary != nil }
    #expect(b.rescue !== old && b.model.openRescue(of: drive) === b.rescue)
}
