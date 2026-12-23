import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    enum Selection: Hashable { case drive(UInt32), saved(URL) }

    struct Job {
        let drive: DriveInfo
        /// This drive and the others of its set: macOS can't see their disks for now.
        let away: Set<UInt32>
        var progress: JobProgress
        let started = Date()
        var stopping = false
    }

    /// Something to say about the last read of a drive, above its report.
    struct Trouble: Equatable { var title, text: String }

    /// What the user has to do in System Settings before a drive can be read.
    struct Blocked: Equatable {
        enum Why { case approval, privacy }
        var drive: UInt32
        var why: Why
    }

    @Published private(set) var groups: [DriveGroup] = []
    /// Newest first.
    @Published private(set) var saved: [SavedReport] = []
    /// Folders the user opened, for this session.
    @Published private(set) var opened: [SavedReport] = []
    @Published var selection: Selection?
    @Published private(set) var job: Job?
    /// Until the drive's next read.
    @Published private(set) var troubles: [UInt32: Trouble] = [:]
    @Published private(set) var helper = HelperState.notInstalled
    @Published private(set) var blocked: Blocked?
    /// The report whose readings are open. It stays open when the drive is unplugged.
    @Published var readings: SavedReport?
    @Published var confirmingExtendedTest = false
    /// Reports from this session, by where the drive is plugged in; gone when it's unplugged. For drives
    /// that have no key, or the same one as another.
    private var here: [UInt32: SavedReport] = [:]
    /// After a job macOS needs a moment to find the drives again. Until then they stay on screen.
    var settleTime: TimeInterval = 10
    private var returning: (drives: Set<UInt32>, until: Date)?

    private let devices: DeviceSource
    private let reader: DriveReader
    private let store: ReportStore

    init(devices: DeviceSource, reader: DriveReader, store: ReportStore) {
        self.devices = devices
        self.reader = reader
        self.store = store
        saved = store.all()
        refresh()
        devices.watch { [weak self] in self?.refresh() }
    }

    // MARK: What is on screen

    var drives: [DriveInfo] { groups.flatMap(\.drives) }

    var selectedDrive: DriveInfo? {
        guard case .drive(let id) = selection else { return nil }
        return job?.drive.id == id ? job?.drive : drives.first { $0.id == id }
    }

    func latest(_ drive: DriveInfo) -> SavedReport? {
        guard let key = drive.key, drives.filter({ $0.key == key }).count == 1 else {
            // Not if another drive is in that place now.
            return here[drive.id].flatMap { $0.driveKey == nil || drive.key == nil || $0.driveKey == drive.key ? $0 : nil }
        }
        return saved.first { $0.driveKey == key }
    }

    var selectedReport: SavedReport? {
        switch selection {
        case .drive: selectedDrive.flatMap(latest)
        case .saved(let url): (opened + saved).first { $0.folder == url }
        case nil: nil
        }
    }

    var readingCount: Int { selectedReport.map { $0.report.attributes.count + $0.report.statistics.count } ?? 0 }

    /// The last report of each drive that isn't connected, and anything the user opened.
    var absent: [SavedReport] {
        // Without a key, a report still says which drive it is about. That doesn't help to know the drive
        // again before it's read, but it keeps the list to one line per drive.
        func name(_ r: SavedReport) -> String { r.driveKey ?? r.report.drive.map { $0.model + " " + $0.serial } ?? r.folder.path }
        var seen = Set(drives.compactMap(\.key) + drives.compactMap(latest).map(name))
        let past = saved.filter { seen.insert(name($0)).inserted }
        return opened + past
    }

    func condition(_ drive: DriveInfo) -> Condition {
        if job?.drive.id == drive.id { return .busy }
        return latest(drive).map { .known(ReportText($0.report).verdict) } ?? .unread
    }

    func refresh() {
        helper = reader.state
        if helper == .ready, blocked?.why == .approval { blocked = nil }
        var now = devices.groups()
        var present = Set(now.flatMap(\.drives).map(\.id))
        if let r = returning {
            let missing = drives.filter { r.drives.contains($0.id) && !present.contains($0.id) }
            let elsewhere = Set(now.flatMap(\.drives).compactMap(\.key))
            let moved = missing.contains { $0.key.map(elsewhere.contains) ?? false }
            if missing.isEmpty || moved || Date() >= r.until { returning = nil }
        }
        // Drives we took, or that aren't all back yet, stay as they were. The others come and go.
        let held = job?.away ?? returning?.drives ?? []
        if !held.isEmpty {
            let others = now.compactMap { g -> DriveGroup? in
                let rest = g.drives.filter { !held.contains($0.id) }
                return rest.isEmpty ? nil : DriveGroup(id: g.id, title: g.title, drives: rest)
            }
            let kept = groups.compactMap { g in
                g.drives.contains { held.contains($0.id) } ? g : others.first { $0.id == g.id }
            }
            now = kept + others.filter { o in !kept.contains { $0.id == o.id } }
            present = Set(now.flatMap(\.drives).map(\.id))
        }
        groups = now
        here = here.filter { present.contains($0.key) }
        troubles = troubles.filter { present.contains($0.key) }
        if let b = blocked, !present.contains(b.drive) { blocked = nil }
        switch selection {
        case .drive(let id) where present.contains(id): break
        case .saved(let url) where (opened + saved).contains(where: { $0.folder == url }): break
        default: selection = drives.first.map { .drive($0.id) } ?? absent.first.map { .saved($0.folder) }
        }
    }

    // MARK: Reading

    func start(_ operation: HelperRequest.Operation, on drive: DriveInfo) {
        guard job == nil else { return }
        troubles[drive.id] = nil
        blocked = nil
        let away = Set(groups.first { $0.drives.contains(drive) }?.drives.map(\.id) ?? [drive.id])
        job = Job(drive: drive, away: away, progress: JobProgress(operation: operation))
        Task { await perform(operation, on: drive) }
    }

    private func perform(_ operation: HelperRequest.Operation, on drive: DriveInfo) async {
        // Sleep would cut the USB connection in the middle of a job.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Reading a drive")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        await run(operation, on: drive)
        let missing = job?.progress.notBack ?? []
        if !missing.isEmpty {
            let before = troubles[drive.id].map { $0.title + ". " + $0.text + "\n" } ?? ""
            troubles[drive.id] = Trouble(title: "Not everything came back", text: before + missing.map(ReportText.sentence).joined(separator: "\n"))
        }
        // With a volume missing its drive may be too, and then there is something to read about it.
        let wait = missing.isEmpty ? settleTime : settleTime * 12
        returning = (job?.away ?? [], Date().addingTimeInterval(wait))
        job = nil
        refresh()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1e9) + 1_000_000)
            self?.refresh()
        }
    }

    private func run(_ operation: HelperRequest.Operation, on drive: DriveInfo) async {
        do { try await reader.install() } catch {
            troubles[drive.id] = Trouble(title: "macsmart couldn’t set up its helper", text: error.localizedDescription)
            return
        }
        helper = reader.state
        guard helper == .ready else {
            blocked = Blocked(drive: drive.id, why: .approval)
            return
        }
        guard job?.stopping != true else { return }          // stopped before there was anything to stop
        let request = HelperRequest(operation: operation, location: drive.location, includeRAIDSet: drive.inRAIDSet)
        let reply = await reader.run(request) { [weak self] in self?.job?.progress.take($0) }
        func failed(_ why: String) { troubles[drive.id] = Trouble(title: "The last read didn’t work", text: why) }
        switch reply.outcome {
        case .stopped: break
        case .denied: blocked = Blocked(drive: drive.id, why: .privacy)
        case .failed: failed(ReportText.sentence(reply.message ?? "The read failed."))
        case .report:
            let names = await Task.detached { (try? DriveDBLoader.load(.automatic)) ?? .generic(note: nil) }.value
            guard let done = CompletedRead(reply, names: names) else { return failed("macsmart couldn’t make sense of what the drive sent.") }
            if let why = ReportText.failure(done.report) { return failed(why) }
            keep(done, of: drive)
        }
    }

    private func keep(_ done: CompletedRead, of drive: DriveInfo) {
        let text = ReportText(done.report)
        // A poor read must not hide what a good one found, least of all that the drive is failing.
        // But what it did find, like a failed self-test, must not get lost either.
        let warnings = done.report.summary.findings.filter { $0.level != "note" }.map(\.message)
        if text.verdict == .unknown, let last = latest(drive).map({ ReportText($0.report).verdict }), last != .unknown,
           last == .failing || warnings.isEmpty {
            let parts = [text.explanation] + warnings + ["What you see here is the read before it."]
            troubles[drive.id] = Trouble(title: "The last read got too little from the drive", text: parts.joined(separator: " "))
            return
        }
        let report: SavedReport
        do {
            report = try store.save(done.report, pages: done.pages, date: Date(), driveKey: drive.key, adapter: drive.adapter)
        } catch {
            report = SavedReport(folder: store.directory.appendingPathComponent("unsaved-\(UUID().uuidString)"), date: Date(),
                                 driveKey: drive.key, adapter: drive.adapter, report: done.report)
            troubles[drive.id] = Trouble(title: "This report couldn’t be saved",
                                         text: "It’s here until you quit macsmart. " + error.localizedDescription)
        }
        saved.insert(report, at: 0)
        here[drive.id] = report
    }

    func dismissBlocked() { blocked = nil }

    func stop() {
        job?.stopping = true
        reader.stop()
    }

    func openApprovalSettings() { reader.openApprovalSettings() }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") { NSWorkspace.shared.open(url) }
    }

    // MARK: Reports

    /// The drive's own estimate, from the last read.
    func estimatedMinutes(_ kind: SelfTestKind, for report: SavedReport) -> Int? {
        RawPages.load(directory: report.folder).smartData.flatMap(SMARTData.init)?.estimatedMinutes(kind)
    }

    /// Open a folder that `macsmart read --dump` made, or one of ours.
    func open(_ folder: URL) {
        if let known = (opened + saved).first(where: { $0.folder.standardizedFileURL == folder.standardizedFileURL }) {
            selection = .saved(known.folder)
            return
        }
        let pages = RawPages.load(directory: folder)
        guard pages.identify != nil || pages.smartData != nil else {
            let alert = NSAlert()
            alert.messageText = "“\(folder.lastPathComponent)” isn’t a saved report"
            alert.informativeText = "Choose a folder made with “macsmart read --dump”. It has files like identify.bin in it."
            alert.runModal()
            return
        }
        let names = (try? DriveDBLoader.load(.automatic)) ?? .generic(note: nil)
        let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        let report = SavedReport(folder: folder, date: date, driveKey: nil, adapter: folder.lastPathComponent,
                                 report: DriveReport.build(transport: nil, pages: pages, names: names))
        opened.insert(report, at: 0)
        selection = .saved(folder)
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a folder made with “macsmart read --dump”."
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func copyReport() {
        guard let r = selectedReport else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ReportText.shareable(r.report), forType: .string)
    }

    /// False for a report that couldn't be saved.
    var canReveal: Bool { selectedReport.map { FileManager.default.fileExists(atPath: $0.folder.path) } ?? false }

    func revealReport() {
        guard let r = selectedReport, canReveal else { return }
        NSWorkspace.shared.activateFileViewerSelecting([r.folder])
    }
}
