import AppCore
import Foundation
import MacSmartCore
import MacSmartDevices
import MacSmartRescue
import Testing
@testable import macsmartApp

// The Mount button, with a stand-in for macOS.

private final class Blank: ByteSource, @unchecked Sendable {
    let size: UInt64 = 1 << 20
    func read(_ offset: UInt64, _ length: Int) -> Reading { .data([UInt8](repeating: 0, count: length)) }
}
/// Never gets far.
private final class Slow: ByteSource, @unchecked Sendable {
    let size: UInt64 = 1 << 20
    func read(_ offset: UInt64, _ length: Int) -> Reading { usleep(50_000); return .data([UInt8](repeating: 1, count: length)) }
}
/// Goes away in the middle, once.
private final class Dropout: ByteSource, @unchecked Sendable {
    let size: UInt64 = 1 << 20
    private let lock = NSLock()
    private var gone = false, did = false
    func back() { lock.withLock { gone = false } }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        lock.withLock {
            if !did, offset + UInt64(length) > 1 << 19 { gone = true; did = true }
            return gone ? .gone : .data([UInt8](repeating: 0, count: length))
        }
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

@MainActor private final class Bench: DeviceSource, DriveReader {
    var state = HelperState.ready
    var changed: (@MainActor () -> Void)?
    /// A stick, as disk 4, with these volumes.
    var volumes = [WaitingVolume(disk: "disk4s1", kind: "exfat", name: "TRIP", uuid: "U")]
    var mounted: Set<String> = []
    var present = true, size: UInt64 = 1 << 20
    var asked: [String] = []
    /// What macOS says no to.
    var answers: [String: UInt32] = [:]
    /// Until it is set to false, macOS doesn't answer.
    var isSlow = false
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-mount-\(UUID().uuidString)")
    var model: AppModel!

