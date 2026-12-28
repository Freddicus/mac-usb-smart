// Getting files off something that macOS won't open: the offer, the choice, and the time it takes. What it
// finds is in RescueGallery.swift.

import AppCore
import MacSmartCore
import MacSmartRescue
import SwiftUI

/// The page of a stick or card that isn't mounted begins with this: mount it if macOS knows its file system, or look
/// for its files.
struct UnmountedHeadline: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        let page = UnmountedText(model, drive)
        if page.isMounting { Headline(page.status, title: page.title, text: page.text) } else {
            VStack(alignment: .leading, spacing: 12) {
                Headline(page.status, title: page.title, text: page.text) { UnmountedButtons(drive: drive, page: page, isMain: true) }
                PageNotes(notes: page.notes)
            }
        }
    }
}

/// The same below the headline of a device that is failing, because its files come first.
struct RescueSection: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        if model.canRescue(drive) {
            let page = UnmountedText(model, drive)
            Section(title: page.title) {
                Paragraph(page.text)
                HStack(spacing: 10) { UnmountedButtons(drive: drive, page: page, isMain: true) }.controlSize(.large).padding(.vertical, 4)
                PageNotes(notes: page.notes)
            }
        }
    }
}

private struct PageNotes: View {
    let notes: [String]
    var body: some View {
        ForEach(notes, id: \.self) { Text($0).lineSpacing(2).foregroundStyle(Theme.secondary).frame(maxWidth: 620, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
    }
}

struct UnmountedButtons: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    let page: UnmountedText
    var isMain = false

    var body: some View {
        if !page.isMounting {
            if let open = model.openRescue(of: drive) {
                OpenRescueButtons(rescue: open, drive: drive, isMain: isMain)
                if page.canMount { mount }
            } else if page.mountsFirst && !model.isWorn(drive) {
                // A failing one shouldn't be written to before its files are safe.
                mount.main(isMain)
                if page.refusal?.isLocked != true { rescue }
            } else {
                rescue.main(isMain)
                if page.canMount { mount }
            }
        }
    }

    private var rescue: some View {
        Button(drive.partitionFormat == nil ? "Rescue Files…" : "Linux Files…") { model.startRescue(drive) }.disabled(model.job != nil || model.movesVolumes || model.removingHelper)
    }

    private var mount: some View {
        Button(page.refusal == nil ? "Mount" : "Try Again") { model.startMount(drive) }.disabled(!model.canMount(drive))
    }
}

/// What to say about a device that isn't mounted.
struct UnmountedText: Equatable {
    let title, text: String
    let status: Status
    var notes: [String] = []
    let refusal: MountText.Refusal?
    let isMounting, canMount: Bool
    /// Otherwise a rescue is what to do first.
    var mountsFirst: Bool { canMount && refusal?.mayBeDamaged != true }

    init(drive: DriveInfo, refusal: MountText.Refusal?, isMounting: Bool, wasUnmounted: Bool = false, isBeingRead: Bool = false) {
        let noun = drive.kind.noun
        let neverErase = "If macOS offers to initialize it, choose Ignore. Initializing erases it."
        self.refusal = refusal
        self.isMounting = isMounting
        canMount = !drive.waiting.isEmpty
        if isMounting {
            title = "macOS is mounting this \(noun)"
            text = "macOS may check the \(noun) first, and that can take minutes on a big one."
            status = .condition(.busy)
        } else if let refusal {
            title = refusal.title
            text = refusal.text
            status = refusal.isLocked ? .needsApproval : .unopened
            if refusal.mayBeDamaged { notes = [neverErase] }
        } else if canMount {
            title = "This \(noun) isn’t mounted"
            text = MountText.waiting(drive.waiting)
            status = .unmounted
            notes = (isBeingRead ? [] : [wasUnmounted ? "You can unplug it now, or mount it again." : "If you’ve just plugged it in, macOS may still be checking it."])
                + ["Mounting lets macOS write to it. If it may be failing, or holds the only copy of something, choose Rescue Files first."]
        } else {
            title = "macOS hasn’t opened this \(noun)"
            text = drive.partitionFormat.map { "It has a \($0) partition, which macOS can’t read. Nothing has to be wrong with the \(noun). macsmart can show the folders of the usual Linux file systems (ext2, ext3 and ext4), and changes nothing." }
                ?? "If macOS can’t read it, its files may still be there. macsmart can look for them, and changes nothing on it."
            status = .unopened
            notes = [neverErase]
        }
    }
}

extension UnmountedText {
    @MainActor init(_ model: AppModel, _ drive: DriveInfo) {
        self.init(drive: drive, refusal: model.refused[drive.id], isMounting: model.mounting == drive.id, wasUnmounted: model.canUnplug(drive), isBeingRead: model.isBeingRead(drive))
    }
}

/// For a device whose rescue is open already.
struct OpenRescueButtons: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    let drive: DriveInfo
    var isMain = false
    @State private var asks = false

