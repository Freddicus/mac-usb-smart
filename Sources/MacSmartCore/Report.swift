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
    public var selfTestLog: [UInt8]?
    /// The first sector of the extended self-test log; read only if the standard one says nothing.
    public var selfTestLogExtended: [UInt8]?
    /// The adapter didn't answer even the first commands (not saved in a dump).
    public var adapterSilent = false

    public init() {}

    public enum File {
        public static let inquiry = "inquiry.bin"
        public static let identify = "identify.bin"
        public static let returnStatusSense = "return-status-sense.bin"
        public static let smartData = "smart-data.bin"
        public static let smartThresholds = "smart-thresholds.bin"
        public static let selfTestLog = "self-test-log.bin"
        public static let selfTestLogExtended = "self-test-log-extended.bin"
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
        p.selfTestLog = read(File.selfTestLog)
        p.selfTestLogExtended = read(File.selfTestLogExtended)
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
    /// The drive's self-test log, newest first. nil when it wasn't read.
    public var selfTests: [SelfTest]?
    /// How much of a self-test is left, if one was running during the read.
    public var selfTestPercentLeft: Int?
    /// How the last self-test failed, from the SMART data's status byte. It counts if the log doesn't show the failure.
    public var selfTestFailure: String?
    public var summary: Summary
    /// Things that went wrong while reading (failed commands, bad checksums).
    public var problems: [String] = []
    /// Where attribute names and raw formats came from.
    public var attributeNames = AttributeNamesInfo(source: "generic")
    /// True when the adapter answered nothing at all (a transport problem, not the drive).
    public var adapterSilent = false
    /// Integrity of what was read; an incomplete page counts as a bad checksum. Either one means
    /// the verdict can't be trusted.
    public var identifyChecksumValid: Bool?
    public var smartChecksumValid: Bool?
    public var thresholdsChecksumValid: Bool?
    /// True when sound thresholds were read for at least one attribute.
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

    public struct AttributeNamesInfo: Codable, Equatable, Sendable {
        /// "drivedb" (smartmontools' database) or "generic" (built-in table).
        public var source: String
        public var databaseVersion: String?
        public var databasePath: String?
        /// The drivedb family that matched this drive, if any.
        public var driveFamily: String?
        /// The database's warning for this drive model/firmware, if any.
        public var warning: String?
        /// Why the generic table was used (e.g. smartmontools not installed).
        public var note: String?
    }

    public struct Attribute: Codable, Equatable, Sendable {
        public var id: Int
        public var name: String
        /// Raw value formatted as smartctl would (drivedb format, or the generic default).
        public var rawDisplay: String = ""
        public var format: String = RawFormat.raw48.rawValue
        /// True when the drive's own drivedb entry defines this attribute.
        public var definedForDrive = false
        /// The raw value in the drive entry's byte order (equals `raw` when it gives none).
        public var orderedRaw: UInt64?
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

        public init(level: String, message: String, attributeID: Int? = nil) {
            self.level = level
            self.message = message
            self.attributeID = attributeID
        }
    }
}

// MARK: - Building

extension DriveReport {
    /// Where to get attribute names: smartmontools' database, or the built-in table.
    public enum NameSource: Sendable {
        case drivedb(DriveDB, path: String)
        case generic(note: String?)
    }