    init() {
        let store = ReportStore(directory: folder.appendingPathComponent("Reports"))
        model = AppModel(devices: self, reader: self, store: store, preferences: Preferences(defaults: NoDefaults()), usualStore: store)
        model.mountTime = 0
        model.copiesFolder = folder.appendingPathComponent("Copies")
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// It is one of a set's drives, or a dock with a second drive.
    var inSet = false, isDock = false
    /// Its EFI partition, and one that only other software can mount.
    var systemPart: String?, foreign: String?
    var path: String?
    func groups() -> [DriveGroup] {
        let second = DiskInfo(bsdName: "disk5", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, unit: 1)
        let parts = ["disk4s1", "disk4s2"].map { DiskInfo(bsdName: $0, content: $0 == systemPart ? "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" : "", isWhole: false, isVirtual: false) }
        let stick = AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "STICK-4711", locationID: 1,
                                disks: [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: size)] + parts + (isDock ? [second] : []), raidSets: inSet ? ["SET"] : [], kind: inSet || isDock ? .drive : .flashDrive)
        let up = mounted.map { ($0, MountedVolume(name: $0, path: path ?? "/Volumes/" + $0, canReturn: $0 != foreign)) }
        return DriveList.groups(adapters: present ? [stick] : [], mounted: Dictionary(uniqueKeysWithValues: up),
                                waiting: Dictionary(uniqueKeysWithValues: volumes.map { ($0.disk, $0) }))
    }
    /// Only for mounting.
    var mountAnswers: [String: UInt32] = [:]
    func mount(_ disk: String) async -> UInt32? {
        asked.append(disk)
        if let no = mountAnswers[disk] { return no }
        while isSlow { try? await Task.sleep(nanoseconds: 5_000_000) }
        if let no = answers[disk] { return no }
        mounted.insert(disk)
        return nil
    }
    func unmount(_ disk: String) async -> UInt32? {
        asked.append("-" + disk)
        while isSlow { try? await Task.sleep(nanoseconds: 5_000_000) }
        if let no = answers[disk] { return no }
        mounted.remove(disk)
        return nil
    }
    func watch(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    func install() async throws {}
    func remove() async throws {}
    func openApprovalSettings() {}
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply { HelperReply(outcome: .stopped) }
    func stop() {}
    func stopLinking() {}
    var links = 0
    /// What the helper answers instead of connecting.
    var refusal: LinkReply?
    var source: ByteSource = Blank()
    func link(disk: UInt16) async -> LinkReply { links += 1; if let refusal { return refusal }; return .open(DeviceLink(source: source) {}) }

    var stick: DriveInfo { model.drives[0] }
    func until(_ what: () -> Bool, _ line: Int = #line) async {
        for _ in 0..<800 where !what() { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !what() { Issue.record("timed out, line \(line)") }
    }
}

@MainActor @Test func aMountMakesTheDeviceUsable() async {
    let b = Bench()
    #expect(b.model.offersMount(b.stick) && b.model.canMount(b.stick))
    await b.model.mount(b.stick)
    #expect(b.asked == ["disk4s1"])
    #expect(b.stick.volumes == ["disk4s1"] && b.model.mounting == nil && b.model.refused.isEmpty && b.model.troubles.isEmpty)
    #expect(!b.model.offersMount(b.stick) && !b.model.canRescue(b.stick))
}

@MainActor @Test func whatMacOSDoesNotKnowIsNotOfferedForMounting() async {
    let b = Bench()
    b.volumes = []
    b.model.refresh()
    #expect(!b.model.offersMount(b.stick) && b.model.canRescue(b.stick))
    await b.model.mount(b.stick)
    #expect(b.asked.isEmpty)
}

@MainActor @Test func aRefusalLeavesTheRescue() async {
    let b = Bench()
    b.answers = ["disk4s1": 0xD001]
    await b.model.mount(b.stick)
    #expect(b.model.refused[b.stick.id]?.mayBeDamaged == true)
    #expect(b.model.canRescue(b.stick) && b.model.canMount(b.stick))
    // The second try works, and nothing is left of the first.
    b.answers = [:]
    await b.model.mount(b.stick)
    #expect(b.model.refused.isEmpty && b.stick.volumes == ["disk4s1"])
}

@MainActor @Test func aRefusalIsForgottenWithTheDevice() async {
    let b = Bench()
    b.answers = ["disk4s1": 0xD001]
    await b.model.mount(b.stick)
    b.present = false; b.changed?()
    b.present = true; b.changed?()
    #expect(b.model.refused.isEmpty)
    // Also when it was mounted some other way.
    await b.model.mount(b.stick)
    #expect(!b.model.refused.isEmpty)
    b.mounted = ["disk4s1"]; b.changed?()
    #expect(b.model.refused.isEmpty)
}

@MainActor @Test func somethingElseMountedItFirst() async {
    let b = Bench()
    b.isSlow = true
    b.answers = ["disk4s1": 0xF8DA_0002]
    let stick = b.stick
    let task = Task { await b.model.mount(stick) }
    await b.until { b.asked.count == 1 }
    b.mounted = ["disk4s1"]
    b.isSlow = false
    await task.value
    #expect(b.model.refused.isEmpty && b.model.troubles.isEmpty && b.stick.volumes == ["disk4s1"])
}

@MainActor @Test func onlySomeVolumesComeUp() async {
    let b = Bench()
    b.volumes.append(WaitingVolume(disk: "disk4s2", kind: "exfat", name: "Work"))
    b.answers = ["disk4s1": 0xD001]
    b.model.refresh()
    await b.model.mount(b.stick)
    #expect(b.asked == ["disk4s1", "disk4s2"])
    // It is mounted now, so its page is the usual one, with a note.
    #expect(b.stick.volumes == ["disk4s2"] && b.model.refused.isEmpty)
    #expect(b.model.troubles[b.stick.id]?.text.contains("“TRIP” didn’t come up") == true)
}

@MainActor @Test func aDevicePulledOutDuringAMountLeavesNoMessage() async {
    let b = Bench()
    b.volumes.append(WaitingVolume(disk: "disk4s2", kind: "exfat", name: "Work"))
    b.model.refresh()
    b.isSlow = true
    b.answers = ["disk4s1": 0xD001, "disk4s2": 0xD001]
    let stick = b.stick
    let task = Task { await b.model.mount(stick) }
    await b.until { b.asked.count == 1 }
    #expect(b.model.mounting == stick.id && b.model.isBusy && !b.model.canMount(stick))
    b.present = false; b.changed?()
    // macOS can take its time to answer, and nothing waits for that.
    #expect(b.model.mounting == nil && !b.model.isBusy)
    // Another stick in the same place, with the same disk number.
    b.size = 2 << 20
    b.present = true; b.changed?()
    b.isSlow = false
    await task.value
    #expect(b.asked == ["disk4s1"], "the second volume would be the other stick's")
    #expect(b.model.refused.isEmpty && b.model.troubles.isEmpty)
}

@MainActor @Test func anotherDeviceInItsPlaceIsNotMounted() async {
    let b = Bench()
    let before = b.stick
    b.size = 2 << 20
    await b.model.mount(before)
    #expect(b.asked.isEmpty)
}

@MainActor @Test func mountAndRescueKeepOutOfEachOthersWay() async {
    let b = Bench()
    b.isSlow = true
    let stick = b.stick
    let task = Task { await b.model.mount(stick) }
    await b.until { b.asked.count == 1 }
    b.model.startRescue(stick)
    #expect(b.model.rescues.isEmpty)
    b.model.start(.check, on: stick)
    #expect(b.model.job == nil)
    b.answers = ["disk4s1": 0xD001]
    b.isSlow = false
    await task.value
    // Now a rescue that holds the device.
    b.model.startRescue(b.stick)
    #expect(b.model.canMount(b.stick), "nothing is read yet")
    b.model.rescues[0].wantsCopy = false
    b.model.rescues[0].start()
    await b.until { b.model.reading != nil }
    #expect(!b.model.canMount(b.stick))
    await b.model.mount(b.stick)
    #expect(b.asked.count == 1)
}

@MainActor @Test func aRescueThatWasOnScreenWaitsForTheMount() async {
    let b = Bench()
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    b.isSlow = true
    let stick = b.stick
    let task = Task { await b.model.mount(stick) }
    await b.until { b.asked.count == 1 }
    rescue.start()
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(b.links == 0)
    b.isSlow = false
    await task.value
}

@MainActor @Test func anUnfinishedCopyIsKnown() async throws {
    let b = Bench()
    #expect(!b.model.hasUnfinishedCopy(of: b.stick))
    let folder = b.model.copies.usualFolder, url = folder.appendingPathComponent("c.img")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let copy = try DeviceCopy.create(at: url, device: RescueModel.identity(b.stick), size: b.stick.capacity)
    b.model.copies.remember(url)
    #expect(b.model.hasUnfinishedCopy(of: b.stick))
    _ = copy.fill(from: Blank())
    copy.close()
    #expect(!b.model.hasUnfinishedCopy(of: b.stick))
}

@MainActor @Test func whatIsRecognizedLateIsOffered() async {
    let b = Bench()
    b.present = false; b.changed?()
    b.model.mountTime = 0.1
    let volumes = b.volumes
    b.volumes = []
    b.present = true; b.changed?()
    #expect(!b.model.offersMount(b.stick))
    b.volumes = volumes                    // no event says so
    await b.until { b.model.offersMount(b.stick) }
}

@MainActor @Test func theButtonAsksIfACopyIsNotFinished() async throws {
    let b = Bench()
    b.model.startMount(b.stick)
    await b.until { b.stick.volumes == ["disk4s1"] }
    #expect(!b.model.confirmingMount)
    b.mounted = []; b.changed?()
    let folder = b.model.copies.usualFolder, url = folder.appendingPathComponent("c.img")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let copy = try DeviceCopy.create(at: url, device: RescueModel.identity(b.stick), size: b.stick.capacity)
    defer { copy.close() }
    b.model.copies.remember(url)
    b.model.startMount(b.stick)
    #expect(b.model.confirmingMount && b.asked.count == 1)
}

@MainActor @Test func thePageLeadsWithWhatCanWork() async {
    let b = Bench()
    func page() -> UnmountedText { UnmountedText(drive: b.stick, refusal: b.model.refused[b.stick.id], isMounting: b.model.mounting == b.stick.id) }
    #expect(page().mountsFirst && page().title == "This flash drive isn’t mounted" && page().notes.contains { $0.contains("lets macOS write") })
    b.answers = ["disk4s1": 0xF8DA_0002]                   // in use
    await b.model.mount(b.stick)
    #expect(page().mountsFirst && page().refusal != nil)
    b.answers = ["disk4s1": 0xD001]
    await b.model.mount(b.stick)
    #expect(!page().mountsFirst && page().canMount && page().notes.contains { $0.contains("Initializing erases it") })
    b.volumes = []; b.changed?()
    #expect(!page().canMount)
}

@MainActor @Test func aPausedRescueNeedsAWordAfterAMount() async throws {
    let b = Bench()
    let source = Dropout()
    b.source = source
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .paused(.gone) && b.model.reading == nil }
    source.back()
    // It never left, and now macOS writes to it.
    #expect(b.model.hasUnfinishedCopy(of: b.stick))
    await b.model.mount(b.stick)
    #expect(b.stick.volumes == ["disk4s1"] && rescue.mayHaveChanged)
    b.mounted = []; b.changed?()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(rescue.phase == .paused(.gone) && b.links == 1, "only the user can say that nothing changed")
    // Nor after a replug.
    b.present = false; b.changed?()
    b.present = true; b.changed?()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(b.links == 1)
    rescue.resume()
    #expect(rescue.asksWhetherSame && b.links == 1, "also with a serial number: it says what may have happened")
    rescue.itIsTheSame()
    await b.until { rescue.summary != nil }
    #expect(b.links == 2 && !rescue.mayHaveChanged)
}

/// A paused copy of a stick that comes back, was mounted, and is unmounted again.
@MainActor private func mountedWhilePaused(_ b: Bench) async -> RescueModel {
    let source = Dropout()
    b.source = source
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .paused(.gone) && b.model.reading == nil }
    source.back()
    b.present = false; b.changed?()
    b.mounted = ["disk4s1"]; b.present = true; b.changed?()
    b.mounted = []; b.changed?()
    return rescue
}

