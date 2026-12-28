import AppCore
import MacSmartCore
import SwiftUI

struct DetailView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if let rescue = model.selectedRescue {
                RescueView(rescue: rescue).id(rescue.id)
            } else { Page { content } }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(Theme.ink)
        .background(Theme.ground)
    }

    @ViewBuilder private var content: some View {
        if let drive = model.selectedDrive, let job = model.job, job.drive.id == drive.id {
            if job.progress.operation == .check { CheckJobView(job: job) } else { JobView(job: job, report: model.latest(drive)) }
        } else if let blocked = model.blocked, blocked.drive == model.selectedDrive?.id {
            if blocked.why == .approval { ApprovalView { model.dismissBlocked() } } else { PrivacyView { model.dismissBlocked() } }
        } else if let report = model.selectedReport {
            if let drive = model.selectedDrive, let trouble = model.troubles[drive.id] { TroubleNote(trouble: trouble) }
            // Its own identity per report, so that a serial number shown for one stays hidden for the next.
            ReportView(saved: report, drive: model.selectedDrive).id(report.id)
        } else if let drive = model.selectedDrive, drive.kind != .drive {
            MediaView(drive: drive)
        } else if let drive = model.selectedDrive {
            UnreadView(drive: drive, trouble: model.troubles[drive.id])
        } else {
            NoDrivesView()
        }
    }
}

/// Text and pictures that scroll as one.
struct Page<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) { content }
                .padding(EdgeInsets(top: 26, leading: 40, bottom: 36, trailing: 40))
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

// MARK: - A finished report

struct ReportView: View {
    @EnvironmentObject private var model: AppModel
    let saved: SavedReport
    /// nil when the drive isn't connected.
    let drive: DriveInfo?
    @State private var showsSerial = false

    var body: some View {
        let text = ReportText(saved.report)
        let damage = drive.flatMap(model.damage)
        if let drive, let damage {
            DamageHeadline(drive: drive, text: damage, more: text.verdict == .healthy ? "The drive’s own health data doesn’t show this." : nil)
        } else {
            Headline(condition: .known(text.verdict), title: text.headline, text: text.explanation)
            if text.verdict == .failing { FinderButton(drive: drive) }
        }
        if let drive { RescueSection(drive: drive); LinuxSection(drive: drive) }
        DriveRow(caption: saved.adapter) {
            LabelText(title: text.model, subtitle: text.kind)
            if let life = text.lifeUsed {
                VStack(alignment: .leading, spacing: 7) {
                    Text("**\(life)%** of its write life used")
                    CellGauge(percent: life, meaning: "Write life used")
                }
            } else if let why = text.lifeMissing {
                Text(why).foregroundStyle(Theme.faintPrint)
            }
            Spacer(minLength: 0)
            footer(text)
        } detail: {
            FactGrid(facts: text.facts)
        }
        if !text.findings.isEmpty {
            Section(title: text.verdict == .healthy ? "Worth knowing" : "What macsmart found") {
                VStack(alignment: .leading, spacing: 12) { ForEach(text.findings) { FindingRow(finding: $0) } }
            }
        }
        if !text.problems.isEmpty {
            Section(title: "What couldn’t be read") {
                ForEach(text.problems, id: \.self) { Paragraph($0).foregroundStyle(Theme.secondary) }
            }
        }
        if let drive { SelfTestSection(drive: drive, saved: saved, verdict: damage == nil ? text.verdict : .failing) }
        // The self-tests do this better, where there are any.
        if let drive, text.verdict == .unknown || model.check(drive) != nil { CheckSection(drive: drive) }
        if let drive { ImageSection(drive: drive) }
        if model.readingCount > 0 {
            Button("Show all \(model.readingCount) readings") { model.readings = saved }
                .buttonStyle(LinkButton())
        }
    }

