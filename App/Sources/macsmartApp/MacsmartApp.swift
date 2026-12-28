import AppCore
import AppKit
import MacSmartCore
import SwiftUI

/// `macsmartApp --install-helper` and `--remove-helper` do just that and quit, for package managers
/// and for uninstalling. Without them, the window opens and installs the helper at the first read.
@main enum Main {
    static func main() {
        guard let option = CommandLine.arguments.dropFirst().first(where: { $0 == "--install-helper" || $0 == "--remove-helper" }) else {
            return MacsmartApp.main()
        }
        Task { @MainActor in
            let client = HelperClient()
            do {
                if option == "--install-helper" { try await client.install() } else { try await client.remove() }
                print("helper: \(client.state)")
                exit(0)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }
        dispatchMain()
    }
}

struct MacsmartApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model: AppModel

    init() {
        let model = AppModel.forLaunch()
        _model = StateObject(wrappedValue: model)
        AppDelegate.model = model
    }

    var body: some Scene {
        Window("macsmart", id: "main") {
            MainWindow().environmentObject(model)
        }
        .defaultSize(width: 1120, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Saved Report…") { model.chooseFolder() }.keyboardShortcut("o")
                Button("Rescue Files from a Disk Image…") { model.chooseCopy() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Show Report in Finder") { model.revealReport() }.disabled(!model.canReveal)
            }
            CommandMenu("Drive") { DriveCommands(model: model) }
        }
        Settings { SettingsView().environmentObject(model) }        // macOS puts it in the app menu, with Command-comma
    }
}

/// The Drive menu: everything the window can do to a drive, from the keyboard.
struct DriveCommands: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let drive = model.isBusy ? nil : model.selectedDrive
        Button("Read") { drive.map { model.start(.read, on: $0) } }
            .keyboardShortcut("r").disabled(!model.offersRead(drive))
        Button("Check That All of It Can Be Read") { drive.map { model.start(.check, on: $0) } }
            .keyboardShortcut("k").disabled(drive == nil)
        Button("Run Short Test") { drive.map { model.start(.shortTest, on: $0) } }.disabled(drive?.kind != .drive)
        Button("Run Extended Test…") { model.confirmingExtendedTest = true }.disabled(drive?.kind != .drive)
        Button("Mount") { model.selectedDrive.map(model.startMount) }.disabled(!model.canMount(model.selectedDrive))
        Button("Unmount") { if let d = model.selectedDrive { Task { await model.unmount(d) } } }.disabled(!model.canUnmount(model.selectedDrive))
        Button(drive?.partitionFormat == nil ? "Rescue Files…" : "Linux Files…") { drive.map(model.startRescue) }.disabled(!model.canRescue(drive) && !model.offersLinux(drive))
        Button("Create Image…") { drive.map(model.startImage) }.disabled(!model.canImage(drive))
        Divider()
        let rescue = model.selectedRescue
        Button("Stop") { if let rescue { rescue.stop() } else { model.stop() } }
            .keyboardShortcut(".").disabled(rescue == nil && (model.job == nil || model.job?.stopping == true))
        Divider()
        if let drive = model.selectedDrive, let first = model.openable(drive).first {
            Button("Open \(first.name) in Finder") { model.openInFinder(first) }.keyboardShortcut("r", modifiers: [.command, .shift])
            FinderItems(model: model, drive: drive, others: true)
        } else {
            Button("Open in Finder") {}.disabled(true)
        }
        Button("Show All Readings") { model.readings = model.selectedReport }.keyboardShortcut("i").disabled(model.readingCount == 0)
        Button("Copy Report Without Serial Number") { model.copyReport() }
            .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(model.selectedReport == nil)
    }
}

/// While a file is held over the window.
struct DropHint: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            VStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.plus").font(.system(size: 40)).foregroundStyle(Theme.action)
                Text("Drop a disk image to look for its files").font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
                Text("Nothing in it is changed.").foregroundStyle(Theme.secondary)
            }
            .padding(.horizontal, 36).padding(.vertical, 26)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.action, style: StrokeStyle(lineWidth: 2, dash: [8, 6])).padding(16)
        }
        .allowsHitTesting(false)
    }
}

struct MainWindow: View {
    @EnvironmentObject private var model: AppModel
    @State private var copied = false
    @State private var isTargeted = false

