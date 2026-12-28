// A drive report in the window's words. The verdict and the findings come from MacSmartCore;
// nothing here judges a drive.

import Foundation
import MacSmartCore

public enum Verdict: String, Sendable { case healthy, watch, failing, unknown }

public struct ReportText: Equatable, Sendable {
    public struct Fact: Equatable, Sendable, Identifiable {
        public var label, value: String
        public var note: String?
        /// The value only says that there is none.
        public var isMissing: Bool
        public var id: String { label }

        public init(label: String, value: String, note: String? = nil, isMissing: Bool = false) {
            self.isMissing = isMissing
            self.label = label
            self.value = value
            self.note = note
        }
    }
    public struct Finding: Equatable, Sendable, Identifiable {
        public enum Level: String, Sendable { case failing, warning, note }
        public var id: Int
        public var level: Level
        public var title: String
        public var detail: String?
    }

    public let verdict: Verdict
    public let headline, explanation: String
    /// What is printed on the drive's label.
    public let model, kind: String
    public let firmware, serial: String?
    /// Percent of the rated write endurance, 0 to 100 and sometimes beyond.
    public let lifeUsed: Int?
    /// Why there is no wear gauge.
    public let lifeMissing: String?
    public let facts: [Fact]
    public let findings: [Finding]
    /// What went wrong during the read.
    public let problems: [String]
    /// There is no verdict, and another read may bring one.
    public let isWorthAnotherRead: Bool

    public init(_ r: DriveReport) {
        let v = Verdict(rawValue: r.summary.verdict) ?? .unknown
        verdict = v
        let checkPassed = r.selfAssessment == "passed"
        isWorthAnotherRead = v == .unknown && (r.adapterSilent || r.drive != nil && r.drive?.smartEnabled != false)
        switch v {
        case .healthy:
            headline = "This drive is healthy"
            explanation = checkPassed ? "The drive’s own check passed, and macsmart found no warnings."
                : "macsmart found no warnings. This adapter doesn’t pass on the drive’s own check."
        case .watch:
            headline = "Back up this drive and keep an eye on it"
            explanation = "It still works, but it shows signs of trouble. Read it again in a few weeks to see if they grow."
        case .failing:
            headline = "Copy your data off this drive now"
            explanation = r.selfAssessment == "failing" ? "The drive’s own health check says it is failing."
                : "A reading that predicts failure has reached its limit."
        case .unknown where r.adapterSilent:
            headline = "The adapter didn’t answer"
            explanation = "Unplug the adapter, plug it back in and read the drive again. This says nothing about the drive itself."
        case .unknown:
            headline = "macsmart can’t tell how this drive is doing"
            explanation = r.drive == nil ? "The adapter didn’t pass on the drive’s health data. Another adapter may."
                : r.drive?.smartEnabled == false ? "The drive doesn’t offer health data, or has it turned off."
                : "Some of the drive’s health data was missing or damaged. Read the drive again."
        }

        model = r.drive?.model ?? "Unknown drive"
        kind = r.drive.map { ReportText.kind(capacity: $0.capacityBytes, solidState: $0.isSolidState, rpm: $0.rotationRate) } ?? ""
        firmware = r.drive.flatMap { $0.firmware.isEmpty ? nil : $0.firmware }
        serial = r.drive.flatMap { $0.serial.isEmpty ? nil : $0.serial }
        lifeUsed = r.summary.lifeUsedPercent
        lifeMissing = r.summary.lifeUsedPercent != nil || (r.attributes.isEmpty && r.statistics.isEmpty) ? nil
            : r.drive?.isSolidState == true ? "This drive doesn’t say how much of its write life is used."
            : (r.drive?.rotationRate ?? 0) > 1 ? "Hard drives don’t report how much life is left." : nil

        let s = r.summary
        let missing = "Not reported"
        var f: [Fact] = []
        f.append(Fact(label: "Powered on", value: s.powerOnHours.map(ReportText.age) ?? missing,
                      note: s.powerOnHours.flatMap { $0 >= 48 ? "\(Fmt.int($0)) hours" : nil }, isMissing: s.powerOnHours == nil))
        f.append(Fact(label: "Power cycles", value: s.powerCycles.map(Fmt.int) ?? missing, isMissing: s.powerCycles == nil))
        if s.bytesWritten != nil || r.drive?.isSolidState == true {
            f.append(Fact(label: "Data written", value: s.bytesWritten.map(ReportText.size) ?? missing, isMissing: s.bytesWritten == nil))
        }
        if s.bytesRead != nil || r.drive?.isSolidState == true {
            f.append(Fact(label: "Data read", value: s.bytesRead.map(ReportText.size) ?? missing, isMissing: s.bytesRead == nil))
        }
        f.append(Fact(label: "Temperature", value: s.temperatureCelsius.map { "\($0) °C" } ?? missing, isMissing: s.temperatureCelsius == nil))
        f.append(ReportText.lastSelfTest(r.selfTests))
        facts = f.allSatisfy { $0.value == missing } ? [] : f

        findings = s.findings.enumerated().map { i, x in
            let (title, detail) = ReportText.split(x.message)
            return Finding(id: i, level: .init(rawValue: x.level) ?? .note, title: title, detail: detail)
        }
        problems = r.problems.map(ReportText.typographic)
    }

