import AppCore
import Foundation
import MacSmartCore
import MacSmartDevices
import Testing
@testable import macsmartApp

// What the window does around a read, with a stand-in for the helper and for the USB bus.

@MainActor private final class FakeDevices: DeviceSource {
    var adapters: [AdapterInfo] = []
    var changed: (@MainActor () -> Void)?
    func groups() -> [DriveGroup] { DriveList.groups(adapters: adapters, mounted: ["disk4s1": MountedVolume(name: "Photos", path: "/Volumes/Photos")]) }
    func watch(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    func mount(_ disk: String) async -> UInt32? { nil }
    func unmount(_ disk: String) async -> UInt32? { nil }

    /// Cards in the slots of one reader, without a key.
    func plugInReader(_ location: Int, slots: [Int]) {
        adapters.append(AdapterInfo(product: "Card Reader", vendorID: 1, productID: 2, serial: "", locationID: location,
                                    disks: slots.map { DiskInfo(bsdName: "disk\(20 + $0)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, unit: $0) },
                                    kind: .card))
    }
    /// A flash drive: one partition, 9 bytes.
    func plugInStick(_ location: Int, key: String?) {
        adapters.append(AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: location,
                                    disks: [DiskInfo(bsdName: "disk\(location + 3)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9),
                                            DiskInfo(bsdName: "disk\(location + 3)s1", content: "", isWhole: false, isVirtual: false, uuid: key)],
                                    kind: .flashDrive))
    }
    func plugIn(_ location: Int, key: String?) {
        let part = DiskInfo(bsdName: "disk\(location + 3)s1", content: "", isWhole: false, isVirtual: false, uuid: key)
        adapters.append(AdapterInfo(product: "Adapter \(location)", vendorID: 1, productID: 2, serial: "", locationID: location,
                                    disks: [DiskInfo(bsdName: "disk\(location + 3)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9), part],
                                    raidSets: []))
    }
}

@MainActor private final class FakeReader: DriveReader {
    var state = HelperState.ready
    var requests: [HelperRequest] = []
    var stops = 0
    private var waiting: CheckedContinuation<HelperReply, Never>?
    private var progress: (@MainActor (String) -> Void)?

    var installing: CheckedContinuation<Void, Never>?
    var slowInstall = false
    func install() async throws { if slowInstall { await withCheckedContinuation { installing = $0 } } }
    var removing: CheckedContinuation<Void, Never>?
    func remove() async throws {
        await withCheckedContinuation { removing = $0 }
        state = .notInstalled
    }
    func openApprovalSettings() {}
    func stop() { stops += 1 }
    func stopLinking() {}
    func link(disk: UInt16) async -> LinkReply { .failed("not here") }
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply {
        requests.append(request)
        self.progress = progress
        return await withCheckedContinuation { waiting = $0 }
    }
    func say(_ line: String) { progress?(line) }
    func finish(_ reply: HelperReply) { waiting?.resume(returning: reply); waiting = nil }
    var isRunning: Bool { waiting != nil }
}

/// Leaves no file in the user's Preferences folder.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

@MainActor private final class Bench {
    let devices = FakeDevices(), reader = FakeReader()
    let store = ReportStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-bench-\(UUID().uuidString)"))
    let preferences = Preferences(defaults: MemoryDefaults())
    lazy var model = AppModel(devices: devices, reader: reader, store: store, preferences: preferences, usualStore: store)
    deinit { try? FileManager.default.removeItem(at: store.directory) }

    func until(_ what: () -> Bool) async {
        for _ in 0..<500 where !what() { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(what(), "timed out")
    }
    func read(_ location: UInt64 = 1, _ reply: HelperReply) async {
        model.start(.read, on: model.drives.first { $0.id == location }!)
        await until { reader.isRunning }
        reader.finish(reply)
        await until { model.job == nil }
    }

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../Tests/MacSmartCoreTests/Fixtures/crucial-m4").standardizedFileURL
    static func goodReply() -> HelperReply {
        let r = DriveReport.build(transport: "UAS", pages: RawPages.load(directory: folder), names: .generic(note: nil))
        var files: [String: Data] = [:]
        for f in try! FileManager.default.contentsOfDirectory(atPath: folder.path) {
            files[f] = try! Data(contentsOf: folder.appendingPathComponent(f))
        }
        return HelperReply(outcome: .report, report: Data(r.renderJSON().utf8), pages: files)
    }
}

@MainActor @Test func aFinishedReadIsShownAndKept() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    #expect(b.model.selection == .drive(1))
    #expect(b.model.condition(b.model.drives[0]) == .unread)
    await b.read(1, Bench.goodReply())
    #expect(b.reader.requests == [HelperRequest(operation: .read, location: 1, includeRAIDSet: false)])
    #expect(b.model.condition(b.model.drives[0]) == .known(.healthy))
    #expect(b.model.selectedReport?.report.drive?.model == "M4-CT256M4SSD2")
    #expect(b.model.troubles.isEmpty)
    // Another launch knows the drive, even in another adapter.
    b.devices.adapters = []
    b.devices.plugIn(2, key: "K")
    let later = AppModel(devices: b.devices, reader: b.reader, store: b.store)
    #expect(later.condition(later.drives[0]) == .known(.healthy))
}

@MainActor @Test func aFailedReadKeepsTheLastReport() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    await b.read(1, Bench.goodReply())
    await b.read(1, HelperReply(outcome: .failed, message: "could not unmount Photos: it is in use."))
    #expect(b.model.troubles[1]?.text == "Could not unmount Photos: it is in use.")
    #expect(b.model.selectedReport != nil)
    // So does one that got nothing out of the adapter.
    var empty = DriveReport.build(transport: nil, pages: RawPages(), names: .generic(note: nil))
    empty.adapterSilent = true
    await b.read(1, HelperReply(outcome: .report, report: Data(empty.renderJSON().utf8)))
    #expect(b.model.troubles[1]?.text.hasPrefix("The adapter didn’t answer.") == true)
    #expect(b.model.selectedReport?.report.drive != nil)
    await b.read(1, Bench.goodReply())
    #expect(b.model.troubles.isEmpty)
}

@MainActor @Test func theDriveStaysOnScreenWhileItIsAwayForARead() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.start(.shortTest, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.devices.adapters = []                          // captured: macOS doesn't see its disks
    b.devices.changed?()
    #expect(b.model.selectedDrive?.id == 1)
    #expect(b.model.drives.count == 1)
    b.reader.say("  30% left")
    #expect(b.model.job?.progress.step == .testing(percentDone: 70))
    b.model.start(.read, on: b.model.drives[0])      // one job at a time
    #expect(b.reader.requests.count == 1)
    b.model.stop()
    #expect(b.reader.stops == 1)
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    #expect(b.model.troubles.isEmpty)
}

@MainActor @Test func volumesThatStayAwayAreMentionedEvenWhenTheReadWorked() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.reader.say("  Photos did not come back. Unplug and replug the adapter.")
    b.reader.finish(Bench.goodReply())
    await b.until { b.model.job == nil }
    #expect(b.model.troubles[1]?.text == "Photos did not come back. Unplug and replug the adapter.")
    #expect(b.model.selectedReport != nil)
}

@MainActor @Test func approvalIsAskedForOnlyWhenAReadNeedsIt() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.reader.state = .needsApproval
    #expect(b.model.blocked == nil)
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.model.job == nil }
    #expect(b.model.blocked == .init(drive: 1, why: .approval))
    #expect(b.reader.requests.isEmpty)
    b.reader.state = .ready                          // approved in System Settings, then back to the app
    b.model.refresh()
    #expect(b.model.blocked == nil)
}

@MainActor @Test func aDriveWithoutPartitionsIsForgottenWhenUnplugged() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)
    await b.read(1, Bench.goodReply())
    #expect(b.model.selectedReport != nil)
    b.model.settleTime = 0
    b.devices.adapters = []
    b.devices.changed?()
    b.devices.plugIn(1, key: nil)                    // it may be another drive now
    b.devices.changed?()
    #expect(b.model.condition(b.model.drives[0]) == .unread)
}

