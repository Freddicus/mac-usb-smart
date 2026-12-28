// One rescue, from the choice how to read a card to the files on the Mac. Only the reading is done by a root
// process, at the other end of a `DeviceLink`; all else happens here, with the user's own rights.

import AppCore
import AppKit
import MacSmartCore
import MacSmartDevices
import MacSmartRescue

@MainActor final class RescueModel: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case choosing
        /// Waiting for the helper, or for the user's answer to macOS's question.
        case connecting
        case copying
        /// The copy isn't complete, and nothing runs.
        case paused(Copier.Ending)
        case gallery
        /// The image is there. `whole`: with every byte of the device.
        case imaged(whole: Bool)
    }
    /// What the copy is for.
    enum Purpose: Equatable { case files, image(URL) }
    enum Shown: String, CaseIterable { case all, good, bad, deleted }
    struct Saving: Equatable {
        var done = 0, count: Int
        var bytes: UInt64 = 0
        let total: UInt64
        let folder: URL
        var stopping = false
    }
    struct Saved {
        let result: Rescue.SaveResult
        let folder: URL
        /// What it didn't get to.
        let left: [RescueItem]
        /// What a Linux folder had that isn't a file.
        var leftOut = ""
        var bad: Int { result.saved.filter { $0.state == .damaged || $0.state == .incomplete }.count }
    }
    /// A device that may be the one we lost, or the one that a copy is of.
    struct Candidate: Equatable {
        var drive: DriveInfo
        /// Its serial number says so. Otherwise the user has to.
        var isCertain: Bool

        /// What macOS knows about its volumes changes while it is connected.
        static func == (a: Candidate, b: Candidate) -> Bool {
            let x = a.drive, y = b.drive
            // Unless its own IDs say that it's another one of the same kind.
            if let k = x.key, let l = y.key, !DriveList.sameDevice(k, l) { return false }
            return a.isCertain == b.isCertain && x.id == y.id && x.disk == y.disk && x.capacity == y.capacity && x.name == y.name && x.serial == y.serial
        }
    }

    let id = UUID()
    let name: String
    let kind: DeviceKind
    /// What it reads from now, or read from. nil for a copy that was opened without its device.
    @Published private(set) var drive: DriveInfo?
    let size: UInt64
    let purpose: Purpose
    var isImage: Bool { purpose != .files }

    @Published private(set) var phase = Phase.choosing
    @Published private(set) var blocked: AppModel.Blocked.Why?
    @Published var trouble: AppModel.Trouble?
    @Published private(set) var isDirect = false
    /// The user's choice on the first screen.
    @Published var wantsCopy = true
    @Published private(set) var folder: URL
    @Published private(set) var stopping = false

    @Published private(set) var progress: Copier.Progress?
    private(set) var started = Date()
    private var doneBefore: UInt64 = 0

    @Published private(set) var items: [RescueItem] = []
    @Published private(set) var visible: [RescueItem] = []
    @Published private(set) var stage: Rescue.Stage?
    @Published private(set) var summary: Rescue.Summary?
    @Published var selected = Set<Int>()
    @Published private(set) var tab = FileKind.photo { didSet { if tab != oldValue { selected = []; arrange() } } }
    @Published var shown = Shown.all { didSet { arrange() } }
    @Published var lowResolution = false { didSet { arrange() } }
    @Published var asList: [FileKind: Bool] = [.other: true]

    /// The folders of a Linux file system, if there is one.
    @Published private(set) var folders: LinuxFolders?
    @Published private(set) var showsFolders = false
    /// Files counted so far, while it looks through Linux folders before it saves them.
    @Published private(set) var collecting: Int?

    @Published private(set) var saving: Saving?
    @Published private(set) var saved: Saved?
    /// The device went away while it was being read directly.
    @Published private(set) var isLost = false
    /// It could not read some place, or went away.
    @Published private(set) var isFailing = false
    @Published private(set) var candidate: Candidate? {
        didSet {
            // It was taken out, or swapped, while the question was on screen.
            guard candidate != askedAbout else { return }
            askedAbout = nil
            asksWhetherSame = false
        }
    }
    /// Changes with each search: the numbers of the items start over.
    @Published private(set) var generation = 0
    private var searchesAll = false
    /// Until then, the first one that isn't empty is shown.
    private var tabWasChosen = false
    @Published private(set) var opening: Int?
    @Published var looking: URL?
    /// Files of Linux folders that were opened for a closer look.
    private var lookedAt: [String: RescueItem] = [:]
    @Published private(set) var copy: URL?
    /// Made by a rescue, so there are notes beside it, and it may be thrown away when it isn't needed.
    @Published private(set) var isOurCopy = false

    let copies: RescueCopies
    private let reader: DriveReader
    /// What is connected now.
    private let look: () -> [DriveInfo]
    var tell: ((String, String) -> Void)?
    /// It holds the helper, so nothing else can be read.
    var onLink: ((Bool) -> Void)?
    /// Whether the helper is free, or works for this rescue.
    var mayRead: () -> Bool = { true }
    /// Whether a rescue has this copy open.
    var isOpen: (URL) -> Bool = { _ in false }

    /// Has macOS let go of the volumes that it could write to. Says why, if that didn't work.
    var takeOffline: (DriveInfo) async -> AppModel.Trouble? = { _ in nil }
    /// Mounts them again.
    var putBack: (DriveInfo) async -> Void = { _ in }
    /// The device whose volumes are unmounted because of this copy.
    private(set) var takenOffline: DriveInfo?
    private var goingOffline: Task<AppModel.Trouble?, Never>?, comingBack: Task<Void, Never>?
    /// It went on although macOS could have changed the device in between.
    var isMixed: Bool { source?.map.isMixed == true }

    private let work = DispatchQueue(label: "macsmart.rescue", qos: .userInitiated)
    private var link: DeviceLink? { didSet { onLink?(link != nil || phase == .connecting) } }
    private var source: DeviceCopy?
    private var rescue: Rescue?
    private var previews: RescuePreviews?
    private var scratch: URL?
    /// macOS could write to some of it while it was being read directly.
    private var wasWritable = false
    private var flag = Flag(), searchFlag = Flag()
    private(set) var isClosed = false
    /// Since the device was lost: it was seen to be gone.
    @Published private(set) var wasAway = false
    /// macOS mounted it since the last read, or tried to, and may have written to it. Going on takes the user's
    /// word then, until something is read again.
    @Published private(set) var mayHaveChanged = false
    /// Also the places where the device dropped out before. Until the copy ends, or the user has enough.
    @Published private(set) var tryingAgain = false
    /// Which of several came last: goes up each time that one begins to read.
    private(set) var begun = 0
    private static var lastBegun = 0
    /// Whether the same device has a newer rescue open.
    var hasNewer: () -> Bool = { false }
    /// Then this one doesn't take the device by itself.
    var isSetAside: Bool { hasNewer() }
    /// Whether what is connected now is the same device as before. Only the user can tell.
    @Published var asksWhetherSame = false
    private var asksToTryAgain = false
    private var askedAbout: Candidate?
    /// Turning a direct rescue into a copy, which must not be cut off halfway.
    private var making: Task<Void, Never>?

    init(_ drive: DriveInfo, purpose: Purpose = .files, reader: DriveReader, copies: RescueCopies, look: @escaping () -> [DriveInfo]) {
        self.purpose = purpose
        self.drive = drive
        self.reader = reader
        self.copies = copies
        self.look = look
        name = drive.title
        kind = drive.kind
        size = drive.capacity
        folder = copies.usualFolder
        if case .image(let url) = purpose { folder = url.deletingLastPathComponent() } else {
            // The folders of a Linux card are there at once, and nobody needs all of it for them.
            wantsCopy = drive.partitionFormat == nil && RescueCopies.fits(size, free: RescueCopies.free(at: folder))
        }
    }

    /// A copy from earlier, or any other image of a disk.
    init(copy url: URL, reader: DriveReader, copies: RescueCopies, look: @escaping () -> [DriveInfo]) throws {
        let source = try DeviceCopy.open(url)
        purpose = .files
        self.source = source
        self.reader = reader
        self.copies = copies
        self.look = look
        let map = source.map
        name = map.device.name
        kind = DeviceKind(rawValue: map.device.kind) ?? .drive
        size = map.size
        folder = url.deletingLastPathComponent()
        copy = url
        isOurCopy = FileManager.default.fileExists(atPath: DeviceCopy.mapURL(for: url).path)
        mayHaveChanged = copies.mayHaveChanged(url) || map.comesBack
        phase = .gallery
        findDevice()
        search()
    }

    // MARK: What to say

    var noun: String { kind.noun }
    var hasDevice: Bool { link != nil }
    /// Quitting would cut something off.
    var isBusy: Bool { phase == .copying || phase == .connecting || saving != nil }
    var isSearching: Bool { stage != nil }
    /// Nobody has searched for anything else yet, so "0 photos" would be wrong about a card full of them.
    var hasOnlyFolders: Bool { showsFolders && folders != nil && items.isEmpty && !isSearching && summary?.searchedByContent != true }
    var map: CopyMap? { source?.map }
    var free: UInt64? { RescueCopies.free(at: folder) }

    /// By its serial number, where there is one. Without, by where it is plugged in.
    func belongs(to d: DriveInfo) -> Bool {
        let before = map?.device ?? drive.map(RescueModel.identity), size = map?.size ?? drive?.capacity ?? 0
        guard let before else { return false }
        switch CopyMap(device: before, size: size).compare(RescueModel.identity(d), size: d.capacity) {
        case .same: return true
        case .different: return false
        case .unsure: return drive?.id == d.id
        }
    }

    /// nil while it is still searching.
    var situation: RescueText.Situation? {
        guard let summary, stage == nil else { return isLost ? .init(noun: noun, summary: .init(), isDirect: true, isLost: true) : nil }
        return .init(noun: noun, summary: summary, isEmpty: items.isEmpty, isDirect: isDirect, isLost: isLost, isFailing: isFailing, canGoOn: candidate != nil, canTryAgain: map?.canTryAgain == true,
                     wasPulledOut: folders?.volumes.contains { $0.replayed > 0 || $0.hasOldState } == true, lacksNewest: folders?.volumes.contains(where: \.hasOldState) == true)
    }

    /// Copies of this very device, or of one just like it.
    var earlier: [RescueCopy] {
        guard let drive else { return [] }
        return copies.all().filter { $0.map.compare(RescueModel.identity(drive), size: drive.capacity) != .different && !isOpen($0.url) }
    }

    static func identity(_ d: DriveInfo) -> CopyMap.Device { CopyMap.Device(name: d.name, kind: d.kind.rawValue, key: d.serial) }

    /// Seconds, once there is enough to go by.
    func timeLeft(at now: Date) -> Double? {
        guard let p = progress, !p.retrying, p.done > doneBefore else { return nil }
        let elapsed = now.timeIntervalSince(started), new = Double(p.done - doneBefore)
        guard elapsed >= 10, new > Double(p.size) / 100 || elapsed > 60 else { return nil }
        return elapsed / new * Double(p.size - min(p.size, p.done))
    }

    func count(_ k: FileKind) -> Int { items.lazy.filter { $0.kind == k && (self.lowResolution || !$0.lowResolution) }.count }
    var hiddenClips: Int { lowResolution ? 0 : items.lazy.filter(\.lowResolution).count }
    var hasLowResolution: Bool { items.contains(where: \.lowResolution) }
    var all: [RescueItem] { items.filter { lowResolution || !$0.lowResolution } }
    var selection: [RescueItem] { visible.filter { selected.contains($0.id) } }

    private func arrange() {
        visible = items.filter { i in
            guard i.kind == tab, lowResolution || !i.lowResolution else { return false }
            switch shown {
            case .all: return true
            case .good: return i.isGood
            case .bad: return !i.isGood
            case .deleted: return i.deleted
            }
        }
        // As they were taken. The list has an order of its own.
        visible.sort { a, b in (a.date ?? .distantFuture, a.name) < (b.date ?? .distantFuture, b.name) }
        // What can't be seen must not be saved by surprise.
        if !selected.isEmpty { selected.formIntersection(visible.map(\.id)) }
    }

    // MARK: Reading

    func chooseFolder(_ url: URL) { folder = url; wantsCopy = true }

    func start() {
        // Plugged in again since the choice was offered, it has another disk number.
        if phase == .choosing, let d = drive, let now = look().first(where: { $0.id == d.id && $0.serial == d.serial && $0.capacity == d.capacity }) { drive = now }
        if wantsCopy { startCopy() } else { startDirectly() }
    }

    /// Says why, if it can't be read now.
    private func helperIsFree() -> Bool {
        if mayRead() { return true }
        trouble = .init(title: "macsmart is reading something else", text: "It reads one device at a time. Wait until the other one is done, or close its rescue if it is being read directly.")
        return false
    }

    private func startCopy() {
        guard let drive, phase == .choosing, helperIsFree() else { return }
        begin()
        wasAway = false
        Task {
            guard await goOffline(drive), let link = await connect(drive) else { return await giveUp(.choosing) }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var url = RescueCopies.newURL(in: folder, name: drive.name, size: ReportText.size(size))
                if case .image(let chosen) = purpose { url = chosen }
                source = try DeviceCopy.create(at: url, device: RescueModel.identity(drive), size: size)
                if takenOffline != nil { source?.markComesBack() }
                copy = url
                isOurCopy = true
                copies.remember(url)
            } catch {
                hangUp()
                trouble = .init(title: isImage ? "The image couldn’t be started" : "The copy couldn’t be started", text: ReportText.sentence(error.localizedDescription))
                return await giveUp(.choosing)
            }
            await fill(link)
        }
    }

    /// A copy whose parts come from different times is worth little, so macOS must not write to the device meanwhile.
    private func goOffline(_ drive: DriveInfo) async -> Bool {
        guard !drive.isAtRest else { return true }
        // Closing waits for this, or nobody would mount them again.
        let task = Task { () -> AppModel.Trouble? in
            let why = await takeOffline(drive)
            if why == nil { takenOffline = drive }
            return why
        }
        goingOffline = task
        let why = await task.value
        goingOffline = nil
        guard !isClosed, !stopping else { return false }
        trouble = why
        return why == nil
    }

    /// What was unmounted for this copy is mounted again. On a page that is closing, only once nothing reads any more:
    /// `closeRescue` sees to that.
    func comeBack(closing: Bool = false) async {
        guard closing || !isClosed else { return }
        if let drive = takenOffline {
            takenOffline = nil
            comingBack = Task { await putBack(drive) }
        }
        await comingBack?.value
    }

    /// From the page that had unmounted them, and is closed now.
    func takeOver(_ drive: DriveInfo) {
        guard takenOffline == nil else { return }
        takenOffline = drive
        source?.markComesBack()
    }

    /// As it is now: what is mounted on it can have changed since `drive` was looked up.
    private var now: DriveInfo? { drive.flatMap { d in look().first { $0.id == d.id && $0.disk == d.disk && $0.serial == d.serial && $0.capacity == d.capacity } } }

    private func giveUp(_ phase: Phase) async {
        give(back: phase)
        await comeBack()
    }

    /// As it was before the click: also with what was mounted then.
    private func goBack(to before: Phase, with drive: DriveInfo) async {
        give(back: before)
        if !isDirect, !drive.isAtRest { await comeBack() }
    }

    /// Goes on with a copy, from this rescue or an earlier one.
    func goOn(with drive: DriveInfo, copy earlier: RescueCopy? = nil) {
        let before = phase
        guard !isBusy, link == nil || isDirect, earlier.map({ !isOpen($0.url) }) ?? true, helperIsFree() else { return }
        // Read directly, the same files stay on screen, and so does what is left to save.
        let unfinished = isDirect ? saved : nil
        begin()
        wasAway = false                          // if this doesn't work, it isn't tried again without a replug
        saved = unfinished
        self.drive = drive
        candidate = nil
        Task {
            if !isDirect { guard await goOffline(drive) else { return await goBack(to: before, with: drive) } }
            guard let link = await connect(drive, directly: isDirect) else { return await goBack(to: before, with: drive) }
            if isDirect { return await reconnect(link) }
            await endSearch()
            if let earlier {
                do {
                    // It may have been opened since the click.
                    guard !isOpen(earlier.url) else { throw AlreadyOpen() }
                    source = try DeviceCopy.open(earlier.url)
                } catch {
                    hangUp()
                    trouble = .init(title: "That copy can’t be used", text: ReportText.sentence(error.localizedDescription))
                    return await goBack(to: before, with: drive)
                }
                mayHaveChanged = copies.mayHaveChanged(earlier)
                copy = earlier.url
                folder = earlier.url.deletingLastPathComponent()
                isOurCopy = true
            }
            if takenOffline != nil { source?.markComesBack() }
            await fill(link)
        }
    }

    /// The places that were left out, because the device dropped out there.
    func tryAgain(with drive: DriveInfo) {
        guard !isBusy, link == nil, !isDirect, helperIsFree() else { return }
        tryingAgain = true
        goOn(with: drive)
    }

    /// An earlier copy with nothing left to read, or nothing that is easy to read.
    func use(_ earlier: RescueCopy) {
        guard phase == .choosing, !isOpen(earlier.url) else { return }
        do { source = try DeviceCopy.open(earlier.url) } catch {
            return trouble = .init(title: "That copy can’t be used", text: ReportText.sentence(error.localizedDescription))
        }
        copy = earlier.url
        isOurCopy = true
        mayHaveChanged = copies.mayHaveChanged(earlier)
        isNewest()
        showFiles()
    }

    private struct AlreadyOpen: LocalizedError { var errorDescription: String? { "another rescue has it open" } }

    /// With the device that is connected now. Another one's data must not get into this copy, so it asks if it can't
    /// tell, and also if this one may have changed.
    func resume(tryingAgain again: Bool = false) {
        guard let c = candidate else { return }
        asksToTryAgain = again
        askedAbout = c
        guard c.isCertain, !mayHaveChanged else { return asksWhetherSame = true }
        itIsTheSame()
    }

    func itIsTheSame() {
        asksWhetherSame = false
        // The answer is about that one, and no other.
        guard let c = candidate, c == askedAbout else { return }
        askedAbout = nil
        if asksToTryAgain { tryAgain(with: c.drive) } else { goOn(with: c.drive) }
    }

    private func isNewest() {
        RescueModel.lastBegun += 1
        begun = RescueModel.lastBegun
    }

    private func begin() {
        phase = .connecting
        isNewest()
        asksWhetherSame = false
        onLink?(true)
        trouble = nil
        blocked = nil
        stopping = false
        saved = nil
        flag = Flag()
    }

    private func give(back phase: Phase) {
        guard !isClosed else { return }
        self.phase = phase
        stopping = false
        if phase == .gallery, summary == nil { search() }
        onLink?(link != nil)
    }

    /// Only then may it call off a connection: it could be another rescue's.
    private var isLinking = false

    /// `directly`: what is on a Linux partition doesn't change while macOS has another one mounted.
    private func connect(_ drive: DriveInfo, directly: Bool = false) async -> DeviceLink? {
        do { try await reader.install() } catch {
            trouble = .init(title: "macsmart couldn’t set up its helper", text: error.localizedDescription)
            return nil
        }
        guard !isClosed, !stopping else { return nil }
        guard reader.state == .ready else { blocked = .approval; return nil }
        guard let number = UInt16(drive.disk.dropFirst(4)) else { return nil }
        isLinking = true
        let answer = await reader.link(disk: number)
        isLinking = false
        switch answer {
        case .open(let l):
            // The number may have gone to another disk since the click.
            let now = look().first { $0.disk == drive.disk }
            guard !isClosed, !stopping, l.source.size == drive.capacity, let now, now.id == drive.id, now.serial == drive.serial, now.isAtRest || directly && now.partitionFormat != nil else {
                DispatchQueue.global().async { l.close() }
                if !stopping, !isClosed { trouble = .init(title: "That didn’t work", text: "Something changed while macsmart was connecting. Try it again.") }
                return nil
            }
            let watched = Watched(l.source) { [weak self] what in DispatchQueue.main.async { MainActor.assumeIsolated { self?.noticed(what) } } }
            link = DeviceLink(source: watched) { watched.isClosing.set(); l.close() }
            return link
        case .denied: blocked = .privacy
        case .stopped: break
        case .failed(let why): trouble = .init(title: "The \(noun) can’t be read", text: ReportText.sentence(why))
        }
        return nil
    }

    private func hangUp() {
        guard let l = link else { return }
        link = nil
        // Waits for a read that is under way.
        DispatchQueue.global().async { l.close() }
    }

    private func fill(_ link: DeviceLink) async {
        guard let source, !isClosed else { return hangUp() }
        items = []
        visible = []
        selected = []
        summary = nil
        isLost = false
        // While it was still getting ready.
        if stopping { return pause(.stopped) }
        folders = nil
        showsFolders = false
        if mayHaveChanged, source.map.done.total > 0 { source.markMixed() }
        hasChanged(false)
        phase = .copying
        started = Date()
        doneBefore = source.map.done.total
        progress = nil
        let flag = flag, again = tryingAgain, latest = Latest<Copier.Progress> { [weak self] in if self?.phase == .copying { self?.progress = $0 } }
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Copying a device")
        let ending: Copier.Ending = await away { source.fill(from: link.source, tryingAgain: again, cancelled: { flag.isSet }) { latest.put($0) } }
        ProcessInfo.processInfo.endActivity(awake)
        hangUp()
        guard !isClosed else { return }
        progress = nil
        // Stopping can mean cutting off a read that hangs, which looks like a device that went away.
        let stopped = stopping
        stopping = false
        switch ending {
        case .finished:
            if isImage { await finishImage() } else { showFiles(); await comeBack() }
        case .gone where !stopped:
            phase = .paused(.gone)
            wasAway = false
            isFailing = true
            findDevice()
            if !isImage, let advice = RescueText.keepsDroppingOut(source.map, noun: noun, tryingAgain: again) {
                tell?(advice.title, "You can save the files that macsmart has so far.")
            } else {
                tell?("The \(noun) stopped responding", "Unplug \(name), wait ten seconds and plug it back in.")
            }
        default:
            phase = .paused(stopped && ending == .gone ? .stopped : ending)
            findDevice()
            if !stopped { tell?(isImage ? "The image isn’t finished" : "The copy didn’t finish", name) }
        }
    }

    /// Only an image with every byte, all from one time, stands by itself. The notes beside another one say what is missing.
    private func finishImage() async {
        guard let source, let copy else { return }
        let mixed = isMixed
        let whole = await away { source.finishAsImage() }
        if whole {
            copies.forget(copy)
            isOurCopy = false
        } else if mixed { hasChanged(true) }
        tryingAgain = false
        guard !isClosed else { return }
        candidate = nil
        phase = .imaged(whole: whole)
        findDevice()
        tell?(whole ? "The image is ready" : "The image isn’t complete", copy.lastPathComponent)
        await comeBack()
    }

    private func pause(_ why: Copier.Ending) {
        phase = .paused(why)
        stopping = false
        hangUp()
        onLink?(link != nil)
        findDevice()
    }

    /// Looks for files in what there is of the copy.
    func showFiles() {
        guard source != nil, !isClosed else { return }
        phase = .gallery
        tryingAgain = false
        candidate = nil
        findDevice()
        search()
        // Nobody would look for them here.
        Task { await comeBack() }
    }

    private func startDirectly() {
        guard let drive, phase == .choosing, helperIsFree() else { return }
        begin()
        wasAway = false
        Task {
            guard let link = await connect(drive, directly: true) else { return give(back: .choosing) }
            do {
                let dir = try temporary()
                scratch = dir
                let free = RescueCopies.free(at: dir) ?? 0
                source = try DeviceCopy.create(at: dir.appendingPathComponent("read"), device: RescueModel.identity(drive), size: size, live: link.source, limit: min(2_000_000_000, free / 2))
            } catch {
                hangUp()
                trouble = .init(title: "That didn’t work", text: error.localizedDescription)
                return give(back: .choosing)
            }
            isDirect = true
            wasWritable = !drive.isAtRest
            stopping = false
            phase = .gallery
            onLink?(true)
            search()
        }
    }

    /// It's back, and reading goes on where it was.
    private func reconnect(_ link: DeviceLink) async {
        source?.reconnect(link.source)
        hasChanged(false)
        isLost = false
        stopping = false
        phase = .gallery
        onLink?(true)
        if folders?.isCut == true { folders?.again() }
        guard summary?.unfinished != false else { return }
        let all = searchesAll
        await endSearch()
        search(byContent: all)
    }

    /// From reading directly to a copy. Everything that was read stays, and isn't read again.
    func makeCopy(in folder: URL) {
        guard isDirect, saving == nil, phase == .gallery, let source, let scratch else { return }
        let link = self.link
        begin()
        making = Task {
            // Until now, macOS could write to the parts that it had mounted.
            // If the app quits meanwhile, what was read is still kept.
            if now?.isAtRest == false { wasWritable = true }
            if let drive = now, !isLost { guard await goOffline(drive) || isClosed else { return await giveUp(.gallery) } }
            self.folder = folder
            folders = nil
            showsFolders = false
            await endSearch()
            let url = RescueCopies.newURL(in: folder, name: drive?.name ?? name, size: ReportText.size(size)), old = source.url
            let moved: Result<DeviceCopy, Error> = await away {
                source.close()
                return Result {
                    let fm = FileManager.default
                    do {
                        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                        try fm.moveItem(at: old, to: url)
                        do { try fm.moveItem(at: DeviceCopy.mapURL(for: old), to: DeviceCopy.mapURL(for: url)) } catch { try? fm.moveItem(at: url, to: old); throw error }
                        return try DeviceCopy.open(url)
                    }
                }
            }
            // First of all, or nobody would know about it.
            if case .success(let copy) = moved {
                copies.remember(url)
                if wasWritable { copy.markMixed() }
                if takenOffline != nil { copy.markComesBack() }
            }
            guard !isClosed else { return }
            switch moved {
            case .failure(let error):
                self.source = try? DeviceCopy.open(old, live: isLost ? nil : link?.source, limit: source.limit)
                trouble = .init(title: "The copy couldn’t be started", text: error.localizedDescription)
                summary = nil
                await giveUp(.gallery)
            case .success(let copy):
                self.source = copy
                self.copy = url
                isOurCopy = true
                isDirect = false
                if mayHaveChanged { hasChanged(true) }
                self.scratch = nil
                try? FileManager.default.removeItem(at: scratch)
                if let link, !isLost {
                    if now?.isAtRest != false { return await fill(link) }
                    // Somebody mounted it again in the last moment.
                    hasChanged(true)
                    pause(.stopped)
                } else {
                    isLost = false
                    pause(.gone)
                }
            }
        }
    }

    private func noticed(_ what: Watched.Event) {
        guard !isClosed else { return }
        isFailing = true
        guard what == .gone, isDirect, !isLost else { return }
        isLost = true
        wasAway = false
        source?.reconnect(nil)
        hangUp()
        findDevice()
        tell?("The \(noun) stopped responding", "Unplug \(name), wait ten seconds and plug it back in.")
    }

    // MARK: The device comes and goes

    func devicesChanged() {
        // Somebody else mounted it. What macOS writes from now on would get mixed into the copy.
        if phase == .copying, !stopping, let d = drive, let now = look().first(where: { $0.id == d.id && $0.disk == d.disk }), !now.isAtRest {
            hasChanged(true)
            stop()
        }
        if isDirect, link != nil, now?.isAtRest == false { wasWritable = true }
        findDevice(mayGoOn: true)
    }

    /// Whether reading can go on with it as it is, or after its volumes were unmounted.
    private func isUsable(_ d: DriveInfo) -> Bool {
        if d.isAtRest || isDirect && d.partitionFormat != nil { return true }
        return !isDirect && d.canReturn && d.drivesInAdapter == 1 && (isImage || d.partitionFormat != nil)
    }

    /// macOS is about to mount it, and may repair it first, even if it then refuses.
    func willBeMounted() { if phase != .choosing { hasChanged(true) } }

    /// Also for the next time that this copy is opened.
    private func hasChanged(_ it: Bool) {
        if mayHaveChanged != it { mayHaveChanged = it }
        if let copy, isOurCopy { copies.set(mayHaveChanged: it, copy) }
    }

    private func findDevice(mayGoOn: Bool = false) {
        guard !isClosed, link == nil, phase != .choosing, phase != .connecting, let map = source?.map, isDirect || !map.isComplete else { candidate = nil; return }
        let all = look().filter { !$0.inRAIDSet }.compactMap { d -> Candidate? in
            switch map.compare(RescueModel.identity(d), size: d.capacity) {
            case .same: return Candidate(drive: d, isCertain: true)
            case .unsure: return Candidate(drive: d, isCertain: false)
            case .different: return nil
            }
        }
        // Two that are just alike: the one in the old place is the better guess.
        let same = all.filter { isUsable($0.drive) }
        if all.contains(where: { !$0.drive.isAtRest && !(isDirect && $0.drive.partitionFormat != nil) && ($0.isCertain || $0.drive.id == drive?.id) }) { hasChanged(true) }
        candidate = same.first(where: \.isCertain) ?? same.first { $0.drive.id == drive?.id } ?? same.first
        guard phase == .paused(.gone) || isLost else { return }
        if all.isEmpty { wasAway = true }
        // By itself only after it was plugged in again: a device that hasn't left would just fail once more.
        if mayGoOn, wasAway, !mayHaveChanged, !isSetAside, let c = candidate, c.isCertain, saving == nil, mayRead() {
            wasAway = false
            goOn(with: c.drive)
        }
    }

    // MARK: Finding files

    /// Reads almost all of the device, for files that no folder mentions.
    func searchEverything() { search(byContent: true) }

    private func search(byContent: Bool? = nil) {
        guard let source, !isClosed, stage == nil else { return }
        let rescue = Rescue(source, direct: isDirect)
        self.rescue = rescue
        // The folders that are open stay open, also while it searches the rest.
        let hadFolders = folders != nil
        let old = previews
        previews = (try? temporary()).map { RescuePreviews(rescue, folder: $0) }
        lookedAt = [:]
        items = []
        visible = []
        selected = []
        summary = nil
        saved = nil
        stage = .looking
        searchFlag = Flag()
        generation += 1
        let flag = searchFlag, isDirect = isDirect
        searchesAll = byContent ?? !isDirect
        let latest = Latest<Rescue.Stage> { [weak self] in if self?.rescue === rescue, self?.stage != nil { self?.stage = $0 } }
        let inbox = Inbox { [weak self] in if self?.rescue === rescue { self?.add($0) } }
        Task {
            await old?.close()
            let awake = ProcessInfo.processInfo.beginActivity(options: isDirect ? [.userInitiated, .idleSystemSleepDisabled] : .userInitiated, reason: "Looking for files")
            let (linux, isWhole) = await away { (rescue.linux, rescue.hasLooked) }
            guard !isClosed, self.rescue === rescue else { return }
            // If the device went away meanwhile, they are read again when it's back.
            if !hadFolders, !linux.isEmpty, isWhole {
                folders = LinuxFolders(linux)
                if !tabWasChosen { showsFolders = true }
            }
            let all = byContent ?? rescue.usuallyByContent
            searchesAll = all
            let sum = await away { rescue.search(byContent: all, cancelled: { flag.isSet }, progress: { latest.put($0) }) { inbox.put($0) } }
            ProcessInfo.processInfo.endActivity(awake)
            guard !isClosed, self.rescue === rescue else { return }
            inbox.empty()
            stage = nil
            // While it is turned into a copy, Stop is about that.
            if phase == .gallery { stopping = false }
            summary = sum
            showSomething()
            if !flag.isSet, !isLost, linux.isEmpty || all { tell?(items.isEmpty ? "The search is over" : "Found \(RescueText.count(all: self.all))", name) }
        }
    }

    private func add(_ new: [RescueItem]) {
        items += new
        showSomething()
        arrange()
    }

    private func showSomething() {
        if !tabWasChosen, count(tab) == 0, let k = FileKind.allCases.first(where: { count($0) > 0 }) { tab = k }
    }

    func choose(_ k: FileKind) { tabWasChosen = true; showsFolders = false; tab = k }
    func chooseFolders() { tabWasChosen = true; showsFolders = folders != nil }

    private func endSearch() async {
        searchFlag.set()
        rescue = nil
        await previews?.close()
        await away {}
        previews = nil
        stage = nil
    }

    func picture(of item: RescueItem) async -> NSImage? { isLost ? nil : await previews?.picture(of: item) }

    func open(_ item: RescueItem) {
        guard opening == nil, let previews else { return }
        opening = item.id
        Task {
            do { looking = try await previews.file(of: item) } catch {
                if !isClosed, error as? SaveProblem != .stopped { trouble = .init(title: "“\(item.name)” can’t be shown", text: ReportText.sentence(error.localizedDescription)) }
            }
            opening = nil
        }
    }

    // MARK: Linux folders

    /// For Quick Look.
    func open(_ e: LinuxVolume.Entry) {
        guard let previews, let folders, !isLost, opening == nil else { return }
        let key = "\(folders.number) \(e.id)", volume = folders.volume
        // The same item has the same preview, so nothing is read or written twice.
        if let known = lookedAt[key] { return open(known) }
        opening = 0
        Task {
            let item = await previews.item(e, on: volume)
            opening = nil
            guard let item, !isClosed, self.previews === previews else { return }
            if item.state != .incomplete { lookedAt[key] = item }
            open(item)
        }
    }

    /// Everything that is selected, with all that is in the folders. nil if it was stopped, or there is none.
    func collect(_ entries: [LinuxVolume.Entry]) async -> Rescue.Collected? {
        guard let rescue, let folders, collecting == nil, saving == nil, stage == nil, !isClosed, !entries.isEmpty else { return nil }
        collecting = 0
        trouble = nil
        flag = Flag()
        let flag = flag, volume = folders.volume
        let latest = Latest<Int> { [weak self] in if self?.collecting != nil { self?.collecting = $0 } }
        let all = await away { rescue.collect(entries, on: volume, cancelled: { flag.isSet }) { latest.put($0) } }
        collecting = nil
        if !isClosed, !flag.isSet, all.items.isEmpty {
            trouble = .init(title: "There is no file in that to save", text: RescueText.leftOut(all) ?? "Folders without any files aren’t saved.")
            return nil
        }
        return isClosed || flag.isSet || all.isStopped || self.rescue !== rescue ? nil : all
    }

    // MARK: Saving

    func save(_ list: [RescueItem], to folder: URL, leftOut: String = "") {
        guard let rescue, saving == nil, stage == nil, !list.isEmpty, !isClosed else { return }
        let total = list.reduce(0) { $0 + $1.size }
        saving = Saving(count: list.count, total: total, folder: folder)
        saved = nil
        trouble = nil
        flag = Flag()
        let flag = flag
        let latest = Latest<(Int, UInt64)> { [weak self] in self?.saving?.done = $0.0; self?.saving?.bytes = $0.1 }
        let began = Date()
        Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Saving files")
            let result = await away { rescue.save(list, to: folder, cancelled: { flag.isSet }) { latest.put(($0, $1)) } }
            ProcessInfo.processInfo.endActivity(awake)
            guard !isClosed else { return }
            saving = nil
            take(result, of: list, in: folder, leftOut: leftOut)
            if Date().timeIntervalSince(began) > 20, !flag.isSet {
                tell?(result.ended == nil ? "Saved \(RescueText.files(result.saved.count))" : "Not everything was saved", name)
            }
        }
    }

    private func take(_ result: Rescue.SaveResult, of list: [RescueItem], in folder: URL, leftOut: String) {
        // Straight from a device, this is the first time that anybody looked at them.
        var states: [Int: RescueItem.State] = [:]
        for s in result.saved {
            let worst: [RescueItem.State] = [.incomplete, .damaged, .notChecked, .complete]
            states[s.item] = worst.first { $0 == s.state || $0 == states[s.item] } ?? s.state
        }
        // Of a recording, some clips may be saved and others not.
        if let e = result.ended { states[e.item] = nil }
        for i in items.indices { if let s = states[items[i].id] { items[i].state = s } }
        if let rescue { summary?.unread = rescue.unread }
        summary?.cutRecordings += result.cut
        let tried = Set(states.keys), failed = Set(result.failed.map(\.item))
        saved = Saved(result: result, folder: folder, left: result.ended == nil ? [] : list.filter { !tried.contains($0.id) && !failed.contains($0.id) }, leftOut: leftOut)
        arrange()
        if isDirect { findDevice(mayGoOn: true) }
    }

    func dismissSaved() { saved = nil }

    // MARK: Ending

    func stop() {
        switch phase {
        case .connecting:
            stopping = true
            if isLinking { reader.stopLinking() }
        case .copying:
            stopping = true
            flag.set()
            // A failing device can keep a read waiting for minutes.
            let now = link.map { ObjectIdentifier($0.source) }
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if phase == .copying, stopping, let l = link, ObjectIdentifier(l.source) == now { DispatchQueue.global().async { l.close() } }
            }
        default:
            if saving != nil { flag.set(); saving?.stopping = true } else if collecting != nil { flag.set() } else if stage != nil { searchFlag.set(); stopping = true }
        }
    }

    func dismissBlocked() { blocked = nil }

    /// Ends everything, and returns when nothing is being written any more.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        flag.set()
        searchFlag.set()
        folders?.close()
        if isLinking { reader.stopLinking() }
        hangUp()
        await making?.value
        _ = await goingOffline?.value
        await previews?.close()
        let source = source
        await away { source?.close() }
        previews = nil
        for t in temporaries { try? FileManager.default.removeItem(at: t) }
        onLink?(false)
    }

    /// After `close`.
    func discardCopy() throws { if let copy, isOurCopy { try copies.discard(copy) } }

    private var temporaries: [URL] = []
    private func temporary() throws -> URL {
        let url = try Scratch.folder()
        temporaries.append(url)
        return url
    }

    /// On this rescue's own thread, one after the other: a device can keep it waiting for long.
    private func away<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in work.async { c.resume(returning: body()) } }
    }
}

