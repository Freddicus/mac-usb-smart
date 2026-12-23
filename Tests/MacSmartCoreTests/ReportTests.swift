import Foundation
import Testing
@testable import MacSmartCore

func pages(_ drive: String) -> RawPages {
    let url = Bundle.module.url(forResource: "Fixtures/\(drive)", withExtension: nil)!
    return RawPages.load(directory: url)
}

@Test func m4Summary() {
    let r = DriveReport.build(transport: "UAS (USB 3 streams)", pages: pages("crucial-m4"))
    #expect(r.summary.verdict == "healthy")
    #expect(r.selfAssessment == "passed")
    #expect(r.summary.lifeUsedPercent == 7)                       // max of statistic (4) and attribute 202 (7)
    #expect(r.summary.lifeUsedSources.count == 2)
    #expect(r.summary.powerOnHours == UInt64(78_570))
    #expect(r.summary.bytesWritten == UInt64(33_505_230_221 * 512))
    #expect(r.summary.temperatureCelsius == nil)                  // the m4 reports 0
    #expect(r.summary.findings.map(\.level) == ["note"])          // 24 program fails
    #expect(r.summary.findings.first?.attributeID == 171)
    let text = r.render(.summary)
    #expect(text.contains("Verdict:            HEALTHY"))
    #expect(text.contains("Data written:       17.2 TB"))
    #expect(text.contains("Powered on:         78,570 hours (9.0 years)"))
}

@Test func transcendSummary() {
    let r = DriveReport.build(transport: nil, pages: pages("transcend-ssd220s"))
    #expect(r.summary.verdict == "healthy")
    #expect(r.summary.lifeUsedPercent == 10)
    #expect(r.summary.temperatureCelsius == 27)
    #expect(r.summary.findings.isEmpty)
    #expect(r.render(.summary).contains("Data written:       2.1 TB"))
}

@Test func detailsIncludesTable() {
    let text = DriveReport.build(transport: nil, pages: pages("crucial-m4")).render(.details)
    #expect(text.contains("ID# ATTRIBUTE_NAME"))
    #expect(text.contains("Serial:            FAKE-SERIAL-M4-00001"))
    #expect(text.contains("Device statistics"))
}

@Test func jsonRoundTrips() throws {
    let r = DriveReport.build(transport: "UAS", pages: pages("crucial-m4"))
    let back = try JSONDecoder().decode(DriveReport.self, from: Data(r.renderJSON().utf8))
    #expect(back == r)
}

/// Take a healthy report, change some attributes, and re-run the assessment.
func assessed(_ change: (inout DriveReport) -> Void) -> DriveReport.Summary {
    var r = DriveReport.build(transport: nil, pages: pages("transcend-ssd220s"))
    change(&r)
    return DriveReport.assess(r)
}

func setRaw(_ r: inout DriveReport, _ id: Int, _ raw: UInt64) {
    if let i = r.attributes.firstIndex(where: { $0.id == id }) { r.attributes[i].raw = raw }
    else { r.attributes.append(.init(id: id, name: AttributeNames.name(UInt8(id)), current: 100, worst: 100, threshold: 0, raw: raw, rawHex: "", prefailure: false)) }
}

@Test func reallocatedSectorsMeanWatch() {
    let s = assessed { setRaw(&$0, 5, 12) }
    #expect(s.verdict == "watch")
    #expect(s.findings.contains { $0.attributeID == 5 && $0.message.hasPrefix("12 reallocated sectors") })
}

@Test func pendingSectorsMeanWatch() {
    #expect(assessed { setRaw(&$0, 197, 1) }.verdict == "watch")
    #expect(assessed { setRaw(&$0, 198, 3) }.verdict == "watch")
}

@Test func crcErrorsAreOnlyANote() {
    let s = assessed { setRaw(&$0, 199, 40) }
    #expect(s.verdict == "healthy")
    #expect(s.findings.first?.level == "note")
}

@Test func failingSelfAssessmentFails() {
    #expect(assessed { $0.selfAssessment = "failing" }.verdict == "failing")
}

@Test func attributeBelowThresholdFails() {
    let s = assessed { r in
        let i = r.attributes.firstIndex { $0.id == 177 }!
        r.attributes[i].prefailure = true
        r.attributes[i].failed = "now"
    }
    #expect(s.verdict == "failing")
    let past = assessed { r in r.attributes[0].prefailure = true; r.attributes[0].failed = "past" }
    #expect(past.verdict == "watch")
}

