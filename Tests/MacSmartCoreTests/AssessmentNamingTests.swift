import Foundation
import Testing
@testable import MacSmartCore

// How drivedb names feed the verdict. The rule: the same checks run with or without drivedb;
// the database can only say a drive's own entry repurposes an ID, or give a byte order or unit.

/// An attribute as the report would hold it; `forDrive` marks it as defined by the drive's drivedb entry.
func attr(_ id: Int, _ name: String, raw: UInt64, forDrive: Bool = false, format: RawFormat = .raw48,
          ordered: UInt64? = nil, prefailure: Bool = false, failed: String? = nil) -> DriveReport.Attribute {
    .init(id: id, name: name, format: format.rawValue, definedForDrive: forDrive, orderedRaw: ordered,
          current: 100, worst: 100, threshold: 0, raw: raw, rawHex: "", prefailure: prefailure, failed: failed)
}

/// A report built from `drive`'s fixture, with its attributes (and optionally statistics) replaced.
func summary(_ attributes: [DriveReport.Attribute], drive: String = "transcend-ssd220s",
             source: String = "drivedb", keepStatistics: Bool = true) -> DriveReport.Summary {
    var r = DriveReport.build(transport: nil, pages: pages(drive))
    r.attributes = attributes
    r.attributeNames.source = source
    if !keepStatistics { r.statistics = [] }
    return DriveReport.assess(r)
}

@Test func renamedAttributesDoNotTriggerChecks() {
    // Only the drive's own entry can say an ID means something else.
    #expect(summary([attr(197, "Something_Else", raw: 5, forDrive: true)]).verdict == "healthy")
    #expect(summary([attr(197, "Current_Pending_Sector", raw: 5, forDrive: true)]).verdict == "watch")
    // A DEFAULT or generic name never suppresses a check.
    #expect(summary([attr(197, "Something_Else", raw: 5)]).verdict == "watch")
}

@Test func vendorNamesForTheSameMeaningStillWarn() {
    // Names drivedb.h gives these IDs when they keep their meaning.
    let same: [(Int, String)] = [(5, "Retired_Block_Count"), (5, "Reallocate_NAND_Blk_Cnt"), (5, "New_Bad_Blk_Cnt"),
                                 (5, "Runtime_Bad_Block"), (187, "Uncorrectable_Error_Cnt"), (187, "Reported_UE_Counts"),
                                 (187, "Total_Unc_NAND_Reads"), (197, "Total_Unc_Read_Failures"),
                                 (197, "Current_Pending_ECC_Cnt"), (198, "Uncor_Read_Error_Ct"),
                                 (198, "Offline_UErr_Media_Scan"), (199, "SATA_CRC_Error_Count")]
    for (id, name) in same {
        #expect(summary([attr(id, name, raw: 3, forDrive: true)]).findings.contains { $0.attributeID == id }, "\(id) \(name)")
    }
    // ...and names that mean something else don't.
    let other: [(Int, String)] = [(198, "Host_Reads_GiB"), (199, "Host_Writes_GiB"), (197, "Not_In_Use"),
                                  (187, "Unknown_JMF_Attribute"), (198, "Read_Sectors_Tot_Ct")]
    for (id, name) in other {
        #expect(summary([attr(id, name, raw: 3, forDrive: true)]).findings.isEmpty, "\(id) \(name)")
    }
}

@Test func countsUseOnlyTheFormatsCountField() {
    // raw16(raw16): the count is the low 16 bits; the words above it are something else.
    func reallocated(_ raw: UInt64, _ format: RawFormat, _ source: String) -> DriveReport.Summary {
        summary([attr(5, "Reallocated_Sector_Ct", raw: raw, format: format)], source: source)
    }
    for source in ["generic", "drivedb"] {
        #expect(reallocated(0x0001_0000, .raw16Raw16, source).verdict == "healthy", "\(source)")
        let s = reallocated(0x0001_0007, .raw16Raw16, source)
        #expect(s.verdict == "watch" && s.findings.first?.message.hasPrefix("7 reallocated") == true, "\(source)")
        #expect(reallocated(0x0001_0000, .raw48, source).verdict == "watch", "\(source)")
    }
}