@MainActor @Test func aDriveThatIsGoneIsListedAsNotConnected() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    await b.read(1, Bench.goodReply())
    #expect(b.model.absent.isEmpty)
    b.devices.adapters = []
    b.devices.changed?()
    #expect(b.model.absent.count == 1)
    #expect(b.model.selectedReport?.driveKey == "K@9")   // still on screen
    #expect(b.model.selectedDrive == nil)
}

@MainActor @Test func aDriveThatTakesAMomentToReturnKeepsItsReport() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)
    let away = b.devices.adapters
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.devices.adapters = []                          // released, and macOS hasn't found its disks yet
    b.reader.finish(Bench.goodReply())
    await b.until { b.model.job == nil }
    #expect(b.model.selectedReport != nil)
    #expect(b.model.selection == .drive(1))
    b.devices.adapters = away
    b.devices.changed?()
    #expect(b.model.selectedReport != nil)
    b.devices.adapters = []                          // now it's really unplugged
    b.devices.changed?()
    #expect(b.model.drives.isEmpty)
}

@MainActor @Test func stopWorksWhileTheHelperIsBeingInstalled() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.reader.slowInstall = true
    b.model.start(.extendedTest, on: b.model.drives[0])
    await b.until { b.reader.installing != nil }
    b.model.stop()
    b.reader.installing?.resume()
    await b.until { b.model.job == nil }
    #expect(b.reader.requests.isEmpty)
}

@MainActor @Test func aReadThatLearnedLessDoesNotHideAVerdict() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    await b.read(1, Bench.goodReply())
    var pages = RawPages.load(directory: Bench.folder)
    pages.smartData = nil
    pages.returnStatusSense = nil
    let poor = DriveReport.build(transport: nil, pages: pages, names: .generic(note: nil))
    #expect(poor.summary.verdict == "unknown")
    await b.read(1, HelperReply(outcome: .report, report: Data(poor.renderJSON().utf8)))
    #expect(b.model.condition(b.model.drives[0]) == .known(.healthy))
    #expect(b.model.troubles[1]?.title == "The last read got too little from the drive")
}

@MainActor @Test func aReportThatCannotBeSavedIsStillShown() async throws {
    let b = Bench()
    try Data().write(to: b.store.directory)          // a file where the folder should be
    b.devices.plugIn(1, key: "K")
    await b.read(1, Bench.goodReply())
    #expect(b.model.condition(b.model.drives[0]) == .known(.healthy))
    #expect(b.model.troubles[1]?.title == "This report couldn’t be saved")
}

