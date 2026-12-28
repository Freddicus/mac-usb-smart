// Flash drives and memory cards. They have no health data, so these screens say so, show what is known
// about the thing itself, and offer the one test that works on anything: reading all of it.

import AppCore
import MacSmartCore
import SwiftUI

struct MediaView: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    var body: some View {
        let check = model.check(drive)
        let text = check.map { CheckText($0.report) }
        if model.canRescue(drive), check?.report.outcome != .errors {
            RescueSection(drive: drive, isHeadline: true)
            if let trouble = model.troubles[drive.id] { TroubleNote(trouble: trouble) }
        } else {
            Headline(condition: model.condition(drive), title: text?.headline ?? "\(plural) don’t report their health",
                     text: text?.explanation ?? "There’s no standard way to ask one how it’s doing. macsmart can read all of it once instead, and tell you if any part can’t be read.")
            if check?.report.outcome == .errors { FinderButton(drive: drive) }
            if let trouble = model.troubles[drive.id] { TroubleNote(trouble: trouble) }
            RescueSection(drive: drive)
        }
        LinuxSection(drive: drive)
        MediaRow(drive: drive) { FactGrid(facts: drive.facts()) }
        // First the files: a check reads all of it, and a failing one may not stand that twice.
        let waits = model.canRescue(drive)
        if !waits || check != nil { CheckSection(drive: drive) }
        Section(title: "Keep a copy") {
            Paragraph("\(plural) often fail all at once, without any sign beforehand. Don’t let one hold the only copy of something that matters.")
        }
        ImageSection(drive: drive)
        // Not with unreadable areas: it goes offline for this, and the files on it need copying first.
        if drive.kind == .flashDrive && check?.report.outcome != .errors && !waits {
            Section(title: "A small SSD in disguise?") {
                Paragraph("Some fast USB sticks are really SSDs, and those can have health data. Asking for it takes \(drive.volumeList ?? "the stick") offline for a few seconds.")
                Button("Ask for Health Data Anyway") { model.start(.read, on: drive) }
                    .buttonStyle(LinkButton())
                    .disabled(model.isBusy)
            }
        }
    }

    private var plural: String { drive.kind == .flashDrive ? "Flash drives" : "Memory cards" }
}

/// Reading all of a device once, and what that found the last time.
struct CheckSection: View {
    @EnvironmentObject private var model: AppModel
    let drive: DriveInfo

    private var others: String? {
        drive.drivesInAdapter > 1 ? "This adapter holds \(drive.drivesInAdapter) drives, and this is only about the first one (\(drive.disk)). For another, use “sudo macsmart check” in Terminal with its disk name." : nil
    }

    var body: some View {
        let check = model.check(drive)
        if let check {
            let text = CheckText(check.report)
            Section(title: "Checked \(check.date.formatted(.relative(presentation: .named)))") {
                if drive.kind == .drive && check.report.outcome != .errors { Paragraph(text.headline + ". " + text.explanation) }
                FactGrid(facts: text.facts, columns: 3).frame(maxWidth: 620).padding(.top, 6)
                ForEach(text.notes, id: \.self) { Paragraph($0).foregroundStyle(Theme.secondary).padding(.top, 4) }
                if let others { Paragraph(others).padding(.top, 4) }
                Button("Check Again") { model.start(.check, on: drive) }
                    .controlSize(.large).disabled(model.isBusy).padding(.top, 8)
            }
        } else {
            Section(title: "See if all of it can be read") {
                Paragraph("Nothing on it changes, and you can keep using it, only slower. \(drive.kind == .drive ? "A big hard drive takes hours." : "Most take a few minutes, big or slow ones an hour or more.") You’ll see the time left once it’s running.")
                if let others { Paragraph(others).padding(.top, 4) }
                Button("Check \(drive.shortName)") { model.start(.check, on: drive) }
                    .buttonStyle(ActionButton()).disabled(model.isBusy).padding(.top, 6)
            }
        }
    }
}

/// Unreadable areas come first, whatever else is known about the drive.
struct DamageHeadline: View {
    let drive: DriveInfo
    let text: CheckText
    var more: String?