    public static func build(transport: String?, pages: RawPages, problems: [String] = [],
                             names: NameSource = .generic(note: nil)) -> DriveReport {
        var r = DriveReport(summary: Summary(verdict: "unknown"))
        r.transport = transport
        r.problems = problems
        r.adapterSilent = pages.adapterSilent

        if let b = pages.inquiry, let q = InquiryData(b) {
            r.bridge = Bridge(vendor: q.vendor, product: q.product, revision: q.revision)
        }
        let id = pages.identify.flatMap(IdentifyData.init)
        /// Record a page that is shorter than a sector. The transport reports success with missing
        /// data when the data phase stalls but the command's status is good.
        func incomplete(_ page: [UInt8]?, _ name: String) -> Bool {
            guard let page, page.count != 512 else { return false }
            r.problems.append("\(name): incomplete, the adapter returned \(page.count) of 512 bytes")
            return true
        }
        if incomplete(pages.identify, "IDENTIFY data") { r.identifyChecksumValid = false }
        if let id {
            r.drive = Drive(model: id.model, serial: id.serial, firmware: id.firmware, capacityBytes: id.capacityBytes,
                            logicalSectorSize: id.logicalSectorSize, rotationRate: id.rotationRate,
                            isSolidState: id.rotationRate == 1,
                            smartSupported: id.smartSupported, smartEnabled: id.smartEnabled)
            r.identifyChecksumValid = id.checksumValid
            if id.checksumValid == false { r.problems.append("IDENTIFY data has a bad checksum; values may be garbled") }
        }
        let naming: AttributeNaming
        switch names {
        case .drivedb(let db, let path):
            naming = id.map { AttributeNaming.forDrive(model: $0.model, firmware: $0.firmware, db: db) } ?? .generic
            r.attributeNames = AttributeNamesInfo(source: naming.source.rawValue, databaseVersion: db.version, databasePath: path,
                                                  driveFamily: naming.family, warning: naming.warning,
                                                  note: naming.source == .generic ? "the database has no DEFAULT entry" : nil)
        case .generic(let note):
            naming = .generic
            r.attributeNames = AttributeNamesInfo(source: "generic", note: note)
        }
        let rotation = id?.rotationRate ?? 0

        if let s = pages.returnStatusSense, let regs = Sense.ataRegisters(s) {
            switch Sense.health(from: regs) {
            case .passed: r.selfAssessment = "passed"
            case .failing: r.selfAssessment = "failing"
            case .unknown:
                // A real ATA reply always has DRDY (status bit 6) set. All-zero registers mean the
                // bridge claimed to return them but didn't (seen on a JMicron JMS578); smartctl calls
                // this "ATA output registers missing". The verdict then rests on the attributes.
                let empty = regs.status & 0x40 == 0 && regs.lbaMid == 0 && regs.lbaHigh == 0
                r.selfAssessment = empty ? "not reported" : "unknown"
            }
        }
        if incomplete(pages.smartData, "SMART data") { r.smartChecksumValid = false }
        if incomplete(pages.smartThresholds, "SMART thresholds") { r.thresholdsChecksumValid = false }
        r.selfTests = SelfTestLogs(pages).best?.tests
        if r.selfTests == nil, pages.selfTestLog != nil || pages.selfTestLogExtended != nil {
            r.problems.append("The drive's self-test log is incomplete or damaged; not used")
        }
        if let b = pages.smartData, var smart = SMARTData(b) {
            if smart.checksumValid {
                if smart.selfTestRunning { r.selfTestPercentLeft = smart.selfTestPercentLeft }
                let last = SelfTest(typeCode: 0, status: smart.selfTestStatus, hours: 0, lba: 0)
                if last.result == "failed" { r.selfTestFailure = last.detail }
            }
            if let t = pages.smartThresholds, t.count == 512 {
                let valid = t.reduce(UInt8(0)) { $0 &+ $1 } == 0
                r.thresholdsChecksumValid = valid
                // Garbled thresholds could fail a good drive or pass a bad one, so they aren't used.
                if valid {
                    smart.applyThresholds(t)
                    r.thresholdsRead = smart.attributes.contains { $0.threshold != nil }
                } else {
                    r.problems.append("SMART thresholds have a bad checksum; not used")
                }
            }
            r.smartChecksumValid = smart.checksumValid
            if !smart.checksumValid { r.problems.append("SMART data has a bad checksum; values may be garbled") }
            r.attributes = smart.attributes.map { a in
                let def = naming.resolve(id: Int(a.id), rotationRate: rotation)
                let bytes = RawAttributeBytes(raw: a.rawBytes, reserved: a.reserved, current: a.current, worst: a.worst)
                return Attribute(id: Int(a.id), name: def.name,
                                 rawDisplay: RawValue.format(bytes, format: def.format, byteOrder: def.byteOrder),
                                 format: def.format.rawValue, definedForDrive: def.fromDriveEntry,
                                 orderedRaw: def.byteOrder.map { RawValue.value(bytes, format: def.format, byteOrder: $0) },
                                 current: Int(a.current), worst: Int(a.worst),
                                 threshold: a.threshold.map(Int.init), raw: a.raw,
                                 rawHex: a.rawBytes.reversed().map { String(format: "%02x", $0) }.joined(),
                                 prefailure: a.isPrefailure,
                                 failed: a.failingNow ? "now" : a.failedInPast ? "past" : nil)
            }
        }
        for page in pages.deviceStatistics.keys.sorted() {
            _ = incomplete(pages.deviceStatistics[page], "Device Statistics page \(page)")
            r.statistics += DeviceStatistics.parse(page: page, pages.deviceStatistics[page]!).map {
                Statistic(page: $0.page, offset: $0.offset, name: $0.name, value: $0.value)
            }
        }
        r.summary = assess(r)
        r.selfTests = r.selfTests?.map { t in
            var t = t
            t.powerOnHours = SelfTest.unwrap(loggedHours: t.loggedHours, now: r.summary.powerOnHours)
            return t
        }
        return r
    }