    private func footer(_ text: ReportText) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let f = text.firmware { Text("Firmware \(f)").foregroundStyle(Theme.faintPrint) }
            Spacer(minLength: 8)
            if let serial = text.serial {
                // Hidden at first, so a screenshot is safe to share.
                if showsSerial {
                    Text(serial).textSelection(.enabled)
                } else {
                    Button("Show serial number") { showsSerial = true }
                        .buttonStyle(.plain).foregroundStyle(Theme.usedCell)
                }
            }
        }
        .font(.system(size: 12))
        .lineLimit(1)
    }
}

struct LabelText: View {
    let title, subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 18, weight: .semibold)).textSelection(.enabled)
            Text(subtitle).foregroundStyle(Theme.faintPrint)
        }
    }
}

struct SelfTestSection: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    let saved: SavedReport
    let verdict: Verdict

    var body: some View {
        if verdict == .failing {
            Section(title: "Self-tests can wait") {
                Paragraph("Copy your files first. An extended test works the whole drive, which can take hours.")
            }
        } else if saved.report.selfTests != nil {
            Section(title: "Have the drive test itself") {
                Paragraph("The short test takes a minute or two. The extended test reads the whole drive\(estimate). "
                    + (drive.volumeList.map { "\($0) stays offline until the test ends." } ?? "The drive stays offline until the test ends."))
                HStack(spacing: 10) {
                    Button("Run Short Test") { model.start(.shortTest, on: drive) }
                    Button("Run Extended Test…") { model.confirmingExtendedTest = true }
                }
                .controlSize(.large)
                .disabled(model.isBusy)
                .padding(.top, 4)
            }
        }
    }

    private var estimate: String {
        model.estimatedMinutes(.extended, for: saved).map { ", which it expects to take \(Self.duration(minutes: $0))" } ?? ""
    }

    static func duration(minutes: Int) -> String {
        if minutes < 100 { return "about \(minutes) minute\(minutes == 1 ? "" : "s")" }
        let hours = (Double(minutes) / 60).rounded()
        return "about \(Int(hours)) hours"
    }
}

// MARK: - Before the first read