@MainActor @Test func aFailedTryDoesNotForgetTheMount() async throws {
    let b = Bench()
    let rescue = await mountedWhilePaused(b)
    #expect(rescue.mayHaveChanged && rescue.candidate != nil && b.links == 1)
    b.refusal = .failed("busy")
    rescue.goOn(with: try #require(rescue.candidate).drive)
    await b.until { b.links == 2 && !rescue.isBusy }
    b.refusal = nil
    b.changed?()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(rescue.phase == .paused(.gone) && rescue.mayHaveChanged && b.links == 2, "it must not go on by itself now")
}

@MainActor @Test func aRefusedMountMayHaveChangedSomethingToo() async throws {
    let b = Bench()
    let source = Dropout()
    b.source = source
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .paused(.gone) && b.model.reading == nil }
    source.back()
    b.answers = ["disk4s1": 0xD001]
    await b.model.mount(b.stick)
    #expect(rescue.mayHaveChanged, "macOS may have repaired it before it gave up")
    b.present = false; b.changed?()
    b.present = true; b.changed?()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(rescue.phase == .paused(.gone) && b.links == 1)
}

@MainActor @Test func aMountThatFindsNothingIsNotSilent() async {
    let b = Bench()
    b.answers = ["disk4s1": 0xC006]
    await b.model.mount(b.stick)
    #expect(b.model.refused[b.stick.id]?.mayBeDamaged == true)
}

