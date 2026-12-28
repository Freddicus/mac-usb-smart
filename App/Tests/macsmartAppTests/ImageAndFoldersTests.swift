import AppCore
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue
import Testing
@testable import macsmartApp

// Create Image, and the folders of a Linux card, with stand-ins for macOS, the helper and the card.

private final class Bytes: ByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: [UInt8]
    private var bad: Range<UInt64>?, gone: Range<UInt64>?, slow = false, count = 0
    init(_ b: [UInt8]) { bytes = b }
    var size: UInt64 { UInt64(bytes.count) }
    var all: [UInt8] { bytes }
    var reads: Int { lock.withLock { count } }
    func set(bad: Range<UInt64>? = nil, gone: Range<UInt64>? = nil, slow: Bool = false) { lock.withLock { self.bad = bad; self.gone = gone; self.slow = slow } }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        for _ in 0..<100 where lock.withLock({ slow }) { usleep(5000) }
        return lock.withLock {
            count += 1
            if let gone, gone.overlaps(offset..<offset + UInt64(length)) { return .gone }
            if let bad, bad.overlaps(offset..<offset + UInt64(length)) { return .unreadable }
            return .data(Array(bytes[Int(offset)..<Int(offset) + length]))
        }
    }
    static func random(_ n: Int) -> Bytes { var x: UInt32 = 7; return Bytes((0..<n).map { _ in x = x &* 1_664_525 &+ 1_013_904_223; return UInt8(x >> 24) }) }

    /// ext2 with blocks of 1 KB: inodes from block 5, folders from 40, files from 60. `pulledOut`: with an empty journal at 100.
    static func linux(pulledOut: Bool = false) -> Bytes {
        var b = [UInt8](repeating: 0, count: 2 << 20)
        func number(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
        func put(_ at: Int, _ x: [UInt8]) { b.replaceSubrange(at..<at + x.count, with: x) }
        for (at, v, n) in [(0, 64, 4), (4, 2048, 4), (20, 1, 4), (32, 8192, 4), (40, 64, 4), (56, 0xEF53, 2), (76, 1, 4), (88, 256, 2), (96, 2, 4)] { put(1024 + at, number(v, n)) }
        put(1024 + 120, Array("rootfs".utf8))
        for (k, v) in [3, 4, 5].enumerated() { put(2048 + k * 4, number(v, 4)) }
        func inode(_ n: Int, _ mode: Int, _ size: Int, _ block: Int) {
            let at = 5 * 1024 + (n - 1) * 256
            put(at, number(mode, 2)); put(at + 4, number(size, 4)); put(at + 16, number(1_600_000_000, 4)); put(at + 40, number(block, 4))
        }
        if pulledOut {
            put(1024 + 92, number(4, 4)); put(1024 + 96, number(6, 4)); put(1024 + 224, number(8, 4))
            inode(8, 0x8180, 4096, 100)
            for k in 0..<4 { put(5 * 1024 + 7 * 256 + 40 + k * 4, number(100 + k, 4)) }
            for (at, v) in [(0, 0xC03B_3998), (4, 4), (12, 1024), (16, 4), (20, 1), (24, 1)] { put(100 * 1024 + at, number(v, 4).reversed()) }
        }
        func folder(_ n: Int, _ block: Int, _ lines: [(Int, String)]) {
            inode(n, 0x41ED, 1024, block)
            var at = 0
            for (k, l) in lines.enumerated() {
                let length = k == lines.count - 1 ? 1024 - at : (8 + l.1.utf8.count + 3) / 4 * 4
                put(block * 1024 + at, number(l.0, 4) + number(length, 2) + [UInt8(l.1.utf8.count), 0] + Array(l.1.utf8))
                at += length
            }
        }
        func file(_ n: Int, _ block: Int, _ s: String) { put(block * 1024, Array(s.utf8)); inode(n, 0x81A4, s.utf8.count, block) }
        folder(2, 40, [(2, "."), (2, ".."), (12, "etc"), (13, "home")])
        folder(12, 41, [(12, "."), (2, ".."), (20, "hosts")])
        folder(13, 42, [(13, "."), (2, ".."), (14, "pi")])
        folder(14, 43, [(14, "."), (13, ".."), (21, "b.txt"), (22, ".secret"), (15, "Zoo"), (23, "a.txt"), (24, "away")])
        folder(15, 44, [(15, "."), (14, ".."), (25, "lion.txt")])
        file(20, 60, "localhost"); file(21, 61, "bee"); file(22, 62, "dots"); file(23, 63, "ant"); file(25, 64, "roar")
        inode(24, 0xA1FF, 4, 0); put(5 * 1024 + 23 * 256 + 40, Array("/etc".utf8))
        return Bytes(b)
    }
}
private final class NoDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