    var body: some View {
        Headline(condition: .damaged, title: text.headline, text: [text.explanation, more].compactMap { $0 }.joined(separator: " "))
        FinderButton(drive: drive)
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
        Headline(condition: .busy, title: job.stopping ? "Stopping" : "Reading all of it",
                 text: (volume.map { "You can keep using \($0), but it will be slow until this ends." } ?? "This changes nothing on it."))
        MediaRow(drive: job.drive) {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("**\(percent)%** read")
                    CellGauge(percent: percent, meaning: "Read so far").animation(.easeOut(duration: 0.4), value: percent)
                }
                TimelineView(.periodic(from: job.started, by: 1)) { context in FactGrid(facts: facts(at: context.date)) }
                Button("Stop Check") { model.stop() }.controlSize(.large).disabled(job.stopping)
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
                .init(label: "Time left", value: left.map { "About \($0)" } ?? "Working it out"),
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

/// The stick or card on the left, facts about it on the right; stacked in a narrow window.
struct MediaRow<Detail: View>: View {
    let drive: DriveInfo
    @ViewBuilder var detail: Detail

    var body: some View {
        if drive.kind == .drive {
            DriveRow(caption: drive.adapter) { LabelText(title: drive.size, subtitle: "In \(drive.adapter)"); BlankSpace() } detail: { detail }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 44) {
                    picture
                    detail.frame(minWidth: 320, idealWidth: 320, maxWidth: 520, alignment: .topLeading)
                }
                VStack(alignment: .leading, spacing: 28) { picture; detail }
            }
        }
    }

    private var picture: some View {
        VStack(spacing: 10) {
            if drive.kind == .flashDrive {
                StickDrawing { LabelText(title: drive.title, subtitle: "\(drive.size) flash drive") }
            } else {
                CardDrawing(locked: drive.card?.locked == true) {
                    LabelText(title: drive.card?.maker ?? "Memory card", subtitle: [drive.card?.type, drive.size].compactMap { $0 }.joined(separator: ", "))
                }
            }
            Text(caption).font(.system(size: 12)).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
        }
        .frame(width: 340)
    }

    private var caption: String {
        switch drive.kind {
        case .builtInCard: "In the Mac’s SD card slot"
        case .card: "In \(drive.adapter), \(drive.usbID)"
        default: drive.usbID
        }
    }
}

/// A USB stick: a metal body with a printed label, and the plug.
struct StickDrawing<Label: View>: View {
    @ViewBuilder var label: Label

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) { label }
                .foregroundStyle(Theme.print)
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
                .background(Theme.paper, in: RoundedRectangle(cornerRadius: 3))
                .padding(14)
                .background { RoundedRectangle(cornerRadius: 14).fill(Theme.metal).accessibilityHidden(true) }
            HStack(spacing: 0) {
                VStack(spacing: 18) { hole; hole }
            }
            .frame(width: 54, height: 70)
            .background(Theme.freeCell, in: UnevenEnd(radius: 3))
            .accessibilityHidden(true)
        }
    }

    private var hole: some View { RoundedRectangle(cornerRadius: 1.5).fill(Theme.connector).frame(width: 13, height: 13) }
}

/// An SD card from the front: the cut corner, and the lock switch on its left side.
struct CardDrawing<Label: View>: View {
    let locked: Bool
    @ViewBuilder var label: Label

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { label }
            .foregroundStyle(Theme.print)
            .padding(14)
            .frame(width: 158, height: 128, alignment: .topLeading)
            .background(Theme.paper, in: RoundedRectangle(cornerRadius: 3))
            .padding(.top, 56)
            .padding([.horizontal, .bottom], 16)
            .background { CutCorner(cut: 34, radius: 9).fill(Theme.metal).accessibilityHidden(true) }
            .overlay(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.screw).frame(width: 7, height: 38)
                    .overlay(alignment: locked ? .bottom : .top) {
                        RoundedRectangle(cornerRadius: 2).fill(Theme.paper).frame(width: 9, height: 16)
                    }
                    .offset(x: -2, y: 40)
                    .accessibilityElement()
                    .accessibilityLabel(locked ? "Lock switch on" : "Lock switch off")
            }
    }
}

private struct CutCorner: Shape {
    let cut, radius: CGFloat
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + radius, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + cut))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: radius)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: radius)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: radius)
        p.closeSubpath()
        return p
    }
}

/// Square where the plug leaves the body, slightly rounded at its tip.
private struct UnevenEnd: Shape {
    let radius: CGFloat
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: r.origin)
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: radius)
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: radius)
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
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
            if kind == .card { f.append(.init(label: "Maker and age", value: "Unknown", note: "The reader doesn’t pass them on. A Mac’s own SD slot does.")) }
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
