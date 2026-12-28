// The devices, drawn: a drive with its printed label, a stick, a card. They are what makes macsmart look like
// macsmart, so every page about a device shows it, and the sidebar shows it small. The label holds what is known
// about the device, and nothing else: how far a job has come belongs beside it.

import AppCore
import MacSmartCore
import SwiftUI

/// The device on the left, what is known about it or going on with it on the right; stacked in a narrow window.
struct DeviceRow<Detail: View>: View {
    let picture: DevicePicture
    @ViewBuilder var detail: Detail

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 44) {
                picture
                detail.frame(minWidth: 320, idealWidth: 320, maxWidth: 480, alignment: .topLeading)
            }
            VStack(alignment: .leading, spacing: 28) { picture; detail }
        }
    }
}

struct DevicePicture: View {
    let kind: DeviceKind
    var report: ReportText?
    let title, subtitle: String
    /// Its volumes, as somebody would write them on the label.
    var volumes: String?
    var caption: String?
    var isLocked = false

    /// `unread`: what to say below the size of a drive that no report is known of.
    init(_ drive: DriveInfo, report: ReportText? = nil, unread: String? = nil) {
        kind = drive.kind
        self.report = report
        volumes = drive.volumeList
        isLocked = drive.card?.locked == true
        switch drive.kind {
        case .drive:
            title = drive.size
            subtitle = unread ?? "In \(drive.adapter)"
            caption = report == nil ? "\(drive.adapter), USB ID \(drive.usbID)" : drive.adapter
        case .flashDrive:
            title = drive.title
            subtitle = "\(drive.size) flash drive"
            caption = "USB ID \(drive.usbID)"
        case .card, .builtInCard:
            title = drive.card?.maker ?? "Memory card"
            subtitle = [drive.card?.type, drive.size].compactMap { $0 }.joined(separator: ", ")
            caption = drive.kind == .builtInCard ? "In the Mac’s SD card slot" : "In \(drive.adapter)"
        }
    }

    /// A drive that isn't connected.
    init(_ report: ReportText, adapter: String) {
        kind = .drive
        self.report = report
        title = report.model
        subtitle = report.kind
        caption = adapter
    }

    /// A device that is only known by its copy.
    init(kind: DeviceKind, name: String, size: UInt64) {
        self.kind = kind
        title = kind == .flashDrive ? name : kind == .drive ? ReportText.size(size) : "Memory card"
        subtitle = kind == .flashDrive ? "\(ReportText.size(size)) flash drive" : kind == .drive ? name : ReportText.size(size)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch kind {
            case .drive:
                DriveDrawing {
                    if let report { DriveLabel(report: report) } else {
                        LabelText(title: title, subtitle: subtitle)
                        BlankSpace()
                    }
                }
                .frame(width: 340)
            case .flashDrive:
                // Some sticks are SSDs, and those have a report too.
                StickDrawing {
                    if let report { DriveLabel(report: report) } else { LabelText(title: title, subtitle: subtitle, volumes: volumes) }
                }
                .frame(width: 340)
            case .card, .builtInCard:
                CardDrawing(locked: isLocked) { LabelText(title: title, subtitle: subtitle, volumes: volumes) }
            }
            if let caption { Text(caption).font(.system(size: 12)).foregroundStyle(Theme.secondary).frame(maxWidth: 340, alignment: .leading).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// What the drive said about itself, printed on its label.
private struct DriveLabel: View {
    let report: ReportText
    @State private var showsSerial = false

    var body: some View {
        LabelText(title: report.model, subtitle: report.kind)
        if let life = report.lifeUsed {
            VStack(alignment: .leading, spacing: 7) {
                Text("**\(life)%** of its write life used")
                CellGauge(percent: life, meaning: "Write life used")
            }
        } else if let why = report.lifeMissing {
            Text(why).foregroundStyle(Theme.faintPrint)
        }
        Spacer(minLength: 0)
        // Below each other on a stick, whose label is narrower, if they need it.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) { firmware; Spacer(minLength: 8); serial }
            VStack(alignment: .leading, spacing: 4) { firmware; serial }
        }
        .font(.system(size: 12))
        .lineLimit(1)
    }

    @ViewBuilder private var firmware: some View {
        if let f = report.firmware { Text("Firmware \(f)").foregroundStyle(Theme.faintPrint) }
    }
    @ViewBuilder private var serial: some View {
        if let serial = report.serial {
            // Hidden at first, so a screenshot is safe to share.
            if showsSerial { Text(serial).textSelection(.enabled) } else {
                Button("Show serial number") { showsSerial = true }.buttonStyle(.plain).foregroundStyle(Theme.usedCell)
            }
        }
    }
}

struct LabelText: View {
    let title, subtitle: String
    var volumes: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 18, weight: .semibold)).textSelection(.enabled)
            Text(subtitle).foregroundStyle(Theme.faintPrint)
            if let volumes { Text(volumes).foregroundStyle(Theme.faintPrint).lineLimit(2).accessibilityLabel("Mounted as \(volumes)") }
        }
    }
}

// MARK: - Gauges