/// A stick, disk 4, with two parts: the first is mounted, and the second may be Linux's.
@MainActor private final class Bench: DeviceSource, DriveReader {
    let bytes: Bytes, folder: URL
    var isLinux = false, mounted = true, isReadOnly = false, inUse = false, inSet = false, isDock = false, hasOther = false, isSlow = false
    var asked: [String] = []
    var state = HelperState.ready, refusal: LinkReply?
    var changed: (@MainActor () -> Void)?
    var model: AppModel!

    init(_ b: Bytes = .random(4 << 20), isLinux: Bool = false) {
        bytes = b
        self.isLinux = isLinux
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-image-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ReportStore(directory: folder.appendingPathComponent("Reports"))
        model = AppModel(devices: self, reader: self, store: store, preferences: Preferences(defaults: NoDefaults()), usualStore: store)
        model.mountTime = 0
        model.copiesFolder = folder.appendingPathComponent("Copies")
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    func groups() -> [DriveGroup] {
        let disks = [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: bytes.size), DiskInfo(bsdName: "disk4s1", content: "", isWhole: false, isVirtual: false)]
            + (isLinux ? [DiskInfo(bsdName: "disk4s2", content: "Linux", isWhole: false, isVirtual: false)] : [])
            + (hasOther ? [DiskInfo(bsdName: "disk4s3", content: "", isWhole: false, isVirtual: false)] : [])
            + (isDock ? [DiskInfo(bsdName: "disk5", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, unit: 1)] : [])
        let stick = AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "STICK-4711", locationID: 1, disks: disks, raidSets: inSet ? ["SET"] : [], kind: inSet || isDock ? .drive : .flashDrive)
        return DriveList.groups(adapters: [stick], mounted: mounted ? ["disk4s1": MountedVolume(name: "BOOT", path: "/Volumes/BOOT", isReadOnly: isReadOnly)] : [:],
                                waiting: ["disk4s1": WaitingVolume(disk: "disk4s1", kind: "msdos", name: "BOOT", uuid: "U")].merging(hasOther ? ["disk4s3": WaitingVolume(disk: "disk4s3", kind: "msdos", name: "OTHER", uuid: "V")] : [:]) { a, _ in a })
    }
    func mount(_ disk: String) async -> UInt32? { asked.append(disk); mounted = true; return nil }
    func unmount(_ disk: String) async -> UInt32? { asked.append("-" + disk); while isSlow { try? await Task.sleep(nanoseconds: 5_000_000) }; if inUse { return 0xC010 }; mounted = false; return nil }
    func watch(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    func install() async throws {}
    func remove() async throws {}
    func openApprovalSettings() {}
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply { HelperReply(outcome: .stopped) }
    func stop() {}
    func stopLinking() {}
    /// Whether it was mounted when the reading began.
    var mountedAtLink: [Bool] = []
    func link(disk: UInt16) async -> LinkReply {
        mountedAtLink.append(mounted)
        if let refusal { return refusal }
        return .open(DeviceLink(source: bytes) {})
    }

    var stick: DriveInfo { model.drives[0] }
    var rescue: RescueModel { model.rescues.last! }
    var image: URL { folder.appendingPathComponent("stick.img") }
    var notes: URL { folder.appendingPathComponent("stick.img.macsmart") }
    func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }
    func until(_ what: () -> Bool, _ line: Int = #line) async {
        for _ in 0..<1600 where !what() { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !what() { Issue.record("timed out, line \(line)") }
    }
    func text(_ path: String...) -> String? { try? String(contentsOf: path.reduce(folder) { $0.appendingPathComponent($1) }, encoding: .utf8) }
}

