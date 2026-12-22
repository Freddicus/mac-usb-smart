// A drive report built from raw pages, a plain-English assessment of it, and three
// renderers: summary (default), details, and JSON. Pure: no hardware, so it can be
// built from a live read or from a saved --dump folder, and tested against fixtures.

import Foundation

// MARK: - Raw pages (what the transport read; also the --dump folder layout)

public struct RawPages: Equatable, Sendable {
    public var inquiry: [UInt8]?
    public var identify: [UInt8]?
    public var returnStatusSense: [UInt8]?
    public var smartData: [UInt8]?
    public var smartThresholds: [UInt8]?
    public var deviceStatistics: [Int: [UInt8]] = [:]
    /// The adapter didn't answer even the first commands (not saved in a dump).
    public var adapterSilent = false

    public init() {}

    public enum File {
        public static let inquiry = "inquiry.bin"
        public static let identify = "identify.bin"
        public static let returnStatusSense = "return-status-sense.bin"
        public static let smartData = "smart-data.bin"
        public static let smartThresholds = "smart-thresholds.bin"
        public static func deviceStatistics(page: Int) -> String { "devstat-page\(page).bin" }
        public static let statisticsPages = [1, 4, 7]
    }

    /// Load a folder written by `--dump`. Missing files stay nil.
    public static func load(directory: URL) -> RawPages {
        func read(_ name: String) -> [UInt8]? {
            (try? Data(contentsOf: directory.appendingPathComponent(name))).map { [UInt8]($0) }
        }
        var p = RawPages()
        p.inquiry = read(File.inquiry)
        p.identify = read(File.identify)
        p.returnStatusSense = read(File.returnStatusSense)
        p.smartData = read(File.smartData)
        p.smartThresholds = read(File.smartThresholds)
        for page in File.statisticsPages {
            if let b = read(File.deviceStatistics(page: page)) { p.deviceStatistics[page] = b }
        }
        return p
    }
}

// MARK: - Report

public struct DriveReport: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var transport: String?
    public var bridge: Bridge?
    public var drive: Drive?
    /// The drive's own verdict from SMART RETURN STATUS: "passed", "failing" or "unknown".
    public var selfAssessment: String?
    public var attributes: [Attribute] = []
    public var statistics: [Statistic] = []
    public var summary: Summary
    /// Things that went wrong while reading (failed commands, bad checksums).
    public var problems: [String] = []
    /// True when the adapter answered nothing at all (a transport problem, not the drive).
    public var adapterSilent = false
    /// Integrity of what was read; a bad checksum means the verdict can't be trusted.
    public var identifyChecksumValid: Bool?
    public var smartChecksumValid: Bool?
    public var thresholdsRead = false

    public struct Bridge: Codable, Equatable, Sendable {
        public var vendor, product, revision: String
    }

    public struct Drive: Codable, Equatable, Sendable {
        public var model, serial, firmware: String
        public var capacityBytes: UInt64
        public var logicalSectorSize: Int
        /// 1 = solid state, 0 = not reported, otherwise RPM.
        public var rotationRate: Int
        public var isSolidState: Bool
        public var smartSupported, smartEnabled: Bool
    }

    public struct Attribute: Codable, Equatable, Sendable {
        public var id: Int
        public var name: String
        public var current, worst: Int
        public var threshold: Int?
        public var raw: UInt64
        public var rawHex: String
        public var prefailure: Bool
        /// "now", "past" or nil, as smartctl's WHEN_FAILED column.
        public var failed: String?
    }

    public struct Statistic: Codable, Equatable, Sendable {
        public var page, offset: Int
        public var name: String
        public var value: UInt64
    }

    public struct Summary: Codable, Equatable, Sendable {
        /// "healthy", "watch", "failing" or "unknown".
        public var verdict: String
        public var lifeUsedPercent: Int?
        public var lifeUsedSources: [LifeSource] = []
        public var powerOnHours: UInt64?
        public var powerCycles: UInt64?
        /// From the Device Statistics log only; vendor attributes use inconsistent units.
        public var bytesWritten: UInt64?
        public var bytesRead: UInt64?
        public var temperatureCelsius: Int?
        public var findings: [Finding] = []
    }

    public struct LifeSource: Codable, Equatable, Sendable {
        public var source: String
        public var percent: Int
    }

    public struct Finding: Codable, Equatable, Sendable {
        /// "failing", "warning" or "note".
        public var level: String
        public var message: String
        public var attributeID: Int?
    }
}

// MARK: - Building

