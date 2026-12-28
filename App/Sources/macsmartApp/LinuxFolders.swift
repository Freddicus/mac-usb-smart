// The folders of a Linux file system, read as they are opened. Such a card can hold a million files, so nothing
// is listed before somebody asks for it.

import AppCore
import MacSmartCore
import MacSmartRescue
import SwiftUI

extension LinuxVolume.Entry {
    /// To sort by.
    var when: Date { modified ?? .distantPast }
    var opens: Bool { kind == .folder && !isEncrypted && !isDamaged }
}

@MainActor final class LinuxFolders: ObservableObject {
    typealias Entry = LinuxVolume.Entry

    let volumes: [LinuxVolume]
    @Published private(set) var number = 0
    /// From the top to the folder that is shown. Empty: the top itself.
    @Published private(set) var path: [Entry] = []
    /// What to see of the folder, in the order to see it.
    @Published private(set) var shown: [Entry] = []
    @Published private(set) var hidden = 0
    /// Not all of the folder could be read.
    @Published private(set) var isCut = false
    @Published private(set) var isLoading = true
    @Published var selected: Set<UInt64> = []
    @Published var showsHidden = false { didSet { if showsHidden != oldValue { arrange() } } }
    @Published var order = [KeyPathComparator(\Entry.name, comparator: .localizedStandard)] { didSet { arrange() } }

    private var all: [Entry] = []
    private var flag = Flag()
    /// Another folder was opened, or another order chosen, while the last one was still on its way.
    private var turn = 0
    private let work = DispatchQueue(label: "macsmart.folders", qos: .userInitiated)

    init(_ volumes: [LinuxVolume]) {
        self.volumes = volumes
        goHome()
    }

    var volume: LinuxVolume { volumes[number] }
    var folder: Entry { path.last ?? LinuxVolume.root }
    var selection: [Entry] { shown.filter { selected.contains($0.id) } }
    var isTop: Bool { path.isEmpty }

    static func name(_ v: LinuxVolume, _ i: Int) -> String { v.label.map(Rescue.clean) ?? (i == 0 ? "Linux" : "Linux \(i + 1)") }
    var title: String { path.last?.name ?? LinuxFolders.name(volume, number) }

    func choose(_ n: Int) {
        guard volumes.indices.contains(n), n != number else { return }
        number = n
        goHome()
    }
    func open(_ e: Entry) { if e.opens { show(path + [e]) } }
    func up() { if !path.isEmpty { show(path.dropLast()) } }
    /// How many folders of the path to keep.
    func go(to depth: Int) { if depth < path.count { show(Array(path.prefix(max(0, depth)))) } }
    /// The device is back, so what couldn't be read may work now.
    func again() { show(path) }
    func close() { flag.set(); turn += 1 }

    private func goHome() {
        let volume = volume
        load { _ in volume.home() }
    }
    private func show(_ p: [Entry]) { load { _ in p } }

    private func load(_ place: @escaping (Flag) -> [Entry]) {
        flag.set()
        flag = Flag()
        turn += 1
        isLoading = true
        let flag = flag, now = turn, volume = volume, order = order, dots = showsHidden
        work.async {
            guard !flag.isSet else { return }
            let path = place(flag), list = volume.list(path.last ?? LinuxVolume.root, cancelled: { flag.isSet })
            let shown = LinuxFolders.arranged(list.entries, order, dots)
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard now == self.turn else { return }
                self.path = path
                self.all = list.entries
                self.isCut = list.isCut
                self.isLoading = false
                self.selected = []
                self.take(shown)
                // The order may have been changed meanwhile.
                if self.order != order || self.showsHidden != dots { self.arrange() }
            } }
        }
    }

    private func take(_ list: [Entry]) {
        shown = list
        hidden = all.count - list.count
        // What can't be seen must not be saved by surprise.
        if !selected.isEmpty { selected.formIntersection(list.map(\.id)) }
    }

    /// A folder can hold 100,000 files, and the window mustn't wait for them to be sorted.
    private func arrange() {
        guard !isLoading else { return }
        let now = turn, all = all, order = order, dots = showsHidden
        work.async {
            let list = LinuxFolders.arranged(all, order, dots)
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard now == self.turn, !self.isLoading, self.order == order, self.showsHidden == dots else { return }
                self.take(list)
            } }
        }
    }

    /// Folders first, whatever the order.
    nonisolated static func arranged(_ all: [Entry], _ order: [KeyPathComparator<Entry>], _ dots: Bool) -> [Entry] {
        let list = (dots ? all : all.filter { !$0.isHidden }).sorted(using: order)
        return list.filter { $0.kind == .folder } + list.filter { $0.kind != .folder }
    }
}

// MARK: - On screen

struct FoldersView: View {
    @ObservedObject var rescue: RescueModel
    @ObservedObject var folders: LinuxFolders

    var body: some View {
        VStack(spacing: 0) {
            PathBar(folders: folders)
            Divider()
            list
        }
    }

