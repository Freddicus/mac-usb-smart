import AppCore
import SwiftUI

/// The answer, first and largest.
struct Headline: View {
    let condition: Condition
    /// Instead of the condition's own symbol, on screens that aren't about a drive.
    var symbol: String?
    let title, text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 13) {
                Image(systemName: symbol ?? condition.symbol)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(condition.color)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 32, weight: .semibold)).tracking(-0.6)
                    .foregroundStyle(condition == .known(.failing) ? Theme.failing : Theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(text).font(.system(size: 15)).foregroundStyle(Theme.secondary)
                .frame(maxWidth: 620, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct Section<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct Paragraph: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).lineSpacing(3).frame(maxWidth: 620, alignment: .leading) }
}

/// The drive on the left, what is known about it on the right; stacked in a narrow window.
struct DriveRow<Label: View, Detail: View>: View {
    let caption: String
    @ViewBuilder var label: Label
    @ViewBuilder var detail: Detail

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 44) {
                drive
                detail.frame(minWidth: 320, idealWidth: 320, maxWidth: 520, alignment: .topLeading)
            }
            VStack(alignment: .leading, spacing: 28) { drive; detail }
        }
    }

    private var drive: some View {
        VStack(spacing: 10) {
            DriveDrawing { label }
            Text(caption).font(.system(size: 12)).foregroundStyle(Theme.secondary)
        }
        .frame(width: 340)
    }
}

struct FactGrid: View {
    let facts: [ReportText.Fact]
    var columns = 2

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .topLeading), count: columns),
                  alignment: .leading, spacing: 22) {
            ForEach(facts) { f in
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.label).foregroundStyle(Theme.secondary)
                    Text(f.value).font(.system(size: 21, weight: .medium)).monospacedDigit()
                    if let note = f.note { Text(note).font(.system(size: 12)).foregroundStyle(Theme.secondary) }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct FindingRow: View {
    let finding: ReportText.Finding

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if finding.level != .note {
                Image(systemName: finding.level == .failing ? Condition.known(.failing).symbol : Condition.known(.watch).symbol)
                    .foregroundStyle(finding.level == .failing ? Theme.failing : Theme.watch)
                    .accessibilityLabel(finding.level == .failing ? "Failing" : "Warning")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.title).fontWeight(.medium)
                if let d = finding.detail { Text(d).foregroundStyle(Theme.secondary).lineSpacing(2) }
            }
            .frame(maxWidth: 620, alignment: .leading)
        }
    }
}

struct TroubleNote: View {
    let trouble: AppModel.Trouble

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.watch).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(trouble.title).fontWeight(.semibold)
                Text(trouble.text).lineSpacing(2).textSelection(.enabled)
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension DriveInfo {
    var size: String { capacity > 0 ? ReportText.size(capacity) : "Drive" }
    /// "Jam Pool", or nil when nothing on the drive is mounted.
    var volumeList: String? { volumes.isEmpty ? nil : volumes.formatted(.list(type: .and)) }
}
