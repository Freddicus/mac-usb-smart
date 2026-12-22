// smartmontools' drive database (drivedb.h): per-model SMART attribute names and raw-value
// formats. Loaded at runtime from a smartmontools install; never bundled (it is GPL).
// Without it, the built-in generic names are used (`AttributeNames`).
//
// The file is a C array of 5-string entries:
//   { "family", "model regex", "firmware regex", "warning", "presets" },
// where each field may be several adjacent string literals. Presets are smartctl options;
// only "-v ID,FORMAT[:BYTEORDER][,NAME[,HDD|SSD]]" matters here.
// Semantics follow smartctl: the first ATA entry whose model regex matches the whole model
// (and firmware regex, if any) wins; its -v options override the DEFAULT entry's.

import Foundation

// MARK: - Raw formats

public enum RawFormat: String, CaseIterable, Sendable, Codable {
    case raw8, raw16, raw48, hex48, raw56, hex56, raw64, hex64
    case raw16Raw16 = "raw16(raw16)", raw16Avg16 = "raw16(avg16)", raw24Raw8 = "raw24(raw8)"
    case raw24Raw24 = "raw24/raw24", raw24Raw32 = "raw24/raw32"
    case sec2hour, min2hour, halfmin2hour, msec24hour32, tempminmax, temp10x

    /// smartctl's default byte order (most significant first) when an entry gives none.
    var defaultByteOrder: String {
        switch self {
        case .raw64, .hex64: return "543210wv"
        case .raw56, .hex56, .raw24Raw32, .msec24hour32: return "r543210"
        default: return "543210"
        }
    }
}

/// How to show one attribute.
public struct AttributeDef: Equatable, Sendable {
    public var name: String?
    public var format: RawFormat
    /// Bytes most significant first: 0-5 raw bytes, r reserved, v current, w worst, z zero.
    public var byteOrder: String?
    public var hddOnly = false
    public var ssdOnly = false

    public init(name: String?, format: RawFormat, byteOrder: String? = nil, hddOnly: Bool = false, ssdOnly: Bool = false) {
        self.name = name; self.format = format; self.byteOrder = byteOrder; self.hddOnly = hddOnly; self.ssdOnly = ssdOnly
    }
}

/// The bytes of one SMART attribute entry needed for formatting.
public struct RawAttributeBytes: Equatable, Sendable {
    public var raw: [UInt8]     // 6 bytes, little-endian as on the wire
    public var reserved: UInt8
    public var current: UInt8
    public var worst: UInt8

    public init(raw: [UInt8], reserved: UInt8 = 0, current: UInt8 = 0, worst: UInt8 = 0) {
        self.raw = raw; self.reserved = reserved; self.current = current; self.worst = worst
    }
}

public enum RawValue {
    /// The value built from the selected bytes in the given order.
    public static func value(_ a: RawAttributeBytes, format: RawFormat, byteOrder: String? = nil) -> UInt64 {
        var v: UInt64 = 0
        for c in byteOrder ?? format.defaultByteOrder {
            let b: UInt8
            switch c {
            case "0"..."5": b = a.raw.count == 6 ? a.raw[Int(String(c))!] : 0
            case "r": b = a.reserved
            case "v": b = a.current
            case "w": b = a.worst
            default: b = 0
            }
            v = (v << 8) | UInt64(b)
        }
        return v
    }

