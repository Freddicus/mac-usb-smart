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
        let drive = model.job == nil ? model.selectedDrive : nil
        Button("Read") { drive.map { model.start(.read, on: $0) } }
            .keyboardShortcut("r").disabled(!model.offersRead(drive))
        Button("Check That All of It Can Be Read") { drive.map { model.start(.check, on: $0) } }
            .keyboardShortcut("k").disabled(drive == nil)
        Button("Run Short Test") { drive.map { model.start(.shortTest, on: $0) } }.disabled(drive?.kind != .drive)
        Button("Run Extended Test…") { model.confirmingExtendedTest = true }.disabled(drive?.kind != .drive)
        Divider()
        Button("Stop") { model.stop() }.keyboardShortcut(".").disabled(model.job == nil || model.job?.stopping == true)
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

struct MainWindow: View {
    @EnvironmentObject private var model: AppModel
    @State private var copied = false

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
        .tint(Theme.button)
        .sheet(item: $model.readings) { ReadingsView(report: $0.report) }
        .confirmationDialog("Run the extended test?", isPresented: $model.confirmingExtendedTest, presenting: model.selectedDrive) { drive in
            Button("Run Extended Test") { model.start(.extendedTest, on: drive) }
        } message: { drive in
            Text("It reads the whole drive, which can take hours on a big one. \(drive.volumeList ?? "The drive") stays offline until it ends. You can stop it at any time.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
        .opensMainWindow(model)
    }

    private var title: String {
        if let r = model.selectedReport { return ReportText(r.report).model }
        return model.selectedDrive?.title ?? "macsmart"
    }

    private var subtitle: String {
        model.selectedReport.map { "Read \($0.date.formatted(.relative(presentation: .named)))" } ?? ""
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
            }
            if let drive = model.selectedDrive, model.selectedReport != nil {
                Button { model.start(.read, on: drive) } label: { Label("Read Again", systemImage: "arrow.clockwise").labelStyle(.titleAndIcon) }
                    .help(drive.volumeList.map { "Unmounts \($0) for a few seconds" } ?? "Read this drive’s health data again")
                    .disabled(model.job != nil)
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
        guard let model = AppDelegate.model, let job = model.job else { return .terminateNow }
        if job.progress.operation != .read {
            let alert = NSAlert()
            let check = job.progress.operation == .check
            alert.messageText = check ? "Stop the check and quit?" : "Stop the self-test and quit?"
            alert.informativeText = check ? "Stopping does no harm, but the check has to start over next time."
                : "\(job.drive.volumeList ?? "The drive") comes back first. The drive isn’t harmed, but the test has to start over next time."
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: check ? "Keep Checking" : "Keep Testing")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        model.stop()
        Task {
            while model.job != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