// MARK: - From other threads

/// Notices when a device fails or disappears, whoever was reading.
private final class Watched: ByteSource {
    enum Event { case unreadable, gone }
    private let source: ByteSource
    private let event: (Event) -> Void
    /// It's us who hang up.
    let isClosing = Flag()
    init(_ source: ByteSource, _ event: @escaping (Event) -> Void) { self.source = source; self.event = event }
    var size: UInt64 { source.size }
    func has(_ range: Range<UInt64>) -> Bool? { source.has(range) }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        let r = source.read(offset, length)
        switch r {
        case .data: break
        case .unreadable: event(.unreadable)
        case .gone: if !isClosing.isSet { event(.gone) }
        }
        return r
    }
}

/// Passes on only the newest of many values, a few times a second.
private final class Latest<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private let show: @MainActor (T) -> Void
    init(_ show: @escaping @MainActor (T) -> Void) { self.show = show }
    func put(_ v: T) {
        let first: Bool = lock.withLock { defer { value = v }; return value == nil }
        guard first else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [self] in
            let v: T? = lock.withLock { defer { value = nil }; return value }
            if let v { MainActor.assumeIsolated { show(v) } }
        }
    }
}

/// Collects what is found, so that the window isn't drawn again for every file.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [RescueItem] = []
    private let take: @MainActor ([RescueItem]) -> Void
    init(_ take: @escaping @MainActor ([RescueItem]) -> Void) { self.take = take }
    func put(_ i: [RescueItem]) {
        let first: Bool = lock.withLock { defer { waiting += i }; return waiting.isEmpty }
        if first { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in MainActor.assumeIsolated { empty() } } }
    }
    @MainActor func empty() {
        let all: [RescueItem] = lock.withLock { defer { waiting = [] }; return waiting }
        if !all.isEmpty { take(all) }
    }
}