    /// Attribute 202 means "percent of life used" only on Crucial/Micron SSDs, and not on the
    /// early Crucial M225, whose Indilinx controller counts flash error bits there.
    var isCrucialOrMicron: Bool {
        guard let m = drive?.model.uppercased() else { return false }
        if m.hasPrefix("CRUCIAL_CT") && m.hasSuffix("M225") { return false }
        return m.hasPrefix("CT") || m.hasPrefix("M4-") || m.hasPrefix("MTFD") || m.contains("CRUCIAL") || m.contains("MICRON")
    }

    func attribute(_ id: Int) -> Attribute? { attributes.first { $0.id == id } }

    // The verdict uses the same rules with or without drivedb. The database can only
    // (a) say that a drive's own entry repurposes an ID, which then isn't checked, and
    // (b) supply a byte order or a time unit that the generic table can't know.

    /// The attribute with this ID unless the drive's own drivedb entry renames it to something
    /// that matches none of `words` (vendors reuse IDs). Generic and DEFAULT names always pass.
    func attribute(_ id: Int, meaning words: [String]) -> Attribute? {
        guard let a = attribute(id) else { return nil }
        // Case-sensitive: drivedb names are consistently capitalized, and short tokens like
        // "_UE_" must not match inside unrelated words.
        if a.definedForDrive && !words.contains(where: { a.name.contains($0) }) { return nil }
        return a
    }

    /// The part of a raw value (in the entry's byte order, if it gives one) that is the count.
    /// The bits above it hold something else, which `rawDisplay` shows in parentheses.
    static func count(_ a: Attribute) -> UInt64 {
        let v = a.orderedRaw ?? a.raw
        switch RawFormat(rawValue: a.format) ?? .raw48 {
        case .raw16Raw16: return v & 0xFFFF
        case .raw24Raw8: return v & 0xFF_FFFF
        default: return v & 0xFFFF_FFFF
        }
    }

    /// Power-on hours from attribute 9. Only a drive's own entry can say the counter is in
    /// minutes/seconds/half-minutes; otherwise it is a count of hours, as without drivedb.
    static func hours(_ a: Attribute) -> UInt64? {
        let v = a.orderedRaw ?? a.raw
        guard a.definedForDrive else { return count(a) }
        switch RawFormat(rawValue: a.format) ?? .raw48 {
        case .min2hour: return ((v & 0xFFFF) + (((v >> 16) & 0xFFFF) << 16)) / 60
        case .sec2hour: return v / 3600
        case .halfmin2hour: return v / 120
        case .msec24hour32, .raw24Raw8, .raw48: return count(a)
        default: return nil
        }
    }

    /// Temperature-type attributes: by ID (190/194, unless the drive's entry renamed them),
    /// by format, or by name. Used to treat a threshold hit as "ran hot", never as failing.
    func isTemperature(_ a: Attribute) -> Bool {
        if a.format == RawFormat.tempminmax.rawValue || a.format == RawFormat.temp10x.rawValue { return true }
        if a.name.contains("Temp") { return true }
        return (a.id == 190 || a.id == 194) && !a.definedForDrive
    }