@MainActor @Test func anImageHoldsEverythingAndTheVolumeComesBack() async throws {
    let b = Bench()
    #expect(b.model.canImage(b.stick) && !b.model.offersLinux(b.stick))
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .imaged(whole: true) && b.mounted }
    #expect(b.asked == ["-disk4s1", "disk4s1"] && b.mountedAtLink == [false])
    #expect(try Data(contentsOf: b.image) == Data(b.bytes.all))
    #expect(!b.exists(b.notes) && b.model.copies.all().isEmpty && !b.rescue.isOurCopy)
    await b.until { b.model.reading == nil && b.model.mounting == nil }
    // It's a file of the user's now, and a second image can be made.
    #expect(b.model.openImage(of: b.stick) == nil)
    await b.model.closeRescue(b.rescue)
    #expect(b.exists(b.image) && b.mounted && b.asked.count == 2)
}

@MainActor @Test func noImageIsMadeWhileAVolumeIsInUse() async {
    let b = Bench()
    b.inUse = true
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .choosing && b.rescue.trouble != nil }
    #expect(b.mounted && b.mountedAtLink.isEmpty && !b.exists(b.image) && !b.exists(b.notes))
    #expect(b.model.troubles.isEmpty, "its own page says it")
    b.inUse = false
    b.rescue.start()
    await b.until { b.rescue.phase == .imaged(whole: true) && b.mounted }
}

@MainActor @Test func theVolumeComesBackIfReadingFails() async {
    let b = Bench()
    b.refusal = .denied
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .choosing && b.mounted && b.asked.count == 2 }
    #expect(b.rescue.blocked == .privacy && !b.exists(b.image))
}

@MainActor @Test func aLockedCardCanStayMounted() async {
    let b = Bench()
    b.isReadOnly = true
    b.model.refresh()
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .imaged(whole: true) }
    #expect(b.asked.isEmpty && b.mounted)
}

@MainActor @Test func anImageWithAHoleIsNotCalledReady() async {
    let b = Bench()
    b.bytes.set(bad: 1 << 20..<(1 << 20) + 512)
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .imaged(whole: false) && b.mounted }
    #expect(b.exists(b.notes) && b.rescue.isOurCopy && !b.rescue.isMixed)
    let t = RescueText.imaged(isWhole: false, isMixed: false, missing: 65_536, noun: "flash drive")
    #expect(t.title == "The image isn’t complete" && t.text.contains(ReportText.size(65_536)))
}

@MainActor @Test func oldAndNewDataNeverPassForAGoodImage() async throws {
    let b = Bench(.random(12 << 20))
    b.bytes.set(slow: true)
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .copying && b.bytes.reads > 2 }
    // Somebody mounts it in Disk Utility.
    b.mounted = true
    b.changed?()
    b.bytes.set()
    await b.until { b.rescue.phase == .paused(.stopped) }
    #expect(b.rescue.mayHaveChanged)
    // The user goes on all the same.
    b.rescue.resume()
    #expect(b.rescue.asksWhetherSame)
    b.rescue.itIsTheSame()
    await b.until { b.rescue.phase == .imaged(whole: false) && b.mounted }
    #expect(b.rescue.isMixed && b.exists(b.notes))
    // Nor after it was opened again.
    let again = try DeviceCopy.open(b.image)
    #expect(again.map.isMixed && !again.finishAsImage() && b.exists(b.notes))
}

@MainActor @Test func closingAnUnfinishedImageMountsTheVolumeAgain() async {
    let b = Bench(.random(12 << 20))
    b.bytes.set(slow: true)
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .copying && b.bytes.reads > 2 }
    b.rescue.stop()
    b.bytes.set()
    await b.until { b.rescue.phase == .paused(.stopped) }
    #expect(!b.mounted && b.model.openImage(of: b.stick) != nil && b.model.openRescue(of: b.stick) == nil)
    await b.model.closeRescue(b.rescue)
    #expect(b.mounted && b.model.copies.mayHaveChanged(b.image))
}

@MainActor @Test func imagesAreOnlyOfferedWhereTheVolumesComeBack() {
    let set = Bench(); set.inSet = true; set.model.refresh()
    let dock = Bench(); dock.isDock = true; dock.model.refresh()
    #expect(!set.model.canImage(set.stick) && !dock.model.canImage(dock.stick))
}