    /// The raw value as smartctl prints it.
    public static func format(_ a: RawAttributeBytes, format: RawFormat, byteOrder: String? = nil) -> String {
        let v = value(a, format: format, byteOrder: byteOrder)
        let r = (0..<6).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) }
        let w = [UInt32(r[0]) | UInt32(r[1]) << 8, UInt32(r[2]) | UInt32(r[3]) << 8, UInt32(r[4]) | UInt32(r[5]) << 8]
        switch format {
        case .raw8: return "\(r[5]) \(r[4]) \(r[3]) \(r[2]) \(r[1]) \(r[0])"
        case .raw16: return "\(w[2]) \(w[1]) \(w[0])"
        case .raw48, .raw56, .raw64: return "\(v)"
        case .hex48: return String(format: "0x%012llx", v)
        case .hex56: return String(format: "0x%014llx", v)
        case .hex64: return String(format: "0x%016llx", v)
        case .raw16Raw16: return "\(w[0])" + (w[1] != 0 || w[2] != 0 ? " (\(w[2]) \(w[1]))" : "")
        case .raw16Avg16: return "\(w[0])" + (w[1] != 0 ? " (Average \(w[1]))" : "")
        case .raw24Raw8: return "\(v & 0xFF_FFFF)" + (r[3] != 0 || r[4] != 0 || r[5] != 0 ? " (\(r[5]) \(r[4]) \(r[3]))" : "")
        case .raw24Raw24: return "\(UInt32(truncatingIfNeeded: v >> 24))/\(v & 0xFF_FFFF)"
        case .raw24Raw32: return "\(UInt32(truncatingIfNeeded: v >> 32))/\(v & 0xFFFF_FFFF)"
        case .min2hour:
            let m = UInt64(w[0]) + (UInt64(w[1]) << 16)
            return String(format: "%lluh+%02llum", m / 60, m % 60) + (w[2] != 0 ? " (\(w[2]))" : "")
        case .sec2hour:
            return String(format: "%lluh+%02llum+%02llus", v / 3600, (v % 3600) / 60, v % 60)
        case .halfmin2hour:
            return String(format: "%lluh+%02llum", v / 120, (v % 120) / 2)
        case .msec24hour32:
            let hours = UInt32(truncatingIfNeeded: v), ms = UInt32(truncatingIfNeeded: v >> 32), s = ms / 1000
            return String(format: "%uh+%02um+%02u.%03us", hours, s / 60, s % 60, ms % 1000)
        case .temp10x: return "\(w[0] / 10).\(w[0] % 10)"
        case .tempminmax: return temperature(r, w)
        }
    }

    /// Current temperature, with min/max when the layout is recognizable (smartctl's heuristics).
    static func temperature(_ r: [UInt8], _ w: [UInt32]) -> String {
        func kind(_ word: UInt32) -> Int {
            if word <= 0x7F { return 0x11 }
            if word <= 0xFF { return 0x01 }
            if word >= 0xFF80 { return 0x10 }
            return 0
        }
        func range(_ t: Int, _ a: UInt8, _ b: UInt8) -> (Int, Int)? {
            var t1 = Int(Int8(bitPattern: a)), t2 = Int(Int8(bitPattern: b))
            if t1 > t2 { swap(&t1, &t2) }
            guard -60 <= t1, t1 <= t, t <= t2, t2 <= 120, !(t1 == -1 && t2 <= 0) else { return nil }
            return (t1, t2)
        }
        let t = Int(Int8(bitPattern: r[0]))
        let k0 = kind(w[0])
        var minMax: (Int, Int)? = nil
        var count: UInt32? = nil
        var recognized = false
        if w[2] == 0 {
            if w[1] == 0 && k0 != 0 { recognized = true }
            else if k0 != 0, let m = range(t, r[2], r[3]) { minMax = m; recognized = true }
            else if r[3] == 0, let m = range(t, r[1], r[2]) { minMax = m; recognized = true }
        } else if k0 != 0 {
            if (k0 & kind(w[1]) & kind(w[2])) != 0, let m = range(t, r[2], r[4]) { minMax = m; recognized = true }
            else if w[2] < 0x7FFF, let m = range(t, r[2], r[3]), m.1 >= 40 { minMax = m; count = w[2]; recognized = true }
        }
        guard recognized else { return "\(r[0]) (\(r[5]) \(r[4]) \(r[3]) \(r[2]) \(r[1]))" }
        guard let (lo, hi) = minMax else { return "\(t)" }
        return "\(t) (Min/Max \(lo)/\(hi)" + (count.map { " #\($0)" } ?? "") + ")"
    }
}

// MARK: - Presets ("-v" options)

public enum Presets {
    /// smartctl's old-style -v arguments and their modern equivalents.
    static let aliases: [String: String] = [
        "9,halfminutes": "9,halfmin2hour,Power_On_Half_Minutes",
        "9,minutes": "9,min2hour,Power_On_Minutes",
        "9,seconds": "9,sec2hour,Power_On_Seconds",
        "9,temp": "9,tempminmax,Temperature_Celsius",
        "192,emergencyretractcyclect": "192,raw48,Emerg_Retract_Cycle_Ct",
        "193,loadunload": "193,raw24/raw24",
        "194,10xCelsius": "194,temp10x,Temperature_Celsius_x10",
        "194,unknown": "194,raw48,Unknown_Attribute",
        "197,increasing": "197,raw48+,Total_Pending_Sectors",
        "198,offlinescanuncsectorct": "198,raw48,Offline_Scan_UNC_SectCt",
        "198,increasing": "198,raw48+,Total_Offl_Uncorrectabl",
        "200,writeerrorcount": "200,raw48,Write_Error_Count",
        "201,detectedtacount": "201,raw48,Detected_TA_Count",
        "220,temp": "220,tempminmax,Temperature_Celsius",
    ]

