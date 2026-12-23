import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    enum Selection: Hashable { case drive(UInt64), saved(URL) }

    struct Job {
        let drive: DriveInfo
        /// This drive and the others of its set: macOS can't see their disks for now. Empty during a check,
        /// which leaves everything where it is.
        let away: Set<UInt64>
        var progress: JobProgress
        let started = Date()
        var stopping = false
    }

    /// Something to say about the last read of a drive, above its report.
    struct Trouble: Equatable { var title, text: String }

    /// What the user has to do in System Settings before a drive can be read.
    struct Blocked: Equatable {
        enum Why { case approval, privacy }
        var drive: UInt64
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
    @Published private(set) var troubles: [UInt64: Trouble] = [:]
    @Published private(set) var helper = HelperState.notInstalled
    @Published private(set) var blocked: Blocked?
    /// The report whose readings are open. It stays open when the drive is unplugged.
    @Published var readings: SavedReport?
    @Published var confirmingExtendedTest = false
    /// Reports from this session, by where the drive is plugged in; gone when it's unplugged. For drives
    /// that have no key, or the same one as another.
    private var here: [UInt64: SavedReport] = [:]
    /// Newest first.
    @Published private(set) var checks: [SavedCheck] = []
    private var checksHere: [UInt64: SavedCheck] = [:]
    /// After a job macOS needs a moment to find the drives again. Until then they stay on screen.
    var settleTime: TimeInterval = 10
    private var returning: (drives: Set<UInt64>, until: Date)?

    private let devices: DeviceSource
    private let reader: DriveReader
    @Published private(set) var store: ReportStore
    let preferences: Preferences
    var notifier: Notifier?
    /// Where the reports are unless the user chose another folder.
    private let usualStore: ReportStore
    @Published private(set) var removingHelper = false

    init(devices: DeviceSource, reader: DriveReader, store: ReportStore, preferences: Preferences = Preferences(), usualStore: ReportStore = .standard) {
        self.devices = devices
        self.reader = reader
        self.store = store
        self.preferences = preferences
        self.usualStore = usualStore
        saved = store.all()
        checks = store.checks()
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

    /// The last time all of it was read.
    func check(_ drive: DriveInfo) -> SavedCheck? {
        func related(_ key: String?) -> Bool { key.flatMap { k in drive.key.map { DriveList.sameDevice(k, $0) } } ?? false }
        // Not if another device is in that place now.
        let mine = checksHere[drive.id].flatMap {
            $0.report.device.capacityBytes == drive.capacity && ($0.driveKey == nil || drive.key == nil || related($0.driveKey)) ? $0 : nil
        }
        guard drives.filter({ related($0.key) }).count == 1, let kept = checks.first(where: { related($0.driveKey) }) else { return mine }
        return mine.map { $0.date > kept.date ? $0 : kept } ?? kept
    }

    /// What to say first about a drive that a check couldn't read all of, unless its own report is worse.
    func damage(_ drive: DriveInfo) -> CheckText? {
        guard let report = check(drive)?.report, report.outcome == .errors,
              latest(drive).map({ ReportText($0.report).verdict }) != .failing else { return nil }
        return CheckText(report)
    }

    /// Whether the Drive menu offers a read. For a flash drive only its page does, which says what it takes.
    func offersRead(_ drive: DriveInfo?) -> Bool { drive?.kind == .drive }

    func condition(_ drive: DriveInfo) -> Condition {
        if job?.drive.id == drive.id { return .busy }
        let verdict = latest(drive).map { ReportText($0.report).verdict }
        if damage(drive) != nil { return .damaged }
        // One good drive doesn't speak for the others in its dock.
        let readable = check(drive)?.report.outcome == .passed && drive.drivesInAdapter == 1
        if let verdict, verdict != .unknown || !readable { return .known(verdict) }
        if readable { return .readable }
        return drive.kind == .drive ? .unread : .noHealthData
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
        let held = (job?.away ?? []).union(returning?.drives ?? [])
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
        checksHere = checksHere.filter { present.contains($0.key) }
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
        guard job == nil, !removingHelper else { return }
        troubles[drive.id] = nil
        blocked = nil
        let away = operation == .check ? [] : Set(groups.first { $0.drives.contains(drive) }?.drives.map(\.id) ?? [drive.id])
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
        announce(operation, of: drive)
        guard job?.away.isEmpty == false else {          // it never left
            job = nil
            return refresh()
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

    /// Not for a read, which takes seconds, nor for what the user stopped or still has to allow.
    private func announce(_ operation: HelperRequest.Operation, of drive: DriveInfo) {
        guard operation != .read, preferences.announces, let job, !job.stopping, blocked == nil else { return }
        let title: String
        if operation == .check, let c = check(drive), c.date >= job.started {
            title = CheckText(c.report).headline
        } else if operation != .check, let r = latest(drive), r.date >= job.started {
            let text = ReportText(r.report)
            // A failing drive is bigger news than its self-test.
            title = text.verdict == .failing ? text.headline : "Self-test: " + (text.fact("Last self-test")?.value.lowercased() ?? "over")
        } else if let trouble = troubles[drive.id] {
            title = trouble.title
        } else { return }
        let name = latest(drive).map { ReportText($0.report).model } ?? drive.title
        notifier?.tell(Notice(title: title, body: [name, drive.volumeList].compactMap { $0 }.joined(separator: ", ")), about: drive.id)
    }

    /// The user clicked a notification.
    func show(_ drive: UInt64) {
        if drives.contains(where: { $0.id == drive }) { selection = .drive(drive) }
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
        if operation != .read && preferences.announces { notifier?.prepare() }
        let request: HelperRequest
        if operation == .check {
            guard let number = UInt16(drive.disk.dropFirst(4)) else { return }
            request = HelperRequest(checkDisk: number)
        } else {
            request = HelperRequest(operation: operation, location: drive.location, includeRAIDSet: drive.inRAIDSet, anyway: drive.kind != .drive)
        }
        let reply = await reader.run(request) { [weak self] in self?.job?.progress.take($0) }
        func failed(_ why: String) {
            troubles[drive.id] = Trouble(title: operation == .check ? "The check didn’t work" : "The last read didn’t work", text: why)
        }
        switch reply.outcome {
        case .stopped: break
        case .denied: blocked = Blocked(drive: drive.id, why: .privacy)
        case .failed: failed(ReportText.sentence(reply.message ?? "The read failed."))
        case .report where operation == .check:
            // The number may have gone to another disk since the click.
            guard let done = reply.report.flatMap({ try? ReadCheckReport(json: $0) }),
                  done.device.disk == drive.disk, done.device.capacityBytes == drive.capacity else {
                return failed("macsmart couldn’t tell which disk was checked. Try it again.")
            }
            keep(done, of: drive)
        case .report:
            let names = await Task.detached { [preferences] in preferences.loadNames() }.value
            guard let done = CompletedRead(reply, names: names) else { return failed("macsmart couldn’t make sense of what the drive sent.") }
            if let why = ReportText.failure(done.report) {
                guard drive.kind != .drive, !done.report.adapterSilent else { return failed(why) }
                troubles[drive.id] = Trouble(title: "It has no health data", text: "macsmart asked, and got none. That’s normal for a \(drive.kind.noun).")
                return
            }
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

    private func keep(_ done: ReadCheckReport, of drive: DriveInfo) {
        // Like a poor read: a check that was cut short must not hide what a whole one found.
        let here = drives.contains { $0.id == drive.id && $0.disk == drive.disk && $0.capacity == drive.capacity }
        let before = check(drive)?.report.outcome
        if done.outcome == .incomplete, (before != nil && before != .incomplete) || (!here && drive.key == nil) {
            troubles[drive.id] = Trouble(title: "The check didn’t finish", text: CheckText(done).explanation
                + (before == nil || before == .incomplete ? "" : " What you see here is the check before it."))
            return
        }
        let check = SavedCheck(date: Date(), driveKey: drive.key, report: done)
        checks.insert(check, at: 0)
        if here { checksHere[drive.id] = check }         // or something else is in that place now
        guard drive.key != nil else { return }           // nothing could find it again
        do { try store.save(done, date: check.date, driveKey: drive.key) } catch {
            troubles[drive.id] = Trouble(title: "This result couldn’t be saved", text: "It’s here until you quit macsmart. " + error.localizedDescription)
        }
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

    // MARK: Settings

    /// Turns the helper off. The next read asks for it again.
    func removeHelper() async throws {
        guard job == nil, !removingHelper else { return }
        removingHelper = true                            // a read that starts now would lose its helper halfway
        defer { removingHelper = false; refresh() }
        try await reader.remove()
    }

    func clearHistory(_ dispose: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        guard job == nil else { return }
        do { try store.clear(dispose) } catch {
            // Some may be gone and some not.
            let left = store.all().map(\.folder.lastPathComponent), checksLeft = store.checks()
            here = here.filter { left.contains($0.value.folder.lastPathComponent) }
            checksHere = checksHere.filter { checksLeft.contains($0.value) }
            reload()
            throw error
        }
        here = [:]
        checksHere = [:]
        reload()
    }

    struct FolderMissing: LocalizedError {
        var errorDescription: String? { "The folder with your reports isn’t there now, so they can’t be moved." }
    }

    /// Whether the reports are where they should be. The usual folder is made when it's needed.
    var reportsAreReachable: Bool {
        preferences.reportsFolder == nil || (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) != nil
    }

    /// nil goes back to the usual place. Returns the old copies that couldn't be deleted.
    @discardableResult
    func moveReports(to folder: URL?, leavingTheOldOnes: Bool = false) throws -> [URL] {
        guard job == nil else { return [] }
        guard reportsAreReachable || leavingTheOldOnes else { throw FolderMissing() }
        let new = folder.map(ReportStore.init(directory:)) ?? usualStore
        // What couldn't be saved in the old place, and is only here.
        let kept = store.checks()
        let unsaved = saved.filter { !FileManager.default.fileExists(atPath: $0.folder.path) && reportsAreReachable }
        let unsavedChecks = checks.filter { !kept.contains($0) && reportsAreReachable }
        let left = try store.move(to: new) { preferences.reportsFolder = folder }
        store = new
        var moved: [URL: SavedReport] = [:]
        for r in unsaved {
            // Without its raw pages, which are gone. If this fails too, it stays as it is.
            moved[r.folder] = (try? new.save(r.report, pages: RawPages(), date: r.date, driveKey: r.driveKey, adapter: r.adapter)) ?? r
        }
        for c in unsavedChecks where c.driveKey != nil { try? new.save(c.report, date: c.date, driveKey: c.driveKey) }
        let there = new.all()
        // Drives without a key are known by these, so they must follow.
        here = here.compactMapValues { old in moved[old.folder] ?? there.first { $0.folder.lastPathComponent == old.folder.lastPathComponent } }
        saved = (there + moved.values.filter { r in !there.contains { $0.folder == r.folder } }).sorted { $0.date > $1.date }
        let checksThere = new.checks()
        checks = (checksThere + unsavedChecks.filter { !checksThere.contains($0) }).sorted { $0.date > $1.date }
        if case .saved(let old) = selection, let r = there.first(where: { $0.folder.lastPathComponent == old.lastPathComponent }) {
            selection = .saved(r.folder)
        }
        refresh()
        return left
    }

    /// Checks that are in the folder; one of a device that nothing could find again isn't.
    var savedChecks: Int { checks.filter { $0.driveKey != nil }.count }

    private func reload() {
        saved = store.all()
        checks = store.checks()
        refresh()
    }

    // MARK: Volumes

    /// What Finder can show now. A read takes the drive's volumes away for a while.
    func openable(_ drive: DriveInfo) -> [MountedVolume] {
        guard job?.away.contains(drive.id) != true, returning?.drives.contains(drive.id) != true else { return [] }
        // Not from `drive`, which can be as old as the job.
        return drives.first { $0.id == drive.id }?.mounts ?? []
    }

    func openInFinder(_ volume: MountedVolume) {
        if !NSWorkspace.shared.open(URL(fileURLWithPath: volume.path)) { refresh() }        // it just left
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
        let names = preferences.loadNames()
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