@MainActor @Test func twoCopiesOfADriveKeepTheirOwnReports() async {
    let b = Bench()
    b.devices.plugIn(1, key: "SAME")
    b.devices.plugIn(2, key: "SAME")
    await b.read(1, Bench.goodReply())
    #expect(b.model.condition(b.model.drives[0]) == .known(.healthy))
    #expect(b.model.condition(b.model.drives[1]) == .unread)
}

@MainActor @Test func whenMacOSDeniesAccessTheAppSaysSoForThatDriveOnly() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.devices.plugIn(2, key: "L")
    await b.read(1, HelperReply(outcome: .denied, message: "macOS doesn't let this app use removable volumes"))
    #expect(b.model.blocked == .init(drive: 1, why: .privacy))
    #expect(b.model.troubles.isEmpty)
    b.model.dismissBlocked()
    #expect(b.model.blocked == nil)
}

@MainActor @Test func aDriveSwappedDuringAnotherDrivesTestIsNotTakenForTheOldOne() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)
    b.devices.plugIn(2, key: "K")
    await b.read(1, Bench.goodReply())
    #expect(b.model.condition(b.model.drives[0]) == .known(.healthy))
    b.model.start(.extendedTest, on: b.model.drives[1])
    await b.until { b.reader.isRunning }
    b.devices.adapters.removeFirst()
    b.devices.changed?()
    #expect(b.model.drives.map(\.id) == [2])
    b.devices.plugIn(1, key: nil)
    b.devices.changed?()
    #expect(Set(b.model.drives.map(\.id)) == [1, 2])
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    #expect(b.model.drives.first { $0.id == 1 }.map(b.model.condition) == .unread)
}

@MainActor @Test func otherDrivesComeAndGoWhileOneIsMissing() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.reader.say("  Photos did not come back. Unplug and replug the adapter.")
    b.devices.adapters = []
    b.reader.finish(Bench.goodReply())
    await b.until { b.model.job == nil }
    #expect(b.model.drives.map(\.id) == [1])         // still there, with what to do about it
    b.devices.plugIn(2, key: "L")
    b.devices.changed?()
    #expect(b.model.drives.map(\.id) == [1, 2])
    b.devices.plugIn(3, key: "K")                    // replugged into another port
    b.devices.changed?()
    #expect(b.model.drives.map(\.id) == [2, 3])
    #expect(b.model.condition(b.model.drives[1]) == .known(.healthy))
}

@MainActor private func poorReport(warning: String) -> HelperReply {
    var pages = RawPages.load(directory: Bench.folder)
    pages.smartData = nil
    pages.returnStatusSense = nil
    var poor = DriveReport.build(transport: nil, pages: pages, names: .generic(note: nil))
    poor.summary.findings.append(.init(level: "warning", message: warning))
    return HelperReply(outcome: .report, report: Data(poor.renderJSON().utf8))
}

@MainActor @Test func aFailedSelfTestIsShownEvenWithoutAVerdict() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    await b.read(1, Bench.goodReply())
    await b.read(1, poorReport(warning: "The last self-test failed. Back up this drive."))
    #expect(b.model.selectedReport?.report.summary.findings.contains { $0.message.hasPrefix("The last self-test failed") } == true)
    #expect(b.model.condition(b.model.drives[0]) == .known(.unknown))
}

@MainActor @Test func aFailingDriveStaysFailingAndTheNewWarningIsMentioned() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    var failing = DriveReport.build(transport: nil, pages: RawPages.load(directory: Bench.folder), names: .generic(note: nil))
    failing.selfAssessment = "failing"
    failing.summary.verdict = "failing"
    await b.read(1, HelperReply(outcome: .report, report: Data(failing.renderJSON().utf8)))
    await b.read(1, poorReport(warning: "The last self-test failed. Back up this drive."))
    #expect(b.model.condition(b.model.drives[0]) == .known(.failing))
    #expect(b.model.troubles[1]?.text.contains("The last self-test failed.") == true)
}

@MainActor @Test func aDriveWithoutAKeyIsListedOnceItIsGone() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)
    b.model.settleTime = 0
    await b.read(1, Bench.goodReply())
    await b.read(1, Bench.goodReply())
    #expect(b.model.absent.isEmpty)
    b.devices.adapters = []
    b.devices.changed?()
    #expect(b.model.absent.count == 1)
    #expect(AppModel(devices: b.devices, reader: b.reader, store: b.store).absent.count == 1)
}

private func checked(disk: String = "disk4", size: UInt64 = 9, _ change: (inout ReadCheck.Result) -> Void = { _ in }) -> HelperReply {
    var r = ReadCheck.Result()
    r.bytesRead = size
    r.seconds = 3
    change(&r)
    let report = ReadCheckReport(device: .init(kind: .flashDrive, name: "Stick", disk: disk, capacityBytes: size), result: r)
    return HelperReply(outcome: .report, report: Data(report.renderJSON().utf8))
}
@MainActor private extension Bench {
    func check(_ reply: HelperReply) async {
        model.start(.check, on: model.drives[0])
        await until { reader.isRunning }
        reader.finish(reply)
        await until { model.job == nil }
    }
}

