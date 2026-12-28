// What was found: pictures or a list, and saving them.

import AppCore
import MacSmartCore
import MacSmartRescue
import QuickLook
import SwiftUI
// Holds quickLookPreview. SwiftPM 6.1, which CI has, doesn't find it by itself.
import _QuickLook_SwiftUI

/// Before going on with a device that may be another one, or may have changed. On every page that can go on.
struct AsksWhetherSame: ViewModifier {
    @ObservedObject var rescue: RescueModel

    func body(content: Content) -> some View {
        content
            .confirmationDialog(isUnsure ? "Is this the same \(rescue.noun)?" : "Go on, although the \(rescue.noun) may have changed?", isPresented: $rescue.asksWhetherSame) {
                Button(isUnsure ? "It’s the Same, Go On" : "Go On") { rescue.itIsTheSame() }
            } message: {
                Text(question)
            }
    }

    private var isUnsure: Bool { rescue.candidate?.isCertain != true }
    private var question: String {
        var parts: [String] = []
        if isUnsure {
            let what = rescue.candidate.map { "\($0.drive.title), \($0.drive.size), is connected. It" } ?? "It"
            parts.append(what + " has no serial number, so macsmart can’t tell. If it’s another one, its data would get mixed in with this.")
        }
        if rescue.mayHaveChanged { parts.append(RescueText.mayHaveChanged) }
        return parts.joined(separator: " ")
    }
}

struct GalleryView: View {
    @ObservedObject var rescue: RescueModel

    var body: some View {
        VStack(spacing: 0) {
            // Gets the height it needs before the pictures get theirs. A fixed size would do that too, but then
            // the window's smallest height is that of these texts at their narrowest.
            Notices(rescue: rescue).layoutPriority(1)
            GalleryBar(rescue: rescue)
            Divider()
            files.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            SaveBar(rescue: rescue)
        }
        .quickLookPreview($rescue.looking)
        .modifier(AsksWhetherSame(rescue: rescue))
    }

    @ViewBuilder private var files: some View {
        if rescue.showsFolders, let f = rescue.folders { FoldersView(rescue: rescue, folders: f) } else if rescue.visible.isEmpty { empty } else if rescue.asList[rescue.tab] == true { FileTable(rescue: rescue).id(rescue.generation) } else { FileGrid(rescue: rescue).id(rescue.generation) }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            if rescue.isSearching {
                ProgressView().controlSize(.small)
                Text(rescue.items.isEmpty ? "Files show up here as they are found" : "No \(RescueText.tab(rescue.tab).lowercased()) so far").foregroundStyle(Theme.secondary)
            } else if rescue.items.isEmpty, let s = rescue.situation {
                let t = RescueText.nothing(s)
                Text(t.title).font(.system(size: 21, weight: .semibold))
                Text(t.text).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
            } else {
                Text(rescue.shown == .all ? "No \(RescueText.tab(rescue.tab).lowercased()) were found" : "Nothing here matches the filter").foregroundStyle(Theme.secondary)
                if rescue.shown != .all { Button("Show Everything") { rescue.shown = .all } }
                if rescue.shown == .all, rescue.hiddenClips > 0 { Text("Low-resolution copies are hidden. The Show menu brings them in.").foregroundStyle(Theme.secondary) }
            }
        }
        .padding(40)
    }
}

/// What to know before believing that this is all of it.
private struct Notices: View {
    @ObservedObject var rescue: RescueModel
    @State private var isShort = true

    var body: some View {
        let list = rescue.situation.map(RescueText.notices) ?? []
        VStack(alignment: .leading, spacing: 12) {
            if let trouble = rescue.trouble { TroubleNote(trouble: trouble) }
            if let saved = rescue.saved { SavedNote(rescue: rescue, saved: saved) }
            // The gallery is what people came for, so the first note is enough until they want more.
            ForEach(isShort ? Array(list.prefix(1)) : list) { row($0) }
            if list.count > 1 {
                Button(isShort ? "\(list.count - 1) more thing\(list.count == 2 ? "" : "s") to know" : "Show less") { isShort.toggle() }.buttonStyle(LinkButton())
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, list.isEmpty && rescue.saved == nil && rescue.trouble == nil ? 0 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ n: RescueNotice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: n.isWarning ? "exclamationmark.triangle.fill" : "info.circle").foregroundStyle(n.isWarning ? Theme.watch : Theme.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(n.title).fontWeight(.semibold)
                Text(n.text).lineSpacing(2)
            }
            .frame(maxWidth: 600, alignment: .leading)
            Spacer(minLength: 12)
            button(n.action)
        }
    }

