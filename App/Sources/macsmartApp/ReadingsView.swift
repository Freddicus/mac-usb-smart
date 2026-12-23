// Every attribute and statistic the drive reported, for people who know what they are looking for.

import AppCore
import MacSmartCore
import SwiftUI

struct ReadingsView: View {
    @Environment(\.dismiss) private var dismiss
    let report: DriveReport

    private struct Row: Identifiable {
        let a: DriveReport.Attribute
        var id: Int { a.id }
        var name: String { a.name.replacingOccurrences(of: "_", with: " ") }
        var state: String { a.failed == "now" ? "At its limit" : a.failed == "past" ? "Was at its limit" : "" }
        var limit: String { a.threshold.map(String.init) ?? "" }
        var raw: String { a.rawDisplay.isEmpty ? String(a.raw) : a.rawDisplay }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("All readings").font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text("Health counts down from 100 or 200 towards the limit. The value is the drive’s own count, and what it means depends on the maker.")
                    .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(EdgeInsets(top: 20, leading: 20, bottom: 14, trailing: 20))
            Table(report.attributes.map(Row.init)) {
                TableColumn("ID") { Text("\($0.id)").monospacedDigit().foregroundStyle(Theme.secondary) }.width(34)
                TableColumn("Reading") { r in
                    HStack(spacing: 6) {
                        Text(r.name)
                        if !r.state.isEmpty { Text(r.state).foregroundStyle(r.a.prefailure ? Theme.failing : Theme.watch).fontWeight(.medium) }
                    }
                }.width(min: 200, ideal: 260)
                TableColumn("Health") { Text("\($0.a.current)").monospacedDigit() }.width(50)
                TableColumn("Worst") { Text("\($0.a.worst)").monospacedDigit() }.width(50)
                TableColumn("Limit") { Text($0.limit).monospacedDigit() }.width(50)
                TableColumn("Value") { Text($0.raw).monospacedDigit().textSelection(.enabled) }.width(min: 130, ideal: 170)
            }
            .frame(minHeight: 240)
            if !report.statistics.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Device statistics").font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 5) {
                        ForEach(Array(report.statistics.enumerated()), id: \.offset) { _, s in
                            GridRow {
                                Text(s.name)
                                Text(Fmt.int(s.value)).monospacedDigit().gridColumnAlignment(.trailing).textSelection(.enabled)
                            }
                        }
                    }
                }
                .padding(EdgeInsets(top: 14, leading: 20, bottom: 4, trailing: 20))
            }
            HStack {
                Text(source).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 720, height: 680)
    }

    private var source: String {
        let n = report.attributeNames
        guard n.source == "drivedb" else { return "Generic names. Install smartmontools for names that fit this drive." }
        return "Names from smartmontools’ database" + (n.driveFamily.map { " for \($0)" } ?? "")
    }
}