    var body: some View {
        HStack(spacing: 10) {
            Button("Show the Open Rescue") { model.startRescue(drive) }.main(isMain)
            Button("Start Over…") { asks = true }
                .help(rescue.isBusy ? "The open rescue is still working. Stop it first." : "Start a new rescue of this \(rescue.noun)")
                .disabled(rescue.isBusy || model.job != nil || model.movesVolumes || model.removingHelper)
        }
        .confirmationDialog(rescue.isDirect ? "Close the open rescue and start over?" : "Keep the open rescue?", isPresented: $asks) {
            if rescue.isDirect {
                Button("Close and Start Over") { startOver(keepingOpen: false) }
            } else {
                Button("Keep It Open") { startOver(keepingOpen: true) }
                Button("Close It") { startOver(keepingOpen: false) }
            }
        } message: {
            Text(rescue.isDirect ? "It reads the \(rescue.noun) directly, so it can’t stay open beside a new one. Files that you saved stay where they are."
                 : "You can start over either way. Its copy stays on this Mac, and Settings lists the copies you keep.")
        }
    }

    private func startOver(keepingOpen: Bool) { Task { await model.startOver(drive, keepingOpen: keepingOpen) } }
}

/// Why another device can't be read now.
struct OtherReadingNote: View {
    @ObservedObject var rescue: RescueModel

    var body: some View {
        Text("macsmart reads one device at a time. " + (rescue.isDirect ? "“\(rescue.name)” is being read directly, so close its rescue first."
             : "You can start as soon as “\(rescue.name)” is copied."))
            .foregroundStyle(Theme.secondary)
    }
}

struct RescueRow: View {
    @ObservedObject var rescue: RescueModel
    /// Which copy it is, for when the name doesn't say.
    var showsFile = false

    var body: some View {
        Sidebar.Row(picture: rescue.isImage ? SmallPicture(.file) : SmallPicture(rescue.kind), title: showsFile ? rescue.copy?.lastPathComponent ?? rescue.name : rescue.name, subtitle: subtitle,
                    badge: rescue.isBusy || rescue.isSearching ? .condition(.busy) : status)
    }

    /// Only what needs the user, or is over.
    private var status: Status? {
        switch rescue.phase {
        case .paused(.stopped): .paused
        case .paused: .problem
        case .imaged(let whole): whole ? .condition(.readable) : .problem
        case .gallery: rescue.isLost ? .problem : nil
        case .choosing, .connecting, .copying: nil
        }
    }

    private var subtitle: String {
        switch rescue.phase {
        case .choosing: "Not started"
        case .connecting: "Connecting"
        case .copying: "Copying, \(rescue.progress.map(RescueView.percent) ?? 0)%"
        case .paused(.gone): "Waiting for the \(rescue.noun)"
        case .paused: rescue.isImage ? "Image not finished" : "Copy not finished"
        case .imaged(let whole): whole ? "Image ready" : "Image not complete"
        case .gallery: rescue.saving != nil ? "Saving" : rescue.isLost ? "Waiting for the \(rescue.noun)" : rescue.isSearching ? "Looking for files" : rescue.folders != nil ? "Linux files" : RescueText.files(rescue.all.count)
        }
    }
}