    /// Stricter, for the summary's reading: excludes things like "Drive_Temp_Warning" counts.
    func isTemperatureReading(_ a: Attribute) -> Bool {
        if a.format == RawFormat.tempminmax.rawValue || a.format == RawFormat.temp10x.rawValue { return true }
        if a.name.contains("Temperature") { return true }
        return (a.id == 190 || a.id == 194) && !a.definedForDrive
    }
    func statistic(page: Int, offset: Int) -> UInt64? { statistics.first { $0.page == page && $0.offset == offset }?.value }

    static func assess(_ r: DriveReport) -> Summary {
        var s = Summary(verdict: "unknown")
        let ssd = r.drive?.isSolidState == true
        let sectorSize = UInt64(r.drive?.logicalSectorSize ?? 512)

        // Life used: the standard statistic, plus an attribute whose raw value is "percent used"
        // per the drive's own drivedb entry (or, without drivedb, Crucial/Micron's 202).
        if let v = r.statistic(page: 7, offset: 0x08) {
            s.lifeUsedSources.append(LifeSource(source: "Device Statistics", percent: Int(v)))
        }
        // Crucial/Micron's 202 raw value is percent used whatever drivedb calls it
        // (Perc_Rated_Life_Used, Percent_Lifetime_Remain, ...), so that rule doesn't depend on it.
        if ssd, r.isCrucialOrMicron, let a = r.attribute(202), a.raw <= 100 {
            s.lifeUsedSources.append(LifeSource(source: "attribute 202", percent: Int(a.raw)))
        }
        let usedNames: Set<String> = ["Perc_Rated_Life_Used", "Percent_Lifetime_Used"]
        for a in r.attributes where ssd && a.definedForDrive && usedNames.contains(a.name) && a.raw <= 100
            && !(a.id == 202 && r.isCrucialOrMicron) {
            s.lifeUsedSources.append(LifeSource(source: "attribute \(a.id)", percent: Int(a.raw)))
        }
        s.lifeUsedPercent = s.lifeUsedSources.map(\.percent).max()

        s.powerOnHours = r.statistic(page: 1, offset: 0x10) ?? r.attribute(9, meaning: ["Power_On"]).flatMap(DriveReport.hours)
        s.powerCycles = r.statistic(page: 1, offset: 0x08) ?? r.attribute(12, meaning: ["Power_Cycle"]).map { $0.orderedRaw ?? $0.raw }
        s.bytesWritten = r.statistic(page: 1, offset: 0x18).map { $0.multipliedReportingOverflow(by: sectorSize).partialValue }
        s.bytesRead = r.statistic(page: 1, offset: 0x28).map { $0.multipliedReportingOverflow(by: sectorSize).partialValue }
        // 194 first, then 190 (as without drivedb), then any other temperature-type attribute.
        let temps = [r.attribute(194), r.attribute(190)].compactMap { $0 }.filter(r.isTemperatureReading)
            + r.attributes.filter { $0.id != 194 && $0.id != 190 && r.isTemperatureReading($0) }
        if let a = temps.first {
            let t = a.format == RawFormat.temp10x.rawValue ? Int(a.raw & 0xFFFF) / 10 : Int(Int8(bitPattern: UInt8(a.raw & 0xFF)))
            if (1...100).contains(t) { s.temperatureCelsius = t }
        }

        var f: [Finding] = []
        func add(_ level: String, _ msg: String, _ id: Int? = nil) { f.append(Finding(level: level, message: msg, attributeID: id)) }

        if r.selfAssessment == "failing" {
            add("failing", "The drive's own health check says it is failing. Copy anything important off it now.")
        }
        // Like smartctl's overall health: only pre-failure attributes at threshold mean failing.
        // Temperature attributes "fail" when a drive merely ran hot, so they are only notes.
        for a in r.attributes where a.failed != nil {
            let now = a.failed == "now"
            if r.isTemperature(a) {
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
        if let t = SelfTestLog.standingFailure(r.selfTests ?? []) {
            let sector = t.failingSector.map { " at sector \(Fmt.int($0))" } ?? ""
            add("warning", "The drive failed its own \(t.type) self-test (\(t.detail ?? "no reason given")\(sector)). Back up this drive.")
        } else if let why = r.selfTestFailure {
            add("warning", "The drive's last self-test failed (\(why)). Back up this drive.")
        }
        if let left = r.selfTestPercentLeft { add("note", "A self-test is running: \(left)% left.") }
        // Counters checked only where the attribute's name says it means what we think.
        func count(_ id: Int, _ words: String...) -> UInt64? {
            guard let a = r.attribute(id, meaning: words) else { return nil }
            let n = DriveReport.count(a)
            return n > 0 ? n : nil
        }
        if let w = r.attributeNames.warning {
            add("note", "smartmontools' database has a note for this drive: \(w)")
        }
        /// Some SSDs reuse these IDs. Unless this model's own database entry settles the meaning,
        /// keep the warning (it may be real) but say so.
        func doubt(_ id: Int) -> String {
            guard (r.drive?.rotationRate ?? 0) <= 1, r.attributeNames.driveFamily == nil else { return "" }
            return " Some SSDs use attribute \(id) for something else, and "
                + (r.attributeNames.source == "drivedb" ? "smartmontools' database has no entry for this model."
                   : "only smartmontools' database can tell; it wasn't used.")
        }
        // Word lists cover the names drivedb.h gives these IDs when they keep their meaning.
        if let n = count(5, "Realloc", "Retired", "Retried", "Bad_Bl") {
            add("warning", "\(n) reallocated sector\(n == 1 ? "" : "s"): the drive has replaced areas that went bad. Watch whether this grows.", 5)
        }
        if let a = r.attribute(5), !a.definedForDrive, a.raw > DriveReport.count(a) {
            add("note", "Attribute 5's raw value holds more than the count of reallocated sectors (\(a.rawDisplay.isEmpty ? "\(a.raw)" : a.rawDisplay)). "
                + "What the rest means on this model isn't known.", 5)
        }
        if let n = count(197, "Pending", "Unc", "Read_Failure") {
            add("warning", "\(n) sector\(n == 1 ? "" : "s") waiting to be reallocated (unreadable right now). Back up this drive.\(doubt(197))", 197)
        }
        if let n = count(198, "Uncor", "Offline_Unc", "UErr", "UNC") {
            add("warning", "\(n) uncorrectable sector\(n == 1 ? "" : "s") found by the drive's offline scan. Back up this drive.\(doubt(198))", 198)
        }
        if let n = count(187, "Uncorr", "Unc_", "_UE_") ?? r.statistic(page: 4, offset: 0x08).flatMap({ $0 > 0 ? $0 : nil }) {
            add("warning", "\(n) read error\(n == 1 ? "" : "s") the drive could not correct.", 187)
        }
        if let n = count(199, "CRC") {
            add("note", "\(n) USB/SATA link error\(n == 1 ? "" : "s") (CRC). Usually a cable or adapter problem, not the drive.", 199)
        }
        if ssd {
            for id in [171, 172, 181, 182] {
                guard let a = r.attribute(id, meaning: ["Fail"]) else { continue }
                if r.attributeNames.source == "drivedb" && !a.name.contains("Fail") { continue }
                let n = DriveReport.count(a)
                guard n > 0, n < 1_000_000 else { continue }   // larger raw values are vendor-packed, not counts
                add("note", "\(n) flash program/erase failure\(n == 1 ? "" : "s"): blocks the drive retired. Normal in small numbers; worth watching if it climbs.", id)
                break
            }
        }
        if let life = s.lifeUsedPercent {
            if life >= 100 { add("warning", "The drive has used \(life)% of its rated write endurance.") }
            else if life >= 80 { add("note", "The drive has used \(life)% of its rated write endurance.") }
        }

        // Enough trustworthy data to call a drive healthy: a clear self-assessment, or attributes
        // with their thresholds. Garbled pages never produce "healthy".
        let garbled = r.smartChecksumValid == false || r.identifyChecksumValid == false
        // Bad thresholds weren't used, so what the attributes themselves warn about still stands.
        let thresholdsGarbled = r.thresholdsChecksumValid == false
        let warned = f.contains { $0.level == "warning" }
        let judged = r.selfAssessment == "passed" || r.selfAssessment == "failing"
            || (!r.attributes.isEmpty && r.thresholdsRead && r.smartChecksumValid == true)
        if garbled || thresholdsGarbled {
            add("warning", "Some data was incomplete or failed its checksum, so this report can't be trusted fully. Read the drive again.")
        }
        s.findings = f
        // The drive's own "failing" comes from the sense data, independent of the SMART page.
        if r.selfAssessment == "failing" || (f.contains(where: { $0.level == "failing" }) && !garbled) { s.verdict = "failing" }
        else if garbled { s.verdict = "unknown" }
        else if warned { s.verdict = "watch" }
        else if thresholdsGarbled { s.verdict = "unknown" }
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
        row("Drive's own check:", selfAssessment == "not reported"
            ? "not reported by this adapter (verdict is from the attributes)"
            : selfAssessment ?? "not available")
        if let tests = selfTests { row("Last self-test:", tests.first.map(DriveReport.describe) ?? "none recorded") }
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

    /// "extended, passed at 8,499 hours"
    static func describe(_ t: SelfTest) -> String {
        let hours = t.powerOnHours ?? UInt64(t.loggedHours)
        var when = "at \(Fmt.int(hours)) hours"
        if hours != UInt64(t.loggedHours) { when += " or earlier" }      // the log keeps only 16 bits
        if t.typeCode == 0 && t.result == "unknown" { return when + "; the drive kept no type or result" }
        return "\(t.type), " + (t.result == "failed" ? "FAILED" + (t.detail.map { " (\($0))" } ?? "") : t.result) + " " + when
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
                let raw = a.rawDisplay.isEmpty ? "\(a.raw)" : a.rawDisplay
                lines.append(String(format: "%3d %@ %03d   %03d   %@    %@  %@", a.id,
                                    a.name.padding(toLength: 24, withPad: " ", startingAt: 0),
                                    a.current, a.worst, thresh, fail.padding(toLength: 6, withPad: " ", startingAt: 0), raw))
            }
            let n = attributeNames
            if n.source == "drivedb" {
                lines.append("Names: smartmontools drivedb \(n.databaseVersion ?? "")"
                             + (n.driveFamily.map { " (\($0))" } ?? " (no entry for this model; defaults)"))
            } else {
                lines.append("Names: generic\(n.note.map { " (\($0))" } ?? ""); vendors reuse some IDs with other meanings and units.")
            }
        }
        if !statistics.isEmpty {
            lines.append("")
            lines.append("Device statistics")
            for s in statistics { lines.append("  " + s.name.padding(toLength: 46, withPad: " ", startingAt: 0) + Fmt.int(s.value)) }
        }
        if let tests = selfTests, !tests.isEmpty {
            lines.append("")
            lines.append("Self-tests, newest first")
            for t in tests {
                lines.append("  " + DriveReport.describe(t) + (t.failingSector.map { ", first bad sector \(Fmt.int($0))" } ?? ""))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Locale-independent formatting so output (and tests) are stable.
public enum Fmt {
    public static func int(_ v: UInt64) -> String {
        let s = String(v)
        var out = ""
        for (i, c) in s.enumerated() {
            if i > 0 && (s.count - i) % 3 == 0 { out.append(",") }
            out.append(c)
        }
        return out
    }

    /// Decimal units, like drive makers and Finder: 1 TB = 10^12 bytes.
    public static func bytes(_ v: UInt64) -> String {
        let units = ["bytes", "KB", "MB", "GB", "TB", "PB", "EB"]
        var x = Double(v), i = 0
        while x >= 1000 && i < units.count - 1 { x /= 1000; i += 1 }
        if i == 0 { return "\(v) bytes" }
        return String(format: x >= 100 ? "%.0f %@" : "%.1f %@", x, units[i])
    }
}

extension DriveReport {
    /// Every command goes to the adapter's first logical unit. When it presents several drives
    /// (a two-bay dock, say), the report must not pass for all of them.
    public static func unreadDrivesProblem(physicalDisks: [String]) -> String? {
        guard physicalDisks.count > 1 else { return nil }
        return "this adapter has \(physicalDisks.count) drives (\(physicalDisks.sorted().joined(separator: ", "))), "
            + "but only the first one it offers was read; this report says nothing about the others"
    }
}