@MainActor @Test func aStickIsNotAskedForHealthDataButCanBeChecked() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    #expect(b.model.condition(b.model.drives[0]) == .unchecked)
    await b.check(checked())
    #expect(b.reader.requests == [HelperRequest(checkDisk: 4)])
    #expect(b.model.condition(b.model.drives[0]) == .readable)
    #expect(b.model.check(b.model.drives[0])?.report.outcome == .passed)
    // Another launch still knows.
    let later = AppModel(devices: b.devices, reader: b.reader, store: b.store)
    #expect(later.condition(later.drives[0]) == .readable)
    #expect(later.absent.isEmpty)
}

@MainActor @Test func unreadableAreasShowUntilACheckPasses() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    #expect(b.model.condition(b.model.drives[0]) == .damaged)
    await b.check(checked())
    #expect(b.model.condition(b.model.drives[0]) == .readable)
}

@MainActor @Test func aStickPulledOutDuringItsCheckIsGoneAtOnce() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    b.model.start(.check, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    #expect(b.model.job?.away.isEmpty == true)
    b.devices.adapters = []
    b.devices.changed?()
    #expect(b.model.drives.isEmpty)
    b.reader.finish(checked { $0.ending = .disconnected })
    await b.until { b.model.job == nil }
    #expect(b.model.drives.isEmpty && b.model.selection == nil)
}

@MainActor @Test func aCheckOfAnotherDiskIsNotTakenForThisOne() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    await b.check(checked(size: 10))
    #expect(b.model.check(b.model.drives[0]) == nil)
    #expect(b.model.troubles[1 | 1 << 32]?.title == "The check didn’t work")
}

@MainActor @Test func aStickWithoutHealthDataDoesNotBlameTheAdapter() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    #expect(b.reader.requests.last?.anyway == true)
    let empty = DriveReport.build(transport: nil, pages: RawPages(), names: .generic(note: nil))
    b.reader.finish(HelperReply(outcome: .report, report: Data(empty.renderJSON().utf8)))
    await b.until { b.model.job == nil }
    #expect(b.model.troubles.values.first?.title == "It has no health data")
}

@MainActor @Test func aFailingDriveStaysFailingAfterAGoodCheck() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    var failing = DriveReport.build(transport: nil, pages: RawPages.load(directory: Bench.folder), names: .generic(note: nil))
    failing.selfAssessment = "failing"
    failing.summary.verdict = "failing"
    await b.read(1, HelperReply(outcome: .report, report: Data(failing.renderJSON().utf8)))
    await b.check(checked())
    #expect(b.model.condition(b.model.drives[0]) == .known(.failing))
}

@MainActor @Test func anUnfinishedCheckDoesNotHideTheOneBeforeIt() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    await b.check(checked { $0.ending = .disconnected; $0.bytesRead = 1 })
    #expect(b.model.condition(b.model.drives[0]) == .damaged)
    #expect(b.model.troubles.values.first?.title == "The check didn’t finish")
    let later = AppModel(devices: b.devices, reader: b.reader, store: b.store)
    #expect(later.condition(later.drives[0]) == .damaged)
}

@MainActor @Test func theMenuOnlyReadsRealDrives() {
    let b = Bench()
    b.devices.plugIn(1, key: "D")
    b.devices.plugInStick(2, key: "K")
    b.devices.plugInReader(3, slots: [0])
    b.model.refresh()
    #expect(b.model.drives.map(b.model.offersRead) == [true, false, false])
    #expect(!b.model.offersRead(nil))
}

@MainActor @Test func aCheckGoesOnWhenTheOtherCardIsTakenOut() async {
    let b = Bench()
    b.devices.plugInReader(1, slots: [0, 1])
    b.model.refresh()
    let second = b.model.drives[1]
    b.model.selection = .drive(second.id)
    b.model.start(.check, on: second)
    await b.until { b.reader.isRunning }
    b.devices.adapters = []
    b.devices.plugInReader(1, slots: [1])
    b.devices.changed?()
    #expect(b.model.selection == .drive(second.id) && b.model.condition(b.model.drives[0]) == .busy)
    b.reader.finish(checked(disk: "disk21"))
    await b.until { b.model.job == nil }
    #expect(b.model.condition(b.model.drives[0]) == .readable)
}

@MainActor @Test func aDriveOnItsWayBackStaysDuringACheckOfAnother() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)
    b.devices.plugInStick(5, key: "K")
    b.model.refresh()
    let all = b.devices.adapters
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.devices.adapters = [all[1]]                        // taken from macOS
    b.reader.finish(Bench.goodReply())
    await b.until { b.model.job == nil }
    b.model.start(.check, on: b.model.drives.first { $0.kind == .flashDrive }!)
    await b.until { b.reader.isRunning }
    b.model.refresh()
    #expect(b.model.drives.count == 2)
    b.devices.adapters = all
    b.model.refresh()
    #expect(b.model.drives.first { $0.kind == .drive }.flatMap(b.model.latest) != nil)
    b.reader.finish(checked(disk: "disk8"))
    await b.until { b.model.job == nil }
}

@MainActor @Test func aResultIsNotShownForAnotherStickInTheSamePlace() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "A")
    b.model.refresh()
    b.model.start(.check, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.devices.adapters = [AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: 1,
                                      disks: [DiskInfo(bsdName: "disk30", content: "", isWhole: true, isVirtual: false, sizeBytes: 9)], kind: .flashDrive)]
    b.devices.changed?()
    b.reader.finish(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    await b.until { b.model.job == nil }
    #expect(b.model.condition(b.model.drives[0]) == .unchecked)
}