@MainActor @Test func aReportStaysWithADeviceWhoseVolumesComeAndGo() throws {
    let b = Bench()
    b.volumes = [WaitingVolume(disk: "disk4s1", kind: "exfat", name: "TRIP", uuid: "U"), WaitingVolume(disk: "disk4s2", kind: "apfs", name: "Work", uuid: "V")]
    let pages = RawPages.load(directory: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/MacSmartCoreTests/Fixtures/crucial-m4").standardizedFileURL)
    var report = DriveReport.build(transport: "UAS", pages: pages, names: .generic(note: nil))
    report.summary.verdict = "failing"
    // Read while only the first one was mounted.
    _ = try b.model.store.save(report, pages: pages, date: Date(), driveKey: "U@\(b.size)", adapter: "x")
    let m = AppModel(devices: b, reader: b, store: b.model.store, preferences: b.model.preferences, usualStore: b.model.store)
    #expect(m.drives[0].key == "U+V@\(b.size)")
    #expect(m.latest(m.drives[0]) != nil && m.isWorn(m.drives[0]))
    #expect(m.absent.isEmpty, "it isn't listed a second time, as not connected")
}

@MainActor @Test func aCopyThatCouldBeTriedAgainCountsAsUnfinished() async throws {
    let b = Bench()
    b.source = Dropout()
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .paused(.gone) }
    // Also when its place isn't on the list, like that of a copy from a file.
    b.model.preferences.copies = []
    #expect(b.model.hasUnfinishedCopy(of: b.stick))
}

