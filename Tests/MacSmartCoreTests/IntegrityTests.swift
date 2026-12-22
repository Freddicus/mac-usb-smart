import Foundation
import Testing
@testable import MacSmartCore

// Data that arrives incomplete, corrupt or ambiguous must never quietly become a verdict.

/// Recompute a 512-byte sector's checksum (byte 511) after changing it.
func sealed(_ b: [UInt8]) -> [UInt8] {
    var b = b
    b[511] = 0 &- b[0..<511].reduce(UInt8(0)) { $0 &+ $1 }
    return b
}

// MARK: - Incomplete pages

@Test(arguments: [0, 100, 511])
func incompleteSMARTDataIsUnknownNotHealthy(length: Int) {
    // The transport reports success with missing data when the data phase stalls but the status is good.
    var p = pages("transcend-ssd220s")
    p.smartData = Array(p.smartData!.prefix(length))
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.selfAssessment == "passed")
    #expect(r.summary.verdict == "unknown")
    #expect(r.problems.contains { $0.contains("SMART data") && $0.contains("\(length) of 512 bytes") })
}

@Test func incompleteThresholdsAreAProblem() {
    var p = pages("transcend-ssd220s")
    p.smartThresholds = []
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(!r.thresholdsRead)
    #expect(r.summary.verdict == "unknown")
    #expect(r.problems.contains { $0.contains("thresholds") && $0.contains("0 of 512 bytes") })
}

@Test func incompleteIdentifyIsAProblem() {
    var p = pages("transcend-ssd220s")
    p.identify = []
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.summary.verdict == "unknown")
    #expect(r.problems.contains { $0.contains("IDENTIFY") && $0.contains("0 of 512 bytes") })
}

@Test func incompleteStatisticsAreAProblemButNotAVerdict() {
    var p = pages("transcend-ssd220s")
    p.deviceStatistics[7] = []
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.summary.verdict == "healthy")
    #expect(r.problems.contains { $0.contains("Device Statistics page 7") && $0.contains("0 of 512 bytes") })
}

// MARK: - Corrupt thresholds

@Test func corruptThresholdsCannotFailAGoodDrive() {
    var p = pages("transcend-ssd220s")
    for i in 0..<30 where p.smartThresholds![2 + i * 12] != 0 { p.smartThresholds![3 + i * 12] = 255 }
    p.smartThresholds![511] = sealed(p.smartThresholds!)[511] &+ 1
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.summary.verdict == "unknown")
    #expect(r.attributes.allSatisfy { $0.failed == nil })
    #expect(r.problems.contains { $0.contains("thresholds") && $0.contains("checksum") })
}

@Test func corruptThresholdsCannotPassADrive() {
    var p = pages("transcend-ssd220s")
    p.returnStatusSense = nil                      // so the verdict rests on attributes and thresholds
    p.smartThresholds![2] &+= 1                    // an attribute ID, breaking the checksum
    #expect(DriveReport.build(transport: nil, pages: p).summary.verdict == "unknown")
}

@Test func corruptThresholdsDoNotHideAWarning() {
    // The attributes themselves are sound, so what they warn about still stands.
    var p = pages("transcend-ssd220s")
    p.smartData = makeSMART([(197, 0x32, 100, 100, 4)])
    p.smartThresholds![2] &+= 1
    #expect(DriveReport.build(transport: nil, pages: p).summary.verdict == "watch")
}

@Test func thresholdsThatMatchNoAttributeDoNotCountAsRead() {
    // An all-zero sector has a valid checksum but says nothing.
    var p = pages("transcend-ssd220s")
    p.returnStatusSense = nil
    p.smartThresholds = [UInt8](repeating: 0, count: 512)
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(!r.thresholdsRead)
    #expect(r.summary.verdict == "unknown")
}

// MARK: - IDs that some SSDs reuse

@Test func reusedIDsOnAnSSDSayTheMeaningIsUncertain() throws {
    func message(_ r: DriveReport, _ id: Int) throws -> String {
        try #require(r.summary.findings.first { $0.attributeID == id }).message
    }
    var p = pages("transcend-ssd220s")
    p.smartData = makeSMART([(198, 0x32, 100, 100, 5000)])
    // No database: still a warning (it may be real), but it says what isn't known.
    let generic = DriveReport.build(transport: nil, pages: p)
    #expect(generic.summary.verdict == "watch")
    #expect(try message(generic, 198).contains("Some SSDs use attribute 198 for something else"))

    // A database entry for this model settles the meaning.
    let model = generic.drive!.model
    let db = try DriveDB.parse("""
        { "DEFAULT", "-", "-", "", "-v 198,raw48,Offline_Uncorrectable" },
        { "This drive", "\(model)", "", "", "-v 1,raw48,Raw_Read_Error_Rate" },
        """)
    let known = DriveReport.build(transport: nil, pages: p, names: .drivedb(db, path: "x"))
    #expect(known.attributeNames.driveFamily == "This drive")
    #expect(try !message(known, 198).contains("Some SSDs"))

    // Hard drives use the standard meaning.
    p.identify![2 * 217] = 0x20; p.identify![2 * 217 + 1] = 0x1C      // 7200 rpm
    p.identify = sealed(p.identify!)
    let hdd = DriveReport.build(transport: nil, pages: p)
    #expect(hdd.drive?.rotationRate == 7200)
    #expect(try !message(hdd, 198).contains("Some SSDs"))
}

@Test func crucialM225Attribute202IsNotLifeUsed() {
    // The Indilinx-based M225 counts flash error bits in 202.
    var r = DriveReport.build(transport: nil, pages: pages("crucial-m4"))
    r.statistics = []
    r.attributes = [attr(202, "Perc_Rated_Life_Used", raw: 100)]
    #expect(DriveReport.assess(r).lifeUsedPercent == 100)              // the m4, for contrast
    r.drive!.model = "CRUCIAL_CT64M225"
    #expect(DriveReport.assess(r).lifeUsedPercent == nil)
    #expect(DriveReport.assess(r).verdict == "healthy")
}

// MARK: - Adapters with more than one drive

@Test func adapterWithTwoDrivesSaysOnlyOneWasRead() throws {
    #expect(DriveReport.unreadDrivesProblem(physicalDisks: []) == nil)
    #expect(DriveReport.unreadDrivesProblem(physicalDisks: ["disk4"]) == nil)
    let text = try #require(DriveReport.unreadDrivesProblem(physicalDisks: ["disk5", "disk4"]))
    #expect(text.contains("2 drives (disk4, disk5)"))
    #expect(text.contains("only the first"))
}

@Test func bitsAboveTheReallocatedCountAreMentioned() {
    // Without this model's entry nobody can say whether they belong to the count.
    func findings(_ raw: UInt64, forDrive: Bool = false) -> [DriveReport.Finding] {
        summary([attr(5, "Reallocated_Sector_Ct", raw: raw, forDrive: forDrive, format: .raw16Raw16)]).findings
    }
    #expect(findings(0x0001_0000).map(\.level) == ["note"])
    #expect(findings(0x0001_1170).map(\.level) == ["warning", "note"])
    #expect(findings(0).isEmpty)
    #expect(findings(0x0001_0000, forDrive: true).isEmpty)      // the entry says they aren't
}
