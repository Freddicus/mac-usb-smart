import AppCore
import SwiftUI

/// The first thing on every page: the answer, why, and what to do about it. The one blue button of a page is here,
/// unless it answers a question further down.
struct Headline<Actions: View>: View {
    /// nil: it's no status, only a title.
    let status: Status?
    let title, text: String
    /// What to know before clicking one of its buttons.
    var trouble: AppModel.Trouble?
    @ViewBuilder var actions: Actions

    init(_ status: Status?, title: String, text: String, trouble: AppModel.Trouble? = nil, @ViewBuilder actions: () -> Actions) {
        self.status = status
        self.title = title
        self.text = text
        self.trouble = trouble
        self.actions = actions()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 11) {
                if let status {
                    Image(systemName: status.symbol)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(status.color)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 29, weight: .semibold)).tracking(-0.5)
                    .foregroundStyle(status == .condition(.known(.failing)) || status == .condition(.damaged) ? Theme.failing : Theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            if !text.isEmpty {
                Text(text).font(.system(size: 15)).lineSpacing(2).foregroundStyle(Theme.secondary)
                    .frame(maxWidth: 620, alignment: .leading)
            }
            if let trouble { TroubleNote(trouble: trouble).padding(.top, 10) }
            if Actions.self != EmptyView.self { HStack(spacing: 10) { actions }.controlSize(.large).padding(.top, 10) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension Headline where Actions == EmptyView {
    init(_ status: Status?, title: String, text: String, trouble: AppModel.Trouble? = nil) {
        self.init(status, title: title, text: text, trouble: trouble) {}
    }
}

/// What the symbol before a title says. There is none for decoration.
enum Status: Equatable {
    case condition(Condition)
    /// The device isn't there for macOS, which may be fine.
    case unmounted
    /// macOS doesn't know what is on it, or didn't say.
    case unopened
    case needsApproval, paused, problem

    var symbol: String {
        switch self {
        case .condition(let c): c.symbol
        case .unmounted: "eject.circle.fill"
        case .unopened: "questionmark.circle.fill"
        case .needsApproval: "lock.circle.fill"
        case .paused: "pause.circle.fill"
        case .problem: "exclamationmark.triangle.fill"
        }
    }
    var word: String {
        switch self {
        case .condition(let c): c.word
        case .unmounted: "not mounted"
        case .unopened: "not opened"
        case .needsApproval: "needs your approval"
        case .paused: "paused"
        case .problem: "needs a look"
        }
    }
    var color: Color {
        switch self {
        case .condition(let c): c.color
        case .problem: Theme.watch
        case .unmounted, .unopened, .needsApproval, .paused: Theme.secondary
        }
    }
}

/// One more thing that can be done with a device. Each is a row in one list, so that a new one doesn't need a
/// place of its own on the page.
struct PageAction: Identifiable {
    let title, text: String
    var warning: String?
    let buttons: AnyView
    let id: String

    /// `id`: for several with the same title.
    init<B: View>(_ title: String, _ text: String, warning: String? = nil, id: String? = nil, @ViewBuilder buttons: () -> B) {
        self.title = title
        self.text = text
        self.warning = warning
        self.id = id ?? title
        self.buttons = AnyView(buttons())
    }
}

/// What it is, what it takes, and the button in the same column every time.
struct ActionList: View {
    var title: String?
    let actions: [PageAction]

    var body: some View {
        if !actions.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let title { SectionTitle(title).padding(.bottom, 10) }
                ForEach(actions) { row($0) }
            }
            .frame(maxWidth: Page<EmptyView>.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ a: PageAction) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 28) {
                    words(a).frame(minWidth: 260, idealWidth: 260, maxWidth: 560, alignment: .leading)
                    Spacer(minLength: 0)
                    buttons(a)
                }
                VStack(alignment: .leading, spacing: 10) { words(a); buttons(a) }
            }
            .padding(.vertical, 13)
        }
        .accessibilityElement(children: .contain)
    }

    private func words(_ a: PageAction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(a.title).fontWeight(.medium)
            Text(a.text).foregroundStyle(Theme.secondary).lineSpacing(2)
            if let w = a.warning { Text(w).foregroundStyle(Theme.watch).lineSpacing(2) }
        }
    }
    private func buttons(_ a: PageAction) -> some View { HStack(spacing: 10) { a.buttons }.controlSize(.large).fixedSize() }
}

struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader) }
}

struct Section<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(title)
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

struct FactGrid: View {
    let facts: [ReportText.Fact]
    var columns = 2

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .topLeading), count: columns),
                  alignment: .leading, spacing: 22) {
            ForEach(facts) { f in
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.label).foregroundStyle(Theme.secondary)
                    // "Not reported" isn't a number, and shouldn't look as important as one.
                    Text(f.value).font(.system(size: f.isMissing ? 15 : 21, weight: f.isMissing ? .regular : .medium)).monospacedDigit()
                        .foregroundStyle(f.isMissing ? Theme.secondary : Theme.ink)
                        .frame(minHeight: 25, alignment: .leading)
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