    @ViewBuilder private func button(_ a: RescueNotice.Action?) -> some View {
        switch a {
        case .searchAll: Button("Search All of It") { rescue.searchEverything() }.disabled(rescue.isSearching || rescue.saving != nil || rescue.isLost)
        case .makeCopy: Button("Make a Copy…") { chooseCopyPlace() }.disabled(rescue.saving != nil)
        case .goOn: if rescue.candidate != nil { Button("Go On Copying") { rescue.resume() }.disabled(rescue.saving != nil) }
        case .tryAgain: if rescue.candidate != nil { Button("Try Those Places Again") { rescue.resume(tryingAgain: true) }.disabled(rescue.saving != nil) }
        case nil: if rescue.isLost, let c = rescue.candidate { Button(c.isCertain ? "Go On" : "Go On With \(c.drive.title)") { rescue.resume() }.disabled(rescue.saving != nil) }
        }
    }

    private func chooseCopyPlace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        try? FileManager.default.createDirectory(at: rescue.folder, withIntermediateDirectories: true)
        panel.directoryURL = rescue.folder
        panel.message = "Choose a folder for the copy. It needs up to \(ReportText.size(rescue.size)). What was read already isn’t read again."
        panel.prompt = "Make Copy"
        if panel.runModal() == .OK, let url = panel.url { rescue.makeCopy(in: url) }
    }
}

private struct SavedNote: View {
    @ObservedObject var rescue: RescueModel
    let saved: RescueModel.Saved

    var body: some View {
        let r = saved.result, failed = r.failed.count
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: r.ended == nil && failed == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(r.ended == nil && failed == 0 ? Theme.healthy : Theme.watch).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Saved \(RescueText.files(r.saved.count)) in “\(saved.folder.lastPathComponent)”").fontWeight(.semibold)
                if saved.bad > 0 { Text("\(saved.bad.formatted()) damaged or incomplete one\(saved.bad == 1 ? " is" : "s are") in the folder “Damaged”.") }
                if let e = r.ended, e.problem != .stopped { Text("It ended early: \(e.problem.description).") }
                if !saved.leftOut.isEmpty { Text(saved.leftOut).textSelection(.enabled) }
                if failed > 0 {
                    Text("\(RescueText.files(failed)) couldn’t be saved. " + r.failed.prefix(3).map { "“\($0.name)”: \($0.problem.description)." }.joined(separator: " ")).textSelection(.enabled)
                }
            }
            .frame(maxWidth: 600, alignment: .leading)
            Spacer(minLength: 12)
            if !saved.left.isEmpty { Button("Save the Rest") { rescue.save(saved.left, to: saved.folder, leftOut: saved.leftOut) }.disabled(rescue.isSearching || rescue.isLost) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(r.saved.isEmpty ? [saved.folder] : r.saved.prefix(1).map(\.url)) }
            Button { rescue.dismissSaved() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(Theme.secondary).accessibilityLabel("Dismiss")
        }
    }
}

/// Kinds, filter and layout.
private struct GalleryBar: View {
    @ObservedObject var rescue: RescueModel

    private struct HiddenToggle: View {
        @ObservedObject var folders: LinuxFolders
        var body: some View { Toggle("Show Hidden Files", isOn: $folders.showsHidden).toggleStyle(.checkbox).fixedSize() }
    }