extension DriveReport {
    public static func build(transport: String?, pages: RawPages, problems: [String] = []) -> DriveReport {
        var r = DriveReport(summary: Summary(verdict: "unknown"))
        r.transport = transport
        r.problems = problems
        r.adapterSilent = pages.adapterSilent

        if let b = pages.inquiry, let q = InquiryData(b) {
            r.bridge = Bridge(vendor: q.vendor, product: q.product, revision: q.revision)
        }
        let id = pages.identify.flatMap(IdentifyData.init)
        if let id {
            r.drive = Drive(model: id.model, serial: id.serial, firmware: id.firmware, capacityBytes: id.capacityBytes,
                            logicalSectorSize: id.logicalSectorSize, rotationRate: id.rotationRate,
                            isSolidState: id.rotationRate == 1,
                            smartSupported: id.smartSupported, smartEnabled: id.smartEnabled)
            r.identifyChecksumValid = id.checksumValid
            if id.checksumValid == false { r.problems.append("IDENTIFY data has a bad checksum; values may be garbled") }
        }
        if let s = pages.returnStatusSense, let regs = Sense.ataRegisters(s) {
            switch Sense.health(from: regs) {
            case .passed: r.selfAssessment = "passed"
            case .failing: r.selfAssessment = "failing"
            case .unknown: r.selfAssessment = "unknown"
            }
        }
        if let b = pages.smartData, var smart = SMARTData(b) {
            if let t = pages.smartThresholds, t.count == 512 { smart.applyThresholds(t); r.thresholdsRead = true }
            r.smartChecksumValid = smart.checksumValid
            if !smart.checksumValid { r.problems.append("SMART data has a bad checksum; values may be garbled") }
            r.attributes = smart.attributes.map { a in
                Attribute(id: Int(a.id), name: AttributeNames.name(a.id), current: Int(a.current), worst: Int(a.worst),
                          threshold: a.threshold.map(Int.init), raw: a.raw,
                          rawHex: a.rawBytes.reversed().map { String(format: "%02x", $0) }.joined(),
                          prefailure: a.isPrefailure,
                          failed: a.failingNow ? "now" : a.failedInPast ? "past" : nil)
            }
        }
        for page in pages.deviceStatistics.keys.sorted() {
            r.statistics += DeviceStatistics.parse(page: page, pages.deviceStatistics[page]!).map {
                Statistic(page: $0.page, offset: $0.offset, name: $0.name, value: $0.value)
            }
        }
        r.summary = assess(r)
        return r
    }

    /// Attribute 202 means "percent of life used" only on Crucial/Micron SSDs.
    var isCrucialOrMicron: Bool {
        guard let m = drive?.model.uppercased() else { return false }
        return m.hasPrefix("CT") || m.hasPrefix("M4-") || m.hasPrefix("MTFD") || m.contains("CRUCIAL") || m.contains("MICRON")
    }

    func attribute(_ id: Int) -> Attribute? { attributes.first { $0.id == id } }
    func statistic(page: Int, offset: Int) -> UInt64? { statistics.first { $0.page == page && $0.offset == offset }?.value }