@Test func wornOutDrive() {
    var p = pages("transcend-ssd220s")
    // Device Statistics page 7, offset 8: set the percentage-used byte to 104.
    p.deviceStatistics[7]![8] = 104
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.summary.lifeUsedPercent == 104)
    #expect(r.summary.verdict == "watch")
}

@Test func noDataIsUnknown() {
    let r = DriveReport.build(transport: nil, pages: RawPages())
    #expect(r.summary.verdict == "unknown")
    #expect(r.render(.summary).contains("did not answer IDENTIFY"))
}

@Test func formatting() {
    #expect(Fmt.int(0) == "0")
    #expect(Fmt.int(999) == "999")
    #expect(Fmt.int(1_000) == "1,000")
    #expect(Fmt.int(33_505_230_221) == "33,505,230,221")
    #expect(Fmt.bytes(512) == "512 bytes")
    #expect(Fmt.bytes(256_060_514_304) == "256 GB")
    #expect(Fmt.bytes(2_143_497_472_000) == "2.1 TB")
}

// MARK: - Review fixes

@Test func fixedSenseWithoutATAInfoIsNotRegisters() {
    var s = [UInt8](repeating: 0, count: 18)
    s[0] = 0x70; s[2] = 0x05; s[7] = 10; s[12] = 0x20; s[13] = 0x00     // ILLEGAL REQUEST, invalid opcode
    #expect(Sense.ataRegisters(s) == nil)
}

@Test func unknownSelfAssessmentStillHealthyWithGoodAttributes() {
    #expect(assessed { $0.selfAssessment = "unknown" }.verdict == "healthy")
    #expect(assessed { $0.selfAssessment = nil }.verdict == "healthy")
}

@Test func hotDriveIsOnlyANote() {
    let s = assessed { r in
        let i = r.attributes.firstIndex { $0.id == 194 }!
        r.attributes[i].failed = "now"
    }
    #expect(s.verdict == "healthy")
    #expect(s.findings.first { $0.attributeID == 194 }?.level == "note")
}

@Test func oldAgeAttributeAtThresholdIsWatchNotFailing() {
    let s = assessed { r in
        let i = r.attributes.firstIndex { $0.id == 9 }!   // Power_On_Hours, old-age
        r.attributes[i].prefailure = false
        r.attributes[i].failed = "now"
    }
    #expect(s.verdict == "watch")
}

@Test func garbledSMARTIsUnknownNotHealthy() {
    var p = pages("transcend-ssd220s")
    p.smartData![100] &+= 1                       // break the checksum
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.smartChecksumValid == false)
    #expect(r.summary.verdict == "unknown")
    // ...but the drive's own failing verdict still stands.
    #expect(assessed { $0.smartChecksumValid = false; $0.selfAssessment = "failing" }.verdict == "failing")
}

@Test func noThresholdsAndNoSelfAssessmentIsUnknown() {
    var p = pages("transcend-ssd220s")
    p.smartThresholds = nil
    p.returnStatusSense = nil
    #expect(DriveReport.build(transport: nil, pages: p).summary.verdict == "unknown")
    p.returnStatusSense = pages("transcend-ssd220s").returnStatusSense
    #expect(DriveReport.build(transport: nil, pages: p).summary.verdict == "healthy")
}

@Test func attribute202OnlyCountsForCrucialMicron() {
    var r = DriveReport.build(transport: nil, pages: pages("crucial-m4"))
    r.drive!.model = "SAMSUNG SSD 860"
    let s = DriveReport.assess(r)
    #expect(s.lifeUsedPercent == 4)               // Device Statistics only
    #expect(s.lifeUsedSources.map(\.source) == ["Device Statistics"])
}

@Test func emptyRegistersFromTheBridgeAreNotReportedNotUnknown() {
    // Fixed-format sense from a JMicron JMS578 (2026-12-22): ASC/ASCQ 00/1D "registers available",
    // but every register is zero, so neither "passed" (4F/C2) nor "failing" (F4/2C).
    let jmicron: [UInt8] = [0x70, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00,
                            0x00, 0x00, 0x00, 0x1D, 0x00, 0x00, 0x00, 0x00]
    var p = pages("transcend-ssd220s")
    p.returnStatusSense = jmicron
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.selfAssessment == "not reported")
    #expect(r.summary.verdict == "healthy")           // falls back to the attributes, like smartctl
    #expect(r.render(.summary).contains("not reported by this adapter"))
    // A real reply with DRDY set but odd LBA values stays "unknown".
    var odd = jmicron; odd[4] = 0x50; odd[10] = 0x12; odd[11] = 0x34
    p.returnStatusSense = odd
    #expect(DriveReport.build(transport: nil, pages: p).selfAssessment == "unknown")
}
