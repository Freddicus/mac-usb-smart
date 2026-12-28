import AppCore
import MacSmartCore
import SwiftUI

/// What is connected, by kind, then what is being rescued. The pictures say what each thing is, and a symbol at the end
/// how it's doing, for those of which anything is known.
struct Sidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let drives = model.drives.filter { $0.kind == .drive }, media = model.drives.filter { $0.kind != .drive }
        List(selection: $model.selection) {
            if !drives.isEmpty { SwiftUI.Section("Drives") { ForEach(drives) { row($0) } } }
            if !media.isEmpty { SwiftUI.Section("Flash drives and cards") { ForEach(media) { row($0) } } }
            if !model.rescues.isEmpty {
                SwiftUI.Section(rescues) {
                    ForEach(model.rescues) { r in
                        // Two copies of the same stick have the same name.
                        let isTwin = model.rescues.contains { $0 !== r && $0.name == r.name }
                        RescueRow(rescue: r, showsFile: isTwin).tag(AppModel.Selection.rescue(r.id))
                    }
                }
            }
            if !model.absent.isEmpty {
                SwiftUI.Section("Not connected") {
                    ForEach(model.absent) { r in
                        let text = ReportText(r.report)
                        Row(picture: SmallPicture(DeviceKind.drive), title: text.model, subtitle: "Read \(r.date.formatted(date: .abbreviated, time: .omitted))",
                            badge: .condition(.known(text.verdict)), isAway: true)
                            .tag(AppModel.Selection.saved(r.folder))
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ drive: DriveInfo) -> some View {
        Row(picture: SmallPicture(drive.kind), title: model.latest(drive).map { ReportText($0.report).model } ?? drive.title,
            subtitle: model.sidebarLine(drive), badge: model.sidebarBadge(drive))
            .tag(AppModel.Selection.drive(drive.id))
            .contextMenu {
                FinderItems(model: model, drive: drive)
                if model.canUnmount(drive) { Button("Unmount") { Task { await model.unmount(drive) } } }
            }
    }

    private var rescues: String {
        let images = model.rescues.filter(\.isImage).count, one = model.rescues.count == 1
        return images == 0 ? (one ? "Rescue" : "Rescues") : images == model.rescues.count ? (one ? "Image" : "Images") : "Rescues and images"
    }

    struct Row: View {
        let picture: SmallPicture
        let title, subtitle: String
        var badge: Status?
        var isAway = false

        var body: some View {
            HStack(spacing: 8) {
                picture.opacity(isAway ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if badge == .condition(.busy) {
                    ProgressView().controlSize(.small)
                } else if let badge {
                    // The selected row takes the user's accent color, which can be the symbol's own: a disc in the
                    // color of the page keeps a green check visible on green.
                    Image(systemName: badge.symbol).font(.system(size: 14)).foregroundStyle(badge.color)
                        .background { Circle().fill(Theme.ground).padding(-1) }
                        .accessibilityLabel(badge.word)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
    }
}

extension AppModel {
    /// Under a device's name: what is going on, else what is wrong, else what Finder calls it.
    func sidebarLine(_ drive: DriveInfo) -> String {
        if let job, job.drive.id == drive.id {
            switch (job.stopping, job.progress.step) {
            case (true, _), (_, .stopping): return "Stopping"
            case (_, .checking(let p)): return "Checking, \(p)%"
            case (_, .testing(let p)): return p.map { "Testing itself, \($0)%" } ?? "Testing itself"
            default: return job.progress.operation == .check ? "Checking" : "Reading"
            }
        }
        if mounting == drive.id { return "macOS is mounting it" }
        let c = condition(drive)
        switch c {
        case .known(.watch), .known(.failing), .known(.unknown), .damaged: return "\(drive.size), \(c.word)"
        case .unread where drive.volumes.isEmpty: return "\(drive.size), \(c.word)"
        default: return "\(drive.size), \(drive.volumeList ?? "not mounted")"
        }
    }

    /// nil where there is nothing to say yet: a stick that nobody checked is neither good nor bad.
    func sidebarBadge(_ drive: DriveInfo) -> Status? {
        if mounting == drive.id { return .condition(.busy) }
        let c = condition(drive)
        return c == .unchecked ? nil : .condition(c)
    }
}
