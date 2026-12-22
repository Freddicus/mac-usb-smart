import Foundation
import Testing
@testable import MacSmartCore

// A small database in drivedb.h's format, written for these tests (not copied from
// smartmontools). It reproduces the file's quirks: the array declaration commented out,
// a VERSION entry, a DEFAULT entry with HDD/SSD-only names, a USB entry, adjacent string
// literals, comments everywhere, a preprocessor line and an escaped quote.
let sampleDB = #"""
/*
 * header comment with braces { } and "quotes"
 */
#include "something.h"

/*
const drive_settings builtin_knowndrives[] = {
 */
  { "VERSION: 9.9 $Id: drivedb.h 1234 2026-01-01 00:00:00Z test $",
    "-", "-",
    "Test database",
    ""
  },
  { "DEFAULT",
    "-", "-",
    "Default settings",
    "-v 5,raw16(raw16),Reallocated_Sector_Ct "
    "-v 9,raw24(raw8),Power_On_Hours "
    "-v 177,raw48,Wear_Leveling_Count,SSD "
    "-v 189,raw48,High_Fly_Writes,HDD "
    "-v 194,tempminmax,Temperature_Celsius "
    "-v 197,raw48,Current_Pending_Sector "
    "-v 202,raw48,Data_Address_Mark_Errs,HDD"
  },
  { "USB: Some Bridge; Chip",
    "0x1234:0x5678",
    "",
    "",
    "-d sat"
  },
  { "Example m4 (new firmware)", // comment after a field
    "M4-CT(064|128|256|512)M4SSD[123]|"
      // a comment between adjacent literals
    "C400-MTFDDA[ACK](064|128)MAM",
    "030[9-Z]|03[1-Z].|0[4-Z]..|[1-Z]....*",
    "",
    "-v 171,raw48,Program_Fail_Count "
    "-v 181,raw16,Non4k_Aligned_Access "
    "-v 189,raw48,Factory_Bad_Block_Ct "
    "-v 202,raw48,Perc_Rated_Life_Used "
    "-F xerrorlba -d sat"
  },
  { "Example m4 (old firmware)",
    "M4-CT(064|128|256|512)M4SSD[123]",
    "",
    "This firmware may hang after 5184 hours of power-on time: update to \"0309\" or later",
    "-v 9,seconds -v 194,10xCelsius"
  },
  { "Example HDD",
    "EXAMPLE HDD [0-9]+",
    "", "",
    "-v 197,raw48,Something_Else -v 1,raw48:54321,Read_Err -v N,raw48,Generic_Name_For_All"
  },
/*
}; // builtin_knowndrives[]
 */