    public struct Parsed: Equatable, Sendable {
        public var byID: [Int: AttributeDef] = [:]
        /// "-v N,format[,name]": applies to every attribute the entry doesn't name explicitly.
        public var all: AttributeDef?
        /// -v arguments that couldn't be understood (kept for diagnostics).
        public var rejected: [String] = []
    }

    /// Parse a preset string. Options other than -v (e.g. -F, -d) are skipped with their argument.
    public static func parse(_ s: String) -> Parsed {
        var out = Parsed()
        let tokens = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            if t.hasPrefix("-"), i + 1 < tokens.count {
                if t == "-v" {
                    if let (id, def) = attributeDef(tokens[i + 1]) {
                        if let id { out.byID[id] = def } else { out.all = def }
                    } else {
                        out.rejected.append(tokens[i + 1])
                    }
                }
                i += 2
            } else {
                i += 1
            }
        }
        return out
    }

    /// Parse one -v argument: "ID,FORMAT[+][:ORDER][,NAME[,HDD|SSD]]" or "N,FORMAT[,NAME]".
    /// Returns nil for anything malformed. The ID is nil for the "N," form.
    static func attributeDef(_ arg: String) -> (Int?, AttributeDef)? {
        let parts = (aliases[arg] ?? arg).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.count <= 4 else { return nil }
        let id: Int?
        if parts[0] == "N" { id = nil } else {
            guard let n = Int(parts[0]), (1...255).contains(n) else { return nil }
            id = n
        }
        var fmt = parts[1]
        if fmt.hasSuffix("+") { fmt.removeLast() }   // "increasing" flag; not used here
        var order: String? = nil
        if let colon = fmt.firstIndex(of: ":") {
            order = String(fmt[fmt.index(after: colon)...])
            fmt = String(fmt[..<colon])
            guard let o = order, !o.isEmpty, o.count <= 8, o.allSatisfy({ "012345rvwz".contains($0) }) else { return nil }
        }
        guard let format = RawFormat(rawValue: fmt) else { return nil }
        var def = AttributeDef(name: parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil, format: format, byteOrder: order)
        if parts.count == 4 {
            switch parts[3] {
            case "HDD": def.hddOnly = true
            case "SSD": def.ssdOnly = true
            default: return nil
            }
        }
        return (id, def)
    }
}

// MARK: - Database

public struct DriveDB: Sendable {
    public struct Entry: Sendable {
        public let family: String
        public let modelRegex: String
        public let firmwareRegex: String
        public let warning: String
        public let presets: String
    }