@MainActor @Test func aResultStaysWhenVolumesAreMounted() async {
    // An MBR card gets its key from what is mounted.
    let b = Bench()
    b.devices.plugInStick(1, key: nil)
    b.model.refresh()
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    for key in ["K", "K2"] {
        b.devices.adapters = []
        b.devices.plugInStick(1, key: key)
        b.model.refresh()
        #expect(b.model.condition(b.model.drives[0]) == .damaged)
    }
}

@MainActor @Test func unreadableAreasComeBeforeAHealthyReport() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, Bench.goodReply())
    #expect(b.model.damage(b.model.drives[0]) == nil)
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    #expect(b.model.damage(b.model.drives[0])?.headline == "Copy your files off it now")
}

@MainActor @Test func oneCheckedDriveDoesNotSpeakForTheWholeDock() async {
    let b = Bench()
    b.devices.adapters = [AdapterInfo(product: "Dock", vendorID: 1, productID: 2, serial: "", locationID: 1, disks: [
        DiskInfo(bsdName: "disk5", content: "", isWhole: true, isVirtual: false, sizeBytes: 7, unit: 1),
        DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: 9)])]
    b.model.refresh()
    #expect(b.model.drives[0].disk == "disk4")           // the one that a read is about
    await b.check(checked())
    #expect(b.model.check(b.model.drives[0])?.report.outcome == .passed)
    #expect(b.model.condition(b.model.drives[0]) == .unread)
}

@MainActor @Test func clearedHistoryIsGoneFromTheWindowToo() async throws {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, Bench.goodReply())
    await b.check(checked())
    try b.model.clearHistory { try FileManager.default.removeItem(at: $0) }
    #expect(b.model.condition(b.model.drives[0]) == .unread)
    #expect(b.model.saved.isEmpty && b.model.checks.isEmpty)
    #expect(b.model.selection == .drive(1))
}

@MainActor @Test func reportsGoToTheNewFolderAfterAMove() async throws {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, Bench.goodReply())
    let new = b.store.directory.appendingPathComponent("New")
    try b.model.moveReports(to: new)
    #expect(b.model.latest(b.model.drives[0])?.folder.path.hasPrefix(new.path) == true)
    #expect(b.preferences.reportsFolder?.path == new.path)
    await b.read(1, Bench.goodReply())
    #expect(ReportStore(directory: new).all().count == 2)
}

@MainActor @Test func volumesOpenInFinderOnlyWhileTheyAreThere() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)                        // disk4s1, "Photos"
    b.model.refresh()
    #expect(b.model.openable(b.model.drives[0]).map(\.name) == ["Photos"])
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    #expect(b.model.openable(b.model.drives[0]).isEmpty) // it is offline now
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    b.model.start(.check, on: b.model.drives[0])         // and a check leaves it alone
    #expect(b.model.openable(b.model.drives[0]).count == 1)
    await b.until { b.reader.isRunning }
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
}

@MainActor @Test func reportsInAFolderThatIsNotThereAreNotLeftBehindSilently() async throws {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, Bench.goodReply())
    let archive = b.store.directory.appendingPathComponent("Archive"), away = b.store.directory.appendingPathComponent("Away")
    try b.model.moveReports(to: archive)
    try FileManager.default.moveItem(at: archive, to: away)          // unplugged
    #expect(throws: (any Error).self) { try b.model.moveReports(to: nil) }
    #expect(b.preferences.reportsFolder?.path == archive.path)
    // Unless the user says so.
    try b.model.moveReports(to: nil, leavingTheOldOnes: true)
    #expect(b.preferences.reportsFolder == nil && ReportStore(directory: away).all().count == 1)
}

@MainActor @Test func aReportThatCouldNotBeSavedIsSavedInTheNewFolder() async throws {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    try Data().write(to: b.store.directory)                          // a file where the folder should be
    await b.read(b.model.drives[0].id, Bench.goodReply())
    await b.check(checked())
    #expect(b.model.troubles.values.first?.title == "This result couldn’t be saved")
    let new = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-new-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: new) }
    try b.model.moveReports(to: new)
    #expect(b.model.latest(b.model.drives[0]) != nil && b.model.check(b.model.drives[0]) != nil)
    #expect(ReportStore(directory: new).all().count == 1 && ReportStore(directory: new).checks().count == 1)
}

@MainActor @Test func aDriveWithoutAKeyKeepsItsReportAfterAMove() async throws {
    let b = Bench()
    b.devices.adapters = [AdapterInfo(product: "Blank", vendorID: 1, productID: 2, serial: "", locationID: 1,
                                      disks: [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: 9)])]
    b.model.refresh()
    await b.read(1, Bench.goodReply())
    let new = b.store.directory.appendingPathComponent("New")
    try b.model.moveReports(to: new)
    #expect(b.model.latest(b.model.drives[0])?.folder.path.hasPrefix(new.path) == true)
    #expect(b.model.absent.isEmpty)
    // Nor does a failed attempt to clear make it forget.
    struct Full: Error {}
    #expect(throws: Full.self) { try b.model.clearHistory { _ in throw Full() } }
    #expect(b.model.latest(b.model.drives[0]) != nil)
}