struct RescueView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    @State private var asksAboutCopy = false

    var body: some View {
        Group {
            if let blocked = rescue.blocked {
                Page {
                    if blocked == .approval { ApprovalView { rescue.dismissBlocked() } } else { PrivacyView(isRescue: true) { rescue.dismissBlocked() } }
                }
            } else {
                switch rescue.phase {
                case .choosing: Page { if rescue.isImage { ImageNotStarted(rescue: rescue) } else { RescueChoice(rescue: rescue) } }
                case .imaged(let whole): Page { ImagedView(rescue: rescue, isWhole: whole) }.modifier(AsksWhetherSame(rescue: rescue))
                case .connecting: Page { connecting }
                case .copying: Page { CopyingView(rescue: rescue) }
                case .paused(let why): Page { PausedView(rescue: rescue, why: why) }
                case .gallery: GalleryView(rescue: rescue)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { close() } label: { Label(rescue.isImage ? "Close" : "Close Rescue", systemImage: "xmark.circle").labelStyle(.titleAndIcon) }
                    .help(rescue.isBusy ? "Stop first" : rescue.isImage ? "Close this page" : "Close this list of files")
                    .disabled(rescue.isBusy)
            }
        }
        .confirmationDialog(rescue.isImage ? "Keep the unfinished image?" : "Keep the copy of this \(rescue.noun)?", isPresented: $asksAboutCopy) {
            Button(rescue.isImage ? "Keep It" : "Keep Copy") { Task { await model.closeRescue(rescue) } }
            Button(rescue.isImage ? "Move It to Trash" : "Move Copy to Trash", role: .destructive) { Task { await model.closeRescue(rescue, discardingCopy: true) } }
        } message: { Text(aboutCopy) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Back from System Settings.
            if rescue.blocked == .approval, model.helper == .ready { rescue.dismissBlocked() }
        }
    }

    static func percent(_ p: Copier.Progress) -> Int { p.size == 0 ? 0 : p.done >= p.size ? 100 : min(99, Int(p.done * 100 / p.size)) }

    private func close() {
        if rescue.isOurCopy { asksAboutCopy = true } else { Task { await model.closeRescue(rescue) } }
    }

    private var aboutCopy: String {
        let used = rescue.copy.flatMap { RescueCopy($0) }
        let size = used.map { "It takes up \(ReportText.size($0.used)). " } ?? ""
        return size + (used.map { $0.percent < 100 } == true ? "The copy isn’t complete. If you keep it, macsmart can go on with it later." : "With it, you can look for files again without the \(rescue.noun). Settings lists the copies you keep.")
    }

    @ViewBuilder private var connecting: some View {
        Headline(.condition(.busy), title: rescue.stopping ? "Stopping" : "Connecting to the \(rescue.noun)", text: "macOS may ask whether macsmart can use files on a removable volume. Choose Allow.") {
            Button("Stop") { rescue.stop() }.disabled(rescue.stopping)
        }
    }
}

