import AppCore
import SwiftUI

struct Sidebar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List(selection: $model.selection) {
            if !model.rescues.isEmpty {
                SwiftUI.Section(rescues) {
                    ForEach(model.rescues) { r in
                        // Two copies of the same stick have the same name.
                        let isTwin = model.rescues.contains { $0 !== r && $0.name == r.name }
                        RescueRow(rescue: r, showsFile: isTwin, selected: model.selection == .rescue(r.id)).tag(AppModel.Selection.rescue(r.id))
                    }
                }
            }
            ForEach(model.groups) { group in
                SwiftUI.Section(group.title) {
                    ForEach(group.drives) { drive in
                        let report = model.latest(drive).map { ReportText($0.report) }
                        let condition = model.condition(drive)
                        Row(condition: condition, title: report?.model ?? drive.title,
                            subtitle: "\(drive.size), \(condition.word)", selected: model.selection == .drive(drive.id))
                            .tag(AppModel.Selection.drive(drive.id))
                            .contextMenu {
                                FinderItems(model: model, drive: drive)
                                if model.canUnmount(drive) { Button("Unmount") { Task { await model.unmount(drive) } } }
                            }
                    }
                }
            }
            if !model.absent.isEmpty {
                SwiftUI.Section("Not connected") {
                    ForEach(model.absent) { r in
                        let text = ReportText(r.report)
                        Row(condition: .known(text.verdict), title: text.model,
                            subtitle: "Read \(r.date.formatted(date: .abbreviated, time: .omitted))",
                            selected: model.selection == .saved(r.folder))
                            .tag(AppModel.Selection.saved(r.folder))
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var rescues: String {
        let images = model.rescues.filter(\.isImage).count, one = model.rescues.count == 1
        return images == 0 ? (one ? "Rescue" : "Rescues") : images == model.rescues.count ? (one ? "Image" : "Images") : "Rescues and Images"
    }

    struct Row: View {
        let condition: Condition
        /// Instead of the condition's own.
        var symbol: String?
        let title, subtitle: String
        let selected: Bool
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            HStack(spacing: 6) {
                if condition == .busy {
                    ProgressView().controlSize(.small).frame(width: 24)
                } else {
                    // The selected row takes the user's accent color, which can be the symbol's own: a white
                    // disc keeps a green check visible on green.
                    Image(systemName: symbol ?? condition.symbol).foregroundStyle(symbol != nil && selected ? .white : condition.color).font(.system(size: symbol == nil ? 15 : 13))
                        .background { if selected, symbol == nil { Circle().fill(.white).padding(-1.5) } }
                        .environment(\.colorScheme, selected ? .light : scheme)
                        .frame(width: 24)                 // room for the disc: the list cuts off what sticks out
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 3)
            .accessibilityElement(children: .combine)
        }
    }
}