    @ViewBuilder private var choices: some View {
        Menu {
            Picker("Show", selection: $rescue.shown) { ForEach(RescueModel.Shown.allCases, id: \.self) { Text(RescueText.shown($0)).tag($0) } }.pickerStyle(.inline).labelsHidden()
            if rescue.hasLowResolution { Toggle("Low-Resolution Copies of Clips", isOn: $rescue.lowResolution) }
        } label: { Text(rescue.shown == .all ? "Show" : RescueText.shown(rescue.shown)) }
        .fixedSize()
        Picker("Layout", selection: Binding(get: { rescue.asList[rescue.tab] ?? false }, set: { rescue.asList[rescue.tab] = $0 })) {
            Image(systemName: "square.grid.2x2").accessibilityLabel("Pictures").tag(false)
            Image(systemName: "list.bullet").accessibilityLabel("List").tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    var body: some View {
        HStack(spacing: 12) {
            Picker("Kind", selection: Binding(get: { rescue.showsFolders ? nil : rescue.tab }, set: { $0.map(rescue.choose) ?? rescue.chooseFolders() })) {
                if rescue.folders != nil { Text("Folders").tag(FileKind?.none) }
                ForEach(FileKind.allCases, id: \.self) { k in Text("\(RescueText.tab(k))  \(rescue.count(k).formatted())").tag(FileKind?.some(k)) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer(minLength: 8)
            if rescue.showsFolders, let f = rescue.folders { HiddenToggle(folders: f) } else { choices }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }
}

private struct FileGrid: View {
    @ObservedObject var rescue: RescueModel
    /// Where a selection with Shift starts.
    @State private var anchor: Int?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 14)], spacing: 16) {
                ForEach(rescue.visible) { item in
                    Tile(rescue: rescue, item: item, isSelected: rescue.selected.contains(item.id)) { click(item) }
                }
            }
            .padding(20)
        }
    }

    /// A click adds or removes one: these are for picking many. Shift takes all from the last one to this one.
    private func click(_ item: RescueItem) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.shift), let a = anchor, let from = rescue.visible.firstIndex(where: { $0.id == a }), let to = rescue.visible.firstIndex(where: { $0.id == item.id }) {
            rescue.selected.formUnion(rescue.visible[min(from, to)...max(from, to)].map(\.id))
        } else {
            if rescue.selected.remove(item.id) == nil { rescue.selected.insert(item.id) }
        }
        anchor = item.id
    }
}

private struct Tile: View {
    let rescue: RescueModel
    let item: RescueItem
    let isSelected: Bool
    let click: () -> Void
    @State private var picture: NSImage?

    var body: some View {
        let state = RescueText.state(item)
        Button(action: click) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.freeCell.opacity(0.45))
                    if let picture {
                        Image(nsImage: picture).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 4)).padding(4)
                    } else {
                        Image(systemName: item.kind == .photo ? "photo" : item.kind == .video ? "film" : "doc").font(.system(size: 28)).foregroundStyle(Theme.secondary)
                    }
                }
                .frame(height: 118)
                .overlay(alignment: .bottomTrailing) {
                    if let s = item.seconds {
                        Tile.badge(Tile.length(s)).padding(7)
                    }
                }
                .overlay(alignment: .topLeading) { if item.deleted { Tile.badge("Deleted").padding(7) } }
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square").font(.system(size: 16)).symbolRenderingMode(.palette)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(Theme.secondary), Theme.button)
                        .background(isSelected ? .clear : Theme.ground.opacity(0.85), in: RoundedRectangle(cornerRadius: 3)).padding(7)
                }
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(isSelected ? Theme.action : .clear, lineWidth: 2.5) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 4) {
                        if let symbol = state.symbol { Image(systemName: symbol).foregroundStyle(state.isBad ? Theme.watch : Theme.healthy) }
                        Text(state.word).foregroundStyle(Theme.secondary)
                        Spacer(minLength: 4)
                        Text(ReportText.size(item.size)).foregroundStyle(Theme.secondary).monospacedDigit()
                    }
                    .font(.system(size: 11)).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The two clicks before it cancel each other out.
        .simultaneousGesture(TapGesture(count: 2).onEnded { rescue.open(item) })
        .contextMenu { Button("Quick Look") { rescue.open(item) } }
        .help(help(state.meaning))
        .accessibilityLabel("\(item.name), \(state.word)\(item.deleted ? ", deleted" : "")")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: "Quick Look") { rescue.open(item) }
        .task { if picture == nil { picture = await rescue.picture(of: item) } }
    }

    private static func badge(_ s: String) -> some View {
        Text(s).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 2).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
    }

    private func help(_ meaning: String) -> String {
        [item.folder.isEmpty ? nil : item.folder.joined(separator: "/"), item.date.map { $0.formatted(date: .abbreviated, time: .shortened) }, meaning].compactMap { $0 }.joined(separator: "\n")
    }

    static func length(_ s: Double) -> String {
        let n = Int(s.rounded())
        return n < 3600 ? String(format: "%d:%02d", n / 60, n % 60) : String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }
}