/// How to read it.
struct RescueChoice: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel

    var body: some View {
        let size = ReportText.size(rescue.size), free = rescue.free, fits = RescueCopies.fits(rescue.size, free: free), isLinux = rescue.drive?.partitionFormat != nil
        Headline(nil, title: "How should macsmart read this \(rescue.noun)?", text: "It holds \(size). Nothing on it is changed either way.", trouble: rescue.trouble)
        if let drive = rescue.drive { ActionList(actions: rescue.earlier.map { earlier($0, drive) }) }
        VStack(alignment: .leading, spacing: 18) {
            Choice(title: "Copy it to this Mac first", note: fits && !isLinux ? "Recommended" : nil, isOn: rescue.wantsCopy) { rescue.wantsCopy = true } content: {
                Text("Reads every place once, which is easiest on a failing \(rescue.noun). The copy takes up to \(size).")
                if let d = rescue.drive, !d.isAtRest { Text("\(d.volumeList ?? "What macOS mounted") will be unmounted until the copy is done.") }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(rescue.folder == rescue.copies.usualFolder ? "In macsmart’s own folder" : "In " + (rescue.folder.path as NSString).abbreviatingWithTildeInPath), \(free.map { ReportText.size($0) + " free" } ?? "free space unknown")")
                        .foregroundStyle(fits ? Theme.secondary : Theme.watch)
                    Button("Choose Where…") { choosePlace() }.controlSize(.small)
                }
                if !fits { Text("That may not be enough room. Empty parts of the \(rescue.noun) take none, so it can still work.").foregroundStyle(Theme.secondary) }
            }
            Choice(title: "Read it directly", note: fits && !isLinux ? nil : "Recommended", isOn: !rescue.wantsCopy) { rescue.wantsCopy = false } content: {
                Text(isLinux ? "Opens its folders at once, and needs room only for the files you save. If the \(rescue.noun) is failing, copy it instead." : "Shows files sooner, and needs room only for those you save. If the \(rescue.noun) is failing, it may stop working before you’re done.")
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
        VStack(alignment: .leading, spacing: 10) {
            Button(rescue.wantsCopy ? "Copy and Look for Files" : "Look for Files") { rescue.start() }.buttonStyle(ActionButton()).disabled(model.isBusy)
            if let other = model.rescues.first(where: { $0.id == model.reading }) { OtherReadingNote(rescue: other) }
        }
    }

    private func earlier(_ copy: RescueCopy, _ drive: DriveInfo) -> PageAction {
        let isSure = copy.map.compare(RescueModel.identity(drive), size: drive.capacity) == .same
        let when = copy.changed.formatted(date: .abbreviated, time: .shortened)
        // What a settled one lacks can be tried again from its list of files.
        return PageAction(isSure ? "There is a copy of this \(rescue.noun) already" : "There is a copy of a \(rescue.noun) like this one",
                          "From \(when), \(copy.map.isComplete ? "finished" : "\(copy.percent)% done")." + (isSure ? "" : " It has no serial number, so only you can tell whether it is the same one."),
                          warning: !copy.map.isSettled && rescue.copies.mayHaveChanged(copy) ? RescueText.mayHaveChanged : nil, id: copy.url.path) {
            Button(copy.map.isSettled ? "Use This Copy" : "Go On With This Copy") {
                if copy.map.isSettled { rescue.use(copy) } else { rescue.goOn(with: drive, copy: copy) }
            }
        }
    }

    private func choosePlace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Choose a folder for the copy. It needs up to \(ReportText.size(rescue.size))."
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { rescue.chooseFolder(url) }
    }

    private struct Choice<Content: View>: View {
        let title: String
        let note: String?
        let isOn: Bool
        let choose: () -> Void
        @ViewBuilder var content: Content

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle").font(.system(size: 15)).foregroundStyle(isOn ? Theme.action : Theme.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Button(action: choose) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(title).font(.system(size: 15, weight: .semibold))
                            if let note { Text(note).foregroundStyle(Theme.healthy).fontWeight(.medium) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                    content.lineSpacing(2)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: choose)
        }
    }
}

extension DevicePicture {
    /// The device of a rescue, also when it's gone.
    @MainActor static func of(_ rescue: RescueModel, _ model: AppModel) -> DevicePicture {
        guard let d = rescue.drive else { return DevicePicture(kind: rescue.kind, name: rescue.name, size: rescue.size) }
        return DevicePicture(d, report: model.latest(d).map { ReportText($0.report) })
    }
}

