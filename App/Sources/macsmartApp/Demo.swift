import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices

extension AppModel {
    static func forLaunch() -> AppModel {
        #if DEBUG
        if let demo = Demo.fromEnvironment() { return demo.model() }
        #endif
        return AppModel(devices: USBDevices(), reader: HelperClient(), store: .standard)
    }
}

#if DEBUG
private extension DriveReport {
    mutating func clearSummary(_ verdict: String) {
        summary.verdict = verdict
        summary.lifeUsedPercent = nil
        summary.lifeUsedSources = []
        summary.powerOnHours = nil
        summary.powerCycles = nil
        summary.bytesWritten = nil
        summary.bytesRead = nil
        summary.temperatureCelsius = nil
        summary.findings = []
    }
}

/// Every screen without a drive or the helper, for working on the design:
///   swift Scripts/build-app.swift --debug
///   MACSMART_DEMO=healthy MACSMART_FIXTURES=Tests/MacSmartCoreTests/Fixtures \
///     .build/app-debug/macsmart.app/Contents/MacOS/macsmartApp
/// MACSMART_LOOK=light or dark overrides the system's appearance. MACSMART_PICTURE=file.png saves a
/// picture of the window and quits, which works even while the Mac is locked; MACSMART_SIZE=760x520
/// sets the window's size first, and MACSMART_FRONT=1 brings it to the front, for a picture of an active window.
/// Screens: healthy, unread, watch, failing, unknown, reading, testing, approval, privacy, error, empty, readings.
@MainActor final class Demo: DeviceSource, DriveReader {
    let screen: String
    let fixtures: URL
    var state: HelperState { screen == "approval" ? .needsApproval : screen == "unread" ? .notInstalled : .ready }

    static func fromEnvironment() -> Demo? {
        let env = ProcessInfo.processInfo.environment
        guard let screen = env["MACSMART_DEMO"], let f = env["MACSMART_FIXTURES"] else { return nil }
        return Demo(screen: screen, fixtures: URL(fileURLWithPath: f))
    }

    init(screen: String, fixtures: URL) {
        self.screen = screen
        self.fixtures = fixtures
    }

    func model() -> AppModel {
        let store = ReportStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-demo-\(getpid())"))
        func save(_ fixture: String, key: String, _ change: (inout DriveReport) -> Void = { _ in }) {
            let pages = RawPages.load(directory: fixtures.appendingPathComponent(fixture))
            var r = DriveReport.build(transport: "UAS", pages: pages, names: (try? DriveDBLoader.load(.automatic)) ?? .generic(note: nil))
            r.selfTests = []
            change(&r)
            _ = try? store.save(r, pages: pages, date: Date().addingTimeInterval(-300), driveKey: groups().flatMap(\.drives).compactMap(\.key).first { $0.hasPrefix(key + "@") }, adapter: "Insignia NS-PACS2B25(-C)")
        }
        switch screen {
        case "empty": break
        case "unread", "reading", "approval", "privacy", "error": save("crucial-m4", key: "A")
        case "watch":
            save("transcend-ssd220s", key: "B")
            save("crucial-m4", key: "A") {
                $0.summary.verdict = "watch"
                $0.summary.findings = [.init(level: "warning", message: "3 reallocated sectors: the drive has replaced areas that went bad. Watch whether this grows.", attributeID: 5)] + $0.summary.findings
            }
        case "failing":
            save("transcend-ssd220s", key: "B")
            save("crucial-m4", key: "A") {
                $0.selfAssessment = "failing"
                $0.drive?.model = "Example 1 TB"
                $0.drive?.isSolidState = false
                $0.drive?.rotationRate = 7200
                $0.drive?.capacityBytes = 1_000_204_886_016
                $0.clearSummary("failing")
                $0.summary.powerOnHours = 41_220
                $0.summary.powerCycles = 1902
                $0.summary.temperatureCelsius = 44
                $0.summary.findings = [
                    .init(level: "warning", message: "1204 reallocated sectors: the drive has replaced areas that went bad. Watch whether this grows."),
                    .init(level: "warning", message: "88 sectors waiting to be reallocated (unreadable right now). Back up this drive."),
                ]
            }
        case "unknown": save("crucial-m4", key: "A") {
            $0.clearSummary("unknown")
            $0.attributes = []
            $0.statistics = []
            $0.selfTests = nil
            $0.problems = ["SMART READ DATA: the adapter returned 0 of 512 bytes"]
        }
        default: save("transcend-ssd220s", key: "B"); save("crucial-m4", key: "A")
        }
        let model = AppModel(devices: self, reader: self, store: store)
        if let drive = model.drives.first(where: { ["unread", "reading", "approval", "privacy", "error"].contains(screen) == ($0.key?.hasPrefix("B@") == true) }) {
            model.selection = .drive(drive.id)
            if ["reading", "error", "approval", "privacy"].contains(screen) { model.start(.read, on: drive) }
            if screen == "testing" { model.start(.extendedTest, on: drive) }
        }
        if let look = ProcessInfo.processInfo.environment["MACSMART_LOOK"] {
            DispatchQueue.main.async { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        }
        if screen == "readings" { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.readings = model.selectedReport } }
        if let path = ProcessInfo.processInfo.environment["MACSMART_PICTURE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Demo.resize() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { Demo.savePicture(to: path); exit(0) }
        }
        return model
    }

    private static func resize() {
        let size = (ProcessInfo.processInfo.environment["MACSMART_SIZE"] ?? "1120x780").split(separator: "x").compactMap { Double($0) }
        guard size.count == 2, let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
        window.setFrame(NSRect(x: 100, y: 100, width: size[0], height: size[1]), display: true)
        if ProcessInfo.processInfo.environment["MACSMART_FRONT"] != nil {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// The window draws itself, so there is no need for the screen. A sheet is drawn in its place.
    private static func savePicture(to path: String) {
        guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
        guard let view = (window.attachedSheet ?? window).contentView?.superview,
              let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        try? picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func groups() -> [DriveGroup] {
        guard screen != "empty" else { return [] }
        func adapter(_ location: Int, _ size: UInt64, _ key: String) -> AdapterInfo {
            AdapterInfo(product: "Insignia NS-PACS2B25(-C)", vendorID: 0x6655, productID: 0xa578, serial: "", locationID: location, disks: [
                DiskInfo(bsdName: "disk\(location)", content: "", isWhole: true, isVirtual: false, sizeBytes: size),
                DiskInfo(bsdName: "disk\(location)s1", content: "", isWhole: false, isVirtual: false, uuid: key),
                DiskInfo(bsdName: "disk9s1", content: "", isWhole: false, isVirtual: true),
            ], raidSets: ["SET"])
        }
        return DriveList.groups(adapters: [adapter(1, screen == "failing" ? 1_000_204_886_016 : 256_060_514_304, "A"), adapter(2, 480_103_981_056, "B")], mounted: ["disk9s1": MountedVolume(name: "Jam Pool", path: "/")])
    }
    func watch(_ changed: @escaping @MainActor () -> Void) {}
    func install() async throws {}
    func openApprovalSettings() {}
    func stop() {}
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply {
        progress("Unmounting Jam Pool (/Volumes/Jam Pool)...")
        if screen == "privacy" { return HelperReply(outcome: .denied) }
        if screen == "error" {
            return HelperReply(outcome: .failed, message: "could not unmount Jam Pool: it is in use by an app. Close anything using it and try again.")
        }
        if request.operation != .read {
            progress("Starting the drive's extended self-test. It estimates 95 minutes.")
            progress("  60% left")
        }
        try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        return HelperReply(outcome: .stopped)
    }
}
#endif
