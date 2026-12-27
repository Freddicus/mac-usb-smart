// Getting files off something that macOS won't open: the offer, the choice, and the time it takes. What it
// finds is in RescueGallery.swift.

import AppCore
import MacSmartCore
import MacSmartRescue
import SwiftUI

/// On the page of a device that isn't mounted: mount it if macOS knows its file system, or look for its files.
struct RescueSection: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    /// It's what matters most about a card that macOS can't open.
    var isHeadline = false

    var body: some View {
        if model.canRescue(drive) {
            let page = UnmountedText(drive: drive, refusal: model.refused[drive.id], isMounting: model.mounting == drive.id, wasUnmounted: model.canUnplug(drive), isBeingRead: model.isBeingRead(drive))
            if isHeadline {
                Headline(condition: page.isMounting ? .busy : .unread, symbol: page.isMounting ? nil : page.symbol, title: page.title, text: page.text)
                details(page)
            } else {
                Section(title: page.title) {
                    Paragraph(page.text)
                    details(page).padding(.top, 4)
                }
            }
        }
    }

    @ViewBuilder private func details(_ page: UnmountedText) -> some View {
        if !page.isMounting {
            VStack(alignment: .leading, spacing: 10) {
                // A failing one shouldn't be written to before its files are safe.
                let first = page.mountsFirst && !model.isWorn(drive)
                HStack(spacing: 12) {
                    if let open = model.openRescue(of: drive) {
                        OpenRescueButtons(rescue: open, drive: drive)
                        if page.canMount { mount(page).controlSize(.large) }
                    } else if first {
                        mount(page).buttonStyle(ActionButton())
                        if page.refusal?.isLocked != true { rescue.controlSize(.large) }
                    } else {
                        rescue.buttonStyle(ActionButton())
                        if page.canMount { mount(page).controlSize(.large) }
                    }
                }
                ForEach(page.notes, id: \.self) { Text($0).foregroundStyle(Theme.secondary).frame(maxWidth: 640, alignment: .leading) }
            }
        }
    }

    private var rescue: some View {
        Button("Rescue Files…") { model.startRescue(drive) }.disabled(model.job != nil || model.movesVolumes || model.removingHelper)
    }

    private func mount(_ page: UnmountedText) -> some View {
        Button(page.refusal == nil ? "Mount" : "Try Again") { model.startMount(drive) }.disabled(!model.canMount(drive))
    }
}

/// What to say about a device that isn't mounted.
struct UnmountedText: Equatable {
    let title, text: String
    let symbol: String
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
            symbol = "externaldrive"
        } else if let refusal {
            title = refusal.title
            text = refusal.text
            symbol = refusal.mayBeDamaged ? "questionmark.folder" : "externaldrive"
            if refusal.mayBeDamaged { notes = [neverErase] }
        } else if canMount {
            title = "This \(noun) isn’t mounted"
            text = MountText.waiting(drive.waiting)
            symbol = "externaldrive"
            notes = (isBeingRead ? [] : [wasUnmounted ? "You can unplug it now, or mount it again." : "If you’ve just plugged it in, macOS may still be checking it."])
                + ["Mounting lets macOS write to it. If it may be failing, or holds the only copy of something, choose Rescue Files first."]
        } else {
            title = "macOS hasn’t opened this \(noun)"
            text = drive.partitionFormat.map { "It has a \($0) partition, which macOS can’t read. Nothing has to be wrong with the \(noun). macsmart can look for photos, videos and other files on it by their content, and changes nothing." }
                ?? "If macOS can’t read it, its files may still be there. macsmart can look for them, and changes nothing on it."
            symbol = "questionmark.folder"
            notes = [neverErase]
        }
    }
}