@MainActor @Test func aFailingDeviceIsRescuedFirst() async throws {
    let b = Bench()
    #expect(!b.model.isWorn(b.stick))
    var r = ReadCheck.Result()
    r.bytesRead = b.stick.capacity
    r.unreadable = [.init(offset: 0, length: 512)]
    try b.model.store.save(ReadCheckReport(device: .init(kind: .flashDrive, name: "Stick", disk: "disk4", capacityBytes: b.stick.capacity), result: r), date: Date(), driveKey: b.stick.key)
    let later = AppModel(devices: b, reader: b, store: b.model.store, preferences: b.model.preferences, usualStore: b.model.store)
    #expect(later.isWorn(b.stick))
    // Its own health data says so.
    for (verdict, worn) in [("healthy", false), ("watch", true), ("failing", true)] {
        let c = Bench()
        let pages = RawPages.load(directory: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../Tests/MacSmartCoreTests/Fixtures/crucial-m4").standardizedFileURL)
        var report = DriveReport.build(transport: "UAS", pages: pages, names: .generic(note: nil))
        report.summary.verdict = verdict
        _ = try c.model.store.save(report, pages: pages, date: Date(), driveKey: c.stick.key, adapter: "x")
        let m = AppModel(devices: c, reader: c, store: c.model.store, preferences: c.model.preferences, usualStore: c.model.store)
        #expect(m.latest(c.stick) != nil && m.isWorn(c.stick) == worn, "\(verdict)")
    }
}

@MainActor @Test func theNoteAboutTheRestGoesWhenItComesUp() async {
    let b = Bench()
    b.volumes.append(WaitingVolume(disk: "disk4s2", kind: "apfs", name: "Work", isEncrypted: true))
    b.answers = ["disk4s2": 0xC04D]
    b.model.refresh()
    await b.model.mount(b.stick)
    #expect(b.model.troubles[b.stick.id] != nil)
    b.changed?()
    #expect(b.model.troubles[b.stick.id] != nil)
    b.mounted.insert("disk4s2"); b.changed?()           // unlocked in Disk Utility
    #expect(b.model.troubles.isEmpty)
}

@MainActor @Test func aRefusalIsSaidEvenIfMacOSThenForgetsTheFileSystem() async {
    let b = Bench()
    b.isSlow = true
    b.answers = ["disk4s1": 0xD001]
    let stick = b.stick
    let task = Task { await b.model.mount(stick) }
    await b.until { b.asked.count == 1 }
    b.volumes = []
    b.isSlow = false
    await task.value
    #expect(b.model.refused[stick.id]?.mayBeDamaged == true)
    let page = UnmountedText(drive: b.stick, refusal: b.model.refused[stick.id], isMounting: false)
    #expect(page.title == "macOS couldn’t mount this flash drive" && !page.canMount && !page.mountsFirst)
}

@MainActor @Test func aQuestionAboutADeviceStaysWhenMacOSLearnsMoreAboutIt() {
    let b = Bench()
    let known = b.stick
    b.volumes = []; b.changed?()
    #expect(b.stick != known)
    #expect(RescueModel.Candidate(drive: known, isCertain: false) == RescueModel.Candidate(drive: b.stick, isCertain: false))
    // Another card just like it, in the same place and with the same number.
    b.volumes = [WaitingVolume(disk: "disk4s1", kind: "exfat", name: "TRIP", uuid: "W")]; b.changed?()
    #expect(RescueModel.Candidate(drive: known, isCertain: false) != RescueModel.Candidate(drive: b.stick, isCertain: false))
    b.size = 2 << 20; b.changed?()
    #expect(RescueModel.Candidate(drive: known, isCertain: false) != RescueModel.Candidate(drive: b.stick, isCertain: false))
}

// The Unmount button.

@MainActor @Test func anUnmountGivesTheDeviceBackToMountAndRescue() async {
    let b = Bench()
    #expect(!b.model.canUnmount(b.stick), "nothing on it is mounted")
    b.mounted = ["disk4s1", "disk4s2"]; b.changed?()
    #expect(b.model.canUnmount(b.stick))
    await b.model.unmount(b.stick)
    #expect(b.asked == ["-disk4s1", "-disk4s2"])
    #expect(b.stick.mounts.isEmpty && b.model.unmounting == nil && b.model.troubles.isEmpty)
    #expect(b.model.canMount(b.stick) && b.model.canRescue(b.stick) && !b.model.canUnmount(b.stick))
    // The page says so, until something changes.
    func page() -> UnmountedText { UnmountedText(drive: b.stick, refusal: nil, isMounting: false, wasUnmounted: b.model.unmounted.contains(b.stick.id)) }
    #expect(page().notes.contains { $0.contains("You can unplug it now") } && !page().notes.contains { $0.contains("just plugged it in") })
    await b.model.mount(b.stick)
    b.mounted = []; b.changed?()                           // this time by somebody else
    #expect(!page().notes.contains { $0.contains("You can unplug it now") })
}

@MainActor @Test func aVolumeInUseStaysAndIsNamed() async {
    let b = Bench()
    b.mounted = ["disk4s1", "disk4s2"]; b.changed?()
    b.answers = ["disk4s2": 0xC010]
    await b.model.unmount(b.stick)
    // The other one is put back: half a device in Finder, and no button for the rest, helps nobody.
    #expect(b.asked == ["-disk4s1", "-disk4s2", "disk4s1"])
    #expect(b.stick.mountedDisks == ["disk4s1", "disk4s2"] && b.model.unmounted.isEmpty && b.model.unmounting == nil)
    let t = b.model.troubles[b.stick.id]
    #expect(t?.title == "“disk4s2” is still in use" && t?.text.contains("Don’t unplug") == true)
    // The next try works, and the note goes.
    b.answers = [:]
    await b.model.unmount(b.stick)
    #expect(b.stick.mounts.isEmpty && b.model.troubles.isEmpty && b.model.unmounted == [b.stick.id])
}

@MainActor @Test func theNoteGoesWhenTheVolumeIsUnmountedSomeOtherWay() async {
    let b = Bench()
    b.mounted = ["disk4s1"]; b.changed?()
    b.answers = ["disk4s1": 0x1234]
    await b.model.unmount(b.stick)
    #expect(b.model.troubles[b.stick.id]?.title == "macOS couldn’t unmount “disk4s1”")
    b.changed?()
    #expect(b.model.troubles.count == 1)
    b.mounted = []; b.changed?()
    #expect(b.model.troubles.isEmpty)
}

@MainActor @Test func whatMountCouldNotBringBackIsNotUnmounted() {
    let set = Bench()
    set.inSet = true; set.mounted = ["disk4s1"]; set.changed?()
    #expect(!set.stick.mounts.isEmpty && !set.model.canUnmount(set.stick))
    let dock = Bench()
    dock.isDock = true; dock.mounted = ["disk4s1"]; dock.changed?()
    #expect(!dock.stick.mounts.isEmpty && !dock.model.canUnmount(dock.stick))
    // The Mac started from it.
    let system = Bench()
    system.path = "/"; system.mounted = ["disk4s1"]; system.changed?()
    #expect(!system.stick.mounts.isEmpty && !system.model.canUnmount(system.stick))
}

@MainActor @Test func nothingElseStartsWhileItUnmounts() async {
    let b = Bench()
    b.mounted = ["disk4s1"]; b.changed?()
    b.isSlow = true
    let stick = b.stick
    let task = Task { await b.model.unmount(stick) }
    await b.until { b.asked.count == 1 }
    #expect(b.model.unmounting == stick.id && b.model.isBusy && !b.model.canUnmount(stick))
    b.model.start(.check, on: stick)
    #expect(b.model.job == nil)
    // Pulled out in the middle: nothing waits for macOS then.
    b.present = false; b.changed?()
    #expect(b.model.unmounting == nil && !b.model.isBusy)
    b.isSlow = false
    await task.value
    #expect(b.model.troubles.isEmpty && b.model.unmounted.isEmpty)
}

@MainActor @Test func whatCouldNotBePutBackIsNamed() async {
    let b = Bench()
    b.mounted = ["disk4s1", "disk4s2"]; b.changed?()
    b.answers = ["disk4s2": 0xC010]
    b.mountAnswers = ["disk4s1": 0xD001]
    await b.model.unmount(b.stick)
    #expect(b.stick.mountedDisks == ["disk4s2"])
    let text = b.model.troubles[b.stick.id]?.text
    #expect(text?.contains("couldn’t mount “disk4s1” again") == true)
}

@MainActor @Test func aSystemPartOrAForeignVolumeIsNotUnmounted() {
    let efi = Bench()
    efi.systemPart = "disk4s1"; efi.mounted = ["disk4s1", "disk4s2"]; efi.changed?()
    #expect(!efi.model.canUnmount(efi.stick), "Mount leaves it out")
    efi.mounted = ["disk4s2"]; efi.changed?()
    #expect(efi.model.canUnmount(efi.stick))
    let foreign = Bench()
    foreign.foreign = "disk4s2"; foreign.mounted = ["disk4s1", "disk4s2"]; foreign.changed?()
    #expect(!foreign.model.canUnmount(foreign.stick))
}

@MainActor @Test func thePageDoesNotSayUnplugWhileItIsRead() async throws {
    let b = Bench()
    b.mounted = ["disk4s1"]; b.changed?()
    await b.model.unmount(b.stick)
    #expect(b.model.canUnplug(b.stick))
    b.source = Slow()
    b.model.startRescue(b.stick)
    let rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .copying }
    #expect(b.model.isBeingRead(b.stick) && !b.model.canUnplug(b.stick))
    let page = UnmountedText(drive: b.stick, refusal: nil, isMounting: false, wasUnmounted: b.model.canUnplug(b.stick), isBeingRead: true)
    #expect(!page.notes.contains { $0.contains("unplug") || $0.contains("plugged") })
    rescue.stop()
    await b.until { rescue.phase != .copying && b.model.reading == nil }
    #expect(b.model.canUnplug(b.stick))
}