    var body: some View {
        NavigationSplitView {
            Sidebar().navigationSplitViewColumnWidth(min: 210, ideal: 244, max: 320)
        } detail: {
            DetailView()
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .toolbar { toolbar }
        }
        .frame(minWidth: 760, minHeight: 520)
        .dropDestination(for: URL.self) { urls, _ in model.take(dropped: urls) } isTargeted: { isTargeted = $0 }
        .overlay { if isTargeted { DropHint() } }
        .tint(Theme.button)
        .sheet(item: $model.readings) { ReadingsView(report: $0.report) }
        .confirmationDialog("Run the extended test?", isPresented: $model.confirmingExtendedTest, presenting: model.selectedDrive) { drive in
            Button("Run Extended Test") { model.start(.extendedTest, on: drive) }
        } message: { drive in
            Text("It reads the whole drive, which can take hours on a big one. \(drive.volumeList ?? "The drive") stays offline until it ends. You can stop it at any time.")
        }
        .confirmationDialog("Mount it before its rescue is finished?", isPresented: $model.confirmingMount, presenting: model.selectedDrive) { drive in
            Button("Mount") { Task { await model.mount(drive) } }
        } message: { drive in
            Text("macOS may write to the \(drive.kind.noun) while it’s mounted. If you go on with the rescue after that, its two parts may not fit together.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .opensMainWindow(model)
    }

    private var title: String {
        if let r = model.selectedRescue { return r.name }
        if let r = model.selectedReport { return ReportText(r.report).model }
        return model.selectedDrive?.title ?? "macsmart"
    }

    private var subtitle: String {
        if let r = model.selectedRescue { return r.isImage ? "Image" : "Rescue" }
        return model.selectedReport.map { "Read \($0.date.formatted(.relative(presentation: .named)))" } ?? ""
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if let drive = model.selectedDrive {
                let volumes = model.openable(drive)
                if volumes.count == 1 {
                    Button { model.openInFinder(volumes[0]) } label: { Label("Open in Finder", systemImage: "folder").labelStyle(.titleAndIcon) }
                        .help("Open \(volumes[0].name) in Finder")
                } else if volumes.count > 1 {
                    Menu { FinderItems(model: model, drive: drive) } label: { Label("Open in Finder", systemImage: "folder").labelStyle(.titleAndIcon) }
                }
                if model.canUnmount(drive) || model.unmounting == drive.id {
                    Button { Task { await model.unmount(drive) } } label: { Label("Unmount", systemImage: "eject").labelStyle(.titleAndIcon) }
                        .help("Takes \(drive.volumeList ?? "it") away from Finder, so that you can unplug it. Mount brings it back.")
                        .disabled(!model.canUnmount(drive))
                }
            }
            if let drive = model.selectedDrive, model.selectedReport != nil {
                Button { model.start(.read, on: drive) } label: { Label("Read Again", systemImage: "arrow.clockwise").labelStyle(.titleAndIcon) }
                    .help(drive.volumeList.map { "Unmounts \($0) for a few seconds" } ?? "Read this drive’s health data again")
                    .disabled(model.isBusy)
            }
            if model.selectedReport != nil {
                Button { model.readings = model.selectedReport } label: { Label("Readings", systemImage: "list.bullet.rectangle").labelStyle(.titleAndIcon) }
                    .help("Every attribute the drive reported")
                    .disabled(model.readingCount == 0)
                Button {
                    model.copyReport()
                    copied = true
                    Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
                } label: { Label(copied ? "Copied" : "Copy Report", systemImage: copied ? "checkmark" : "doc.on.doc").labelStyle(.titleAndIcon) }
                    .help("Copy the full report, without the serial number")
            }
        }
    }
}

/// Lets the model open the main window. Settings does it too, because it can be the only window left.
private struct OpensMainWindow: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel

    func body(content: Content) -> some View {
        content.onAppear { model.openMainWindow = { openWindow(id: "main") } }
    }
}

extension View {
    func opensMainWindow(_ model: AppModel) -> some View { modifier(OpensMainWindow(model: model)) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting in the middle of a job stops it, and waits until the volumes are back.
    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = AppDelegate.model else { return .terminateNow }
        guard model.job != nil || !model.rescues.isEmpty else { return .terminateNow }
        let busy = model.rescues.filter(\.isBusy)
        if let q = QuitQuestion.about(model.job?.progress.operation, volumes: model.job?.drive.volumeList, saving: busy.contains { $0.saving != nil }, copying: busy.contains { $0.saving == nil }) {
            let alert = NSAlert()
            alert.messageText = q.title
            alert.informativeText = q.text
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: q.goOn)
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        model.isQuitting = true
        if model.job != nil { model.stop() }
        Task {
            while model.job != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            // Their temporary files go, and their copies stay.
            await model.closeRescues()
            Scratch.removeAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// What quitting would cut off. nil: nothing that anybody would miss.
struct QuitQuestion: Equatable {
    var title: String, text: String
    /// The other button.
    var goOn: String

    static func about(_ job: HelperRequest.Operation?, volumes: String? = nil, saving: Bool = false, copying: Bool = false) -> QuitQuestion? {
        var ends: [(what: String, text: String, goOn: String)] = []
        switch job {
        case .check: ends.append(("the check", "Stopping does no harm, but the check has to start over next time.", "Keep Checking"))
        case .shortTest, .extendedTest:
            ends.append(("the self-test", "\(volumes ?? "The drive") comes back first. The drive isn’t harmed, but the test has to start over next time.", "Keep Testing"))
        case .read, .serve, nil: break
        }
        if saving { ends.append(("saving", "The files that are saved already stay where they are.", "Keep Saving")) }
        if copying { ends.append(("copying", "What was copied is kept, and you can go on with it later.", "Keep Copying")) }
        guard let first = ends.first else { return nil }
        let text = ends.map(\.text).joined(separator: " ")
        guard ends.count > 1 else { return QuitQuestion(title: "Stop \(first.what) and quit?", text: text, goOn: first.goOn) }
        let list = ends.dropLast().map(\.what).joined(separator: ", ") + " and " + ends.last!.what
        return QuitQuestion(title: "Stop \(list), and quit?", text: text, goOn: "Cancel")
    }
}
