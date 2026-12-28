import AppCore
import MacSmartDevices
import SwiftUI

/// One page: there isn't enough for tabs.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var problem: String?
    @State private var confirmingClear = false
    /// Where to go without the old reports, once the user agrees.
    @State private var leaving: Destination?
    @State private var choice = Names.automatic
    @State private var names: (text: String, isProblem: Bool) = ("", false)

    @State private var copies: [RescueCopy] = []
    /// To be thrown away, if the user agrees.
    @State private var unwanted: RescueCopy?
    @State private var announces = true
    @State private var notificationsAllowed = true

    private struct Destination { var folder: URL? }
    private enum Names: Hashable { case automatic, file, off }

    var body: some View {
        Form {
            SwiftUI.Section {
                LabeledContent {
                    HStack {
                        if model.preferences.reportsFolder != nil { Button("Use Default") { move(to: nil) } }
                        Button("Choose…") { chooseFolder() }
                    }
                    .disabled(model.job != nil)
                } label: {
                    Text("Kept in")
                    Text((model.store.directory.path as NSString).abbreviatingWithTildeInPath).textSelection(.enabled)
                }
                LabeledContent {
                    HStack {
                        Button("Show in Finder") { NSWorkspace.shared.open(model.store.directory) }.disabled(!folderExists)
                        Button("Clear…") { confirmingClear = true }.disabled(isEmpty || model.job != nil)
                    }
                } label: {
                    Text("History")
                    Text(history)
                }
                if !model.reportsAreReachable {
                    Text("This folder isn’t there now. If it’s on another drive, connect it and open macsmart again. Until then, new reports can’t be saved.")
                        .font(.system(size: 12)).foregroundStyle(Theme.failing).fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text("Saved reports") } footer: {
                note("Reports hold serial numbers. macsmart doesn’t send them anywhere, but a folder that is shared or synced does.")
            }
            if !copies.isEmpty {
                SwiftUI.Section {
                    ForEach(copies) { c in
                        LabeledContent {
                            HStack {
                                Button("Open") { open(c) }
                                Menu {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([c.url]) }
                                    Button("Move to Trash…") { unwanted = c }.disabled(model.openRescue(from: c.url) != nil)
                                } label: { Image(systemName: "ellipsis").accessibilityLabel("More for this copy") }
                                .menuIndicator(.hidden).fixedSize()
                            }
                        } label: {
                            Text(c.map.device.name)
                            Text("\(ReportText.size(c.used)), \(c.map.isComplete ? "finished" : "\(c.percent)% done"), \(c.changed.formatted(date: .abbreviated, time: .omitted))")
                        }
                    }
                } header: { Text("Copies from rescues") } footer: {
                    note("With a copy, you can look for files again without the card or drive.")
                }
            }
            SwiftUI.Section {
                Picker("Take them from", selection: $choice) {
                    Text("smartmontools, if installed").tag(Names.automatic)
                    Text("A drivedb.h file of your own").tag(Names.file)
                    Text("Generic names only").tag(Names.off)
                }
                if choice == .file {
                    LabeledContent("File") { Button("Choose…") { chooseDatabase() } }
                }
                Text(names.text).font(.system(size: 12)).foregroundStyle(names.isProblem ? Theme.failing : Theme.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } header: { Text("Attribute names") } footer: {
                note("The next read uses this. The verdict doesn’t depend on it, apart from a few SSDs that reuse a number.")
            }
            SwiftUI.Section {
                Toggle("Tell me when a check, self-test or rescue is over", isOn: $announces)
                if announces && !notificationsAllowed {
                    LabeledContent {
                        Button("Open System Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                        }
                    } label: { Text("macOS doesn’t let macsmart show notifications.").font(.system(size: 12)).foregroundStyle(Theme.failing) }
                }
            } header: { Text("Notifications") } footer: {
                if !announces || notificationsAllowed { note("Only while you’re in another app.") }
            }
            SwiftUI.Section {
                LabeledContent {
                    HStack {
                        switch model.helper {
                        case .ready: Button("Turn Off") { turnOff() }.disabled(model.isBusy)
                        case .needsApproval: Button("Open System Settings") { model.openApprovalSettings() }
                        case .notInstalled: EmptyView()
                        }
                    }
                } label: {
                    Text("Reads drives as root, when you ask")
                    Text(helperState)
                }
            } header: { Text("Helper") } footer: {
                note(model.helper == .ready ? "Turn it off before you delete macsmart." : "macsmart sets it up when you next read or check something.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: load)
        .task { await askMacOS() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await askMacOS() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in copies = model.copies.all() }
        .onChange(of: announces) { if $0 != model.preferences.announces { model.setAnnounces($0) } }
        .opensMainWindow(model)
        .onChange(of: choice) { new in choose(new) }
        .confirmationDialog("Clear the history?", isPresented: $confirmingClear) {
            Button("Move to Trash", role: .destructive) { attempt { try model.clearHistory() } }
        } message: {
            Text("\(history) will go to the Trash. macsmart won’t know these drives any more until it reads them again.")
        }
        .confirmationDialog("Move this copy to the Trash?", isPresented: Binding(get: { unwanted != nil }, set: { if !$0 { unwanted = nil } }), presenting: unwanted) { c in
            Button("Move to Trash", role: .destructive) {
                attempt { try model.copies.discard(c.url) }
                copies = model.copies.all()
            }
        } message: { c in
            Text("It holds what was read from \(c.map.device.name). Files that you saved from it stay where they are.")
        }
        .confirmationDialog("Go on without your old reports?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                            presenting: leaving) { to in
            Button("Start a New History") { move(to: to.folder, leavingTheOldOnes: true) }
        } message: { _ in
            Text("Their folder isn’t there now, so they can’t be moved. They stay where they are, and macsmart won’t look there any more.")
        }
        .alert("That didn’t work", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).foregroundStyle(Theme.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
    }

    private var isEmpty: Bool { model.saved.isEmpty && model.savedChecks == 0 }
    private var folderExists: Bool { FileManager.default.fileExists(atPath: model.store.directory.path) }
    private var history: String {
        let r = model.saved.count, c = model.savedChecks
        if isEmpty { return "Nothing yet" }
        return [r > 0 ? "\(r) report\(r == 1 ? "" : "s")" : nil, c > 0 ? "\(c) check\(c == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: " and ")
    }
    private var helperState: String {
        switch model.helper {
        case .ready: "On"
        case .needsApproval: "Waiting for your approval"
        case .notInstalled: "Off"
        }
    }

    private func attempt(_ what: () throws -> Void) {
        do { try what() } catch { problem = error.localizedDescription }
    }

    private func move(to folder: URL?, leavingTheOldOnes: Bool = false) {
        guard model.reportsAreReachable || leavingTheOldOnes else { return leaving = Destination(folder: folder) }
        let old = model.store.directory
        attempt {
            let left = try model.moveReports(to: folder, leavingTheOldOnes: leavingTheOldOnes)
            if !left.isEmpty { problem = "Your reports were moved, but \(left.count) old cop\(left.count == 1 ? "y" : "ies") couldn’t be deleted from \(old.path)." }
        }
    }

    private func turnOff() {
        Task { do { try await model.removeHelper() } catch { problem = error.localizedDescription } }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "macsmart makes a folder of its own in the one you choose, and moves your reports there."
        panel.prompt = "Move Here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        move(to: Preferences.folder(in: url))
    }

    // MARK: The database

    private func askMacOS() async {
        if Bundle.main.bundleIdentifier != nil { notificationsAllowed = await Announcer.allowed() }
    }

    private func open(_ c: RescueCopy) {
        model.openMainWindow?()
        model.rescue(from: c.url)
    }

    private func load() {
        copies = model.copies.all()
        switch model.preferences.names {
        case .automatic: choice = .automatic
        case .file: choice = .file
        case .off: choice = .off
        }
        names = model.preferences.describeNames()
        announces = model.preferences.announces
    }

    private func choose(_ new: Names) {
        switch new {
        case .automatic: model.preferences.names = .automatic
        case .off: model.preferences.names = .off
        case .file:
            if case .file = model.preferences.names { break }
            return chooseDatabase()
        }
        names = model.preferences.describeNames()
    }

    private func chooseDatabase() {
        let panel = NSOpenPanel()
        panel.message = "Choose a drivedb.h file, in smartmontools’ format."
        if panel.runModal() == .OK, let url = panel.url { model.preferences.names = .file(url.path) }
        load()                                           // back to what it was, if nothing was chosen
    }
}