    static func assess(_ r: DriveReport) -> Summary {
        var s = Summary(verdict: "unknown")
        let ssd = r.drive?.isSolidState == true
        let sectorSize = UInt64(r.drive?.logicalSectorSize ?? 512)

        // Life used: the standard statistic, plus Crucial/Micron-style attribute 202 on SSDs.
        if let v = r.statistic(page: 7, offset: 0x08) {
            s.lifeUsedSources.append(LifeSource(source: "Device Statistics", percent: Int(v)))
        }
        if ssd, r.isCrucialOrMicron, let a = r.attribute(202), a.raw <= 100 {
            s.lifeUsedSources.append(LifeSource(source: "attribute 202", percent: Int(a.raw)))
        }
        s.lifeUsedPercent = s.lifeUsedSources.map(\.percent).max()

        s.powerOnHours = r.statistic(page: 1, offset: 0x10) ?? r.attribute(9).map { $0.raw & 0xFFFF_FFFF }
        s.powerCycles = r.statistic(page: 1, offset: 0x08) ?? r.attribute(12)?.raw
        s.bytesWritten = r.statistic(page: 1, offset: 0x18).map { $0.multipliedReportingOverflow(by: sectorSize).partialValue }
        s.bytesRead = r.statistic(page: 1, offset: 0x28).map { $0.multipliedReportingOverflow(by: sectorSize).partialValue }
        if let t = (r.attribute(194) ?? r.attribute(190)).map({ Int($0.raw & 0xFF) }), (1...100).contains(t) {
            s.temperatureCelsius = t
        }

        var f: [Finding] = []
        func add(_ level: String, _ msg: String, _ id: Int? = nil) { f.append(Finding(level: level, message: msg, attributeID: id)) }

        if r.selfAssessment == "failing" {
            add("failing", "The drive's own health check says it is failing. Copy anything important off it now.")
        }
        // Like smartctl's overall health: only pre-failure attributes at threshold mean failing.
        // Temperature attributes "fail" when a drive merely ran hot, so they are only notes.
        let temperatureIDs: Set<Int> = [190, 194]
        for a in r.attributes where a.failed != nil {
            let now = a.failed == "now"
            if temperatureIDs.contains(a.id) {
                add("note", "\(a.name) (\(a.id)) \(now ? "is" : "was once") past its limit: the drive \(now ? "is running" : "ran") hot.", a.id)
            } else if a.prefailure {
                add(now ? "failing" : "warning",
                    now ? "\(a.name) (\(a.id)) is at or below its failure threshold."
                        : "\(a.name) (\(a.id)) dropped to its failure threshold at some point in the past.", a.id)
            } else {
                add(now ? "warning" : "note",
                    "\(a.name) (\(a.id)) \(now ? "is" : "was once") at its threshold (an age/usage attribute, not a failure predictor).", a.id)
            }
        }
        func count(_ id: Int) -> UInt64? { r.attribute(id).map { $0.raw & 0xFFFF_FFFF }.flatMap { $0 > 0 ? $0 : nil } }
        if let n = count(5) {
            add("warning", "\(n) reallocated sector\(n == 1 ? "" : "s"): the drive has replaced areas that went bad. Watch whether this grows.", 5)
        }
        if let n = count(197) {
            add("warning", "\(n) sector\(n == 1 ? "" : "s") waiting to be reallocated (unreadable right now). Back up this drive.", 197)
        }
        if let n = count(198) {
            add("warning", "\(n) uncorrectable sector\(n == 1 ? "" : "s") found by the drive's offline scan. Back up this drive.", 198)
        }
        if let n = count(187) ?? r.statistic(page: 4, offset: 0x08).flatMap({ $0 > 0 ? $0 : nil }) {
            add("warning", "\(n) read error\(n == 1 ? "" : "s") the drive could not correct.", 187)
        }
        if let n = count(199) {
            add("note", "\(n) USB/SATA link error\(n == 1 ? "" : "s") (CRC). Usually a cable or adapter problem, not the drive.", 199)
        }
        if ssd {
            let fails = [171, 172, 181, 182].compactMap { id in count(id).map { (id, $0) } }
                .filter { $0.1 < 1_000_000 }   // larger raw values are vendor-packed, not counts
            if let (id, n) = fails.first {
                add("note", "\(n) flash program/erase failure\(n == 1 ? "" : "s"): blocks the drive retired. Normal in small numbers; worth watching if it climbs.", id)
            }
        }
        if let life = s.lifeUsedPercent {
            if life >= 100 { add("warning", "The drive has used \(life)% of its rated write endurance.") }
            else if life >= 80 { add("note", "The drive has used \(life)% of its rated write endurance.") }
        }

        // Enough trustworthy data to call a drive healthy: a clear self-assessment, or attributes
        // with their thresholds. Garbled pages never produce "healthy".
        let garbled = r.smartChecksumValid == false || r.identifyChecksumValid == false
        let judged = r.selfAssessment == "passed" || r.selfAssessment == "failing"
            || (!r.attributes.isEmpty && r.thresholdsRead && r.smartChecksumValid == true)
        if garbled {
            add("warning", "Some data failed its checksum, so these numbers may be garbled. Read the drive again.")
        }
        s.findings = f
        // The drive's own "failing" comes from the sense data, independent of the SMART page.
        if r.selfAssessment == "failing" || (f.contains(where: { $0.level == "failing" }) && !garbled) { s.verdict = "failing" }
        else if garbled { s.verdict = "unknown" }
        else if f.contains(where: { $0.level == "warning" }) { s.verdict = "watch" }
        else if judged { s.verdict = "healthy" }
        return s
    }
}

// MARK: - Rendering

public enum ReportFormat { case summary, details }

extension DriveReport {
    public func render(_ format: ReportFormat) -> String {
        var out = renderSummary()
        if format == .details { out += "\n" + renderDetails() }
        return out
    }