@MainActor @Test func aLinuxCardIsReadWithoutTouchingWhatIsMounted() async throws {
    let b = Bench(.linux(), isLinux: true)
    #expect(b.model.offersLinux(b.stick) && !b.model.canRescue(b.stick))
    b.model.startRescue(b.stick)
    #expect(!b.rescue.wantsCopy, "its folders are there at once")
    b.rescue.start()
    await b.until { b.rescue.folders?.isLoading == false && b.rescue.summary != nil }
    let f = try #require(b.rescue.folders)
    #expect(b.asked.isEmpty && b.mounted && b.rescue.showsFolders && !b.rescue.mayHaveChanged)
    #expect(f.path.map(\.name) == ["home", "pi"] && f.title == "pi")
    #expect(b.rescue.hasOnlyFolders, "nobody looked for photos yet, so it mustn't say that there are none")
    #expect(f.shown.map(\.name) == ["Zoo", "a.txt", "away", "b.txt"] && f.hidden == 1)

    f.showsHidden = true
    await b.until { f.hidden == 0 }
    #expect(f.shown.map(\.name) == ["Zoo", ".secret", "a.txt", "away", "b.txt"])
    f.order = [KeyPathComparator(\.size, order: .reverse)]
    await b.until { f.shown.map(\.name).prefix(2) == ["Zoo", ".secret"] && f.shown.last?.name == "away" }

    f.go(to: 0)
    await b.until { f.isTop && !f.isLoading }
    #expect(f.shown.map(\.name).sorted() == ["etc", "home"] && f.title == "rootfs")
    f.open(try #require(f.shown.first { $0.name == "etc" }))
    await b.until { f.title == "etc" && !f.isLoading }
    #expect(f.shown.map(\.name) == ["hosts"])
    f.up()
    await b.until { f.isTop && !f.isLoading }

    // Folders come with everything that is in them, hidden files too, and links are counted.
    f.selected = Set(f.shown.filter { $0.name == "home" }.map(\.id))
    let all = try #require(await b.rescue.collect(f.selection))
    #expect(all.items.count == 4 && all.links == 1)
    b.rescue.save(all.items, to: b.folder, leftOut: RescueText.leftOut(all) ?? "")
    await b.until { b.rescue.saved != nil }
    #expect(b.rescue.saved?.leftOut == "1 link was left out: it only points to another file.")
    #expect(b.text("home", "pi", "a.txt") == "ant" && b.text("home", "pi", ".secret") == "dots" && b.text("home", "pi", "Zoo", "lion.txt") == "roar")
    // Nothing but a link.
    f.go(to: 0)
    await b.model.closeRescue(b.rescue)
    #expect(b.asked.isEmpty)
}

@MainActor @Test func whatALinuxCardSays() {
    var s = RescueText.Situation(noun: "memory card", summary: .init(volumes: [FoundVolume(span: Span(offset: 0, length: 1), format: .ext)], linux: 1), isEmpty: true)
    #expect(RescueText.notices(s).map(\.title) == ["Is something missing?"])
    #expect(RescueText.notices(s).allSatisfy { !$0.isWarning })
    #expect(RescueText.nothing(s).title == "Its files are under Folders")
    s.wasPulledOut = true
    #expect(RescueText.notices(s).first?.title == "It wasn’t shut down properly" && RescueText.notices(s).first?.isWarning == false)
    s.lacksNewest = true
    #expect(RescueText.notices(s).first?.isWarning == true)
    s.summary.isFromSpare = true
    #expect(RescueText.notices(s).first?.title == "The start of its Linux file system is gone")
    s.summary.isFromSpare = false
    s.summary.linux = 0
    #expect(RescueText.notices(s).contains { $0.title == "Its files have no names here" })
}

@MainActor @Test func aFinishedImageOpensLikeAnyOther() async throws {
    let b = Bench()
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .imaged(whole: true) && b.mounted && b.model.reading == nil }
    let page = b.rescue.id
    b.model.rescue(from: b.image)
    #expect(b.rescue.id != page && b.rescue.phase == .gallery && b.model.selection == .rescue(b.rescue.id))
    // The same goes for one that isn't complete, but only one of the two may go on filling it.
    let c = Bench()
    c.bytes.set(bad: 1 << 20..<(1 << 20) + 512)
    c.model.createImage(c.stick, at: c.image)
    await c.until { c.rescue.phase == .imaged(whole: false) && c.mounted && c.model.reading == nil }
    c.model.rescue(from: c.image)
    await c.until { c.model.rescues.count == 1 && c.rescue.phase == .gallery }
}