"""#

func sample() throws -> DriveDB { try DriveDB.parse(sampleDB) }

// MARK: - Parsing

@Test func parsesSampleDatabase() throws {
    let db = try sample()
    #expect(db.version == "9.9/1234")
    #expect(db.entries.map(\.family) == ["Example m4 (new firmware)", "Example m4 (old firmware)", "Example HDD"])
    #expect(db.defaults?.byID.count == 7)
    #expect(db.entries[0].modelRegex == "M4-CT(064|128|256|512)M4SSD[123]|C400-MTFDDA[ACK](064|128)MAM")
    #expect(db.entries[1].warning.contains("\"0309\""))
}

@Test func lookupHonoursFirmwareAndOrder() throws {
    let db = try sample()
    #expect(db.lookup(model: "M4-CT256M4SSD2", firmware: "0309")?.family == "Example m4 (new firmware)")
    #expect(db.lookup(model: "M4-CT256M4SSD2", firmware: "0002")?.family == "Example m4 (old firmware)")
    #expect(db.lookup(model: "C400-MTFDDAK128MAM", firmware: "040H")?.family == "Example m4 (new firmware)")
    #expect(db.lookup(model: "M4-CT256M4SSD2X", firmware: "0309") == nil)        // full match only
    #expect(db.lookup(model: "0x1234:0x5678", firmware: "") == nil)               // USB entries skipped
    #expect(db.lookup(model: "Nothing", firmware: "1") == nil)
}

@Test func additionsTakePrecedence() throws {
    let add = try DriveDB.parse(#"{ "Local override", "M4-CT256M4SSD2", "", "", "-v 189,raw48,Mine" },"#)
    let db = try sample().adding(add)
    #expect(db.lookup(model: "M4-CT256M4SSD2", firmware: "0309")?.family == "Local override")
    #expect(db.version == "9.9/1234")
}

@Test func malformedDatabasesThrow() {
    #expect(throws: DriveDB.ParseError.noEntries) { try DriveDB.parse("// nothing here\n") }
    #expect(throws: DriveDB.ParseError.unbalancedBraces) { try DriveDB.parse(#"{ "a", "b", "", "", "" }}"#) }
    #expect(throws: DriveDB.ParseError.unterminatedString) { try DriveDB.parse("{ \"a, \n }") }
}

// MARK: - Presets

@Test func presetsParseAliasesAndSkipOtherOptions() {
    let p = Presets.parse("-F xerrorlba -v 9,seconds -d sat -v 194,10xCelsius -v 1,raw48:54321,Read_Err -v 7,bogus,X -v 300,raw48,Y")
    #expect(p.byID[9] == AttributeDef(name: "Power_On_Seconds", format: .sec2hour))
    #expect(p.byID[194] == AttributeDef(name: "Temperature_Celsius_x10", format: .temp10x))
    #expect(p.byID[1] == AttributeDef(name: "Read_Err", format: .raw48, byteOrder: "54321"))
    #expect(p.rejected == ["7,bogus,X", "300,raw48,Y"])
    #expect(Presets.parse("-v 197,increasing").byID[197]?.name == "Total_Pending_Sectors")
    #expect(Presets.parse("-v N,raw48,All").all?.name == "All")
    #expect(Presets.parse("-v 177,raw48,Wear,SSD").byID[177]?.ssdOnly == true)
    #expect(Presets.parse("-v 1,raw48:5x,Bad").rejected == ["1,raw48:5x,Bad"])
}

// MARK: - Naming rules

@Test func hddAndSSDOnlyDefaults() throws {
    let db = try sample()
    let unknownDrive = AttributeNaming.forDrive(model: "Nothing", firmware: "", db: db)
    #expect(unknownDrive.family == nil)
    // SSD: HDD-only names hidden
    #expect(unknownDrive.resolve(id: 202, rotationRate: 1).name == "Unknown_Attribute")
    #expect(unknownDrive.resolve(id: 177, rotationRate: 1).name == "Wear_Leveling_Count")
    // HDD: SSD-only names hidden
    #expect(unknownDrive.resolve(id: 177, rotationRate: 7200).name == "Unknown_Attribute")
    #expect(unknownDrive.resolve(id: 202, rotationRate: 7200).name == "Data_Address_Mark_Errs")
    // Unknown rotation: both shown
    #expect(unknownDrive.resolve(id: 177, rotationRate: 0).name == "Wear_Leveling_Count")
    #expect(unknownDrive.resolve(id: 202, rotationRate: 0).name == "Data_Address_Mark_Errs")
    // Not in DEFAULT at all
    #expect(unknownDrive.resolve(id: 250, rotationRate: 1) == .init(name: "Unknown_Attribute", format: .raw48, byteOrder: nil, fromDriveEntry: false))
}

@Test func driveEntryOverridesDefaults() throws {
    let n = AttributeNaming.forDrive(model: "M4-CT256M4SSD2", firmware: "0309", db: try sample())
    #expect(n.family == "Example m4 (new firmware)")
    #expect(n.resolve(id: 189, rotationRate: 1) == .init(name: "Factory_Bad_Block_Ct", format: .raw48, byteOrder: nil, fromDriveEntry: true))
    #expect(n.resolve(id: 181, rotationRate: 1).format == .raw16)
    #expect(n.resolve(id: 202, rotationRate: 1).name == "Perc_Rated_Life_Used")   // entry beats DEFAULT's HDD-only name
    #expect(n.resolve(id: 9, rotationRate: 1) == .init(name: "Power_On_Hours", format: .raw24Raw8, byteOrder: nil, fromDriveEntry: false))
    let old = AttributeNaming.forDrive(model: "M4-CT256M4SSD2", firmware: "0002", db: try sample())
    #expect(old.warning?.hasPrefix("This firmware may hang") == true)
    #expect(old.resolve(id: 9, rotationRate: 1).format == .sec2hour)
}

@Test func wildcardAppliesToUnnamedIDs() throws {
    let n = AttributeNaming.forDrive(model: "EXAMPLE HDD 1", firmware: "", db: try sample())
    #expect(n.resolve(id: 42, rotationRate: 7200).name == "Generic_Name_For_All")
    #expect(n.resolve(id: 197, rotationRate: 7200).name == "Something_Else")
    #expect(n.resolve(id: 1, rotationRate: 7200).byteOrder == "54321")
}

@Test func genericNamingWithoutDatabase() {
    let g = AttributeNaming.generic
    #expect(g.source == .generic)
    #expect(g.resolve(id: 5, rotationRate: 1).format == .raw16Raw16)
    #expect(g.resolve(id: 181, rotationRate: 1).name == "Program_Fail_Cnt_Total")
    #expect(g.resolve(id: 250, rotationRate: 1).name == "Unknown_Attribute")
}

// MARK: - Raw formats (expected strings follow smartctl's output conventions)

func bytes(_ v: UInt64, reserved: UInt8 = 0, current: UInt8 = 0, worst: UInt8 = 0) -> RawAttributeBytes {
    RawAttributeBytes(raw: (0..<6).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) },
                      reserved: reserved, current: current, worst: worst)
}

@Test func rawFormats() {
    func f(_ v: UInt64, _ fmt: RawFormat, _ order: String? = nil, r: UInt8 = 0, c: UInt8 = 0, w: UInt8 = 0) -> String {
        RawValue.format(bytes(v, reserved: r, current: c, worst: w), format: fmt, byteOrder: order)
    }
    #expect(f(0x09AC_057C_0430, .raw16) == "2476 1404 1072")              // m4's 181, as smartctl shows it
    #expect(f(0x0102_0304_0506, .raw8) == "1 2 3 4 5 6")
    #expect(f(10_634_431_038_512, .raw48) == "10634431038512")
    #expect(f(0xABCDEF, .hex48) == "0x000000abcdef")
    #expect(f(0x0000_0002_0005, .raw16Raw16) == "5 (0 2)")
    #expect(f(5, .raw16Raw16) == "5")
    #expect(f(0x0000_0064_0032, .raw16Avg16) == "50 (Average 100)")
    #expect(f(0x0102_0300_1E0F, .raw24Raw8) == "7695" + " (1 2 3)")      // 0x001E0F = 7695
    #expect(f(0x0000_0A00_0014, .raw24Raw24) == "10/20")
    #expect(f(0x0003_0000_0007, .raw24Raw32) == "3/7")
    #expect(f(3725, .sec2hour) == "1h+02m+05s")
    #expect(f(125, .min2hour) == "2h+05m")
    #expect(f(250, .halfmin2hour) == "2h+05m")
    #expect(f(0xF03C_0000_000A, .msec24hour32) == "10h+01m+01.500s")       // 61500 ms, 10 h
    #expect(f(275, .temp10x) == "27.5")
    // Byte orders: reserved, current and worst bytes; dropped and zero bytes.
    #expect(f(1, .raw56, r: 1) == "\(UInt64(1) << 48 + 1)")
    #expect(f(0, .raw64, c: 2, w: 1) == "\(UInt64(1) << 8 + 2)")                // default "543210wv"
    #expect(f(0x0102_0304_0506, .raw48, "54321") == "\(UInt64(0x01_0203_0405))")
    #expect(f(0x0102_0304_0506, .raw48, "z0") == "6")
}

@Test func temperatureFormats() {
    func t(_ v: UInt64) -> String { RawValue.format(bytes(v), format: .tempminmax) }
    #expect(t(30) == "30")
    #expect(t(0x00_002D_141E) == "30 (Min/Max 20/45)")       // 00 00 00 HL LH TT
    #expect(t(0x00_2D14_001E) == "30 (Min/Max 20/45)")       // 00 00 HL LH xx TT
    #expect(t(0x0005_3214_0023) == "35 (Min/Max 20/50 #5)")  // CC CC HL LH xx TT
    #expect(t(0x2422_2123_001B) == "27 (36 34 33 35 0)")     // the Transcend's: no known layout
}

// MARK: - Reports

@Test func reportUsesDriveDB() throws {
    let r = DriveReport.build(transport: nil, pages: pages("crucial-m4"), names: .drivedb(try sample(), path: "/x/drivedb.h"))
    #expect(r.attributeNames.source == "drivedb")
    #expect(r.attributeNames.driveFamily == "Example m4 (new firmware)")
    #expect(r.attributeNames.databaseVersion == "9.9/1234")
    let a181 = try #require(r.attributes.first { $0.id == 181 })
    #expect(a181.name == "Non4k_Aligned_Access" && a181.rawDisplay == "2476 1404 1072" && a181.definedForDrive)
    // The 24 program fails are still noted (171 keeps a "Fail" name); 181 is no longer mistaken for one.
    #expect(r.summary.findings.map(\.attributeID) == [171])
    #expect(r.summary.lifeUsedPercent == 7)
    #expect(r.render(.details).contains("Names: smartmontools drivedb 9.9/1234 (Example m4 (new firmware))"))
}

@Test func reportWithoutDriveDBIsUnchanged() throws {
    let r = DriveReport.build(transport: nil, pages: pages("crucial-m4"), names: .generic(note: "smartmontools not installed"))
    #expect(r.attributeNames == .init(source: "generic", note: "smartmontools not installed"))
    #expect(r.summary.verdict == "healthy")
    #expect(r.summary.lifeUsedPercent == 7)                    // Crucial fallback for 202 still applies
    #expect(r.render(.details).contains("Names: generic (smartmontools not installed)"))
    // Same verdict and summary numbers either way.
    let withDB = DriveReport.build(transport: nil, pages: pages("crucial-m4"), names: .drivedb(try sample(), path: "x"))
    #expect(withDB.summary.verdict == r.summary.verdict)
    #expect(withDB.summary.powerOnHours == r.summary.powerOnHours)
}

@Test func driveDBWarningBecomesANote() throws {
    var p = pages("crucial-m4")
    // Pretend the firmware is old so the old-firmware entry (with its warning) matches.
    let fw = Array("0002    ".utf8)
    for k in 0..<4 { p.identify![46 + 2 * k] = fw[2 * k + 1]; p.identify![46 + 2 * k + 1] = fw[2 * k] }
    p.identify![511] = 0; p.identify![510] = 0                    // drop the checksum signature
    let r = DriveReport.build(transport: nil, pages: p, names: .drivedb(try sample(), path: "x"))
    #expect(r.drive?.firmware == "0002")
    #expect(r.attributeNames.driveFamily == "Example m4 (old firmware)")
    #expect(r.summary.findings.contains { $0.level == "note" && $0.message.contains("5184 hours") })
}

// MARK: - The real database, when smartmontools is installed

let realDriveDB = "/opt/homebrew/share/smartmontools/drivedb.h"

@Test(.enabled(if: FileManager.default.fileExists(atPath: realDriveDB)))
func realDriveDBParsesCleanly() throws {
    let db = try DriveDB.parse(String(decoding: try Data(contentsOf: URL(fileURLWithPath: realDriveDB)), as: UTF8.self))
    #expect(db.entries.count > 400)
    #expect(db.defaults != nil)
    #expect(db.entries.allSatisfy { Presets.parse($0.presets).rejected.isEmpty })
    #expect(db.lookup(model: "M4-CT256M4SSD2", firmware: "0309") != nil)
    let m4 = DriveReport.build(transport: nil, pages: pages("crucial-m4"), names: .drivedb(db, path: realDriveDB))
    // Matches smartctl's output for this drive (see ~/drive-inventory/smart-crucial-m4-*.txt).
    #expect(m4.attributes.first { $0.id == 181 }?.rawDisplay == "2476 1404 1072")
    #expect(m4.attributes.first { $0.id == 189 }?.name == "Factory_Bad_Block_Ct")
    #expect(m4.summary.verdict == "healthy")
    #expect(m4.summary.findings.map(\.attributeID) == [171])
    let ts = DriveReport.build(transport: nil, pages: pages("transcend-ssd220s"), names: .drivedb(db, path: realDriveDB))
    #expect(ts.attributes.first { $0.id == 241 }?.name == "Host_Writes_32MiB")
}