struct CopyingView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel

    var body: some View {
        let p = rescue.progress
        Headline(.condition(.busy), title: rescue.stopping ? "Stopping" : p?.retrying == true ? "Trying the difficult places again" : rescue.isImage ? "Creating the image" : "Copying the \(rescue.noun)",
                 text: "macsmart only reads the \(rescue.noun). " + (rescue.takenOffline.map { "\($0.volumeList ?? "Its volume") is unmounted meanwhile, and comes back at the end. " } ?? "") + (rescue.isImage ? "" : "When the copy is done, the search for files starts by itself.")) {
            Button(rescue.isImage ? "Stop" : "Stop Copying") { rescue.stop() }.disabled(rescue.stopping)
        }
        DeviceRow(picture: .of(rescue, model)) {
            VStack(alignment: .leading, spacing: 24) {
                JobGauge(percent: p.map(RescueView.percent) ?? 0, what: "copied", more: "\(ReportText.size(p?.done ?? 0)) of \(ReportText.size(rescue.size))")
                TimelineView(.periodic(from: rescue.started, by: 1)) { context in FactGrid(facts: facts(at: context.date)) }
            }
        }
        Section(title: "You can leave this running") {
            Paragraph("macsmart keeps the Mac from falling asleep. Leave the \(rescue.noun) plugged in, and a laptop’s lid open. " + (rescue.takenOffline == nil ? "If you stop, what was copied is kept, and you can go on later." : "If you stop, you can go on until you close this page."))
        }
    }

    private func facts(at now: Date) -> [ReportText.Fact] {
        let bad = rescue.progress?.unreadable ?? 0, left = rescue.timeLeft(at: now)
        return [.init(label: "Running for", value: ReadCheckReport.duration(max(0, now.timeIntervalSince(rescue.started)).rounded(.down))),
                .init(label: "Time left", value: left.map { "About \(ReadCheckReport.duration($0))" } ?? (rescue.progress?.retrying == true ? "Hard to say" : "Working it out"), isMissing: left == nil),
                .init(label: "Unreadable", value: bad == 0 ? "Nothing so far" : ReportText.size(bad))]
    }
}

struct PausedView: View {
    /// Other rescues matter here too.
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    let why: Copier.Ending

    var body: some View {
        let map = rescue.map, area = why == .gone && !rescue.isImage ? RescueText.keepsDroppingOut(map, noun: rescue.noun, tryingAgain: rescue.tryingAgain) : nil, done = map.map { $0.size == 0 ? 0 : min(99, Int($0.done.total * 100 / $0.size)) } ?? 0
        let sure = rescue.candidate.flatMap { $0.isCertain ? $0 : nil }
        // Without a serial number, the question comes with what makes it one: see `actions`.
        let main: Main? = area != nil ? .files : sure.map { .goOn($0.drive) }
        if let main {
            Headline(why == .stopped ? .paused : .problem, title: area?.title ?? title, text: area?.text ?? text, trouble: trouble) {
                switch main {
                case .files: Button("Look for Files Now") { rescue.showFiles() }.buttonStyle(ActionButton())
                case .goOn(let d): Button("Go On Copying") { rescue.goOn(with: d) }.buttonStyle(ActionButton())
                }
            }
        } else {
            Headline(why == .stopped ? .paused : .problem, title: title, text: text, trouble: trouble)
        }
        DeviceRow(picture: .of(rescue, model)) {
            JobGauge(percent: done, what: "copied", more: "\(ReportText.size(map?.done.total ?? 0)) of \(ReportText.size(rescue.size))")
        }
        if rescue.isImage {
            Paragraph("Until it’s finished, the image can’t stand in for the \(rescue.noun)." + (rescue.takenOffline.map { " \($0.volumeList ?? "Its volume") is mounted again when you close this page." } ?? ""))
        }
        ActionList(title: "What you can do", actions: actions(next: area?.next, sure: sure?.drive))
    }

    private enum Main { case files, goOn(DriveInfo) }

    private var trouble: AppModel.Trouble? {
        guard rescue.mayHaveChanged else { return rescue.trouble }
        let how = rescue.candidate == nil ? " To go on, connect it and unmount it in Disk Utility." : ""
        let more = rescue.trouble.map { " \($0.title). \($0.text)" } ?? ""
        return .init(title: "macOS may have changed the \(rescue.noun)", text: RescueText.mayHaveChanged + how + more)
    }

