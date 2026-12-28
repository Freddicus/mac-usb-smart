import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices
import MacSmartRescue
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    enum Selection: Hashable { case drive(UInt64), saved(URL), rescue(UUID) }

    struct Job {
        let drive: DriveInfo
        /// This drive and the others of its set: macOS can't see their disks for now. Empty during a check,
        /// which leaves everything where it is.
        let away: Set<UInt64>
        var progress: JobProgress
        let started = Date()
        var stopping = false
        /// What came out of it, for the notification: by the end the drive can be gone, and what is known about it too.
        var checked: ReadCheckReport?
        var tested: (report: DriveReport, folder: URL?)?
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
    /// Getting files off things that won't mount. Any number can be open.
    @Published private(set) var rescues: [RescueModel] = []
    /// The rescue that has a line to its device. Only one can: the helper does one thing at a time.
    @Published private(set) var reading: UUID?
    /// Then no waiting rescue may go on, just because another one was closed.
    var isQuitting = false
    /// Nothing else can be read now.
    var isBusy: Bool { job != nil || reading != nil || removingHelper || movesVolumes }
    /// The device that macOS is mounting for us.
    @Published private(set) var mounting: UInt64?
    /// The device whose volumes macOS is taking away for us.
    @Published private(set) var unmounting: UInt64?
    var movesVolumes: Bool { mounting != nil || unmounting != nil }
    /// Devices that the user unmounted here, until they leave or something on them is mounted again.
    @Published private(set) var unmounted = Set<UInt64>()
    /// Volumes that wouldn't unmount, and what `troubles` says about them.
    private var stuck: [UInt64: (disks: Set<String>, trouble: Trouble)] = [:]
    /// Tells a mount from one that nobody waits for any more.
    private var mountID = UUID()
    /// Devices that macOS wouldn't mount, until they leave, come up or are tried again.
    @Published private(set) var refused: [UInt64: MountText.Refusal] = [:]
    /// Volumes that didn't come up with the rest of their device, and what `troubles` says about them.
    private var missing: [UInt64: (disks: Set<String>, trouble: Trouble)] = [:]
    /// When each device was first seen. macOS needs a moment to mount what has just been plugged in.
    private var seen: [UInt64: Date] = [:]
    var mountTime: TimeInterval = 6
    /// The report whose readings are open. It stays open when the drive is unplugged.
    @Published var readings: SavedReport?
    @Published var confirmingExtendedTest = false
    @Published var confirmingMount = false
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
    /// Set by the windows, because only SwiftUI can open one that was closed.
    var openMainWindow: (() -> Void)?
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
        // Whatever was there before macsmart had its time.
        seen = seen.mapValues { _ in .distantPast }
        devices.watch { [weak self] in self?.refresh() }
    }

    // MARK: What is on screen

    var drives: [DriveInfo] { groups.flatMap(\.drives) }

    var selectedDrive: DriveInfo? {
        guard case .drive(let id) = selection else { return nil }
        return job?.drive.id == id ? job?.drive : drives.first { $0.id == id }
    }

    var selectedRescue: RescueModel? {
        guard case .rescue(let id) = selection else { return nil }
        return rescues.first { $0.id == id }
    }

    func latest(_ drive: DriveInfo) -> SavedReport? {
        // Which volumes are in a key can differ from one time to the next.
        guard drive.key != nil, drives.filter({ related($0.key, drive) }).count == 1 else {
            // Not if another drive is in that place now.
            return here[drive.id].flatMap { $0.driveKey == nil || drive.key == nil || related($0.driveKey, drive) ? $0 : nil }
        }
        return saved.first { related($0.driveKey, drive) }
    }

    var selectedReport: SavedReport? {
        switch selection {
        case .drive: selectedDrive.flatMap(latest)
        case .saved(let url): (opened + saved).first { $0.folder == url }
        case .rescue, nil: nil
        }
    }

    var readingCount: Int { selectedReport.map { $0.report.attributes.count + $0.report.statistics.count } ?? 0 }

    private func related(_ key: String?, _ drive: DriveInfo) -> Bool {
        key.flatMap { k in drive.key.map { DriveList.sameDevice(k, $0) } } ?? false
    }

    /// The last report of each drive that isn't connected, and anything the user opened.
    var absent: [SavedReport] {
        // Without a key, a report still says which drive it is about. That doesn't help to know the drive
        // again before it's read, but it keeps the list to one line per drive.
        func name(_ r: SavedReport) -> String { r.driveKey ?? r.report.drive.map { $0.model + " " + $0.serial } ?? r.folder.path }
        var seen = Set(drives.compactMap(\.key) + drives.compactMap(latest).map(name))
        let past = saved.filter { r in !drives.contains { related(r.driveKey, $0) } && seen.insert(name(r)).inserted }
        return opened + past
    }

    /// The last time all of it was read.
    func check(_ drive: DriveInfo) -> SavedCheck? {
        // Not if another device is in that place now.
        let mine = checksHere[drive.id].flatMap {
            $0.report.device.capacityBytes == drive.capacity && ($0.driveKey == nil || drive.key == nil || related($0.driveKey, drive)) ? $0 : nil
        }
        guard drives.filter({ related($0.key, drive) }).count == 1, let kept = checks.first(where: { related($0.driveKey, drive) }) else { return mine }
        return mine.map { $0.date > kept.date ? $0 : kept } ?? kept
    }

    /// What to say first about a drive that a check couldn't read all of, unless its own report is worse.
    func damage(_ drive: DriveInfo) -> CheckText? {
        guard let report = check(drive)?.report, report.outcome == .errors,
              latest(drive).map({ ReportText($0.report).verdict }) != .failing else { return nil }
        return CheckText(report)
    }

    /// What to keep on screen about a drive while something runs on it.
    func known(_ drive: DriveInfo) -> (title: String, warning: String?, urgent: Bool, facts: [ReportText.Fact])? {
        var warning = damage(drive)?.headline
        var urgent = warning != nil
        if let r = latest(drive) {
            let text = ReportText(r.report)
            if text.verdict == .failing || text.verdict == .watch && warning == nil {
                warning = text.headline
                urgent = text.verdict == .failing
            }
            if warning != nil || !text.facts.isEmpty {
                return ("From the last read, \(r.date.formatted(.relative(presentation: .named)))", warning, urgent, text.facts)
            }
        }
        // macOS's error count is from before the job, and could contradict what a check finds.
        let facts = drive.facts(withErrors: false)
        return facts.isEmpty && warning == nil ? nil : ("About this \(drive.kind.noun)", warning, urgent, facts)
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
            if missing.isEmpty || moved || Date() >= r.until {
                returning = nil
                for id in r.drives { seen[id] = nil }            // their volumes may take a little longer
            }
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
        let unknown = present.subtracting(seen.keys)
        seen = seen.filter { present.contains($0.key) }
        for id in unknown { seen[id] = Date() }
        if !unknown.isEmpty {
            Task { [weak self, mountTime] in
                try? await Task.sleep(nanoseconds: UInt64(mountTime * 1e9) + 1_000_000)
                self?.refresh()              // by now macOS knows more about it
            }
        }
        if !owed.isEmpty, job == nil, returning == nil { Task { await settle() } }
        // It can take minutes to answer, also after the device was pulled out.
        if let m = mounting, !present.contains(m) { mounting = nil }
        if let u = unmounting, !present.contains(u) { unmounting = nil }
        unmounted = unmounted.filter { id in now.contains { $0.drives.contains { $0.id == id && $0.mounts.isEmpty } } }
        for (id, s) in stuck {
            let drive = now.flatMap(\.drives).first { $0.id == id }
            guard drive == nil || s.disks.isDisjoint(with: drive!.mountedDisks) else { continue }
            if troubles[id] == s.trouble { troubles[id] = nil }
            stuck[id] = nil
        }
        for (id, m) in missing {
            let drive = now.flatMap(\.drives).first { $0.id == id }
            guard drive == nil || m.disks.isSubset(of: drive!.mountedDisks) else { continue }
            if troubles[id] == m.trouble { troubles[id] = nil }
            missing[id] = nil
        }
        refused = refused.filter { id, _ in now.contains { $0.drives.contains { $0.id == id && $0.mounts.isEmpty } } }
        here = here.filter { present.contains($0.key) }
        checksHere = checksHere.filter { present.contains($0.key) }
        troubles = troubles.filter { present.contains($0.key) }
        if let b = blocked, !present.contains(b.drive) { blocked = nil }
        switch selection {
        case .drive(let id) where present.contains(id): break
        case .saved(let url) where (opened + saved).contains(where: { $0.folder == url }): break
        case .rescue where selectedRescue != nil: break
        default: selection = drives.first.map { .drive($0.id) } ?? absent.first.map { .saved($0.folder) }
        }
        rescues.forEach { $0.devicesChanged() }
    }

    // MARK: Reading

    func start(_ operation: HelperRequest.Operation, on drive: DriveInfo) {
        guard !isBusy else { return }
        troubles[drive.id] = nil
        blocked = nil
        let away = operation == .check ? [] : Set(groups.first { $0.drives.contains { $0.id == drive.id } }?.drives.map(\.id) ?? [drive.id])
        job = Job(drive: drive, away: away, progress: JobProgress(operation: operation))
        Task { await perform(operation, on: drive) }
    }

    private func perform(_ operation: HelperRequest.Operation, on drive: DriveInfo) async {
        // Sleep would cut the USB connection in the middle of a job.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Reading a drive")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        await run(operation, on: drive)
        let missing = job?.progress.notBack ?? [], trouble = troubles[drive.id]?.title
        if !missing.isEmpty {
            let before = troubles[drive.id].map { $0.title + ". " + $0.text + "\n" } ?? ""
            troubles[drive.id] = Trouble(title: "Not everything came back", text: before + missing.map(ReportText.sentence).joined(separator: "\n"))
        }
        announce(operation, of: drive, trouble: trouble, complete: missing.isEmpty)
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
    private func announce(_ operation: HelperRequest.Operation, of drive: DriveInfo, trouble: String?, complete: Bool) {
        guard operation != .read, preferences.announces, let job, !job.stopping, blocked == nil else { return }
        let title: String
        var over = ""
        let result = job.tested.map { ReportText($0.report) }
        // The new report may have been too poor to replace the one that says it is failing.
        let failing = [result, latest(drive).map { ReportText($0.report) }].compactMap { $0 }.first { $0.verdict == .failing }
        if let failing, result != nil || job.checked?.outcome == .passed {      // nothing good about it is news
            title = failing.headline
            over = operation == .check ? "The check is over. " : "The self-test is over. "
        } else if let done = job.checked {
            title = CheckText(done).headline
        } else if let result, let test = result.fact("Last self-test") {
            title = "Self-test: " + test.value.lowercased()
        } else if let trouble {
            title = trouble
        } else if result != nil {
            title = "Self-test: over"
        } else { return }
        let name = (result ?? latest(drive).map { ReportText($0.report) })?.model ?? drive.title
        let body = [name, drive.volumeList].compactMap { $0 }.joined(separator: ", ")
        notifier?.tell(Notice(title: title, body: over + (complete ? "" : "Not everything came back. ") + body),
                       about: Subject(drive: drive, report: job.tested?.folder))
    }

    /// The user clicked a notification.
    func show(_ subject: Subject) {
        openMainWindow?()
        guard let about = subject.drive else {
            if let r = rescues.first(where: { $0.id == subject.rescue }) { selection = .rescue(r.id) }
            return
        }
        func related(_ d: DriveInfo) -> Bool { d.key.flatMap { k in about.key.map { DriveList.sameDevice(k, $0) } } ?? false }
        // Something else can be in its place by now, and it can be in another.
        let same = drives.filter(related)
        let known = same.first { $0.id == about.id } ?? (same.count == 1 ? same[0] : nil)
        // Without a key, the place and the size have to do.
        if let drive = known ?? drives.first(where: { $0.id == about.id && $0.capacity == about.capacity && ($0.key == nil || about.key == nil) }) {
            selection = .drive(drive.id)
        } else if let name = subject.report?.lastPathComponent, let r = saved.first(where: { $0.folder.lastPathComponent == name }) {
            selection = .saved(r.folder)
        }
    }

    func setAnnounces(_ on: Bool) {
        preferences.announces = on
        if on { notifier?.prepare() }            // a job that is running already didn't ask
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
            troubles[drive.id] = Trouble(title: operation == .check ? "The check didn’t work" : operation == .read ? "The last read didn’t work" : "The self-test didn’t work", text: why)
        }
        switch reply.outcome {
        case .stopped:
            guard job?.stopping == false else { break }
            // Someone turned the helper off, or the Mac is shutting down.
            let what = operation == .check ? "check" : operation == .read ? "read" : "self-test"
            troubles[drive.id] = Trouble(title: "The \(what) was stopped", text: "Something other than this window ended it, so there is no result.")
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
        job?.tested = (done.report, nil)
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
        job?.tested?.folder = report.folder
    }

    private func keep(_ done: ReadCheckReport, of drive: DriveInfo) {
        job?.checked = done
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
        guard !isBusy else { return }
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

    // MARK: Rescue

    /// Something that macOS hasn't mounted, though it had the time. A set's member never mounts by itself.
    func canRescue(_ drive: DriveInfo?) -> Bool {
        guard let drive, drive.mounts.isEmpty, !drive.inRAIDSet, drive.capacity > 0, !drive.disk.isEmpty, job?.away.contains(drive.id) != true,
              returning?.drives.contains(drive.id) != true, let since = seen[drive.id] else { return false }
        return Date().timeIntervalSince(since) >= mountTime
    }

    /// macOS shows some of it, but not its Linux partition.
    func offersLinux(_ drive: DriveInfo?) -> Bool {
        guard let drive, drive.partitionFormat != nil, !drive.mounts.isEmpty else { return false }
        return isWithinReach(drive)
    }
    private func isWithinReach(_ drive: DriveInfo) -> Bool {
        !drive.inRAIDSet && drive.capacity > 0 && !drive.disk.isEmpty && job?.away.contains(drive.id) != true && returning?.drives.contains(drive.id) != true
    }

    /// Only of one drive by itself, whose volumes can come back afterwards.
    func canImage(_ drive: DriveInfo?) -> Bool {
        guard let drive, isWithinReach(drive), drive.drivesInAdapter == 1, !drive.mounts.contains(where: { $0.path == "/" }) else { return false }
        return drive.isAtRest || drive.canReturn
    }
    private var mayBegin: Bool { job == nil && !movesVolumes && !removingHelper && !isQuitting }

    /// The Create Image button. One that isn't finished comes first.
    func startImage(_ drive: DriveInfo) {
        if let open = openImage(of: drive) { return selection = .rescue(open.id) }
        guard canImage(drive), mayBegin, let url = chooseImage(drive) else { return }
        createImage(drive, at: url)
    }
    func openImage(of drive: DriveInfo) -> RescueModel? {
        rescues.last { r in
            if case .imaged = r.phase { return false }
            return r.isImage && r.phase != .choosing && r.belongs(to: drive)
        }
    }
    func createImage(_ drive: DriveInfo, at url: URL) {
        guard canImage(drive), mayBegin else { return }
        let new = RescueModel(drive, purpose: .image(url), reader: reader, copies: copies) { [weak self] in self?.devices.groups().flatMap(\.drives) ?? [] }
        show(new)
        new.start()
    }

    private func chooseImage(_ drive: DriveInfo) -> URL? {
        let panel = NSSavePanel(), size = ReportText.size(drive.capacity)
        panel.nameFieldStringValue = RescueCopies.newURL(in: URL(fileURLWithPath: "/"), name: drive.name, size: size).lastPathComponent
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = "An image of this \(drive.kind.noun) needs up to \(size)." + (drive.isAtRest ? "" : " \(drive.volumeList ?? "Its volumes") will be unmounted while it’s made, and mounted again afterwards.")
        panel.prompt = "Create Image"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        func no(_ title: String, _ text: String) -> URL? {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.runModal()
            return nil
        }
        // Writing to it would destroy what the image is of.
        let path = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        if drive.mounts.contains(where: { path == $0.path || path.hasPrefix($0.path + "/") }) {
            return no("The image can’t be on the \(drive.kind.noun) itself", "Choose a place on this Mac or on another disk.")
        }
        if openRescue(from: url) != nil { return no("That file is open here", "Close its rescue first, or choose another name.") }
        if let free = RescueCopies.free(at: url.deletingLastPathComponent()), free < drive.capacity {
            let alert = NSAlert()
            alert.messageText = "There may not be enough room"
            alert.informativeText = "The image needs up to \(size), and \(ReportText.size(free)) are free. Empty parts of the \(drive.kind.noun) take none, so it can still work. macsmart stops when the disk is full."
            alert.addButton(withTitle: "Create Image Anyway")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        }
        // macOS has asked whether to replace it. Last of all, so that Cancel leaves it alone.
        for old in [url, DeviceCopy.mapURL(for: url)] where FileManager.default.fileExists(atPath: old.path) {
            do { try FileManager.default.trashItem(at: old, resultingItemURL: nil) } catch { return no("The old file couldn’t be moved to the Trash", error.localizedDescription) }
        }
        copies.forget(url)
        return url
    }

    /// Where copies go, unless the user chooses another place.
    var copiesFolder: URL?
    var copies: RescueCopies {
        var c = RescueCopies(preferences: preferences)
        if let copiesFolder { c.usualFolder = copiesFolder }
        return c
    }

    /// The rescue of this very device, if it is open, and of several the one that began last. An image's rescue, or another card's, is none of its business.
    func openRescue(of drive: DriveInfo) -> RescueModel? {
        let its = rescues.filter { !$0.isImage && $0.phase != .choosing && $0.belongs(to: drive) }
        return its.first { $0.id == reading } ?? its.max { $0.begun < $1.begun }
    }

    func startRescue(_ drive: DriveInfo) {
        if let open = openRescue(of: drive) { return selection = .rescue(open.id) }
        offerRescue(drive)
    }

    private func offerRescue(_ drive: DriveInfo) {
        guard canRescue(drive) || offersLinux(drive), mayBegin else { return }
        show(RescueModel(drive, reader: reader, copies: copies) { [weak self] in self?.devices.groups().flatMap(\.drives) ?? [] })
    }

    /// A new rescue of a device that has one open. The copy of the old one stays on the Mac either way: a second
    /// try can turn out worse than the first. Read directly, the old one can't stay open, because it holds the device.
    func startOver(_ drive: DriveInfo, keepingOpen: Bool) async {
        guard canRescue(drive) || offersLinux(drive), job == nil, !movesVolumes, !removingHelper, let old = openRescue(of: drive), !old.isBusy else { return }
        // The new one comes first, or a third one that waits for the device could take it in between.
        offerRescue(drive)
        if !keepingOpen || old.isDirect { await closeRescue(old) }
    }

    /// From a copy that macsmart made, or any image of a disk.
    func rescue(from file: URL) {
        // The notes beside a copy mean that copy.
        let isNotes = file.pathExtension == "macsmart" && FileManager.default.fileExists(atPath: file.deletingPathExtension().path)
        let copy = isNotes ? file.deletingPathExtension() : file
        if let open = openRescue(from: copy) {
            guard case .imaged = open.phase else { return selection = .rescue(open.id) }
            // The page of an image that isn't complete has nothing to browse, and only one of the two may go on filling it.
            Task {
                await closeRescue(open)
                if openRescue(from: copy) == nil { rescue(from: copy) }
            }
            return
        }
        do {
            show(try RescueModel(copy: copy, reader: reader, copies: copies) { [weak self] in self?.devices.groups().flatMap(\.drives) ?? [] })
        } catch {
            complain(copy, error)
        }
    }

    /// The same file must never be open twice: both could go on filling it.
    func openRescue(from copy: URL) -> RescueModel? {
        func file(_ u: URL) -> NSObjectProtocol? { (try? URL(fileURLWithPath: u.path).resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier }
        let wanted = file(copy)
        return rescues.first { r in
            // Nothing fills a finished image any more: it's a file like any other.
            guard r.phase != .imaged(whole: true), let c = r.copy else { return false }
            return c.path == copy.path || wanted.map { w in file(c).map { w.isEqual($0) } ?? false } ?? false
        }
    }

    /// Why an image can't be opened. The command that helps can be long, so it can be copied.
    lazy var complain: (URL, Error) -> Void = { image, error in
        let alert = NSAlert(), command = (error as? DeviceCopy.Problem)?.command
        alert.messageText = "“\(image.lastPathComponent)” can’t be opened"
        alert.informativeText = ReportText.sentence(error.localizedDescription) + (command.map { "\n\nIn Terminal:\n\($0)" } ?? "")
        alert.addButton(withTitle: "OK")
        if command != nil { alert.addButton(withTitle: "Copy Command") }
        if alert.runModal() == .alertSecondButtonReturn, let command {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    /// Files dropped on the window.
    func take(dropped urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        // Not while the drop is still going on: this can show an alert.
        DispatchQueue.main.async { urls.forEach { self.rescue(from: $0) } }
        return true
    }

    func chooseCopy() {
        let panel = NSOpenPanel()
        panel.message = "Choose an image of a card or drive: a copy that macsmart made, or a raw one from another program (.img, .dd, .raw)."
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { rescue(from: url) }
    }

    private func show(_ new: RescueModel) {
        new.onLink = { [weak self, weak new] on in
            guard let self, let new else { return }
            if on {
                if self.reading == nil { self.reading = new.id }
                if self.preferences.announces { self.notifier?.prepare() }
            } else if self.reading == new.id {
                self.reading = nil
                // Another one may have been waiting to go on.
                Task { self.rescues.forEach { $0.devicesChanged() } }
            }
        }
        new.mayRead = { [weak self, weak new] in
            guard let self, let new else { return false }
            return !self.isQuitting && self.job == nil && !self.movesVolumes && !self.removingHelper && (self.reading == nil || self.reading == new.id)
        }
        new.hasNewer = { [weak self, weak new] in
            guard let self, let new, let drive = new.drive else { return false }
            return self.rescues.contains { $0 !== new && !$0.isClosed && ($0.phase == .choosing || $0.begun > new.begun) && $0.belongs(to: drive) }
        }
        new.takeOffline = { [weak self] in await self?.takeOffline($0) }
        new.putBack = { [weak self] in await self?.putBack($0) }
        new.isOpen = { [weak self] in self?.openRescue(from: $0) != nil }
        new.tell = { [weak self, id = new.id] title, body in
            guard let self, self.preferences.announces else { return }
            self.notifier?.tell(Notice(title: title, body: body), about: Subject(drive: nil, rescue: id))
        }
        // One that wasn't started has nothing to lose.
        rescues.removeAll { $0.phase == .choosing }
        rescues.append(new)
        selection = .rescue(new.id)
    }

    /// Before the app quits.
    func closeRescues() async {
        isQuitting = true
        for r in rescues { await closeRescue(r) }
        await settle()
    }

    /// Stops whatever it is doing. The copy stays, unless the user has no use for it any more.
    func closeRescue(_ old: RescueModel, discardingCopy: Bool = false) async {
        await old.close()
        await old.comeBack(closing: true)
        guard rescues.contains(where: { $0 === old }) else { return }
        var problem: Error?
        if discardingCopy { do { try old.discardCopy() } catch { problem = error } }
        rescues.removeAll { $0 === old }
        if selection == .rescue(old.id) {
            selection = old.drive.flatMap { d in drives.first { $0.id == d.id } }.map { .drive($0.id) } ?? rescues.last.map { .rescue($0.id) }
        }
        refresh()
        if let problem {
            let alert = NSAlert()
            alert.messageText = "The copy couldn’t be moved to the Trash"
            alert.informativeText = problem.localizedDescription
            alert.runModal()
        }
    }

    // MARK: Volumes

    /// macOS knows the file system, so all it may take is to mount it.
    func offersMount(_ drive: DriveInfo?) -> Bool { canRescue(drive) && drive?.waiting.isEmpty == false }

    /// Not while something reads this very device.
    func canMount(_ drive: DriveInfo?) -> Bool {
        guard let drive, offersMount(drive), !movesVolumes, !isQuitting, job?.drive.id != drive.id else { return false }
        return !rescues.contains { $0.id == reading && $0.belongs(to: drive) }
    }

    /// It shows signs of failing, so its files come first, before anything writes to it.
    func isWorn(_ drive: DriveInfo) -> Bool {
        if check(drive)?.report.outcome == .errors { return true }
        return latest(drive).map { [.failing, .watch].contains(ReportText($0.report).verdict) } ?? false
    }

    /// Whatever macOS writes while it is mounted would end up in the rest of the copy. Also in places that would
    /// only be tried again if the user asks.
    func hasUnfinishedCopy(of drive: DriveInfo) -> Bool {
        rescues.contains { $0.phase != .choosing && $0.belongs(to: drive) && ($0.isDirect ? $0.isLost : ($0.map?.left ?? 0) > 0) }
            || !unfinishedCopies(of: drive).isEmpty
    }

    /// The Mount button.
    func startMount(_ drive: DriveInfo) {
        guard canMount(drive) else { return }
        if hasUnfinishedCopy(of: drive) { confirmingMount = true } else { Task { await mount(drive) } }
    }

    /// A normal mount, as in Disk Utility. macOS can write to the device then, and may repair it first, so this
    /// is only for when the user asks.
    func mount(_ old: DriveInfo) async {
        func current() -> DriveInfo? { still(old) }
        refresh()
        guard let drive = current(), canMount(drive) else { return }
        await bringUp(drive)
    }

    /// `only`: of these disks.
    private func bringUp(_ drive: DriveInfo, only: Set<String>? = nil) async {
        func current() -> DriveInfo? { still(drive) }
        let id = UUID()
        mountID = id
        mounting = drive.id
        refused[drive.id] = nil
        troubles[drive.id] = nil
        rescues.filter { $0.belongs(to: drive) }.forEach { $0.willBeMounted() }
        unfinishedCopies(of: drive).forEach { copies.set(mayHaveChanged: true, $0.url) }
        var failed: [(volume: WaitingVolume, status: UInt32)] = []
        for volume in drive.waiting where only?.contains(volume.disk) != false {
            let status = await devices.mount(volume.disk)
            guard mounting == drive.id, mountID == id else { return }         // it was pulled out
            if let status { failed.append((volume, status)) }
            refresh()
            guard mounting == drive.id, current() != nil else { break }
        }
        mounting = nil
        defer { refresh() }                      // a rescue may have been waiting
        guard let now = current() else { return }
        // Something else may have mounted it in the meantime.
        failed.removeAll { now.mountedDisks.contains($0.volume.disk) }
        guard let no = MountText.refusal(failed, noun: now.kind.noun, others: !now.mounts.isEmpty) else { return }
        guard !now.mounts.isEmpty else { return refused[now.id] = no }
        let trouble = Trouble(title: no.title, text: no.text)
        troubles[now.id] = trouble
        missing[now.id] = (Set(failed.map(\.volume.disk)), trouble)
    }

    /// Before a copy: whatever macOS could write to is unmounted, as with the Unmount button.
    private func takeOffline(_ old: DriveInfo) async -> Trouble? {
        refresh()
        guard let drive = still(old) else { return Trouble(title: "That didn’t work", text: "Something changed while macsmart was connecting. Try it again.") }
        guard !drive.isAtRest else { return nil }
        await unmount(drive)
        guard let now = still(old), !now.isAtRest else {
            tookOffline[drive.id, default: []].formUnion(drive.mountedDisks)
            return nil
        }
        // It's about the copy, so the copy's page says it.
        let why = troubles[now.id]
        troubles[now.id] = nil
        stuck[now.id] = nil
        return why ?? Trouble(title: "macOS didn’t unmount the \(now.kind.noun)", text: "It could change while it’s being copied, so nothing was copied. Unmount it, and try again.")
    }

    /// Also when the app quits: nobody should have to wonder where a volume went.
    private func putBack(_ old: DriveInfo) async {
        guard tookOffline[old.id] != nil else { return }
        // Another drive's volumes may be on their way just now.
        for _ in 0..<600 where movesVolumes { try? await Task.sleep(nanoseconds: 50_000_000) }
        refresh()
        guard let drive = still(old), let disks = tookOffline[old.id] else { return tookOffline[old.id] = nil }
        // Another page copies it by now, so it is that one's turn to mount them, at its end.
        if let other = rescues.first(where: { $0.id == reading && $0.belongs(to: drive) && !$0.isDirect }) { return other.takeOver(drive) }
        // A check, or a read. `refresh` comes back to it.
        if job?.drive.id == drive.id { return owed[drive.id] = old }
        tookOffline[old.id] = nil
        // Only those: what was unmounted before may be so for a reason.
        guard drive.waiting.contains(where: { disks.contains($0.disk) }), !movesVolumes else { return }
        await bringUp(drive, only: disks)
    }
    /// Volumes that wait for the end of a job.
    private var owed: [DriveInfo.ID: DriveInfo] = [:]
    private func settle() async {
        let all = owed.values
        owed = [:]
        for d in all { await putBack(d) }
    }
    /// The disks that were unmounted for a copy, by drive.
    private var tookOffline: [DriveInfo.ID: Set<String>] = [:]

    /// The device, if it is still there. Its disk number can be another one's by now.
    private func still(_ old: DriveInfo) -> DriveInfo? {
        drives.first { $0.id == old.id && $0.disk == old.disk && $0.capacity == old.capacity && $0.name == old.name && $0.serial == old.serial }
    }

    /// Only where Mount can bring everything back: not for a set, a dock with several drives, or the system's own disk.
    func canUnmount(_ drive: DriveInfo?) -> Bool {
        guard let drive, !openable(drive).isEmpty, drive.canReturn, !drive.inRAIDSet, drive.drivesInAdapter == 1, !drive.mounts.contains(where: { $0.path == "/" }) else { return false }
        return !movesVolumes && !isQuitting && job?.drive.id != drive.id
    }

    func isBeingRead(_ drive: DriveInfo) -> Bool {
        job?.drive.id == drive.id || rescues.contains { $0.id == reading && $0.belongs(to: drive) }
    }
    func canUnplug(_ drive: DriveInfo) -> Bool { unmounted.contains(drive.id) && !isBeingRead(drive) }

    /// Copies of it that aren't finished, also those that no rescue has open.
    private func unfinishedCopies(of drive: DriveInfo) -> [RescueCopy] {
        copies.all().filter { $0.map.left > 0 && $0.map.compare(RescueModel.identity(drive), size: drive.capacity) != .different }
    }

    /// The Unmount button: every volume on the device, as in Disk Utility, and never by force.
    func unmount(_ old: DriveInfo) async {
        refresh()
        guard let drive = still(old), canUnmount(drive) else { return }
        let id = UUID()
        mountID = id
        unmounting = drive.id
        troubles[drive.id] = nil
        // macOS may have mounted it while the app wasn't running.
        unfinishedCopies(of: drive).forEach { copies.set(mayHaveChanged: true, $0.url) }
        var failed: [String: UInt32] = [:]
        for disk in drive.mountedDisks.sorted() {
            let status = await devices.unmount(disk)
            guard unmounting == drive.id, mountID == id else { return }       // it was pulled out
            failed[disk] = status
            refresh()
            guard unmounting == drive.id, still(old) != nil else { break }
        }
        // All or nothing: the volumes that did go are put back, as they were before the click.
        let inTheWay = still(old).map { d in (names: d.volumes, disks: d.mountedDisks) }
        if let inTheWay, failed.keys.contains(where: inTheWay.disks.contains) {
            for disk in drive.mountedDisks.subtracting(inTheWay.disks).sorted() {
                _ = await devices.mount(disk)
                guard unmounting == drive.id, mountID == id else { return }
                refresh()
                guard unmounting == drive.id, still(old) != nil else { break }
            }
        }
        unmounting = nil
        defer { refresh() }                      // a rescue may have been waiting
        guard let now = still(old), let inTheWay else { return }
        if now.mounts.isEmpty { unmounted.insert(now.id) }
        // An answer about one that is gone all the same doesn't matter.
        failed = failed.filter { now.mountedDisks.contains($0.key) }
        guard !failed.isEmpty else { return }
        let lost = drive.volumes.filter { !now.volumes.contains($0) }
        let text = MountText.stillMounted(inTheWay.names, statuses: Array(failed.values), noun: now.kind.noun, lost: lost)
        let trouble = Trouble(title: text.title, text: text.text)
        troubles[now.id] = trouble
        stuck[now.id] = (Set(failed.keys), trouble)
    }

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