@MainActor @Test func onlyWhatWasUnmountedIsMountedAgain() async {
    let b = Bench()
    b.hasOther = true                                                     // the user unmounted that one
    b.model.refresh()
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .imaged(whole: true) && b.mounted && b.model.mounting == nil }
    #expect(b.asked == ["-disk4s1", "disk4s1"])
}

@MainActor @Test func theVolumeComesBackIfGoingOnFails() async throws {
    let b = Bench(.linux(), isLinux: true)
    let folder = b.folder.appendingPathComponent("Copies"), url = folder.appendingPathComponent("card.img")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try DeviceCopy.create(at: url, device: RescueModel.identity(b.stick), size: b.stick.capacity).close()
    b.model.copies.remember(url)
    b.model.startRescue(b.stick)
    b.refusal = .denied
    b.rescue.goOn(with: b.stick, copy: try #require(b.rescue.earlier.first))
    await b.until { b.rescue.phase == .choosing && b.asked.count == 2 }
    #expect(b.mounted && b.rescue.blocked == .privacy)
}

@MainActor @Test func theVolumeComesBackIfThePageIsClosedMeanwhile() async {
    let b = Bench()
    b.isSlow = true
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.asked == ["-disk4s1"] }
    let closing = Task { await b.model.closeRescue(b.rescue) }
    try? await Task.sleep(nanoseconds: 50_000_000)
    b.isSlow = false
    await closing.value
    #expect(b.mounted && b.asked == ["-disk4s1", "disk4s1"] && !b.exists(b.image))
}

@MainActor @Test func workingWithPartOfACopyMountsTheVolumeAgain() async {
    let b = Bench(.linux(), isLinux: true)
    b.bytes.set(slow: true)
    b.model.startRescue(b.stick)
    b.rescue.wantsCopy = true
    b.rescue.start()
    await b.until { b.rescue.phase == .copying }
    b.rescue.stop()
    b.bytes.set()
    await b.until { b.rescue.phase == .paused(.stopped) }
    #expect(!b.mounted)
    b.rescue.showFiles()
    await b.until { b.mounted }
    #expect(b.rescue.phase == .gallery)
}

@MainActor @Test func aCopyMadeFromDirectReadingIsMadeAtRest() async {
    let b = Bench(.linux(), isLinux: true)
    b.model.startRescue(b.stick)
    b.rescue.start()
    await b.until { b.rescue.folders?.isLoading == false && b.rescue.summary != nil }
    b.inUse = true
    b.rescue.makeCopy(in: b.folder)
    await b.until { b.rescue.trouble != nil && b.rescue.phase == .gallery }
    #expect(b.rescue.isDirect && b.rescue.folders != nil && b.mounted, "nothing was lost by trying")
    b.inUse = false
    b.asked = []
    b.rescue.makeCopy(in: b.folder)
    await b.until { b.rescue.phase == .gallery && !b.rescue.isDirect && b.mounted }
    #expect(b.asked == ["-disk4s1", "disk4s1"])
    // Some of it was read while macOS could write to it.
    #expect(b.rescue.map?.isComplete == true && b.rescue.isMixed)
}

@MainActor @Test func halfOfALookIsNotKept() async {
    let b = Bench(.linux(pulledOut: true), isLinux: true)
    b.bytes.set(gone: 100 * 1024..<101 * 1024)
    b.model.startRescue(b.stick)
    b.rescue.start()
    await b.until { b.rescue.isLost && b.rescue.candidate != nil && !b.rescue.isSearching }
    b.bytes.set()
    b.rescue.resume()
    await b.until { !b.rescue.isLost && b.rescue.folders?.isLoading == false && b.rescue.summary?.unfinished == false }
    #expect(b.rescue.folders?.volume.hasOldState == false && b.rescue.folders?.shown.isEmpty == false)
}