    /// e.g. "7.5/5706" from the VERSION entry.
    public let version: String?
    public let defaults: Presets.Parsed?
    /// ATA drive entries in file order (USB bridge entries are dropped).
    public let entries: [Entry]

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case noEntries, unterminatedString, unbalancedBraces
        public var description: String {
            switch self {
            case .noEntries: return "no drive entries found (is this a smartmontools drivedb.h?)"
            case .unterminatedString: return "a string is not closed"
            case .unbalancedBraces: return "braces { } don't match"
            }
        }
    }

    public init(version: String?, defaults: Presets.Parsed?, entries: [Entry]) {
        self.version = version; self.defaults = defaults; self.entries = entries
    }

    /// Parse drivedb.h text (or a smart_drivedb.h additions file: same format, no VERSION).
    public static func parse(_ text: String) throws -> DriveDB {
        let raw = try entryFields(text)
        var version: String? = nil
        var defaults: Presets.Parsed? = nil
        var entries: [Entry] = []
        for f in raw where f.count >= 5 {
            let family = f[0]
            if family.hasPrefix("VERSION:") { version = versionString(family); continue }
            if family == "DEFAULT" { defaults = Presets.parse(f[4]); continue }
            if family.hasPrefix("USB:") { continue }
            entries.append(Entry(family: family, modelRegex: f[1], firmwareRegex: f[2], warning: f[3], presets: f[4]))
        }
        guard !entries.isEmpty || defaults != nil else { throw ParseError.noEntries }
        return DriveDB(version: version, defaults: defaults, entries: entries)
    }

    /// Entries from `additions` (smart_drivedb.h) take precedence, as in smartctl.
    public func adding(_ additions: DriveDB) -> DriveDB {
        DriveDB(version: version, defaults: additions.defaults ?? defaults, entries: additions.entries + entries)
    }

    /// The first entry matching the model (and firmware, when the entry has a firmware regex).
    /// How long one drive lookup may spend matching patterns. The real database takes a few
    /// milliseconds; this only stops a hostile file (we run as root on a user-writable path).
    public static let lookupBudget: TimeInterval = 2

    /// First entry whose model pattern fully matches, and whose firmware pattern (if any) does too.
    /// If the time budget runs out, gives up and returns nil (generic names), never hangs.
    public func lookup(model: String, firmware: String, budget: TimeInterval = DriveDB.lookupBudget) -> Entry? {
        let deadline = Date().addingTimeInterval(budget)
        for e in entries {
            guard let m = DriveDB.fullMatch(e.modelRegex, model, deadline: deadline) else { return nil }
            guard m else { continue }
            if e.firmwareRegex.isEmpty { return e }
            guard let f = DriveDB.fullMatch(e.firmwareRegex, firmware, deadline: deadline) else { return nil }
            if f { return e }
        }
        return nil
    }

    /// POSIX extended regex as smartctl uses; ICU accepts the subset drivedb uses.
    /// Returns nil when the deadline passes, which also stops a catastrophically backtracking match.
    static func fullMatch(_ pattern: String, _ s: String, deadline: Date) -> Bool? {
        if Date() > deadline { return nil }
        guard !pattern.isEmpty, pattern.utf8.count <= 4096,
              let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return false }
        var matched = false, timedOut = false
        re.enumerateMatches(in: s, options: [.reportProgress], range: NSRange(s.startIndex..., in: s)) { m, _, stop in
            if m != nil { matched = true; stop.pointee = true }
            else if Date() > deadline { timedOut = true; stop.pointee = true }
        }
        return timedOut ? nil : matched
    }

    static func versionString(_ family: String) -> String? {
        // "VERSION: 7.5 $Id: drivedb.h 5706 2025-04-27 16:54:06Z chrfranke $" -> "7.5/5706"
        let words = family.split(separator: " ").map(String.init)
        guard words.count >= 2 else { return nil }
        let rel = words[1]
        if let i = words.firstIndex(of: "drivedb.h"), i + 1 < words.count, Int(words[i + 1]) != nil {
            return rel + "/" + words[i + 1]
        }
        return rel
    }

    /// Tokenize the C source: skip comments and preprocessor lines, join adjacent string
    /// literals, and collect the comma-separated fields of each innermost { ... } block.
    /// The real drivedb.h comments out its array declaration (smartctl #includes it inside
    /// one), so entries may sit at the top brace level or inside an array; both work.
    static func entryFields(_ text: String) throws -> [[String]] {
        let c = Array(text.utf8)
        var i = 0
        var depth = 0
        var entries: [[String]] = []
        var fields: [String] = []
        var current: [UInt8]? = nil       // the field being built from string literals
        var atLineStart = true

        func endField() {
            if let cur = current { fields.append(String(decoding: cur, as: UTF8.self)) }
            current = nil
        }

        while i < c.count {
            let ch = c[i]
            if ch == UInt8(ascii: "\n") { atLineStart = true; i += 1; continue }
            if ch == UInt8(ascii: " ") || ch == UInt8(ascii: "\t") || ch == UInt8(ascii: "\r") { i += 1; continue }
            if atLineStart && ch == UInt8(ascii: "#") {           // preprocessor line
                while i < c.count && c[i] != UInt8(ascii: "\n") { i += 1 }
                continue
            }
            atLineStart = false
            if ch == UInt8(ascii: "/"), i + 1 < c.count, c[i + 1] == UInt8(ascii: "/") {
                while i < c.count && c[i] != UInt8(ascii: "\n") { i += 1 }
                continue
            }
            if ch == UInt8(ascii: "/"), i + 1 < c.count, c[i + 1] == UInt8(ascii: "*") {
                i += 2
                while i + 1 < c.count && !(c[i] == UInt8(ascii: "*") && c[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i += 2
                continue
            }
            if ch == UInt8(ascii: "\"") {
                i += 1
                var lit: [UInt8] = []
                var closed = false
                while i < c.count {
                    let x = c[i]
                    if x == UInt8(ascii: "\\"), i + 1 < c.count {
                        let e = c[i + 1]
                        switch e {
                        case UInt8(ascii: "n"): lit.append(UInt8(ascii: "\n"))
                        case UInt8(ascii: "t"): lit.append(UInt8(ascii: "\t"))
                        default: lit.append(e)                  // \" \\ and anything else literal
                        }
                        i += 2
                        continue
                    }
                    if x == UInt8(ascii: "\"") { closed = true; i += 1; break }
                    if x == UInt8(ascii: "\n") { break }
                    lit.append(x)
                    i += 1
                }
                guard closed else { throw ParseError.unterminatedString }
                if depth >= 1 {
                    if current == nil { current = lit } else { current!.append(contentsOf: lit) }   // in place: linear
                }
                continue
            }
            switch ch {
            case UInt8(ascii: "{"):
                depth += 1
                fields = []; current = nil
            case UInt8(ascii: "}"):
                endField()
                if !fields.isEmpty { entries.append(fields) }
                fields = []
                depth -= 1
                if depth < 0 { throw ParseError.unbalancedBraces }
            case UInt8(ascii: ","):
                if depth >= 1 { endField() }
            default:
                break
            }
            i += 1
        }
        guard depth == 0 else { throw ParseError.unbalancedBraces }
        return entries
    }
}

// MARK: - Resolving names for one drive

/// Attribute names and formats for one drive: drivedb (DEFAULT + the drive's entry) when
/// available, otherwise the built-in generic table.
public struct AttributeNaming: Sendable {
    public enum Source: String, Sendable, Codable { case drivedb, generic }

    public let source: Source
    public let family: String?
    public let warning: String?
    public let databaseVersion: String?
    let defaults: Presets.Parsed
    let entry: Presets.Parsed?

    /// Generic names, no database.
    public static let generic = AttributeNaming(source: .generic, family: nil, warning: nil, databaseVersion: nil,
                                                defaults: AttributeNames.builtinDefaults, entry: nil)

    public init(source: Source, family: String?, warning: String?, databaseVersion: String?,
                defaults: Presets.Parsed, entry: Presets.Parsed?) {
        self.source = source; self.family = family; self.warning = warning
        self.databaseVersion = databaseVersion; self.defaults = defaults; self.entry = entry
    }

    /// Look the drive up in `db`; fall back to generic names if the database has no DEFAULT entry.
    public static func forDrive(model: String, firmware: String, db: DriveDB) -> AttributeNaming {
        guard let defaults = db.defaults else { return .generic }
        let e = db.lookup(model: model, firmware: firmware)
        return AttributeNaming(source: .drivedb, family: e?.family, warning: e.flatMap { $0.warning.isEmpty ? nil : $0.warning },
                               databaseVersion: db.version, defaults: defaults, entry: e.map { Presets.parse($0.presets) })
    }

    public struct Resolved: Equatable, Sendable {
        public let name: String
        public let format: RawFormat
        public let byteOrder: String?
        /// True when the drive's own database entry defines this attribute.
        public let fromDriveEntry: Bool
    }

    /// smartctl's rules: the entry's definition wins; otherwise DEFAULT, whose HDD-only names
    /// are hidden on SSDs and SSD-only names on HDDs (rotation 1 = SSD, 0 = unknown).
    public func resolve(id: Int, rotationRate: Int) -> Resolved {
        let own = entry?.byID[id] ?? entry?.all
        let d = defaults.byID[id]
        var name = own?.name
        if name == nil, let d {
            let hidden = (d.hddOnly && rotationRate == 1) || (d.ssdOnly && rotationRate > 1)
            name = hidden ? nil : d.name
        }
        return Resolved(name: name ?? "Unknown_Attribute", format: own?.format ?? d?.format ?? .raw48,
                        byteOrder: own?.byteOrder, fromDriveEntry: entry?.byID[id] != nil)
    }
}