@MainActor @Test func finderIsNotOfferedAVolumeThatIsNotBack() async {
    let b = Bench()
    b.devices.plugIn(1, key: nil)                                    // has "Photos"
    b.model.refresh()
    let all = b.devices.adapters
    b.model.start(.read, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.devices.adapters = []
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    #expect(b.model.drives.count == 1 && b.model.openable(b.model.drives[0]).isEmpty)
    b.devices.adapters = all
    b.model.refresh()
    #expect(b.model.openable(b.model.drives[0]).count == 1)
    // Ejected during a check.
    let before = b.model.drives[0]
    b.model.start(.check, on: before)
    await b.until { b.reader.isRunning }
    b.devices.adapters = [AdapterInfo(product: "Adapter 1", vendorID: 1, productID: 2, serial: "", locationID: 1,
                                      disks: [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: 9)])]
    b.model.refresh()
    #expect(b.model.openable(before).isEmpty)
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
}

@MainActor @Test func nothingStartsWhileTheHelperIsBeingTurnedOff() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    let off = Task { try await b.model.removeHelper() }
    await b.until { b.reader.removing != nil }
    b.model.start(.read, on: b.model.drives[0])
    #expect(b.model.job == nil)
    b.reader.removing?.resume()
    _ = await off.result
    #expect(b.model.helper == .notInstalled)
}

@MainActor @Test func theUsualFolderIsTheOneItWasGiven() throws {
    // So that the demo can't reach the real reports.
    let b = Bench()
    try b.model.moveReports(to: b.store.directory.appendingPathComponent("New"))
    try b.model.moveReports(to: nil)
    #expect(b.model.store.directory == b.store.directory)
}

@MainActor private final class FakeNotifier: Notifier {
    var asked = 0
    var told: [(notice: Notice, subject: Subject)] = []
    func prepare() { asked += 1 }
    func tell(_ notice: Notice, about subject: Subject) { told.append((notice, subject)) }
}

@MainActor @Test func theEndOfACheckIsAnnounced() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    await b.check(checked())
    #expect(n.asked == 1)
    #expect(n.told.map(\.notice) == [Notice(title: "All of it could be read", body: "Stick, Photos")])
    #expect(n.told.first?.subject.drive == b.model.drives[0])
    // Bad news, even if the result couldn't be saved.
    try? FileManager.default.removeItem(at: b.store.directory)
    try? Data().write(to: b.store.directory)
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    #expect(n.told.last?.notice.title == "Copy your files off it now")
    await b.check(HelperReply(outcome: .failed, message: "no answer"))
    #expect(n.told.last?.notice.title == "The check didn’t work")
}

