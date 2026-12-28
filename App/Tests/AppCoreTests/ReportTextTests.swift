import Foundation
import MacSmartCore
import Testing
@testable import AppCore

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../Tests/MacSmartCoreTests/Fixtures").standardizedFileURL

func pages(_ drive: String) -> RawPages { RawPages.load(directory: fixtures.appendingPathComponent(drive)) }
func report(_ drive: String) -> DriveReport { DriveReport.build(transport: "UAS", pages: pages(drive), names: .generic(note: nil)) }

@Test func theCrucialReadsAsHealthy() {
    let t = ReportText(report("crucial-m4"))
    #expect(t.verdict == .healthy)
    #expect(t.headline == "This drive is healthy")
    #expect(t.explanation == "The drive’s own check passed, and macsmart found no warnings.")
    #expect(t.model == "M4-CT256M4SSD2")
    #expect(t.kind == "256 GB solid state drive")
    #expect(t.lifeUsed == 7)
    #expect(t.fact("Powered on") == .init(label: "Powered on", value: "9.0 years", note: "78,570 hours"))
    #expect(t.fact("Data written")?.value == "17.2 TB")
    #expect(t.fact("Temperature")?.value == "Not reported" && t.fact("Temperature")?.isMissing == true)
    #expect(t.fact("Powered on")?.isMissing == false)
}

@Test func findingsSplitIntoATitleAndTheRest() {
    let f = ReportText(report("crucial-m4")).findings
    #expect(f.count == 1)
    #expect(f.first?.title == "24 flash program/erase failures")
    #expect(f.first?.detail == "Blocks the drive retired. Normal in small numbers; worth watching if it climbs.")
    #expect(f.first?.level == .note)

    var r = report("crucial-m4")
    r.summary.findings = [.init(level: "failing", message: "The drive's own health check says it is failing. Copy anything important off it now.", attributeID: nil),
                          .init(level: "warning", message: "End-to-End_Error (184) is at or below its failure threshold.", attributeID: 184)]
    let g = ReportText(r).findings
    #expect(g[0].title == "The drive’s own health check says it is failing")
    #expect(g[0].detail == "Copy anything important off it now.")
    #expect(g[1].title == "End-to-End_Error (184) is at or below its failure threshold")
    #expect(g[1].detail == nil)
}

@Test func eachVerdictHasItsOwnHeadline() {
    var r = report("transcend-ssd220s")
    r.summary.verdict = "failing"
    #expect(ReportText(r).headline == "Copy your data off this drive now")
    r.summary.verdict = "watch"
    #expect(ReportText(r).headline == "Back up this drive and keep an eye on it")
    r.summary.verdict = "unknown"
    #expect(ReportText(r).headline == "macsmart can’t tell how this drive is doing")
    r.adapterSilent = true
    #expect(ReportText(r).headline == "The adapter didn’t answer")
    r.summary.verdict = "something new"
    #expect(ReportText(r).verdict == .unknown)
}

@Test func anotherReadIsOfferedOnlyWhereItMayHelp() {
    var r = report("crucial-m4")
    #expect(!ReportText(r).isWorthAnotherRead)
    r.summary.verdict = "unknown"
    #expect(ReportText(r).isWorthAnotherRead)
    r.drive?.smartEnabled = false
    #expect(!ReportText(r).isWorthAnotherRead, "it has no health data, or it's turned off")
    r.drive = nil
    #expect(!ReportText(r).isWorthAnotherRead, "that takes another adapter")
    r.adapterSilent = true
    #expect(ReportText(r).isWorthAnotherRead)
}

@Test func aSilentSelfCheckIsNotClaimedAsPassed() {
    var r = report("transcend-ssd220s")
    r.selfAssessment = "unknown"
    #expect(ReportText(r).explanation == "macsmart found no warnings. This adapter doesn’t pass on the drive’s own check.")
}

@Test func ageUsesTheUnitThatReadsBest() {
    #expect(ReportText.age(hours: 1) == "1 hour")
    #expect(ReportText.age(hours: 47) == "47 hours")
    #expect(ReportText.age(hours: 48) == "2 days")
    #expect(ReportText.age(hours: 8_499) == "354 days")
    #expect(ReportText.age(hours: 41_220) == "4.7 years")
}

@Test func kindsOfDrive() {
    #expect(ReportText.kind(capacity: 1_000_204_886_016, solidState: false, rpm: 7200) == "1 TB hard drive, 7,200 rpm")
    #expect(ReportText.kind(capacity: 480_103_981_056, solidState: true, rpm: 1) == "480 GB solid state drive")
    #expect(ReportText.kind(capacity: 500_107_862_016, solidState: false, rpm: 0) == "500 GB drive")
}

@Test func theLastSelfTestIsShownHonestly() {
    var r = report("crucial-m4")
    r.selfTests = []
    #expect(ReportText(r).fact("Last self-test")?.value == "None recorded")
    r.selfTests = nil
    #expect(ReportText(r).fact("Last self-test")?.value == "Not reported")
}

@Test func theCopiedReportHasNoSerialNumber() {
    for drive in ["crucial-m4", "transcend-ssd220s"] {
        let r = report(drive)
        let serial = r.drive!.serial
        #expect(r.render(.details).contains(serial))
        let shared = ReportText.shareable(r)
        #expect(!shared.contains(serial))
        #expect(shared.contains(r.drive!.model))
        #expect(shared.contains("Reallocat"))
        #expect(shared.components(separatedBy: "Verdict:").count == 2)     // once
    }
}

@Test func aReadThatGotNothingIsAFailureNotAReport() {
    #expect(ReportText.failure(report("crucial-m4")) == nil)
    var r = report("crucial-m4")
    r.attributes = []                      // the drive answered, only its health data is missing
    #expect(ReportText.failure(r) == nil)
    r.drive = nil
    #expect(ReportText.failure(r) == "The adapter didn’t pass on the drive’s health data. Another adapter may.")
    r.adapterSilent = true
    #expect(ReportText.failure(r)?.hasPrefix("The adapter didn’t answer. Unplug the adapter") == true)
}

@Test func missingReadingsAreNotBlamedOnTheDrive() {
    var r = report("crucial-m4")
    r.summary.lifeUsedPercent = nil
    #expect(ReportText(r).lifeMissing == "This drive doesn’t say how much of its write life is used.")
    r.attributes = []
    r.statistics = []
    r.selfTests = nil
    r.summary.powerOnHours = nil
    r.summary.powerCycles = nil
    r.summary.bytesWritten = nil
    r.summary.bytesRead = nil
    let t = ReportText(r)
    #expect(t.lifeMissing == nil)
    #expect(t.facts.isEmpty)               // six times "Not reported" says nothing
}