@MainActor @Test func aClosedCopyRemembersTheMount() async throws {
    let b = Bench()
    let source = Dropout()
    b.source = source
    b.model.startRescue(b.stick)
    var rescue = b.model.rescues[0]
    rescue.wantsCopy = true
    rescue.start()
    await b.until { rescue.phase == .paused(.gone) && b.model.reading == nil }
    source.back()
    let copy = try #require(rescue.copy)
    #expect(!b.model.copies.mayHaveChanged(copy))
    await b.model.closeRescue(rescue)
    #expect(b.model.rescues.isEmpty && b.model.copies.all().count == 1)
    await b.model.mount(b.stick)
    #expect(b.model.copies.mayHaveChanged(copy), "the choice says so before it goes on")
    let fromFile = try RescueModel(copy: copy, reader: b, copies: b.model.copies, look: { [] })
    #expect(fromFile.mayHaveChanged)
    await fromFile.close()
    b.mounted = []; b.changed?()
    // Going on is the user's word. Then it is settled.
    b.model.startRescue(b.stick)
    rescue = b.model.rescues[0]
    rescue.goOn(with: b.stick, copy: try #require(rescue.earlier.first))
    await b.until { rescue.summary != nil }
    #expect(!b.model.copies.mayHaveChanged(copy))
}

@MainActor @Test func anUnmountTellsTheCopiesToo() async throws {
    let b = Bench()
    let folder = b.model.copies.usualFolder, url = folder.appendingPathComponent("c.img")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let copy = try DeviceCopy.create(at: url, device: RescueModel.identity(b.stick), size: b.stick.capacity)
    copy.close()
    b.model.copies.remember(url)
    b.mounted = ["disk4s1"]; b.changed?()                   // by macOS, when it was plugged in
    await b.model.unmount(b.stick)
    #expect(b.model.copies.mayHaveChanged(url))
}