    /// Why a finished read is no report at all: the drive never identified itself. Such a read must
    /// not take the place of the drive's last good report.
    public static func failure(_ r: DriveReport) -> String? {
        guard r.drive == nil else { return nil }
        var unknown = r
        unknown.summary.verdict = "unknown"
        let t = ReportText(unknown)
        return r.adapterSilent ? t.headline + ". " + t.explanation : t.explanation
    }

    public func fact(_ label: String) -> Fact? { facts.first { $0.label == label } }

    static func lastSelfTest(_ tests: [SelfTest]?) -> Fact {
        let label = "Last self-test"
        guard let tests else { return Fact(label: label, value: "Not reported", isMissing: true) }
        guard let t = tests.first else { return Fact(label: label, value: "None recorded", isMissing: true) }
        let hours = Fmt.int(t.powerOnHours ?? UInt64(t.loggedHours))
        guard !(t.typeCode == 0 && t.result == "unknown") else {
            return Fact(label: label, value: "Unknown", note: "At \(hours) hours; the drive kept no result", isMissing: true)
        }
        return Fact(label: label, value: t.result.prefix(1).uppercased() + t.result.dropFirst(),
                    note: "\(t.type.prefix(1).uppercased() + t.type.dropFirst()), at \(hours) hours")
    }

    static func age(hours: UInt64) -> String {
        if hours < 48 { return hours == 1 ? "1 hour" : "\(hours) hours" }
        let days = hours / 24
        if days < 365 { return "\(days) days" }
        return String(format: "%.1f years", Double(hours) / 8766)
    }

    /// "17.2 TB", and "1 TB" rather than "1.0 TB".
    public static func size(_ bytes: UInt64) -> String { Fmt.bytes(bytes).replacingOccurrences(of: ".0 ", with: " ") }

    static func kind(capacity: UInt64, solidState: Bool, rpm: Int) -> String {
        if solidState { return size(capacity) + " solid state drive" }
        return rpm > 1 ? size(capacity) + " hard drive, \(Fmt.int(UInt64(rpm))) rpm" : size(capacity) + " drive"
    }

    /// The core's findings are one string: "what: why" or "What. What to do."
    static func split(_ message: String) -> (title: String, detail: String?) {
        let text = typographic(message)
        let cuts = [": ", ". "].compactMap { text.range(of: $0) }
        guard let cut = cuts.min(by: { $0.lowerBound < $1.lowerBound }) else {
            return (text.hasSuffix(".") ? String(text.dropLast()) : text, nil)
        }
        let rest = text[cut.upperBound...]
        return (String(text[..<cut.lowerBound]), rest.prefix(1).uppercased() + rest.dropFirst())
    }

    /// One of the command's messages, as a sentence of its own.
    public static func sentence(_ s: String) -> String { let t = typographic(s); return t.prefix(1).uppercased() + t.dropFirst() }

    static func typographic(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "’") }

    /// The full report, without the drive's serial number, to paste somewhere public.
    public static func shareable(_ report: DriveReport) -> String {
        var r = report
        let serial = r.drive?.serial ?? ""
        r.drive?.serial = "(left out)"
        let text = r.render(.details)
        // In case a problem or a database note repeats it.
        return serial.count < 4 ? text : text.replacingOccurrences(of: serial, with: "(left out)")
    }
}