struct UnreadView: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    let trouble: AppModel.Trouble?

    var body: some View {
        let volume = drive.volumeList
        if let damage = model.damage(drive) {
            DamageHeadline(drive: drive, text: damage)
        } else {
            Headline(condition: .unread, title: "This drive hasn’t been read yet",
                     text: volume.map { "Reading it takes \($0) offline for a few seconds. It comes back by itself." }
                        ?? "Reading it takes a few seconds.")
        }
        if let trouble { TroubleNote(trouble: trouble) }
        RescueSection(drive: drive)
        LinuxSection(drive: drive)
        DriveRow(caption: "\(drive.adapter), \(drive.usbID)") {
            LabelText(title: drive.size, subtitle: "Model appears after the first read")
            BlankSpace()
        } detail: {
            VStack(alignment: .leading, spacing: 20) {
                Text("What happens").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 12) {
                    if let volume {
                        point("macsmart unmounts \(volume). If a file on it is still open, it stops there and changes nothing.")
                    }
                    if drive.inRAIDSet && drive.partners == 0 {
                        point("The drive is part of an AppleRAID set, or was. A set that is in use goes offline until the read is over.")
                    }
                    if drive.partners > 0 {
                        point("\(volume ?? "This RAID set") spans \(drive.partners == 1 ? "two" : String(drive.partners + 1)) drives, so macsmart holds \(drive.partners == 1 ? "both" : "them all") and gives them back together.")
                    }
                    if drive.drivesInAdapter > 1 {
                        point("This adapter holds \(drive.drivesInAdapter) drives. Only the first one is read.")
                    }
                    point("macsmart asks the drive for its health data. It never writes to the drive.")
                }
                Button(volume.map { "Unmount \($0) and Read" } ?? "Read Drive") { model.start(.read, on: drive) }
                    .buttonStyle(ActionButton())
                    .disabled(model.isBusy)
            }
        }
        if trouble != nil || model.check(drive) != nil { CheckSection(drive: drive) }
        ImageSection(drive: drive)
        if model.helper != .ready {
            Section(title: "The first time only") {
                Paragraph("Talking to a drive directly needs your permission twice. macOS asks you to turn on macsmart’s helper in System Settings, and then whether it may use files on a removable volume.")
            }
        }
    }

    private func point(_ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text("•").foregroundStyle(Theme.secondary).accessibilityHidden(true)
            Text(s).lineSpacing(2)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ApprovalView: View {
    @EnvironmentObject private var model: AppModel
    let dismiss: () -> Void

    var body: some View {
        Headline(condition: .unread, symbol: "lock.shield", title: "Approve macsmart’s helper",
                 text: "macOS wants your OK before macsmart can talk to a drive directly. You only do this once.")
        Section(title: "In System Settings") {
            Paragraph("Under Login Items & Extensions, find macsmart in the list of background items and turn it on. Then come back here.")
            HStack(spacing: 10) {
                Button("Open System Settings") { model.openApprovalSettings() }.buttonStyle(ActionButton())
                Button("Not Now", action: dismiss).controlSize(.large)
            }
            .padding(.top, 6)
        }
        Section(title: "What the helper can do") {
            Paragraph("It reads a drive’s health data, starts or stops the drive’s own self-tests, and reads a drive, stick or card to check it or to get files off it. It never writes to one. It does so only when this app asks. It quits when it has nothing to do.")
        }
    }
}

struct PrivacyView: View {
    @EnvironmentObject private var model: AppModel
    /// It wants to see the files, and not only the drive's health.
    var isRescue = false
    let dismiss: () -> Void

    var body: some View {
        Headline(condition: .unread, symbol: "lock.shield", title: "macOS didn’t let macsmart use this drive",
                 text: "Nothing was unmounted or read. macsmart needs access to removable volumes, which macOS gives only with your OK.")
        Section(title: "In System Settings") {
            Paragraph("Under Privacy & Security, open Files & Folders, find macsmart and turn on Removable Volumes. Then \(isRescue ? "try again" : "read the drive again").")
            HStack(spacing: 10) {
                Button("Open System Settings") { model.openPrivacySettings() }.buttonStyle(ActionButton())
                Button("Not Now", action: dismiss).controlSize(.large)
            }
            .padding(.top, 6)
        }
        Section(title: "Why it asks for that") {
            Paragraph(isRescue ? "macOS counts everything that is plugged in as a removable volume, also what it can’t open itself. What macsmart reads stays on this Mac."
                : "To macOS, a drive in a USB adapter is a removable volume. macsmart asks the drive for its health data and doesn’t open your files.")
        }
    }
}

// MARK: - While a drive is in use

struct JobView: View {
    @EnvironmentObject private var model: AppModel
    let job: AppModel.Job
    let report: SavedReport?

    var body: some View {
        Headline(condition: .busy, title: title, text: text)
        DriveRow(caption: job.drive.adapter) {
            if let known = report.map({ ReportText($0.report) }) {
                LabelText(title: known.model, subtitle: known.kind)
            } else {
                LabelText(title: job.drive.size, subtitle: "Reading the model…")
            }
            if case .testing(let done) = job.progress.step {
                VStack(alignment: .leading, spacing: 7) {
                    Text(done.map { "**\($0)%** tested" } ?? "Waiting for the first progress report")
                    CellGauge(percent: done ?? 0, meaning: "Self-test progress")
                        .animation(.easeOut(duration: 0.4), value: done)
                }
            } else if isTest, report != nil {
                CellGauge(percent: 0, meaning: "Self-test progress")
            } else {
                BlankSpace()
            }
        } detail: {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 13) {
                    ForEach(steps, id: \.title) { StepRow(step: $0) }
                }
                if isTest {
                    TimelineView(.periodic(from: job.started, by: 1)) { context in
                        FactGrid(facts: times(at: context.date))
                    }
                }
                Button(isTest ? "Stop Test" : "Stop") { model.stop() }
                    .controlSize(.large)
                    .disabled(job.stopping)
            }
        }
        if isTest {
            Section(title: "You can leave this running") {
                Paragraph("macsmart keeps the Mac from falling asleep until the test ends. Leave the adapter plugged in, and a laptop’s lid open. Quitting macsmart stops the test without harming the drive.")
            }
        }
        KnownFacts(drive: job.drive)
    }

    private var isTest: Bool { job.progress.operation != .read }

    private var title: String {
        if job.stopping || job.progress.step == .stopping { return "Stopping" }
        return switch job.progress.operation {
        case .read: "Reading this drive"
        case .shortTest: "This drive is testing itself"
        case .extendedTest: "This drive is testing itself"
        case .check, .serve: "Reading all of it"
        }
    }

    private var text: String {
        let volume = job.drive.volumeList ?? "The drive"
        return job.stopping ? "\(volume) comes back in a moment."
            : isTest ? "\(volume) is offline until the \(job.progress.operation == .shortTest ? "short" : "extended") test ends, and then comes back by itself."
            : "\(volume) is offline for a few seconds, and then comes back by itself."
    }

    private func times(at now: Date) -> [ReportText.Fact] {
        let style = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)
        let elapsed = max(0, Int(now.timeIntervalSince(job.started)))
        return [.init(label: "Running for", value: Duration.seconds(elapsed).formatted(style)),
                .init(label: "The drive’s estimate", value: job.progress.estimatedMinutes.map { Duration.seconds($0 * 60).formatted(style) } ?? "None")]
    }

    struct Step { var title: String; var state: State; enum State { case done, now, later } }

    /// The steps in the order they happen; the command's progress says which one is current.
    private var steps: [Step] {
        let volume = job.drive.volumeList
        var names: [String] = []
        if let volume { names.append("Unmount \(volume)") }
        names.append("Read the drive’s health data")
        if isTest { names.append("Wait for the drive to test itself") }
        names.append(volume.map { "Bring \($0) back" } ?? "Give the drive back to macOS")
        let current = switch job.progress.step {
        case .starting: 0
        case .unmounting: volume == nil ? 0 : 1        // unmounting is quick; reading follows without a line of its own
        case .reading, .checking: volume == nil ? 0 : 1
        case .testing, .stopping: names.count - 2
        case .remounting: names.count - 1
        }
        return names.enumerated().map { Step(title: $1, state: $0 < current ? .done : $0 == current ? .now : .later) }
    }

    private struct StepRow: View {
        let step: Step
        var body: some View {
            HStack(spacing: 10) {
                Group {
                    switch step.state {
                    case .done: Image(systemName: "checkmark").foregroundStyle(Theme.healthy)
                    case .now: ProgressView().controlSize(.small)
                    case .later: Circle().fill(Theme.freeCell).frame(width: 6, height: 6)
                    }
                }
                .frame(width: 18, height: 18)
                Text(step.title).fontWeight(step.state == .now ? .semibold : .regular)
                    .foregroundStyle(step.state == .later ? Theme.secondary : Theme.ink)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(step.state == .done ? "done" : step.state == .now ? "in progress" : "waiting")
        }
    }
}

// MARK: - Nothing connected

struct NoDrivesView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Headline(condition: .unread, symbol: "cable.connector", title: "Plug in a drive",
                 text: "Connect a SATA drive with a USB adapter, dock or enclosure. It shows up here by itself. So do flash drives and memory cards.")
        DriveDrawing { BlankSpace() }.frame(width: 340)
        Section(title: "Have an image of a card or drive?") {
            Paragraph("macsmart can look for files in it, without the device. Drop it on this window, or choose it here.")
            Button("Open Disk Image…") { model.chooseCopy() }.controlSize(.large).padding(.top, 4)
        }
        Section(title: "Already have a saved report?") {
            Paragraph("Open a folder made with “macsmart read --dump” to see it here. No drive needed.")
            Button("Open Saved Report…") { model.chooseFolder() }.controlSize(.large).padding(.top, 4)
        }
    }
}

// MARK: - Buttons

/// The one thing to do on a screen, in the blue of a USB 3 port.
struct ActionButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.medium)
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(minHeight: 34)
            .background(Theme.button.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? 1 : 0.45)
            .contentShape(Rectangle())
    }
}

struct LinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(Theme.action).opacity(configuration.isPressed ? 0.6 : 1).contentShape(Rectangle())
    }
}