@Test func countsFollowTheEntryByteOrder() {
    // e.g. "-v 5,raw48:54": the count is in bytes 5-4, bytes 0-3 are something else.
    #expect(summary([attr(5, "Reallocated_Sector_Ct", raw: 0x1234_5678, forDrive: true, ordered: 0)]).verdict == "healthy")
    #expect(summary([attr(5, "Reallocated_Sector_Ct", raw: 0x0002_0000_0000, forDrive: true, ordered: 2)]).verdict == "watch")
}

@Test func powerOnHoursUnitsComeOnlyFromTheDriveEntry() {
    func hours(_ a: DriveReport.Attribute) -> UInt64? { summary([a], keepStatistics: false).powerOnHours }
    #expect(hours(attr(9, "Power_On_Seconds", raw: 7200, forDrive: true, format: .sec2hour)) == 2)
    #expect(hours(attr(9, "Power_On_Hours", raw: 0x0100_0010, format: .raw24Raw8)) == 0x10)   // raw24(raw8): 24 bits are hours
    #expect(hours(attr(9, "Proprietary_9", raw: 5, forDrive: true)) == nil)
}

@Test func temperaturePrefers194ThenAnyTemperatureReading() {
    func temp(_ attrs: [DriveReport.Attribute]) -> Int? { summary(attrs).temperatureCelsius }
    #expect(temp([attr(190, "Airflow_Temperature_Cel", raw: 33), attr(194, "Temperature_Celsius", raw: 38)]) == 38)
    #expect(temp([attr(194, "Temperature_Internal", raw: 41, forDrive: true)]) == 41)
    #expect(temp([attr(190, "Drive_Temp_Warning", raw: 2, forDrive: true)]) == nil)
    #expect(temp([attr(194, "Proprietary_194", raw: 30, forDrive: true)]) == nil)
    #expect(temp([attr(194, "Temperature_Celsius_x10", raw: 415, forDrive: true, format: .temp10x)]) == 41)
}

@Test func hotDriveIsANoteWhateverTheName() {
    for name in ["Temperature_Celsius", "Drive_Temp", "Case_Temperature"] {
        let s = summary([attr(194, name, raw: 70, forDrive: true, format: .tempminmax, prefailure: true, failed: "now")])
        #expect(s.verdict == "healthy", "\(name)")
        #expect(s.findings.map(\.level) == ["note"], "\(name)")
    }
}

@Test func crucial202IsLifeUsedWhateverDrivedbCallsIt() {
    for name in ["Perc_Rated_Life_Used", "Percent_Lifetime_Remain", "Unknown_Attribute"] {
        let s = summary([attr(202, name, raw: 92, forDrive: true)], drive: "crucial-m4", keepStatistics: false)
        #expect(s.lifeUsedPercent == 92, "\(name)")
    }
}

@Test func hostilePatternsCannotHangALookup() throws {
    let db = try DriveDB.parse("""
        { "Evil", "(a|a)*b", "", "", "" },
        { "Evil 2", "(.*)*X", "", "", "" },
        { "Fine", "a+c", "", "", "" },
        """)
    let start = Date()
    #expect(db.lookup(model: String(repeating: "a", count: 40) + "c", firmware: "", budget: 0.3) == nil)
    #expect(Date().timeIntervalSince(start) < 2)
    #expect(db.lookup(model: "aac", firmware: "")?.family == "Fine")       // normal input still works
}

@Test func manyAdjacentLiteralsParseInLinearTime() throws {
    let field = String(repeating: "\"a\" ", count: 200_000)
    let start = Date()
    let db = try DriveDB.parse("{ \"F\", \(field), \"\", \"\", \"\" },")
    #expect(db.entries.first?.modelRegex.count == 200_000)
    #expect(Date().timeIntervalSince(start) < 2)
}