    /// `next`: what to do if it keeps dropping out.
    private func actions(next: String?, sure: DriveInfo?) -> [PageAction] {
        var a: [PageAction] = []
        if let next {
            a.append(PageAction("Try for more", next) { if let sure { Button("Go On Copying") { rescue.goOn(with: sure) } } })
        }
        if let c = rescue.candidate, !c.isCertain {
            a.append(PageAction(rescue.wasAway || why != .gone ? "Is this the same \(rescue.noun)?" : "Is it back already?",
                                "\(c.drive.title), \(c.drive.size), is connected. It has no serial number, so macsmart can’t tell whether it’s the same one.") {
                Button("It’s the Same, Go On") { rescue.goOn(with: c.drive) }.main(next == nil)
            })
        }
        if !rescue.isImage, next == nil {
            a.append(PageAction("Don’t want to wait?", "macsmart can look for files in the part that was copied. You can go on copying afterwards.") {
                Button("Look for Files Now") { rescue.showFiles() }
            })
        }
        return a
    }

    private var title: String {
        switch why {
        case .gone: "The \(rescue.noun) stopped responding"
        case .noSpace: rescue.isImage ? "The disk with the image is full" : "The disk with the copy is full"
        case .tooLarge: "That disk can’t hold such a big file"
        case .writeFailed: rescue.isImage ? "The image can’t be written" : "The copy can’t be written"
        case .stopped, .finished: rescue.isImage ? "The image isn’t finished" : "The copy isn’t finished"
        }
    }

    private var text: String {
        switch why {
        case .gone where rescue.isSetAside: "There is a newer rescue of this \(rescue.noun), so this one doesn’t go on by itself. What was copied is kept."
        case .gone where rescue.mayHaveChanged: "What was copied is kept."
        case .gone: "Unplug it, wait ten seconds and plug it back in. macsmart goes on where it stopped."
        case .noSpace: "What was copied is kept. Make some room, then go on."
        case .tooLarge: "Disks formatted as FAT32 stop at 4 GB. Close this and start again in another place."
        case .writeFailed: "What was copied is kept. Look whether the disk with the copy is still connected."
        case .stopped, .finished: "What was copied is kept, and macsmart can go on where it stopped."
        }
    }
}

/// The volumes couldn't be unmounted, or the helper isn't there yet.
struct ImageNotStarted: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel

    var body: some View {
        Headline(.problem, title: "The image wasn’t started", text: rescue.trouble.map { "\($0.title). \($0.text)" } ?? "Nothing on the \(rescue.noun) was changed.") {
            Button("Try Again") { rescue.start() }.buttonStyle(ActionButton()).disabled(model.isBusy)
        }
        DeviceRow(picture: .of(rescue, model)) { FactGrid(facts: rescue.drive?.facts() ?? []) }
    }
}

struct ImagedView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    let isWhole: Bool

    var body: some View {
        let text = RescueText.imaged(isWhole: isWhole, isMixed: rescue.isMixed, missing: rescue.map.map { $0.size - min($0.size, $0.done.total) } ?? 0, noun: rescue.noun)
        Headline(isWhole ? .condition(.readable) : .problem, title: text.title, text: text.text, trouble: rescue.trouble) {
            if let copy = rescue.copy { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([copy]) }.buttonStyle(ActionButton()) }
            if !isWhole, !rescue.isMixed, rescue.map?.canTryAgain == true, rescue.candidate != nil { Button("Try Those Places Again") { rescue.resume(tryingAgain: true) } }
        }
        DeviceRow(picture: .of(rescue, model)) {
            if let copy = rescue.copy {
                let used = RescueCopies.used(copy)
                FactGrid(facts: [.init(label: "File", value: copy.lastPathComponent), .init(label: "Holds", value: ReportText.size(rescue.size)),
                                 .init(label: "Takes up", value: used.map(ReportText.size) ?? "Unknown", isMissing: used == nil)], columns: 1)
            }
        }
        if isWhole {
            Section(title: "To use it later") {
                Paragraph("Raspberry Pi Imager, balenaEtcher and other programs can write it to a \(rescue.noun) of at least the same size, which erases what is on that one. To get single files out, drop the image on macsmart’s window.")
            }
        }
    }
}