@MainActor @Test func aSelfTestIsAnnouncedWithItsResult() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: nil)                                    // has "Photos"
    b.model.refresh()
    var r = DriveReport.build(transport: nil, pages: RawPages.load(directory: Bench.folder), names: .generic(note: nil))
    r.selfTests = [try! JSONDecoder().decode(SelfTest.self, from: Data(#"{"typeCode":1,"type":"short","result":"passed","percentLeft":0,"loggedHours":5}"#.utf8))]
    b.model.start(.shortTest, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.reader.finish(HelperReply(outcome: .report, report: Data(r.renderJSON().utf8)))
    await b.until { b.model.job == nil }
    #expect(n.told.count == 1)
    #expect(n.told.first?.notice.title.hasPrefix("Self-test: ") == true)
    #expect(n.told.first?.notice.body.contains("Photos") == true)
}

@MainActor @Test func whatTheUserSeesOrDidThemselvesIsNotAnnounced() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, Bench.goodReply())                               // seconds, not hours
    #expect(n.asked == 0)
    b.model.start(.check, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    b.model.stop()
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    await b.check(HelperReply(outcome: .denied))                     // the window asks for something instead
    #expect(n.told.isEmpty)
    b.preferences.announces = false
    let asked = n.asked
    await b.check(checked())
    #expect(n.told.isEmpty && n.asked == asked)
}

@MainActor @Test func aCheckOfAStickThatWentAwayIsAnnounced() async {
    for key in ["K", nil] {
        let b = Bench(), n = FakeNotifier()
        b.model.notifier = n
        b.devices.plugInStick(1, key: key)
        b.model.refresh()
        for change: (inout ReadCheck.Result) -> Void in [{ $0.ending = .disconnected; $0.bytesRead = 4 }, { $0.unreadable = [.init(offset: 0, length: 4)] }] {
            b.model.start(.check, on: b.model.drives[0])
            await b.until { b.reader.isRunning }
            let stick = b.devices.adapters
            b.devices.adapters = []                                  // macOS notices before the command does
            b.devices.changed?()
            b.reader.finish(checked(change))
            await b.until { b.model.job == nil }
            b.devices.adapters = stick
            b.devices.changed?()
        }
        #expect(n.told.map(\.notice.title) == ["The check didn’t finish", "Copy your files off it now"])
    }
}

@MainActor private extension HelperReply {
    static var selfTested: HelperReply {
        var r = DriveReport.build(transport: nil, pages: RawPages.load(directory: Bench.folder), names: .generic(note: nil))
        r.selfTests = [try! JSONDecoder().decode(SelfTest.self, from: Data(#"{"typeCode":1,"type":"short","result":"passed","percentLeft":0,"loggedHours":5}"#.utf8))]
        return HelperReply(outcome: .report, report: Data(r.renderJSON().utf8))
    }
}
@MainActor private extension Bench {
    /// On a drive that has "Photos".
    func selfTest(_ reply: HelperReply, saying: [String] = []) async {
        model.start(.extendedTest, on: model.drives[0])
        await until { reader.isRunning }
        saying.forEach(reader.say)
        reader.finish(reply)
        await until { model.job == nil }
    }
}

@MainActor @Test func aVolumeThatStaysAwayIsPartOfTheNews() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    let missing = ["warning: Photos did not come back. Replug the drive."]
    var progress = JobProgress(operation: .extendedTest)
    missing.forEach { progress.take($0) }
    #expect(!progress.notBack.isEmpty)
    await b.selfTest(.selfTested, saying: missing)
    #expect(n.told.last?.notice.title.hasPrefix("Self-test: ") == true)
    #expect(n.told.last?.notice.body.hasPrefix("Not everything came back. ") == true)
    // Nor does it hide that the test itself failed.
    await b.selfTest(HelperReply(outcome: .failed, message: "lost track"), saying: missing)
    #expect(n.told.last?.notice.title == "The self-test didn’t work")
    #expect(n.told.last?.notice.body.hasPrefix("Not everything came back. ") == true)
}

@MainActor @Test func aJobThatSomethingElseStoppedIsAnnounced() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.selfTest(HelperReply(outcome: .stopped))
    await b.check(HelperReply(outcome: .stopped))
    #expect(n.told.map(\.notice.title) == ["The self-test was stopped", "The check was stopped"])
    #expect(b.model.troubles[1]?.title == "The check was stopped")
}

@MainActor @Test func turningAnnouncementsOnAsksMacOS() {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.model.setAnnounces(false)
    #expect(n.asked == 0 && !b.preferences.announces)
    b.model.setAnnounces(true)
    #expect(n.asked == 1 && b.preferences.announces)
}

@MainActor @Test func aClickedNotificationShowsItsOwnDrive() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: "A")
    b.model.refresh()
    await b.selfTest(.selfTested)
    let a = n.told[0].subject, report = b.model.saved[0].folder
    b.model.settleTime = 0
    func now(_ plug: () -> Void) async {
        try? await Task.sleep(nanoseconds: 50_000_000)
        b.devices.adapters = []
        plug()
        b.model.refresh()
        b.model.selection = nil
        b.model.show(a)
    }
    b.model.show(a)
    #expect(b.model.selection == .drive(1))
    b.model.start(.read, on: b.model.drives[0])                      // ends the wait for the drives to return
    await b.until { b.reader.isRunning }
    b.reader.finish(HelperReply(outcome: .failed))
    await b.until { b.model.job == nil }
    await now { b.devices.plugIn(1, key: "B"); b.devices.plugIn(2, key: "A") }
    #expect(b.model.selection == .drive(2))                          // it moved
    await now { b.devices.plugIn(1, key: "B") }
    #expect(b.model.selection == .saved(report))                     // it's gone, but its report isn't
    await now {}
    #expect(b.model.selection == .saved(report))
}

@MainActor @Test func aClickOnTheNoticeOfAStickThatIsGoneShowsNoOther() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugInStick(1, key: "A")
    b.devices.plugIn(2, key: "C")
    b.model.refresh()
    await b.check(checked())
    b.devices.adapters = []
    b.devices.plugInStick(1, key: "B")
    b.devices.plugIn(2, key: "C")
    b.model.refresh()
    b.model.selection = .drive(2)
    b.model.show(n.told[0].subject)
    #expect(b.model.selection == .drive(2))
}

@MainActor @Test func whatIsKnownStaysOnScreenDuringAJob() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    func stick(_ location: Int, speed: UInt64) -> AdapterInfo {
        AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: location,
                    disks: [DiskInfo(bsdName: "disk2\(location)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, errors: 0)],
                    kind: .flashDrive, linkSpeed: speed)
    }
    b.devices.adapters += [stick(2, speed: 5_000_000_000), stick(3, speed: 0)]
    b.model.refresh()
    let drive = b.model.drives.first { $0.location == 1 }!, fast = b.model.drives.first { $0.location == 2 }!, unknown = b.model.drives.first { $0.location == 3 }!
    #expect(b.model.known(fast)?.title == "About this flash drive")
    // The count is from before the check, and would contradict what it finds.
    #expect(b.model.known(fast)?.facts.map(\.label) == ["Connection"])
    #expect(fast.facts().count == 2)
    #expect(b.model.known(unknown) == nil)
    await b.read(1, Bench.goodReply())
    #expect(b.model.known(drive)?.title.hasPrefix("From the last read, ") == true)
    #expect(b.model.known(drive)?.facts == b.model.latest(drive).map { ReportText($0.report).facts })
}

