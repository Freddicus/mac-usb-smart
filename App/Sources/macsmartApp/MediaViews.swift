// Flash drives and memory cards. They have no health data, so these screens say so, show what is known
// about the thing itself, and offer the one test that works on anything: reading all of it. The pictures
// are in DevicePictures.swift.

import AppCore
import MacSmartCore
import SwiftUI

struct MediaView: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        let check = model.check(drive), trouble = model.troubles[drive.id]
        let isDamaged = check?.report.outcome == .errors, isAway = model.canRescue(drive)
        let showsLinux = !isDamaged && !isAway && model.offersLinux(drive)
        if isDamaged, let check {
            DamageHeadline(drive: drive, text: CheckText(check.report))
            RescueSection(drive: drive)
        } else if isAway {
            UnmountedHeadline(drive: drive)
        } else if showsLinux {
            Headline(.unopened, title: "macOS shows only part of this \(noun)",
                     text: "It also has a Linux partition, which macOS can’t read. macsmart can show its folders if it’s ext2, ext3 or ext4, as on most Raspberry Pi cards, and save files from them. It changes nothing.") {
                LinuxButtons(drive: drive, isMain: true)
            }
        } else if let check {
            let text = CheckText(check.report)
            Headline(.condition(model.condition(drive)), title: text.headline, text: text.explanation)
        } else {
            Headline(.condition(model.condition(drive)), title: "This \(noun) hasn’t been checked yet",
                     text: "\(plural) don’t report their health, and often fail without any sign. macsmart can read all of it once, and tell you if any part can’t be read. Even then, don’t let one hold the only copy of something that matters.") {
                CheckButton(drive: drive).buttonStyle(ActionButton())
            }
        }
        // Below the buttons, because it can be about any of them, or about Unmount.
        if let trouble { TroubleNote(trouble: trouble) }
        DeviceRow(picture: DevicePicture(drive)) { FactGrid(facts: drive.facts()) }
        CheckResult(drive: drive, isInHeadline: !isAway && !showsLinux)
        ActionList(title: "What you can do", actions: actions(isDamaged: isDamaged, isAway: isAway, showsLinux: showsLinux))
    }

    private func actions(isDamaged: Bool, isAway: Bool, showsLinux: Bool) -> [PageAction] {
        let can = DeviceActions(model: model, drive: drive), wasChecked = model.check(drive) != nil
        var a: [PageAction] = showsLinux ? [] : can.linux
        // First the files: a check reads all of it, and a failing one may not stand that twice.
        if wasChecked || showsLinux { a += can.check }
        a += can.image
        // Not with unreadable areas: it goes offline for this, and the files on it need copying first.
        if drive.kind == .flashDrive, !isDamaged, !isAway { a += can.healthAnyway }
        return a
    }

    private var noun: String { drive.kind.noun }
    private var plural: String { drive.kind == .flashDrive ? "Flash drives" : "Memory cards" }
}

/// What the last check of all of it found.
struct CheckResult: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo
    /// Then its verdict is up there already.
    var isInHeadline = false

    var body: some View {
        if let check = model.check(drive) {
            let text = CheckText(check.report)
            Section(title: "Checked \(check.date.formatted(.relative(presentation: .named)))") {
                if !isInHeadline && check.report.outcome != .errors { Paragraph(text.headline + ". " + text.explanation) }
                FactGrid(facts: text.facts, columns: 3).frame(maxWidth: 620).padding(.top, 6)
                ForEach(text.notes, id: \.self) { Paragraph($0).foregroundStyle(Theme.secondary).padding(.top, 4) }
            }
        }
    }
}

/// Unreadable areas come first, whatever else is known about the drive.
struct DamageHeadline: View {
    let drive: DriveInfo
    let text: CheckText
    var more: String?
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let words = [text.explanation, more].compactMap { $0 }.joined(separator: " ")
        if model.openable(drive).first == nil {
            Headline(.condition(.damaged), title: text.headline, text: words)
        } else {
            Headline(.condition(.damaged), title: text.headline, text: words) { FinderButton(drive: drive) }
        }
    }
}

struct FinderButton: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo?

    var body: some View {
        if let drive, let volume = model.openable(drive).first {
            Button("Open \(volume.name) in Finder") { model.openInFinder(volume) }
                .buttonStyle(ActionButton())
        }
    }
}

/// The same for menus and the toolbar: one item per volume.
struct FinderItems: View {
    @ObservedObject var model: AppModel
    let drive: DriveInfo
    /// All but the first one.
    var others = false

    var body: some View {
        ForEach(Array(model.openable(drive).dropFirst(others ? 1 : 0)), id: \.path) { volume in
            Button("Open \(volume.name) in Finder") { model.openInFinder(volume) }
        }
    }
}

