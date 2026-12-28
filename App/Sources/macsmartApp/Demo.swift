import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices
import MacSmartRescue
import SwiftUI

extension AppModel {
    static func forLaunch() -> AppModel {
        #if DEBUG
        if let demo = Demo.fromEnvironment() { return demo.model() }
        #endif
        Scratch.cleanUp()
        let model = AppModel(devices: USBDevices(), reader: HelperClient(), store: Preferences().store)
        // Notifications only work, and don't crash, in a real app bundle.
        if Bundle.main.bundleIdentifier != nil {
            let announcer = Announcer()
            announcer.opened = { [weak model] in model?.show($0) }
            model.notifier = announcer
        }
        return model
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
/// Screens: healthy, unread, watch, failing, unknown, reading, testing, approval, privacy, error, empty, readings,
/// and with a flash drive and two cards: stick, card, reader, checking, checked, damaged.
/// "settings" is the Settings window, with the usual choices.
/// Getting files off a card: offer, choice, copying, gone, keeps, gallery, list, saved, direct, again. They need MACSMART_IMAGE, a
/// made-up card from Scripts/demo-card.swift, and go through the same code as a real one.
/// Images: imaging, imaged, imagegap, and imagebusy, where macOS wouldn't unmount the stick. "linuxcard" is a card with
/// a Linux partition beside a mounted one, and "folders" shows that; MACSMART_IMAGE is one from Scripts/demo-linux.swift.
/// Not mounted: unmounted, mounting, refused, locked, linux. "inuse" is a stick that macOS wouldn't unmount.
/// "unreadable" is a drive with a healthy report that a check couldn't read all of.
@MainActor final class Demo: DeviceSource, DriveReader {
    let screen: String
    let fixtures: URL
    private static var settings: NSWindow?
    private static let rescues = ["offer", "choice", "copying", "gone", "keeps", "gallery", "list", "saved", "direct", "again"]
    private static let images = ["imaging", "imaged", "imagebusy", "imagegap", "linuxcard", "folders"]
    private static let unmounted = ["unmounted", "mounting", "refused", "locked", "linux"]
    private var isRescue: Bool { Demo.rescues.contains(screen) }
    private var image: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["MACSMART_IMAGE"] ?? "") }
    /// The gallery is about what is on the image, and the other screens about a card as people have them.
    private var cardSize: UInt64 {
        guard !["offer", "choice", "copying", "gone", "keeps", "linuxcard"].contains(screen), let size = try? FileManager.default.attributesOfItem(atPath: image.path)[.size] as? UInt64 else { return 7_948_206_080 }
        return size
    }
    private var hasMedia: Bool { isRescue || Demo.images.contains(screen) || Demo.unmounted.contains(screen) || ["stick", "ssdstick", "inuse", "card", "reader", "checking", "checkingcard", "checked", "damaged"].contains(screen) }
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
        if screen == "ssdstick" { save("crucial-m4", key: "M6") }
        }
        if screen == "checked" || screen == "damaged", let stick = groups().flatMap(\.drives).first(where: { $0.kind == .flashDrive }) {
            var r = ReadCheck.Result()
            r.bytesRead = stick.capacity
            r.seconds = 412
            if screen == "damaged" {
                r.unreadable = [.init(offset: 9_400_000_000, length: 131_072), .init(offset: 41_000_000_000, length: 65_536)]
                r.slow = [.init(offset: 9_300_000_000, length: 1 << 20)]
            }
            let report = ReadCheckReport(device: .init(kind: .flashDrive, name: stick.title, disk: stick.disk, capacityBytes: stick.capacity), result: r)
            try? store.save(report, date: Date().addingTimeInterval(-7200), driveKey: stick.key)
        }
        // Never the real settings or the real reports.
        let defaults = UserDefaults(suiteName: "macsmart-demo-\(screen)")!
        defaults.removePersistentDomain(forName: "macsmart-demo-\(screen)")
        if screen == "unreadable", let drive = groups().first?.drives.first {
            var r = ReadCheck.Result()
            r.bytesRead = drive.capacity - 65_536
            r.seconds = 1130
            r.unreadable = [.init(offset: 9_400_000_000, length: 65_536)]
            let report = ReadCheckReport(device: .init(kind: .drive, name: drive.title, disk: drive.disk, capacityBytes: drive.capacity), result: r)
            try? store.save(report, date: Date().addingTimeInterval(-7200), driveKey: drive.key)
        }
        let model = AppModel(devices: self, reader: self, store: store, preferences: Preferences(defaults: defaults), usualStore: store)
        if let drive = model.drives.first(where: { ["unread", "reading", "approval", "privacy", "error"].contains(screen) == ($0.key?.hasPrefix("B@") == true) }) {
            model.selection = .drive(drive.id)
            if ["reading", "error", "approval", "privacy"].contains(screen) { model.start(.read, on: drive) }
            if screen == "testing" { model.start(.extendedTest, on: drive) }
        }
        model.mountTime = 0
        model.copiesFolder = store.directory.appendingPathComponent("Copies")
        let kind: DeviceKind = isRescue ? .card : screen == "card" || screen == "checkingcard" ? .builtInCard : ["reader", "linuxcard", "folders"].contains(screen) ? .card : .flashDrive
        if hasMedia, let drive = model.drives.first(where: { $0.kind == kind }) {
            model.selection = .drive(drive.id)
            if screen.hasPrefix("checking") { model.start(.check, on: drive) }
            if isRescue, screen != "offer" { rescue(drive, model) }
            if ["mounting", "refused", "locked"].contains(screen) { model.startMount(drive) }
            if screen == "inuse" { Task { await model.unmount(drive) } }
            if screen.hasPrefix("imag") {
                try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
                model.createImage(drive, at: store.directory.appendingPathComponent("Travel, 2026-06-01.img"))
            }
            if screen == "folders" {
                model.startRescue(drive)
                model.rescues.last?.start()
            }
        }
        if let look = ProcessInfo.processInfo.environment["MACSMART_LOOK"] {
            DispatchQueue.main.async { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        }
        if screen == "readings" { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.readings = model.selectedReport } }
        if screen == "settings" {
            keepCopy(model)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                NSApp.windows.forEach { $0.orderOut(nil) }
                let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView().environmentObject(model)))
                window.title = "Settings"
                window.styleMask = [.titled, .closable]
                window.makeKeyAndOrderFront(nil)
                Demo.settings = window
            }
        }
        if let path = ProcessInfo.processInfo.environment["MACSMART_PICTURE"] {
            // It must not take the keyboard from whoever is working on this Mac.
            if ProcessInfo.processInfo.environment["MACSMART_FRONT"] == nil { DispatchQueue.main.async { NSApp.setActivationPolicy(.prohibited) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Demo.resize() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { Demo.savePicture(to: path); exit(0) }
        }
        return model
    }

    /// A copy for the list in Settings, half done.
    private func keepCopy(_ model: AppModel) {
        guard let folder = model.copiesFolder else { return }
        let url = folder.appendingPathComponent("Card in USB 3.0 Card Reader 7.9 GB.img"), pretend = Pretend(size: 7_948_206_080, image: nil, goes: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let copy = try? DeviceCopy.create(at: url, device: .init(name: "Card in USB 3.0 Card Reader", kind: "card", key: nil), size: pretend.size) else { return }
        _ = copy.fill(from: pretend)
        copy.close()
        model.copies.remember(url)
    }

    private func rescue(_ drive: DriveInfo, _ model: AppModel) {
        model.startRescue(drive)
        guard let rescue = model.rescues.last, screen != "choice" else { return }
        rescue.wantsCopy = screen != "direct"
        rescue.start()
        if screen == "keeps" {
            Task {
                // Three dropouts in one area.
                for _ in 0..<2 {
                    while rescue.phase != .paused(.gone) { try? await Task.sleep(nanoseconds: 20_000_000) }
                    if let c = rescue.candidate { rescue.goOn(with: c.drive) }
                }
            }
        }
        // Back on the card's page, with its rescue open.
        if screen == "again" { model.selection = .drive(drive.id) }
        guard ["list", "saved", "gallery"].contains(screen) else { return }
        Task {
            while rescue.summary == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
            rescue.selected = Set(rescue.visible.prefix(7).suffix(4).map(\.id))
            if screen == "list" { rescue.asList[.photo] = true }
            if screen == "saved" {
                let folder = model.store.directory.appendingPathComponent("Rescued")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                rescue.save(rescue.all, to: folder)
            }
        }
    }

    /// A card's bytes: from the image, or none of interest, and then it gets slow or goes away.
    private final class Pretend: ByteSource {
        let size: UInt64
        private let image: DeviceCopy?, goes: Bool, isQuick: Bool, gap: Bool
        init(size: UInt64, image: DeviceCopy?, goes: Bool, isQuick: Bool = false, gap: Bool = false) { self.size = size; self.image = image; self.goes = goes; self.isQuick = isQuick; self.gap = gap }
        func read(_ offset: UInt64, _ length: Int) -> Reading {
            if let image { return image.read(offset, length) }
            if isQuick { return gap && offset >> 20 == 1 << 10 ? .unreadable : .data([UInt8](repeating: 0, count: length)) }
            if offset == 1 << 30 { return .unreadable }
            if offset > size / 100 * 38 {
                if goes { return .gone }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return .data([UInt8](repeating: 0, count: length))
        }
    }

    /// Without the focus, `canBecomeMain` says no.
    private static var window: NSWindow? { NSApp.windows.first { $0.styleMask.contains(.titled) } }

    private static func resize() {
        let size = (ProcessInfo.processInfo.environment["MACSMART_SIZE"] ?? "1120x780").split(separator: "x").compactMap { Double($0) }
        guard size.count == 2, let window else { return }
        window.setFrame(NSRect(x: 100, y: 100, width: size[0], height: size[1]), display: true)
        if ProcessInfo.processInfo.environment["MACSMART_FRONT"] != nil {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// The window draws itself, so there is no need for the screen. A sheet is drawn in its place.
    private static func savePicture(to path: String) {
        guard let window = settings ?? window else { return }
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
        if hasMedia {
            func disks(_ n: Int, _ size: UInt64, errors: UInt64 = 0) -> [DiskInfo] {
                [DiskInfo(bsdName: "disk\(n)", content: "", isWhole: true, isVirtual: false, sizeBytes: size, errors: errors),
                 DiskInfo(bsdName: "disk\(n)s1", content: screen == "linux" && n == 6 ? "Linux" : "", isWhole: false, isVirtual: false, uuid: "M\(n)")]
                    + (["linuxcard", "folders"].contains(screen) && n == 7 ? [DiskInfo(bsdName: "disk7s2", content: "Linux", isWhole: false, isVirtual: false, uuid: "L7")] : [])
            }
            let card = CardInfo(makerID: 3, product: "EXMPL", type: "SDXC", made: "2021-04", serial: 1, speedClass: 10, speedMode: "UHS: SDR104", locked: true)
            let media = [
                adapter(1, 256_060_514_304, "A"),
                AdapterInfo(product: "SD card slot", vendorID: 0, productID: 0, serial: "", locationID: 0, disks: disks(5, 63_864_569_856), kind: .builtInCard, card: card),
                AdapterInfo(product: "Flash Drive", vendorID: 0x1234, productID: 0x5678, serial: "", locationID: 6,
                            disks: disks(6, ["imaged", "imagegap"].contains(screen) ? 2_004_877_312 : 64_160_000_000, errors: screen == "damaged" ? 7 : 0), kind: .flashDrive, vendor: "Example", linkSpeed: 5_000_000_000),
                AdapterInfo(product: "USB 3.0 Card Reader", vendorID: 0x1234, productID: 0x9abc, serial: "", locationID: 7, disks: disks(7, isRescue || screen == "folders" ? cardSize : 31_400_000_000), kind: .card, linkSpeed: 5_000_000_000),
            ]
            return DriveList.groups(adapters: media, mounted: ["disk9s1": MountedVolume(name: "Jam Pool", path: "/Volumes"), "disk5s1": MountedVolume(name: "CAMERA", path: "/Volumes")]
                .merging(["linuxcard", "folders"].contains(screen) ? ["disk7s1": MountedVolume(name: "boot", path: "/Volumes")] : [:]) { $1 }
                .merging(Demo.unmounted.contains(screen) || isAway ? [:] : ["disk6s1": MountedVolume(name: "Travel", path: "/Volumes")]) { $1 },
                waiting: Demo.unmounted.contains(screen) && screen != "linux" ? ["disk6s1": WaitingVolume(disk: "disk6s1", kind: screen == "locked" ? "apfs" : "exfat", name: "Travel", isEncrypted: screen == "locked")] : [:])
        }
        return DriveList.groups(adapters: [adapter(1, screen == "failing" ? 1_000_204_886_016 : 256_060_514_304, "A"), adapter(2, 480_103_981_056, "B")], mounted: ["disk9s1": MountedVolume(name: "Jam Pool", path: "/Volumes")])
    }
    func watch(_ changed: @escaping @MainActor () -> Void) {}
    func mount(_ disk: String) async -> UInt32? {
        isAway = false
        if screen.hasPrefix("imag") { return nil }
        if screen == "mounting" { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        return screen == "locked" ? 0xC04D : 0xD001
    }
    func unmount(_ disk: String) async -> UInt32? {
        guard screen.hasPrefix("imag"), screen != "imagebusy" else { return 0xC010 }
        isAway = true
        return nil
    }
    /// The stick, while an image is made of it.
    private var isAway = false
    func install() async throws {}
    func remove() async throws {}
    func openApprovalSettings() {}
    func stop() {}
    func stopLinking() {}
    func link(disk: UInt16) async -> LinkReply {
        if ["imaged", "imagegap"].contains(screen) { return .open(DeviceLink(source: Pretend(size: 2_004_877_312, image: nil, goes: false, isQuick: true, gap: screen == "imagegap")) {}) }
        if screen == "imaging" { return .open(DeviceLink(source: Pretend(size: 64_160_000_000, image: nil, goes: false)) {}) }
        let real = !["copying", "gone", "keeps"].contains(screen)
        return .open(DeviceLink(source: Pretend(size: cardSize, image: real ? try? DeviceCopy.open(image) : nil, goes: ["gone", "keeps"].contains(screen))) {})
    }
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply {
        if request.operation == .check {
            progress("Reading all of Example Flash Drive (disk6, 64.2 GB).")
            progress("  38% read")
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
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