@MainActor private extension HelperReply {
    /// A drive that says it is failing.
    static var failing: HelperReply { changed { $0.summary.verdict = "failing" } }
    /// Not enough to tell, but with a passed self-test.
    static var poor: HelperReply {
        changed {
            $0.summary.verdict = "unknown"
            $0.summary.findings = []
            $0.selfTests = [try! JSONDecoder().decode(SelfTest.self, from: Data(#"{"typeCode":1,"type":"short","result":"passed","percentLeft":0,"loggedHours":5}"#.utf8))]
        }
    }
    static func changed(_ change: (inout DriveReport) -> Void) -> HelperReply {
        var r = DriveReport.build(transport: nil, pages: RawPages.load(directory: Bench.folder), names: .generic(note: nil))
        change(&r)
        return HelperReply(outcome: .report, report: Data(r.renderJSON().utf8))
    }
}

@MainActor @Test func aFailingDriveStaysBadNews() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    let drive = b.model.drives[0]
    await b.read(1, .failing)
    let headline = ReportText(b.model.latest(drive)!.report).headline
    #expect(b.model.condition(drive) == .known(.failing))
    #expect(b.model.known(drive)?.warning == headline)
    #expect(b.model.known(drive)?.urgent == true)
    await b.selfTest(.poor)
    #expect(b.model.condition(drive) == .known(.failing))
    #expect(n.told.last?.notice.title == headline)
    #expect(n.told.last?.notice.body.hasPrefix("The self-test is over. ") == true)
    await b.check(checked())
    #expect(n.told.last?.notice.title == headline)
    #expect(n.told.last?.notice.body.hasPrefix("The check is over. ") == true)
}

@MainActor @Test func whatIsKnownIncludesWhatACheckFound() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    #expect(b.model.known(b.model.drives[0]) == nil)
    await b.check(checked { $0.unreadable = [.init(offset: 0, length: 4)] })
    #expect(b.model.known(b.model.drives[0])?.warning == "Copy your files off it now")
}

@MainActor @Test func aReportWithoutFactsMakesNoEmptySection() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, .changed {
        $0.summary.verdict = "unknown"
        $0.summary.lifeUsedPercent = nil
        $0.summary.lifeUsedSources = []
        $0.summary.powerOnHours = nil
        $0.summary.powerCycles = nil
        $0.summary.bytesWritten = nil
        $0.summary.bytesRead = nil
        $0.summary.temperatureCelsius = nil
        $0.summary.findings = []
        $0.attributes = []
        $0.selfTests = nil
    })
    #expect(b.model.latest(b.model.drives[0]).map { ReportText($0.report).facts.isEmpty } == true)
    #expect(b.model.known(b.model.drives[0]) == nil)
}

@MainActor @Test func aClickPrefersTheRightStickToOneWithoutAKey() async {
    let b = Bench(), n = FakeNotifier()
    b.model.notifier = n
    b.devices.plugInStick(1, key: "A")
    b.model.refresh()
    await b.check(checked())
    b.devices.adapters = []
    b.devices.plugInStick(2, key: "A")
    b.devices.adapters.append(AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: 1,
                                          disks: [DiskInfo(bsdName: "disk30", content: "", isWhole: true, isVirtual: false, sizeBytes: 9)], kind: .flashDrive))
    b.model.refresh()
    #expect(b.model.drives.first { $0.location == 1 }?.key == nil)
    b.model.show(n.told[0].subject)
    #expect(b.model.selectedDrive?.location == 2)
}

@MainActor @Test func aDriveToWatchIsNoEmergency() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    b.model.refresh()
    await b.read(1, .changed { $0.summary.verdict = "watch" })
    let known = b.model.known(b.model.drives[0])
    #expect(known?.warning == ReportText(b.model.latest(b.model.drives[0])!.report).headline)
    #expect(known?.urgent == false)
}

// MARK: - The sidebar

@MainActor @Test func theSidebarSaysWhatMattersMostAboutADrive() async {
    let b = Bench()
    b.devices.plugIn(1, key: "K")
    func line() -> String { b.model.sidebarLine(b.model.drives[0]) }
    let size = b.model.drives[0].size
    func badge() -> Status? { b.model.sidebarBadge(b.model.drives[0]) }
    #expect(line() == "\(size), Photos" && badge() == .condition(.unread), "the symbol says that it wasn't read")
    b.model.start(.shortTest, on: b.model.drives[0])
    await b.until { b.reader.isRunning }
    #expect(badge() == .condition(.busy))
    b.reader.say("  60% left")
    #expect(line() == "Testing itself, 40%")
    b.model.stop()
    #expect(line() == "Stopping")
    b.reader.finish(HelperReply(outcome: .stopped))
    await b.until { b.model.job == nil }
    await b.read(1, Bench.goodReply())
    #expect(line() == "\(size), Photos" && badge() == .condition(.known(.healthy)))
    // Another one, with nothing mounted.
    b.devices.plugIn(2, key: "L")
    b.model.refresh()
    let other = b.model.drives[1]
    #expect(b.model.sidebarLine(other) == "\(other.size), not read yet" && b.model.sidebarBadge(other) == .condition(.unread))
}

@MainActor @Test func aStickThatNobodyCheckedHasNoSymbolThatCouldPassForNews() async {
    let b = Bench()
    b.devices.plugInStick(1, key: "K")
    b.model.refresh()
    let stick = b.model.drives[0], size = stick.size
    #expect(b.model.sidebarBadge(stick) == nil && b.model.sidebarLine(stick) == "\(size), Photos")
    await b.check(checked())
    #expect(b.model.sidebarBadge(stick) == .condition(.readable))
}
