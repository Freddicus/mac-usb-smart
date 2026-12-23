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
    func openApprovalSettings() {}
    func stop() { stops += 1 }
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply {
        requests.append(request)
        self.progress = progress
        return await withCheckedContinuation { waiting = $0 }
    }
    func say(_ line: String) { progress?(line) }
    func finish(_ reply: HelperReply) { waiting?.resume(returning: reply); waiting = nil }
    var isRunning: Bool { waiting != nil }
}

@MainActor private final class Bench {
    let devices = FakeDevices(), reader = FakeReader()
    let store = ReportStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-bench-\(UUID().uuidString)"))
    lazy var model = AppModel(devices: devices, reader: reader, store: store)
    deinit { try? FileManager.default.removeItem(at: store.directory) }

    func until(_ what: () -> Bool) async {
        for _ in 0..<500 where !what() { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(what(), "timed out")
    }
    func read(_ location: UInt32 = 1, _ reply: HelperReply) async {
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