/// 100 flash cells, one for each percent.
struct CellGauge: View {
    let percent: Int
    let meaning: String
    /// On the page, and not on a printed label, which stays light in dark mode.
    var isOnPage = false

    var body: some View {
        let filled = min(max(percent, 0), 100)
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<4, id: \.self) { row in
                GridRow {
                    ForEach(0..<25, id: \.self) { column in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(color(row * 25 + column < filled))
                            .frame(height: isOnPage ? 11 : 8)
                    }
                }
            }
        }
        // Wider, and the cells would be dashes.
        .frame(maxWidth: isOnPage ? 380 : nil)
        .accessibilityElement()
        .accessibilityLabel(meaning)
        .accessibilityValue("\(percent) percent")
    }

    private func color(_ isFilled: Bool) -> Color {
        if isOnPage { return isFilled ? Theme.done : Theme.toCome }
        return isFilled ? Theme.usedCell : Theme.freeCell
    }
}

/// How far a job has come. The same for a self-test, a check, a rescue and an image.
struct JobGauge: View {
    /// nil: it hasn't said so yet.
    let percent: Int?
    /// "read", "copied": what the percentage counts.
    let what: String
    var more: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let percent { Text("**\(percent)%** \(what)") + Text(more.map { ", \($0)" } ?? "") } else { Text("Waiting for the first progress report") }
            CellGauge(percent: percent ?? 0, meaning: "\(what.prefix(1).uppercased() + what.dropFirst()) so far", isOnPage: true)
                .animation(.easeOut(duration: 0.4), value: percent)
        }
        .monospacedDigit()
    }
}

// MARK: - Drawings

struct DriveDrawing<Label: View>: View {
    @ViewBuilder var label: Label

    var body: some View {
        VStack(alignment: .leading, spacing: 14) { label }
            .foregroundStyle(Theme.print)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .background(Theme.paper, in: RoundedRectangle(cornerRadius: 3))
            .padding(EdgeInsets(top: 20, leading: 20, bottom: 26, trailing: 20))
            .background {
                RoundedRectangle(cornerRadius: 12).fill(Theme.metal)
                    .overlay(alignment: .topLeading) { screw }
                    .overlay(alignment: .topTrailing) { screw }
                    .overlay(alignment: .bottomLeading) { screw }
                    .overlay(alignment: .bottomTrailing) { screw }
                    .accessibilityHidden(true)
            }
            // The SATA connector.
            .overlay(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.connector)
                    .frame(width: 124, height: 14).offset(y: 7)
                    .accessibilityHidden(true)
            }
            .padding(.bottom, 7)
    }

    private var screw: some View { Circle().fill(Theme.screw).frame(width: 9, height: 9).padding(6) }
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

/// Space on the label that nothing has been printed in yet.
struct BlankSpace: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 3)
            .strokeBorder(Theme.freeCell, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}

/// The same things in the size of a sidebar icon.
struct SmallPicture: View {
    enum What { case drive, stick, card, file }
    let what: What

    init(_ what: What) { self.what = what }
    init(_ kind: DeviceKind) { what = kind == .drive ? .drive : kind == .flashDrive ? .stick : .card }

    var body: some View {
        Group {
            switch what {
            case .drive:
                // Not with its connector: that would be a computer on its stand.
                RoundedRectangle(cornerRadius: 2.5).fill(Theme.metal).frame(width: 24, height: 18)
                    .overlay { paper.padding(2.5) }
                    .overlay {
                        VStack(spacing: 1.5) {
                            HStack(spacing: 1.5) { ForEach(0..<4, id: \.self) { cell(Theme.usedCell, $0) } }
                            HStack(spacing: 1.5) { ForEach(0..<4, id: \.self) { cell(Theme.freeCell, $0) } }
                        }
                    }
            case .stick:
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Theme.metal).frame(width: 18, height: 11).overlay { paper.padding(2.5) }
                    Rectangle().fill(Theme.connector).frame(width: 6, height: 7)
                }
            case .card:
                CutCorner(cut: 5, radius: 2).fill(Theme.metal).frame(width: 16, height: 20)
                    .overlay(alignment: .bottom) { paper.frame(width: 11, height: 10).padding(.bottom, 2.5) }
            case .file:
                // An image: the cells of a device on a sheet of paper.
                CutCorner(cut: 5, radius: 2).fill(Theme.paper).overlay { CutCorner(cut: 5, radius: 2).stroke(Theme.screw, lineWidth: 1) }
                    .frame(width: 16, height: 20)
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 1.5) {
                            ForEach(0..<2, id: \.self) { _ in HStack(spacing: 1.5) { ForEach(0..<3, id: \.self) { _ in Rectangle().fill(Theme.usedCell).frame(width: 2.5, height: 2.5) } } }
                        }
                        .padding(.bottom, 4)
                    }
            }
        }
        .frame(width: 26, height: 22)
        .accessibilityHidden(true)
    }

    private var paper: some View { RoundedRectangle(cornerRadius: 1).fill(Theme.paper) }
    private func cell(_ color: Color, _ number: Int) -> some View { Rectangle().fill(color).frame(width: 2.5, height: 2.5) }
}