    @ViewBuilder private var list: some View {
        if folders.isLoading, folders.shown.isEmpty {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if folders.shown.isEmpty {
            VStack(spacing: 8) {
                Text(folders.isCut ? "This folder can’t be read" : folders.hidden > 0 ? "Everything in this folder is hidden" : "This folder is empty").foregroundStyle(Theme.secondary)
                if folders.hidden > 0 { Button("Show Hidden Files") { folders.showsHidden = true } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            if folders.isCut {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.watch).accessibilityHidden(true)
                    Text("Part of this folder can’t be read, so something in it may be missing.")
                    Spacer()
                }
                .padding(.horizontal, 20).padding(.vertical, 8)
            }
            EntryTable(folders: folders, look: rescue.open)
        }
    }
}

private struct PathBar: View {
    @ObservedObject var folders: LinuxFolders

    var body: some View {
        HStack(spacing: 10) {
            Button { folders.up() } label: { Image(systemName: "chevron.up") }
                .help("Go to the folder above").accessibilityLabel("Folder Above")
                .keyboardShortcut(.upArrow, modifiers: .command).disabled(folders.isTop)
            if folders.volumes.count > 1 {
                Picker("Volume", selection: Binding(get: { folders.number }, set: { folders.choose($0) })) {
                    ForEach(folders.volumes.indices, id: \.self) { Text(LinuxFolders.name(folders.volumes[$0], $0)).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        step(LinuxFolders.name(folders.volume, folders.number), depth: 0)
                        ForEach(Array(folders.path.enumerated()), id: \.offset) { i, e in
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                            step(Rescue.clean(e.name), depth: i + 1)
                        }
                    }
                }
                .onChange(of: folders.path) { p in reader.scrollTo(p.count, anchor: .trailing) }
            }
            if folders.isLoading { ProgressView().controlSize(.small) }
            Toggle("Show Hidden Files", isOn: $folders.showsHidden).toggleStyle(.checkbox).fixedSize()
        }
        .padding(.horizontal, 20)
        .frame(height: 42)
    }

    @ViewBuilder private func step(_ name: String, depth: Int) -> some View {
        if depth == folders.path.count { Text(name).fontWeight(.semibold).id(depth) } else {
            Button(name) { folders.go(to: depth) }.buttonStyle(LinkButton()).id(depth)
        }
    }
}

private struct EntryTable: View {
    @ObservedObject var folders: LinuxFolders
    let look: (LinuxVolume.Entry) -> Void

    var body: some View {
        Table(folders.shown, selection: $folders.selected, sortOrder: $folders.order) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { e in EntryName(entry: e) }.width(min: 140, ideal: 260)
            TableColumn("Date", value: \.when) { e in Text(e.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "").monospacedDigit() }.width(min: 140, ideal: 160)
            TableColumn("Size", value: \.size) { e in
                Text(e.kind == .file && !e.isDamaged ? ReportText.size(e.size) : "").monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: UInt64.self) { ids in
            if let e = one(ids) {
                if e.opens { Button("Open") { folders.open(e) } }
                if e.kind == .file, !e.isEncrypted, !e.isDamaged { Button("Quick Look") { look(e) } }
            }
        } primaryAction: { ids in
            guard let e = one(ids) else { return }
            if e.opens { folders.open(e) } else if e.kind == .file, !e.isEncrypted, !e.isDamaged { look(e) }
        }
        .scrollContentBackground(.hidden)
    }

    private func one(_ ids: Set<UInt64>) -> LinuxVolume.Entry? { ids.count == 1 ? folders.shown.first { ids.contains($0.id) } : nil }
}

private struct EntryName: View {
    let entry: LinuxVolume.Entry

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(entry.kind == .folder ? AnyShapeStyle(Theme.action) : AnyShapeStyle(.secondary)).frame(width: 18).accessibilityHidden(true)
            Text(Rescue.clean(entry.name)).lineLimit(1).truncationMode(.middle)
            if let more { Text(more).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
        }
        .opacity(entry.isHidden ? 0.65 : 1)
        .help(entry.kind == .link ? "A link only points to another file. It isn’t saved." : "")
    }

    private var symbol: String {
        if entry.isDamaged { return "questionmark.square.dashed" }
        if entry.isEncrypted { return "lock" }
        switch entry.kind {
        case .folder: return "folder.fill"
        case .link: return "arrow.turn.up.right"
        case .other: return "gearshape"
        case .file:
            switch entry.fileKind {
            case .photo: return "photo"
            case .video: return "film"
            case .other: return "doc"
            }
        }
    }
    private var more: String? {
        if entry.isDamaged { return "can’t be read" }
        if entry.isEncrypted { return "encrypted" }
        switch entry.kind {
        case .link: return entry.target.map { "→ " + $0.split(separator: "/", omittingEmptySubsequences: false).map { $0.isEmpty || $0.allSatisfy { $0 == "." } ? String($0) : Rescue.clean(String($0)) }.joined(separator: "/") } ?? "link"
        case .other: return "a device or socket"
        case .file, .folder: return nil
        }
    }
}