/// For a device whose rescue is open already.
private struct OpenRescueButtons: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    let drive: DriveInfo
    @State private var asks = false

    var body: some View {
        HStack(spacing: 12) {
            Button("Show the Open Rescue") { model.startRescue(drive) }.buttonStyle(ActionButton())
            Button("Start Over…") { asks = true }.controlSize(.large)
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
    let selected: Bool

    var body: some View {
        Sidebar.Row(condition: rescue.isBusy || rescue.isSearching ? .busy : .unread, symbol: "photo.on.rectangle.angled", title: showsFile ? rescue.copy?.lastPathComponent ?? rescue.name : rescue.name, subtitle: subtitle, selected: selected)
    }

    private var subtitle: String {
        switch rescue.phase {
        case .choosing: "Not started"
        case .connecting: "Connecting"
        case .copying: "Copying, \(rescue.progress.map(RescueView.percent) ?? 0)%"
        case .paused(.gone): "Waiting for the \(rescue.noun)"
        case .paused: "Copy not finished"
        case .gallery: rescue.saving != nil ? "Saving" : rescue.isLost ? "Waiting for the \(rescue.noun)" : rescue.isSearching ? "Looking for files" : RescueText.files(rescue.all.count)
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
                case .choosing: Page { RescueChoice(rescue: rescue) }
                case .connecting: Page { connecting }
                case .copying: Page { CopyingView(rescue: rescue) }
                case .paused(let why): Page { PausedView(rescue: rescue, why: why) }
                case .gallery: GalleryView(rescue: rescue)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { close() } label: { Label("Close Rescue", systemImage: "xmark.circle").labelStyle(.titleAndIcon) }
                    .help(rescue.isBusy ? "Stop first" : "Close this list of files")
                    .disabled(rescue.isBusy)
            }
        }
        .confirmationDialog("Keep the copy of this \(rescue.noun)?", isPresented: $asksAboutCopy) {
            Button("Keep Copy") { Task { await model.closeRescue(rescue) } }
            Button("Move Copy to Trash", role: .destructive) { Task { await model.closeRescue(rescue, discardingCopy: true) } }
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
        Headline(condition: .busy, title: rescue.stopping ? "Stopping" : "Connecting to the \(rescue.noun)", text: "macOS may ask whether macsmart can use files on a removable volume. Choose Allow.")
        Button("Stop") { rescue.stop() }.controlSize(.large).disabled(rescue.stopping)
    }
}

/// How to read it.
struct RescueChoice: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel

    var body: some View {
        let size = ReportText.size(rescue.size), free = rescue.free, fits = RescueCopies.fits(rescue.size, free: free)
        Headline(condition: .unread, symbol: "photo.on.rectangle.angled", title: "How should macsmart read it?", text: "This \(rescue.noun) holds \(size). Nothing on it is changed either way.")
        if let trouble = rescue.trouble { TroubleNote(trouble: trouble) }
        if let drive = rescue.drive {
            ForEach(rescue.earlier) { copy in
                let sure = copy.map.compare(RescueModel.identity(drive), size: drive.capacity) == .same
                Section(title: sure ? "There is a copy of this \(rescue.noun) already" : "There is a copy of a \(rescue.noun) like this one") {
                    Paragraph("From \(copy.changed.formatted(date: .abbreviated, time: .shortened)), \(copy.map.isComplete ? "finished" : "\(copy.percent)% done")."
                        + (sure ? "" : " It has no serial number, so only you can tell whether it is the same one."))
                    if !copy.map.isSettled, rescue.copies.mayHaveChanged(copy.url) { Paragraph(RescueText.mayHaveChanged).foregroundStyle(Theme.watch) }
                    // What a settled one lacks can be tried again from its list of files.
                    Button(copy.map.isSettled ? "Use This Copy" : "Go On With This Copy") {
                        if copy.map.isSettled { rescue.use(copy) } else { rescue.goOn(with: drive, copy: copy) }
                    }
                    .controlSize(.large).padding(.top, 4)
                }
            }
        }
        VStack(alignment: .leading, spacing: 18) {
            Choice(title: "Copy it to this Mac first", note: fits ? "Recommended" : nil, isOn: rescue.wantsCopy) { rescue.wantsCopy = true } content: {
                Text("Reads every place once, which is easiest on a failing \(rescue.noun). The copy takes up to \(size).")
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(rescue.folder == rescue.copies.usualFolder ? "In macsmart’s own folder" : "In " + (rescue.folder.path as NSString).abbreviatingWithTildeInPath), \(free.map { ReportText.size($0) + " free" } ?? "free space unknown")")
                        .foregroundStyle(fits ? Theme.secondary : Theme.watch)
                    Button("Choose Where…") { choosePlace() }.controlSize(.small)
                }
                if !fits { Text("That may not be enough room. Empty parts of the \(rescue.noun) take none, so it can still work.").foregroundStyle(Theme.secondary) }
            }
            Choice(title: "Read it directly", note: fits ? nil : "Recommended", isOn: !rescue.wantsCopy) { rescue.wantsCopy = false } content: {
                Text("Shows files sooner, and needs room only for those you save. If the \(rescue.noun) is failing, it may stop working before you’re done.")
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
        VStack(alignment: .leading, spacing: 10) {
            Button(rescue.wantsCopy ? "Copy and Look for Files" : "Look for Files") { rescue.start() }.buttonStyle(ActionButton()).disabled(model.isBusy)
            if let other = model.rescues.first(where: { $0.id == model.reading }) { OtherReadingNote(rescue: other) }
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

struct CopyingView: View {
    @ObservedObject var rescue: RescueModel

    var body: some View {
        let p = rescue.progress
        Headline(condition: .busy, title: rescue.stopping ? "Stopping" : p?.retrying == true ? "Trying the difficult places again" : "Copying the \(rescue.noun)",
                 text: "macsmart only reads it. When the copy is done, the search for files starts by itself.")
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 7) {
                Text("**\(p.map(RescueView.percent) ?? 0)%** copied, \(ReportText.size(p?.done ?? 0)) of \(ReportText.size(rescue.size))")
                CellGauge(percent: p.map(RescueView.percent) ?? 0, meaning: "Copied so far")
            }
            TimelineView(.periodic(from: rescue.started, by: 1)) { context in FactGrid(facts: facts(at: context.date), columns: 3) }
            Button("Stop Copying") { rescue.stop() }.controlSize(.large).disabled(rescue.stopping)
        }
        .frame(maxWidth: 620, alignment: .leading)
        Section(title: "You can leave this running") {
            Paragraph("macsmart keeps the Mac from falling asleep. Leave the \(rescue.noun) plugged in, and a laptop’s lid open. If you stop, what was copied is kept, and you can go on later.")
        }
    }

    private func facts(at now: Date) -> [ReportText.Fact] {
        let bad = rescue.progress?.unreadable ?? 0
        return [.init(label: "Running for", value: ReadCheckReport.duration(max(0, now.timeIntervalSince(rescue.started)).rounded(.down))),
                .init(label: "Time left", value: rescue.timeLeft(at: now).map { "About \(ReadCheckReport.duration($0))" } ?? (rescue.progress?.retrying == true ? "Hard to say" : "Working it out")),
                .init(label: "Unreadable", value: bad == 0 ? "Nothing so far" : ReportText.size(bad))]
    }
}

struct PausedView: View {
    /// Other rescues matter here too.
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rescue: RescueModel
    let why: Copier.Ending

    var body: some View {
        let map = rescue.map, area = why == .gone ? RescueText.keepsDroppingOut(map, noun: rescue.noun, tryingAgain: rescue.tryingAgain) : nil, done = map.map { $0.size == 0 ? 0 : min(99, Int($0.done.total * 100 / $0.size)) } ?? 0
        Headline(condition: .unread, symbol: why == .stopped ? "pause.circle" : "exclamationmark.triangle.fill", title: area?.title ?? title, text: area?.text ?? text)
        if let trouble = rescue.trouble { TroubleNote(trouble: trouble) }
        if rescue.mayHaveChanged {
            let how = rescue.candidate == nil ? " To go on, connect it and unmount it in Disk Utility." : ""
            TroubleNote(trouble: .init(title: "macOS may have changed the \(rescue.noun)", text: RescueText.mayHaveChanged + how))
        }
        VStack(alignment: .leading, spacing: 7) {
            Text("**\(done)%** copied, \(ReportText.size(map?.done.total ?? 0)) of \(ReportText.size(rescue.size))")
            CellGauge(percent: done, meaning: "Copied so far")
        }
        .frame(maxWidth: 620, alignment: .leading)
        if let area {
            Button("Work With What We Have") { rescue.showFiles() }.buttonStyle(ActionButton())
            Section(title: "Want to try for more?") {
                Paragraph(area.next)
                if let c = rescue.candidate, c.isCertain { Button("Go On Copying") { rescue.goOn(with: c.drive) }.controlSize(.large).padding(.top, 4) }
            }
        }
        if let c = rescue.candidate, !c.isCertain {
            Section(title: rescue.wasAway || why != .gone ? "Is this the same \(rescue.noun)?" : "Is it back already?") {
                Paragraph("\(c.drive.title), \(c.drive.size), is connected. It has no serial number, so macsmart can’t tell whether it’s the same one.")
                if area == nil {
                    Button("It’s the Same, Go On") { rescue.goOn(with: c.drive) }.buttonStyle(ActionButton()).padding(.top, 4)
                } else {
                    Button("It’s the Same, Go On") { rescue.goOn(with: c.drive) }.controlSize(.large).padding(.top, 4)
                }
            }
        } else if let c = rescue.candidate, area == nil {
            Button("Go On Copying") { rescue.goOn(with: c.drive) }.buttonStyle(ActionButton())
        }
        if area == nil {
            Section(title: "Don’t want to wait?") {
                Paragraph("macsmart can look for files in the part that was copied. You can go on copying afterwards.")
                Button("Work With What We Have") { rescue.showFiles() }.controlSize(.large).padding(.top, 4)
            }
        }
    }

    private var title: String {
        switch why {
        case .gone: "The \(rescue.noun) stopped responding"
        case .noSpace: "The disk with the copy is full"
        case .tooLarge: "That disk can’t hold such a big file"
        case .writeFailed: "The copy can’t be written"
        case .stopped, .finished: "The copy isn’t finished"
        }
    }

    private var text: String {
        switch why {
        case .gone where rescue.isSetAside: "There is a newer rescue of this \(rescue.noun), so this one doesn’t go on by itself. What was copied is kept."
        case .gone where rescue.mayHaveChanged: "What was copied is kept."
        case .gone: "Unplug it, wait ten seconds and plug it back in. macsmart goes on where it stopped."
        case .noSpace: "What was copied is kept. Make some room, then go on."
        case .tooLarge: "Disks formatted as FAT32 stop at 4 GB. Close this rescue and start again with a copy in another place."
        case .writeFailed: "What was copied is kept. Look whether the disk with the copy is still connected."
        case .stopped, .finished: "What was copied is kept, and macsmart can go on where it stopped."
        }
    }
}