private struct FileTable: View {
    @ObservedObject var rescue: RescueModel
    @State private var order = [KeyPathComparator(\Row.name)]
    @State private var rows: [Row] = []

    /// Everything a column can sort by.
    struct Row: Identifiable {
        let item: RescueItem
        var id: Int { item.id }
        var name: String { item.name }
        let folder: String
        var date: Date { item.date ?? .distantPast }
        var size: UInt64 { item.size }
        var state: String { RescueText.state(item).word }
        init(_ i: RescueItem) { item = i; folder = i.folder.joined(separator: "/") }
    }

    var body: some View {
        Table(rows, selection: $rescue.selected, sortOrder: $order) {
            TableColumn("Name", value: \.name) { r in Text(r.name).lineLimit(1).truncationMode(.middle) }.width(min: 120, ideal: 220)
            TableColumn("Folder", value: \.folder) { r in Text(r.item.unnamed ? "Found by its contents" : r.folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }.width(min: 80, ideal: 170)
            TableColumn("Date", value: \.date) { r in Text(r.item.date.map { $0.formatted(date: .numeric, time: .shortened) } ?? "").monospacedDigit() }.width(min: 90, ideal: 140)
            TableColumn("Size", value: \.size) { r in Text(ReportText.size(r.size)).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing) }.width(min: 60, ideal: 76)
            TableColumn("State", value: \.state) { r in
                let s = RescueText.state(r.item)
                HStack(spacing: 4) {
                    if let symbol = s.symbol { Image(systemName: symbol).foregroundStyle(s.isBad ? Theme.watch : Theme.healthy) }
                    Text(s.word + (r.item.deleted ? ", deleted" : ""))
                }
                .help(s.meaning)
            }
            .width(min: 90, ideal: 140)
        }
        .contextMenu(forSelectionType: Int.self) { ids in
            if ids.count == 1 { Button("Quick Look") { look(ids) } }
        } primaryAction: { look($0) }
        .scrollContentBackground(.hidden)
        .onAppear { sort() }
        .onChange(of: order) { _ in sort() }
        .onReceive(rescue.$visible) { sort($0) }
    }

    private func sort(_ items: [RescueItem]? = nil) { rows = (items ?? rescue.visible).map(Row.init).sorted(using: order) }
    private func look(_ ids: Set<Int>) { if let i = rescue.visible.first(where: { ids.contains($0.id) }) { rescue.open(i) } }
}

/// What goes on, what is selected, and the buttons that people came for.
private struct SaveBar: View {
    @ObservedObject var rescue: RescueModel
    /// Chosen, but there may not be room for them.
    @State private var tight: Tight?

    private struct Tight { let items: [RescueItem], folder: URL, needed: UInt64, free: UInt64, leftOut: String }

