// A read check in the window's words.

import Foundation
import MacSmartCore

public struct CheckText: Equatable, Sendable {
    public let headline, explanation: String
    public let facts: [ReportText.Fact]
    /// Worth saying, but no reason to worry yet.
    public let notes: [String]

    public init(_ r: ReadCheckReport) {
        let noun = r.device.kind.noun
        let all = ReportText.size(r.result.bytesRead)
        let areas = r.result.unreadable.count
        switch r.outcome {
        case .passed:
            headline = "All of it could be read"
            explanation = r.device.kind == .drive ? "macsmart read all \(all) without an error."
                : "macsmart read all \(all) without an error. That’s a good sign but no promise: a \(noun) can fail without warning."
        case .errors:
            headline = "Copy your files off it now"
            explanation = "\(areas) area\(areas == 1 ? "" : "s") can’t be read, up to \(ReportText.size(r.unreadableBytes)) in all. "
                + "Files there may be damaged. Copy what you need, then stop using this \(noun)."
        case .incomplete:
            headline = "The check didn’t finish"
            explanation = "\(r.cutShort ?? "") The \(all) that macsmart did read was fine."
        }
        let speed = r.bytesPerSecond.map { ReportText.size(UInt64($0)) + "/s" } ?? "Too quick to tell"
        let slow = r.result.slow.count
        facts = [.init(label: "Average speed", value: speed),
                 .init(label: "Took", value: ReadCheckReport.duration(r.result.seconds)),
                 .init(label: "Slow spots", value: slow == 0 ? "None" : "\(slow)")]
        var n: [String] = []
        if r.outcome == .errors, let why = r.cutShort { n.append(why) }
        if slow > 0 { n.append("Slow spots can be early signs of wear, or just the \(noun) or the Mac being busy.") }
        let again = r.result.retried
        if again > 0 { n.append("\(again) place\(again == 1 ? "" : "s") could only be read at the second try. Check it again to see if that grows.") }
        if let caveat = r.capacityCaveat { n.append(caveat) }
        notes = n
    }
}