    public func renderJSON() -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(self)) ?? Data("{}".utf8), as: UTF8.self)
    }

    func renderSummary() -> String {
        var lines: [String] = []
        if let d = drive {
            let kind = d.isSolidState ? "SSD" : d.rotationRate > 1 ? "\(d.rotationRate) rpm HDD" : "drive"
            lines.append("\(d.model)  \(Fmt.bytes(d.capacityBytes)) \(kind)")
        } else if adapterSilent {
            lines.append("The adapter did not answer; nothing was read from the drive.")
        } else {
            lines.append("Drive did not answer IDENTIFY; this adapter may not support SAT pass-through.")
        }
        var via: [String] = []
        if let b = bridge { via.append("\(b.vendor) \(b.product)".trimmingCharacters(in: .whitespaces)) }
        if let t = transport { via.append(t) }
        if !via.isEmpty { lines.append("via " + via.joined(separator: ", ")) }
        lines.append("")

        let verdictText: String = switch summary.verdict {
        case "healthy": "HEALTHY"
        case "watch": "WATCH: see below"
        case "failing": "FAILING: copy your data off this drive"
        default: "UNKNOWN: not enough data to judge"
        }
        lines.append("Verdict:            " + verdictText)
        func row(_ k: String, _ v: String) { lines.append(k.padding(toLength: 20, withPad: " ", startingAt: 0) + v) }
        row("Drive's own check:", selfAssessment ?? "not available")
        if let life = summary.lifeUsedPercent {
            let srcs = summary.lifeUsedSources
            let detail = Set(srcs.map(\.percent)).count > 1
                ? "  (" + srcs.map { "\($0.source): \($0.percent)%" }.joined(separator: ", ") + ")" : ""
            row("Life used:", "\(life)%" + detail)
        }
        if let h = summary.powerOnHours {
            row("Powered on:", "\(Fmt.int(h)) hours" + (h >= 8766 ? String(format: " (%.1f years)", Double(h) / 8766) : h >= 48 ? " (\(h / 24) days)" : ""))
        }
        if let w = summary.bytesWritten { row("Data written:", Fmt.bytes(w)) }
        if let rd = summary.bytesRead { row("Data read:", Fmt.bytes(rd)) }
        if let c = summary.powerCycles { row("Power cycles:", Fmt.int(c)) }
        row("Temperature:", summary.temperatureCelsius.map { "\($0) °C" } ?? "not reported")

        if !summary.findings.isEmpty {
            lines.append("")
            for f in summary.findings {
                let tag = f.level == "note" ? "note" : f.level == "warning" ? "WARNING" : "FAILING"
                lines.append("  [\(tag)] \(f.message)")
            }
        }
        if !problems.isEmpty {
            lines.append("")
            for p in problems { lines.append("  problem: \(p)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func renderDetails() -> String {
        var lines: [String] = []
        func row(_ k: String, _ v: String) { lines.append(k.padding(toLength: 19, withPad: " ", startingAt: 0) + v) }
        if let t = transport { row("Transport:", t) }
        if let b = bridge { row("Bridge:", "\(b.vendor) \(b.product) rev \(b.revision)") }
        if let d = drive {
            row("Model:", d.model)
            row("Serial:", d.serial)
            row("Firmware:", d.firmware)
            row("Capacity:", "\(Fmt.int(d.capacityBytes)) bytes [\(Fmt.bytes(d.capacityBytes))]")
            if d.logicalSectorSize != 512 { row("Sector size:", "\(d.logicalSectorSize) bytes") }
            row("Rotation:", d.isSolidState ? "Solid State Device" : d.rotationRate == 0 ? "not reported" : "\(d.rotationRate) rpm")
            row("SMART:", "\(d.smartSupported ? "supported" : "NOT supported"), \(d.smartEnabled ? "enabled" : "disabled")")
        }
        if !attributes.isEmpty {
            lines.append("")
            lines.append("ID# ATTRIBUTE_NAME           VALUE WORST THRESH FAIL     RAW_VALUE")
            for a in attributes {
                let thresh = a.threshold.map { String(format: "%03d", $0) } ?? "---"
                let fail = a.failed == "now" ? "NOW" : a.failed == "past" ? "Past" : "-"
                // Temperatures: just the current reading, as smartctl prints it.
                let raw = (a.id == 190 || a.id == 194) ? "\(a.raw & 0xFF)" : "\(a.raw)"
                lines.append(String(format: "%3d %@ %03d   %03d   %@    %@  %@", a.id,
                                    a.name.padding(toLength: 24, withPad: " ", startingAt: 0),
                                    a.current, a.worst, thresh, fail.padding(toLength: 6, withPad: " ", startingAt: 0), raw))
            }
            lines.append("Attribute names are generic; vendors reuse some IDs with other meanings and units.")
        }
        if !statistics.isEmpty {
            lines.append("")
            lines.append("Device statistics")
            for s in statistics { lines.append("  " + s.name.padding(toLength: 46, withPad: " ", startingAt: 0) + Fmt.int(s.value)) }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Locale-independent formatting so output (and tests) are stable.
enum Fmt {
    static func int(_ v: UInt64) -> String {
        let s = String(v)
        var out = ""
        for (i, c) in s.enumerated() {
            if i > 0 && (s.count - i) % 3 == 0 { out.append(",") }
            out.append(c)
        }
        return out
    }

    /// Decimal units, like drive makers and Finder: 1 TB = 10^12 bytes.
    static func bytes(_ v: UInt64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB", "PB", "EB"]
        var x = Double(v), i = 0
        while x >= 1000 && i < units.count - 1 { x /= 1000; i += 1 }
        if i == 0 { return "\(v) bytes" }
        return String(format: x >= 100 ? "%.0f %@" : "%.1f %@", x, units[i])
    }
}