    var body: some View {
        HStack(spacing: 12) {
            if let s = rescue.saving {
                ProgressView(value: s.total == 0 ? 1 : min(1, Double(s.bytes) / Double(s.total))).frame(width: 160)
                Text(s.stopping ? "Stopping" : "Saving \(min(s.done + 1, s.count).formatted()) of \(s.count.formatted())").monospacedDigit()
                Spacer()
                Button("Stop Saving") { rescue.stop() }.disabled(s.stopping)
            } else if let stage = rescue.stage {
                ProgressView(value: fraction(stage)).frame(width: 160)
                Text(rescue.stopping ? "Stopping" : words(stage)).foregroundStyle(Theme.secondary).monospacedDigit()
                Spacer()
                Button("Stop Searching") { rescue.stop() }.disabled(rescue.stopping)
            } else if let n = rescue.collecting {
                ProgressView().controlSize(.small)
                Text(n == 0 ? "Looking through the folders" : "Looking through the folders, \(RescueText.files(n)) so far").foregroundStyle(Theme.secondary).monospacedDigit()
                Spacer()
                Button("Stop") { rescue.stop() }
            } else if rescue.showsFolders, let f = rescue.folders {
                FolderButtons(rescue: rescue, folders: f) { save($0.items, leftOut: RescueText.leftOut($0) ?? "") }
            } else {
                let some = rescue.selection, all = rescue.all
                Text(some.isEmpty ? "Click the ones you want" : "\(some.count.formatted()) selected, \(size(some))").foregroundStyle(Theme.secondary).monospacedDigit()
                if !rescue.visible.isEmpty {
                    Button(some.count == rescue.visible.count ? "Select None" : "Select All") {
                        rescue.selected = some.count == rescue.visible.count ? [] : Set(rescue.visible.map(\.id))
                    }
                    .buttonStyle(LinkButton())
                    .keyboardShortcut("a")
                }
                Spacer()
                if rescue.opening != nil { ProgressView().controlSize(.small) }
                Button("Save All \(all.count.formatted())…") { save(all) }.modifier(Main(isOn: some.isEmpty)).disabled(all.isEmpty || rescue.isLost)
                    .help("All photos, videos and other files, \(size(all))")
                if !some.isEmpty { Button("Save Selected…") { save(some) }.modifier(Main(isOn: true)).disabled(rescue.isLost) }
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .frame(height: 58)
        .confirmationDialog("There may not be enough room", isPresented: Binding(get: { tight != nil }, set: { if !$0 { tight = nil } }), presenting: tight) { t in
            Button("Save Anyway") { rescue.save(t.items, to: t.folder, leftOut: t.leftOut) }
            Button("Choose Another Folder…") { save(t.items, leftOut: t.leftOut) }
        } message: { t in
            Text("The files need \(ReportText.size(t.needed)), and the disk with “\(t.folder.lastPathComponent)” has \(ReportText.size(t.free)) free. macsmart would stop when it’s full.")
        }
    }

    /// For what is selected in a Linux folder, or all of it.
    private struct FolderButtons: View {
        @ObservedObject var rescue: RescueModel
        @ObservedObject var folders: LinuxFolders
        let save: (Rescue.Collected) -> Void

        var body: some View {
            let some = folders.selection, n = folders.shown.count
            Text(folders.isLoading ? "" : some.isEmpty ? "\(n.formatted()) item\(n == 1 ? "" : "s")\(folders.hidden > 0 ? ", \(folders.hidden.formatted()) hidden" : "")" : "\(some.count.formatted()) selected")
                .foregroundStyle(Theme.secondary).monospacedDigit()
            Spacer()
            if rescue.opening != nil { ProgressView().controlSize(.small) }
            Button("Save All of “\(short(folders.title))”…") { collect([folders.folder]) }.modifier(Main(isOn: some.isEmpty)).disabled(folders.isLoading || rescue.isLost)
                .help("This folder with everything in it, hidden files too")
            if !some.isEmpty { Button("Save Selected…") { collect(some) }.modifier(Main(isOn: true)).disabled(rescue.isLost) }
        }
        private func short(_ s: String) -> String { let c = Rescue.clean(s); return c.count > 24 ? c.prefix(22) + "…" : c }
        private func collect(_ e: [LinuxVolume.Entry]) { Task { if let all = await rescue.collect(e) { save(all) } } }
    }

    /// The button that Command-S presses.
    private struct Main: ViewModifier {
        let isOn: Bool
        func body(content: Content) -> some View {
            if isOn { content.buttonStyle(.borderedProminent).keyboardShortcut("s") } else { content }
        }
    }

    private func size(_ i: [RescueItem]) -> String { ReportText.size(i.reduce(0) { $0 + $1.size }) }

    private func words(_ s: Rescue.Stage) -> String {
        switch s {
        case .looking: "Looking for files"
        case .checking(let done, let all): "Checking \(min(done + 1, all).formatted()) of \(all.formatted())"
        case .content(let f): "Searching all of it, \(Int(f * 100))%"
        }
    }
    private func fraction(_ s: Rescue.Stage) -> Double? {
        switch s {
        case .looking: nil
        case .checking(let done, let all): all == 0 ? nil : min(1, Double(done) / Double(all))
        case .content(let f): min(1, max(0, f))
        }
    }

    private func save(_ items: [RescueItem], leftOut: String = "") {
        let needed = items.reduce(0) { $0 + $1.size }, panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.message = "Choose a folder for \(RescueText.files(items.count)), \(ReportText.size(needed)). Files that are there already aren’t replaced."
        panel.prompt = "Save Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        if let free = RescueCopies.free(at: folder), free < needed + 200_000_000 { tight = Tight(items: items, folder: folder, needed: needed, free: free, leftOut: leftOut) } else { rescue.save(items, to: folder, leftOut: leftOut) }
    }
}
