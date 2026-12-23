import Foundation
import MacSmartCore
import Testing
@testable import AppCore

func withStore(_ body: (ReportStore) throws -> Void) rethrows {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-store-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(ReportStore(directory: dir))
}

@Test func aSavedReportComesBackTheSame() throws {
    try withStore { store in
        let when = Date(timeIntervalSince1970: 1_798_000_000)
        let saved = try store.save(report("crucial-m4"), pages: pages("crucial-m4"), date: when, driveKey: "AAAA-1", adapter: "Insignia")
        let all = store.all()
        #expect(all.count == 1)
        #expect(all.first == saved)
        #expect(all.first?.report == report("crucial-m4"))
        // The folder is also what `macsmart show` reads.
        #expect(RawPages.load(directory: saved.folder) == pages("crucial-m4"))
    }
}

@Test func theNewestReportOfADriveWins() throws {
    try withStore { store in
        for (i, drive) in ["crucial-m4", "transcend-ssd220s", "crucial-m4"].enumerated() {
            try store.save(report(drive), pages: pages(drive), date: Date(timeIntervalSince1970: Double(1000 + i)),
                           driveKey: drive == "crucial-m4" ? "K1" : "K2", adapter: "A")
        }
        #expect(store.all().map(\.date.timeIntervalSince1970) == [1002, 1001, 1000])
        #expect(store.latest(driveKey: "K1")?.date.timeIntervalSince1970 == 1002)
        #expect(store.latest(driveKey: "K3") == nil)
    }
}

@Test func onlyTheUserCanReadSavedReports() throws {
    try withStore { store in
        let saved = try store.save(report("crucial-m4"), pages: pages("crucial-m4"), date: Date(), driveKey: nil, adapter: "A")
        for url in [store.directory, saved.folder] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
        }
    }
}

@Test func damagedReportsAreSkipped() throws {
    try withStore { store in
        let saved = try store.save(report("crucial-m4"), pages: pages("crucial-m4"), date: Date(), driveKey: "K", adapter: "A")
        try Data("not json".utf8).write(to: saved.folder.appendingPathComponent("report.json"))
        #expect(store.all().isEmpty)
    }
}

@Test func aHelperReplyBecomesAReport() throws {
    // The helper's JSON has generic names and anything a self-test added; the pages have the rest.
    var r = report("transcend-ssd220s")
    r.problems = ["READ LOG EXT: something"]
    r.transport = "UAS (USB 3 streams)"
    var files: [String: Data] = [:]
    let folder = fixtures.appendingPathComponent("transcend-ssd220s")
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        files[name] = try Data(contentsOf: folder.appendingPathComponent(name))
    }
    let reply = HelperReply(outcome: .report, report: Data(r.renderJSON().utf8), pages: files)
    let done = try #require(CompletedRead(reply, names: .generic(note: nil)))
    #expect(done.pages == pages("transcend-ssd220s"))
    #expect(done.report.problems == r.problems)
    #expect(done.report.transport == r.transport)
    #expect(done.report.summary == r.summary)
    #expect(CompletedRead(HelperReply(outcome: .report, report: Data("x".utf8)), names: .generic(note: nil)) == nil)
}

@Test func pageNamesFromTheHelperStayInTheFolder() {
    // Only names a dump really uses are read back, so nothing can point outside.
    #expect(CompletedRead.isPageName("identify.bin"))
    #expect(CompletedRead.isPageName("devstat-page7.bin"))
    #expect(!CompletedRead.isPageName("../identify.bin"))
    #expect(!CompletedRead.isPageName("other.bin"))
}

private func files(_ drive: String) throws -> [String: Data] {
    let folder = fixtures.appendingPathComponent(drive)
    return try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: folder.path).map {
        ($0, try Data(contentsOf: folder.appendingPathComponent($0)))
    })
}

@Test func aReportWithoutItsPagesIsStillAReport() throws {
    // The command couldn't save its pages (a full disk), but its report is complete.
    let r = report("crucial-m4")
    let done = try #require(CompletedRead(HelperReply(outcome: .report, report: Data(r.renderJSON().utf8)), names: .generic(note: nil)))
    #expect(done.report == r)
    var some = try files("crucial-m4")
    some["smart-data.bin"] = nil
    let partly = try #require(CompletedRead(HelperReply(outcome: .report, report: Data(r.renderJSON().utf8), pages: some), names: .generic(note: nil)))
    #expect(partly.report == r)
}

@Test func anOldSelfTestIsNotAddedAgain() throws {
    // A log page with one short test that passed at 13,000 hours.
    var page = [UInt8](repeating: 0, count: 512)
    page.replaceSubrange(0..<6, with: [1, 0, 1, 0, 0xC8, 0x32])
    page[508] = 1
    page[511] = 0 &- page.reduce(0, &+)
    var some = try files("crucial-m4")
    some["self-test-log.bin"] = Data(page)
    var p = pages("crucial-m4")
    p.selfTestLog = page
    // Without the drive's own names, the helper can put a logged test at other hours.
    var r = DriveReport.build(transport: nil, pages: p, names: .generic(note: nil))
    let logged = try #require(r.selfTests?.first)
    let count = r.selfTests!.count
    r.selfTests![0].powerOnHours = (logged.powerOnHours ?? 0) + 65_536
    let done = try #require(CompletedRead(HelperReply(outcome: .report, report: Data(r.renderJSON().utf8), pages: some), names: .generic(note: nil)))
    #expect(done.report.selfTests?.count == count)
    #expect(done.report.selfTests?.first == logged)
}

@Test(arguments: ["return-status-sense.bin", "smart-thresholds.bin"])
func aLostPageDoesNotMakeAFailingDriveLookBetter(page: String) throws {
    var r = report("crucial-m4")
    r.selfAssessment = "failing"
    r.summary.verdict = "failing"
    var some = try files("crucial-m4")
    some[page] = nil
    let done = try #require(CompletedRead(HelperReply(outcome: .report, report: Data(r.renderJSON().utf8), pages: some), names: .generic(note: nil)))
    #expect(done.report == r)
}