@MainActor @Test func aFileIsReadOnceForACloserLook() async throws {
    let b = Bench(.linux(), isLinux: true)
    b.model.startRescue(b.stick)
    b.rescue.start()
    await b.until { b.rescue.folders?.isLoading == false && b.rescue.summary != nil }
    let file = try #require(b.rescue.folders?.shown.first { $0.name == "a.txt" })
    b.rescue.open(file)
    await b.until { b.rescue.looking != nil }
    let first = b.rescue.looking
    b.rescue.looking = nil
    await b.until { b.rescue.opening == nil }
    b.rescue.open(file)
    await b.until { b.rescue.looking != nil }
    #expect(b.rescue.looking == first)
}

@MainActor @Test func theNotesSayThatTheVolumesComeBack() async throws {
    let b = Bench(.random(12 << 20))
    b.bytes.set(slow: true)
    b.model.createImage(b.stick, at: b.image)
    await b.until { b.rescue.phase == .copying && b.bytes.reads > 2 }
    b.rescue.stop()
    b.bytes.set()
    await b.until { b.rescue.phase == .paused(.stopped) }
    // The command goes by these, and doesn't know the app's settings.
    #expect(b.rescue.map?.comesBack == true && !b.rescue.mayHaveChanged)
    b.rescue.resume()
    await b.until { b.rescue.phase == .imaged(whole: true) }              // still unmounted, so nothing got mixed

    // One that the command began.
    let c = Bench(.random(12 << 20))
    let copy = try DeviceCopy.create(at: c.image, device: RescueModel.identity(c.stick), size: c.stick.capacity)
    copy.markComesBack()
    copy.close()
    c.model.rescue(from: c.image)
    #expect(c.rescue.mayHaveChanged)
}

@MainActor @Test func closingOnePageDoesNotMountWhatAnotherOneCopies() async {
    let b = Bench(.linux(), isLinux: true)
    b.bytes.set(slow: true)
    b.model.createImage(b.stick, at: b.image)
    let image = b.rescue
    await b.until { image.phase == .copying }
    image.stop()
    await b.until { image.phase == .paused(.stopped) && b.model.reading == nil }
    b.asked = []
    // Now a rescue copies the same card, which is still at rest.
    b.model.startRescue(b.stick)
    let copy = b.rescue
    copy.wantsCopy = true
    copy.start()
    await b.until { copy.phase == .copying }
    await b.model.closeRescue(image)
    #expect(b.asked.isEmpty && !b.mounted && copy.phase == .copying)
    b.bytes.set()
    await b.until { copy.phase == .gallery && b.mounted }
    #expect(copy.map?.isComplete == true && !copy.isMixed && b.asked == ["disk4s1"])
}

@MainActor @Test func aCopyKnowsWhatWasMountedSinceReadingBegan() async {
    let b = Bench(.linux(), isLinux: true)
    b.mounted = false
    b.model.refresh()
    b.model.startRescue(b.stick)
    b.rescue.wantsCopy = false
    b.rescue.start()
    await b.until { b.rescue.folders?.isLoading == false && b.rescue.summary != nil }
    // In Disk Utility.
    b.mounted = true
    b.changed?()
    b.rescue.makeCopy(in: b.folder)
    await b.until { b.rescue.phase == .gallery && !b.rescue.isDirect && b.mounted }
    #expect(b.asked == ["-disk4s1", "disk4s1"] && b.rescue.isMixed)
}

@MainActor @Test func stoppingWhileItUnmountsStopsTheCopy() async {
    let b = Bench(.linux(), isLinux: true)
    b.model.startRescue(b.stick)
    b.rescue.start()
    await b.until { b.rescue.folders?.isLoading == false && b.rescue.summary != nil }
    b.bytes.set(slow: true)
    b.rescue.searchEverything()
    b.isSlow = true
    b.rescue.makeCopy(in: b.folder)
    await b.until { b.asked == ["-disk4s1"] }
    b.rescue.stop()
    // The search ends before the unmount does.
    b.bytes.set()
    await b.until { !b.rescue.isSearching }
    b.isSlow = false
    await b.until { b.rescue.phase == .gallery && b.mounted }
    #expect(b.rescue.isDirect && b.rescue.copy == nil)
}