/// While all of it is being read.
struct CheckJobView: View {
    let job: AppModel.Job
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let volume = job.drive.volumeList
        Headline(.condition(.busy), title: job.stopping ? "Stopping" : "Checking this \(job.drive.kind.noun)",
                 text: "macsmart reads all of it once. " + (volume.map { "You can keep using \($0), but it will be slow until this ends." } ?? "This changes nothing on it.")) {
            Button("Stop Check") { model.stop() }.disabled(job.stopping)
        }
        DeviceRow(picture: DevicePicture(job.drive, report: model.latest(job.drive).map { ReportText($0.report) })) {
            VStack(alignment: .leading, spacing: 24) {
                JobGauge(percent: percent, what: "read")
                TimelineView(.periodic(from: job.started, by: 1)) { context in FactGrid(facts: facts(at: context.date)) }
            }
        }
        if job.progress.unreadableAreas > 0 {
            Section(title: "Some of it can’t be read") {
                Paragraph("If you need the files on it, stop the check and copy them first. Reading wears out a failing \(job.drive.kind.noun) further.")
            }
        } else {
            Section(title: "You can leave this running") {
                Paragraph("macsmart keeps the Mac from falling asleep until it’s done. Leave it plugged in, and a laptop’s lid open. Stopping does no harm.")
            }
        }
        KnownFacts(drive: job.drive)
    }

    private var percent: Int { if case .checking(let p) = job.progress.step { p } else { 0 } }

    private func facts(at now: Date) -> [ReportText.Fact] {
        let elapsed = max(0, now.timeIntervalSince(job.started))
        // The first percents say little about the rest.
        let left = percent >= 2 && elapsed >= 10 ? ReadCheckReport.duration(elapsed / Double(percent) * Double(100 - percent)) : nil
        let areas = job.progress.unreadableAreas
        return [.init(label: "Running for", value: ReadCheckReport.duration(elapsed.rounded(.down))),
                .init(label: "Time left", value: left.map { "About \($0)" } ?? "Working it out", isMissing: left == nil),
                .init(label: "Unreadable areas", value: areas == 0 ? "None so far" : "\(areas)")]
    }
}

/// Under the progress of a job, so that it doesn't hide what is known.
struct KnownFacts: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        if let known = model.known(drive) {
            Section(title: known.title) {
                if let warning = known.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").fontWeight(.medium).foregroundStyle(known.urgent ? Theme.failing : Theme.watch).padding(.top, 2)
                }
                if !known.facts.isEmpty { FactGrid(facts: known.facts, columns: 3).frame(maxWidth: 780, alignment: .leading).padding(.top, 6) }
            }
        }
    }
}

extension DriveInfo {
    var shortName: String { kind == .drive ? "Drive" : kind == .flashDrive ? "Flash Drive" : "Card" }

    /// What macOS knows about it without reading it.
    func facts(withErrors: Bool = true) -> [ReportText.Fact] {
        var f: [ReportText.Fact] = []
        if let c = card {
            if let made = c.made { f.append(.init(label: "Made", value: DriveInfo.month(made))) }
            if let s = c.speedClass { f.append(.init(label: "Speed class", value: "\(s)", note: c.speedMode.map { "Connected as \($0.replacingOccurrences(of: ":", with: ""))" })) }
            f.append(.init(label: "Lock switch", value: c.locked ? "On" : "Off", note: c.locked ? "Nothing can be written to it" : nil))
            if let p = c.product { f.append(.init(label: "Product", value: p, note: c.makerID.map { String(format: "Maker code 0x%02X", $0) })) }
        } else {
            if linkSpeed > 0 { f.append(.init(label: "Connection", value: DriveInfo.speed(linkSpeed))) }
            if withErrors, let errors { f.append(.init(label: "Errors macOS has seen", value: errors == 0 ? "None" : "\(errors)", note: "Since it was plugged in")) }
            if kind == .card { f.append(.init(label: "Maker and age", value: "Unknown", note: "The reader doesn’t pass them on. A Mac’s own SD slot does.", isMissing: true)) }
        }
        return f
    }

    private static func speed(_ bits: UInt64) -> String {
        bits >= 1_000_000_000 ? "\(bits / 1_000_000_000) Gb/s" : "\(bits / 1_000_000) Mb/s"
    }

    /// "2016-12" becomes "December 2016", in the user's language.
    private static func month(_ s: String) -> String {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, (1...12).contains(parts[1]),
              let d = Calendar(identifier: .gregorian).date(from: DateComponents(year: parts[0], month: parts[1], day: 15)) else { return s }
        return d.formatted(.dateTime.month(.wide).year())
    }
}
