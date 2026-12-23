import Foundation
import Testing
@testable import MacSmartCore

// MARK: - Builders

/// A SMART self-test log sector. `tests` are oldest first, as a drive would add them.
func makeSelfTestLog(_ tests: [(type: UInt8, status: UInt8, hours: UInt16, lba: UInt32)]) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 512)
    b[0] = 1
    for (n, t) in tests.enumerated() {
        let o = 2 + (n % 21) * 24
        b[o] = t.type; b[o + 1] = t.status
        b[o + 2] = UInt8(t.hours & 0xFF); b[o + 3] = UInt8(t.hours >> 8)
        for k in 0..<4 { b[o + 5 + k] = UInt8((t.lba >> (8 * UInt32(k))) & 0xFF) }
    }
    b[508] = tests.isEmpty ? 0 : UInt8((tests.count - 1) % 21 + 1)
    return sealed(b)
}

/// An Extended SMART self-test log sector (log 0x07). `tests` are oldest first.
func makeExtendedLog(_ tests: [(type: UInt8, status: UInt8, hours: UInt16, lba: UInt64)]) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 512)
    b[0] = 1
    for (n, t) in tests.enumerated() {
        let o = 4 + (n % 19) * 26
        b[o] = t.type; b[o + 1] = t.status
        b[o + 2] = UInt8(t.hours & 0xFF); b[o + 3] = UInt8(t.hours >> 8)
        for k in 0..<6 { b[o + 5 + k] = UInt8((t.lba >> (8 * UInt64(k))) & 0xFF) }
    }
    b[2] = tests.isEmpty ? 0 : UInt8((tests.count - 1) % 19 + 1)
    return sealed(b)
}

/// What a real Transcend SSD220S returns for log 0x06 after an extended test at 8,499 (0x2133) hours:
/// no test type, only the low byte of the hours, and no checksum.
let transcendStandardLog: [UInt8] = {
    var b = [UInt8](repeating: 0, count: 512)
    b[0] = 1; b[4] = 0x33; b[508] = 1
    return b
}()

func logs(_ standard: [UInt8]?, _ extended: [UInt8]? = nil) -> SelfTestLogs {
    var p = RawPages(); p.selfTestLog = standard; p.selfTestLogExtended = extended
    return SelfTestLogs(p)
}

/// The Transcend's SMART data with another self-test execution status byte.
func smartData(status: UInt8) -> [UInt8] {
    var b = pages("transcend-ssd220s").smartData!
    b[363] = status
    return sealed(b)
}

func observed(_ status: UInt8) -> SMARTData { SMARTData(smartData(status: status))! }

func report(_ log: [UInt8]?, status: UInt8 = 0) -> DriveReport {
    var p = pages("transcend-ssd220s")
    p.smartData = smartData(status: status)
    p.selfTestLog = log
    return DriveReport.build(transport: nil, pages: p)
}

// MARK: - Commands and policy

@Test func selfTestCDBs() {
    #expect(Commands.smartReadSelfTestLog().cdb == [0x85, 0x08, 0x0E, 0, 0xD5, 0, 1, 0, 0x06, 0, 0x4F, 0, 0xC2, 0x40, 0xB0, 0])
    #expect(Commands.smartReadSelfTestLog().dataInLength == 512)
    #expect(Commands.startSelfTest(.short).cdb == [0x85, 0x06, 0, 0, 0xD4, 0, 0, 0, 0x01, 0, 0x4F, 0, 0xC2, 0x40, 0xB0, 0])
    #expect(Commands.startSelfTest(.extended).cdb[8] == 0x02)
    #expect(Commands.abortSelfTest().cdb[8] == 0x7F)
    #expect(Commands.startSelfTest(.short).dataInLength == 0)
}

@Test func selfTestsNeedExplicitPermission() throws {
    try ReadOnlyPolicy.check(Commands.smartReadSelfTestLog())            // a plain read
    for c in [Commands.startSelfTest(.short), Commands.startSelfTest(.extended), Commands.abortSelfTest()] {
        #expect(throws: ReadOnlyPolicy.Violation.ataCommandNotAllowed(command: 0xB0, feature: 0xD4)) { try ReadOnlyPolicy.check(c) }
        try ReadOnlyPolicy.check(c, selfTests: true)
    }
}

@Test func selfTestPermissionAllowsNothingElse() {
    func refused(_ base: Command, _ what: String, _ change: (inout [UInt8]) -> Void) {
        var cdb = base.cdb
        change(&cdb)
        #expect(throws: (any Error).self, "\(what)") {
            try ReadOnlyPolicy.check(Command(name: what, cdb: cdb, dataInLength: base.dataInLength), selfTests: true)
        }
    }
    let start = Commands.startSelfTest(.short), log = Commands.smartReadSelfTestLog()
    // Other EXECUTE OFF-LINE IMMEDIATE subcommands: off-line collection, conveyance, selective, captive, vendor.
    for sub: UInt8 in [0x00, 0x03, 0x04, 0x05, 0x40, 0x7E, 0x80, 0x81, 0x82, 0x83, 0x84, 0x90, 0xFF] {
        refused(start, String(format: "subcommand %02X", sub)) { $0[8] = sub }
    }
    // Neighbouring SMART features: autosave, save attributes, WRITE LOG, enable, disable, auto off-line.
    for feature: UInt8 in [0xD2, 0xD3, 0xD6, 0xD7, 0xD8, 0xD9, 0xDB] {
        refused(start, String(format: "feature %02X", feature)) { $0[4] = feature }
        refused(log, String(format: "log feature %02X", feature)) { $0[4] = feature }
    }
    refused(start, "as data-in") { $0[1] = 4 << 1; $0[2] = 0x0E }
    refused(start, "extended") { $0[1] |= 1 }
    refused(start, "high LBA bits") { $0[7] = 1 }
    refused(start, "other ATA command") { $0[14] = 0xF4 }
    refused(log, "selective self-test log") { $0[8] = 0x09 }
    refused(log, "two sectors") { $0[6] = 2 }
}

// MARK: - The log

@Test func readsTheLogNewestFirst() throws {
    let log = try #require(SelfTestLog(makeSelfTestLog([(1, 0x00, 100, 0), (2, 0x73, 200, 12345), (0x81, 0x10, 300, 0)])))
    #expect(log.tests.map(\.type) == ["captive short", "extended", "short"])
    #expect(log.tests.map(\.result) == ["aborted", "failed", "passed"])
    #expect(log.tests[1].detail == "read failure")
    #expect(log.tests[1].percentLeft == 30)
    #expect(log.tests[1].failingSector == UInt64(12345))
    #expect(log.tests[0].failingSector == nil)
    #expect(log.tests.map(\.loggedHours) == [300, 200, 100])
}

@Test func logWrapsAround() throws {
    // 25 tests in 21 slots: the newest is in slot 4, and the four oldest are gone.
    let log = try #require(SelfTestLog(makeSelfTestLog((1...25).map { (1, 0, UInt16($0), 0) })))
    #expect(log.tests.map(\.loggedHours) == Array((5...25).reversed()))
}

@Test func emptyAndDamagedLogs() {
    #expect(SelfTestLog(makeSelfTestLog([]))?.tests == [])
    #expect(SelfTestLog([]) == nil)
    var bad = makeSelfTestLog([(1, 0, 100, 0)]); bad[3] ^= 1
    #expect(SelfTestLog(bad) == nil)
    var index = makeSelfTestLog([(1, 0, 100, 0)]); index[508] = 22
    #expect(SelfTestLog(sealed(index)) == nil)
}

@Test func namesEveryResult() {
    let results = (0...15).map { SelfTest(typeCode: 1, status: UInt8($0) << 4, hours: 0, lba: 0).result }
    let failed = [String](repeating: "failed", count: 6), unknown = [String](repeating: "unknown", count: 6)
    // In one expression, this is too much for Xcode 16.4's compiler.
    var expected: [String] = ["passed", "aborted", "interrupted"]
    expected += failed
    expected += unknown
    expected.append("running")
    #expect(results == expected)
    #expect(SelfTest(typeCode: 0xFF, status: 0, hours: 0, lba: 0).type == "vendor-specific")
}

// MARK: - The extended log

@Test func readsTheExtendedLog() throws {
    let log = try #require(SelfTestLog(extended: makeExtendedLog([(1, 0x00, 100, 0), (2, 0x70, 200, 0x1_2345_6789)])))
    #expect(log.tests.map(\.type) == ["extended", "short"])
    #expect(log.tests[0].failingSector == UInt64(0x1_2345_6789))                       // beyond 32 bits
    #expect(log.tests.map(\.loggedHours) == [200, 100])
    let wrapped = try #require(SelfTestLog(extended: makeExtendedLog((1...21).map { (1, 0, UInt16($0), 0) })))
    #expect(wrapped.tests.map(\.loggedHours) == Array((3...21).reversed()))
    #expect(SelfTestLog(extended: makeExtendedLog([]))?.tests == [])
}

@Test func damagedExtendedLogs() {
    #expect(SelfTestLog(extended: []) == nil)
    var bad = makeExtendedLog([(1, 0, 100, 0)]); bad[5] ^= 1
    #expect(SelfTestLog(extended: bad) == nil)
    // The newest entry is in a later sector, which isn't read.
    var far = makeExtendedLog([(1, 0, 100, 0)]); far[2] = 20
    #expect(SelfTestLog(extended: sealed(far)) == nil)
    far[2] = 1; far[3] = 1
    #expect(SelfTestLog(extended: sealed(far)) == nil)
}

@Test func transcendFallsBackToTheExtendedLog() {
    var p = pages("transcend-ssd220s")
    p.selfTestLog = transcendStandardLog
    p.selfTestLogExtended = makeExtendedLog([(2, 0, 8499, 0), (2, 0, 8499, 0)])
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.selfTests?.map(\.type) == ["extended", "extended"])
    #expect(r.render(.summary).contains("Last self-test:     extended, passed at 8,499 hours\n"))
    #expect(r.problems.isEmpty)
    p.selfTestLogExtended = nil
    #expect(DriveReport.build(transport: nil, pages: p).problems.contains { $0.contains("elf-test log") })
}

/// The same drive's extended log six power cycles later: the two entries are gone, and slot 4
/// holds only the hours.
let transcendFadedLog: [UInt8] = {
    var b = [UInt8](repeating: 0, count: 512)
    b[0] = 1; b[2] = 4; b[0x54] = 0x33; b[0x55] = 0x21; b[511] = 0xA7
    return b
}()

@Test func anEntryWithoutATypeIsNotAPassedTest() {
    var p = pages("transcend-ssd220s")
    p.selfTestLog = transcendStandardLog
    p.selfTestLogExtended = transcendFadedLog
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.selfTests?.map(\.result) == ["unknown"])
    #expect(r.selfTests?.first?.powerOnHours == UInt64(8499))
    #expect(r.render(.summary).contains("Last self-test:     at 8,499 hours; the drive kept no type or result\n"))
    #expect(!r.render(.details).contains("off-line, passed"))
    #expect(r.summary.verdict == "healthy" && r.problems.isEmpty)
    // A failure code is still a failure, whatever the type.
    #expect(SelfTest(typeCode: 0, status: 0x70, hours: 1, lba: 0).result == "failed")
}

@Test func followsATestLoggedWithoutAType() {
    // If the drive logs the new test that way too, the status byte decides, after a short wait
    // for a proper entry.
    let before = logs(transcendStandardLog, makeExtendedLog([])), after = logs(transcendStandardLog, transcendFadedLog)
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    #expect(m.observe(observed(0), logs: after, elapsed: 2) == .running(percentLeft: nil))
    _ = m.observe(observed(0xF5), logs: nil, elapsed: 7)
    #expect(m.observe(observed(0), logs: after, elapsed: 60) == .running(percentLeft: nil))
    #expect(m.observe(observed(0), logs: after, elapsed: 65) == .running(percentLeft: nil))
    guard case .finished(let t) = m.observe(observed(0), logs: after, elapsed: 70) else { Issue.record("not finished"); return }
    #expect(t.type == "short" && t.result == "passed")
}

@Test func theStandardLogIsPreferredUnlessEmpty() {
    let short = makeSelfTestLog([(1, 0, 5, 0)]), extended = makeExtendedLog([(2, 0, 9, 0)])
    #expect(logs(short, extended).best?.tests.map(\.type) == ["short"])
    #expect(logs(makeSelfTestLog([]), extended).best?.tests.map(\.type) == ["extended"])
    #expect(logs(makeSelfTestLog([]), nil).best?.tests == [])
    #expect(logs(nil, nil).best == nil)
}

@Test func extendedLogIsNeededOnlyWhenTheStandardOneSaysNothing() {
    #expect(!logs(makeSelfTestLog([(1, 0, 5, 0)])).needsExtended)
    #expect(logs(makeSelfTestLog([])).needsExtended)
    #expect(logs(transcendStandardLog).needsExtended)
    #expect(logs(nil).needsExtended)
}

@Test func followsATestInTheExtendedLog() {
    let before = logs(transcendStandardLog, makeExtendedLog([(2, 0, 8499, 0)]))
    let after = logs(transcendStandardLog, makeExtendedLog([(2, 0, 8499, 0), (1, 0, 8499, 0)]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    #expect(m.observe(observed(0), logs: before, elapsed: 2) == .running(percentLeft: nil))
    guard case .finished(let t) = m.observe(observed(0), logs: after, elapsed: 7) else { Issue.record("not finished"); return }
    #expect(t.type == "short" && t.result == "passed")
}

@Test func aLogThatOnlyNowCanBeReadIsNotNews() {
    // Its entries may be old: only a log that was readable before can show a new one.
    let old = makeExtendedLog([(1, 0, 100, 0)])
    #expect(logs(nil, old).newEntry(.short, since: logs(makeSelfTestLog([]))) == nil)
    #expect(logs(nil, old).newEntry(.short, since: logs(nil, old)) == nil)
}

// MARK: - The report

@Test func reportShowsTheLastSelfTest() {
    let r = report(makeSelfTestLog([(1, 0, 50, 0), (2, 0, 8499, 0)]))
    #expect(r.selfTests?.count == 2)
    #expect(r.summary.verdict == "healthy")
    #expect(r.render(.summary).contains("Last self-test:     extended, passed at 8,499 hours\n"))
    #expect(r.render(.details).contains("Self-tests"))
    #expect(report(makeSelfTestLog([])).render(.summary).contains("Last self-test:     none recorded"))
    #expect(!report(nil).render(.summary).contains("Last self-test"))
}

@Test func wrappedHoursAreTheLatestThatFit() {
    // The log keeps 16 bits of hours. The m4 has 78,570, and its log says 11,601.
    var p = pages("crucial-m4")
    p.selfTestLog = makeSelfTestLog([(0xFF, 0, 11601, 0)])
    let r = DriveReport.build(transport: nil, pages: p)
    #expect(r.selfTests?.first?.loggedHours == 11601)
    #expect(r.selfTests?.first?.powerOnHours == UInt64(77137))
    #expect(r.render(.summary).contains("vendor-specific, passed at 77,137 hours or earlier"))
}

@Test func failedSelfTestMeansWatch() throws {
    let r = report(makeSelfTestLog([(2, 0x79, 8000, 4242)]))
    #expect(r.summary.verdict == "watch")
    let f = try #require(r.summary.findings.first { $0.level == "warning" })
    #expect(f.message.contains("extended self-test") && f.message.contains("read failure") && f.message.contains("4,242"))
}

@Test func laterPassesClearOnlyWhatTheyCover() {
    let failedShort: (UInt8, UInt8, UInt16, UInt32) = (1, 0x70, 10, 1), failedExtended: (UInt8, UInt8, UInt16, UInt32) = (2, 0x70, 10, 1)
    func verdict(_ t: [(UInt8, UInt8, UInt16, UInt32)]) -> String { report(makeSelfTestLog(t.map { ($0.0, $0.1, $0.2, $0.3) })).summary.verdict }
    #expect(verdict([failedExtended, (2, 0, 20, 0)]) == "healthy")
    #expect(verdict([failedShort, (2, 0, 20, 0)]) == "healthy")
    #expect(verdict([failedShort, (1, 0, 20, 0)]) == "healthy")
    #expect(verdict([failedExtended, (1, 0, 20, 0)]) == "watch")      // a short test covers less
    #expect(verdict([failedExtended, (0xFF, 0, 20, 0)]) == "watch")
    #expect(verdict([(2, 0, 5, 0), failedExtended]) == "watch")
    #expect(verdict([(2, 0x10, 5, 0), (1, 0x20, 6, 0)]) == "healthy") // stopped tests prove nothing
}

@Test func damagedLogIsAProblemButNotAVerdict() {
    var bad = makeSelfTestLog([(2, 0x70, 10, 1)]); bad[3] ^= 1
    for log in [bad, []] {
        let r = report(log)
        #expect(r.summary.verdict == "healthy" && r.selfTests == nil)
        #expect(r.problems.contains { $0.contains("elf-test log") })
    }
}

@Test func runningSelfTestIsANote() {
    let r = report(makeSelfTestLog([]), status: 0xF4)
    #expect(r.summary.verdict == "healthy")
    #expect(r.summary.findings.contains { $0.level == "note" && $0.message.contains("40% left") })
}

@Test func dumpKeepsTheSelfTestLog() throws {
    try withTemporaryFolder { dir in
        var p = pages("crucial-m4")
        p.selfTestLog = makeSelfTestLog([(1, 0, 5, 0)])
        p.selfTestLogExtended = makeExtendedLog([(2, 0, 6, 0)])
        try p.save(to: dir)
        #expect(RawPages.load(directory: dir) == p)
        p.selfTestLog = nil
        try p.save(to: dir)
        #expect(RawPages.load(directory: dir).selfTestLog == nil)
    }
}

// MARK: - Before starting

@Test func realDrivesOfferSelfTests() throws {
    // smartctl reports 1 and 2 minutes for the Transcend, 2 and 19 for the m4.
    for (drive, short, extended) in [("transcend-ssd220s", 1, 2), ("crucial-m4", 2, 19)] {
        let d = try #require(SMARTData(pages(drive).smartData!))
        #expect(d.selfTestsSupported)
        #expect(d.estimatedMinutes(.short) == short && d.estimatedMinutes(.extended) == extended)
    }
}

@Test func longEstimatesUseTheWideField() throws {
    var b = pages("crucial-m4").smartData!
    b[373] = 0xFF; b[375] = 0x2C; b[376] = 0x01
    #expect(SMARTData(sealed(b))?.estimatedMinutes(.extended) == 300)
}

@Test func reasonsNotToStart() {
    var p = pages("transcend-ssd220s")
    #expect(SelfTestMonitor.reasonNotToStart(p) == nil)
    p.smartData = smartData(status: 0xF3)
    #expect(SelfTestMonitor.reasonNotToStart(p)?.contains("already running (30% left)") == true)
    var none = pages("transcend-ssd220s").smartData!; none[367] &= ~0x10
    p.smartData = sealed(none)
    #expect(SelfTestMonitor.reasonNotToStart(p)?.contains("doesn't offer") == true)
    p.smartData![100] &+= 1
    #expect(SelfTestMonitor.reasonNotToStart(p) != nil)
    p.smartData = nil
    #expect(SelfTestMonitor.reasonNotToStart(p) != nil)
}

// MARK: - Following a test

@Test func followsATestToItsLogEntry() {
    let before = logs(makeSelfTestLog([(1, 0, 100, 0)]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    #expect(m.observe(observed(0xF9), logs: nil, elapsed: 2) == .running(percentLeft: 90))
    #expect(m.observe(observed(0xF1), logs: nil, elapsed: 30) == .running(percentLeft: 10))
    let after = logs(makeSelfTestLog([(1, 0, 100, 0), (1, 0x70, 101, 7)]))
    guard case .finished(let t) = m.observe(observed(0x70), logs: after, elapsed: 60) else { Issue.record("not finished"); return }
    #expect(t.result == "failed" && t.failingSector == UInt64(7))
}

@Test func anOldPassIsNotThisTestsPass() {
    // Right after the start, the drive may still show the previous test's "completed" status.
    let before = logs(makeSelfTestLog([(1, 0, 100, 0)]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    #expect(m.observe(observed(0), logs: before, elapsed: 2) == .running(percentLeft: nil))
    #expect(m.observe(observed(0), logs: before, elapsed: 31) == .neverStarted)
}

@Test func aQuickTestCountsWithoutBeingSeenRunning() {
    // Same hour, same result: only the slot is new.
    let before = logs(makeSelfTestLog([(1, 0, 100, 0)])), after = logs(makeSelfTestLog([(1, 0, 100, 0), (1, 0, 100, 0)]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    guard case .finished(let t) = m.observe(observed(0), logs: after, elapsed: 2) else { Issue.record("not finished"); return }
    #expect(t.result == "passed")
}

@Test func anotherKindOfTestIsNotThisOne() {
    // The m4 logs its own vendor tests.
    let before = logs(makeSelfTestLog([])), vendor = logs(makeSelfTestLog([(0xFF, 0, 100, 0)]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    #expect(m.observe(observed(0), logs: vendor, elapsed: 2) == .running(percentLeft: nil))
}

@Test func withoutALogTheStatusDecidesOnceSeenRunning() {
    var m = SelfTestMonitor(kind: .extended, logsBefore: logs(nil), statusBefore: 0)
    #expect(m.observe(observed(0), logs: nil, elapsed: 2) == .running(percentLeft: nil))
    #expect(m.observe(observed(0xF5), logs: nil, elapsed: 5) == .running(percentLeft: 50))
    guard case .finished(let t) = m.observe(observed(0x20), logs: nil, elapsed: 60) else { Issue.record("not finished"); return }
    #expect(t.result == "interrupted" && t.type == "extended")
}

@Test func aLateLogEntryIsWaitedForBriefly() {
    let before = logs(makeSelfTestLog([]))
    var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0)
    _ = m.observe(observed(0xF1), logs: nil, elapsed: 5)
    #expect(m.observe(observed(0), logs: before, elapsed: 10) == .running(percentLeft: nil))
    #expect(m.observe(observed(0), logs: before, elapsed: 15) == .running(percentLeft: nil))
    guard case .finished(let t) = m.observe(observed(0), logs: before, elapsed: 20) else { Issue.record("not finished"); return }
    #expect(t.result == "passed")
}

@Test func aResultTheLogMissedStillCounts() {
    // The drive has no readable log, or never wrote the entry: the test just run must still show.
    var r = report(nil)
    r.include(SelfTest(typeCode: 1, status: 0x70, hours: 0, lba: 0))
    #expect(r.summary.verdict == "watch")
    #expect(r.selfTests?.map(\.result) == ["failed"])
    #expect(r.selfTests?.first?.powerOnHours == r.summary.powerOnHours)
    #expect(!r.render(.summary).contains("or earlier"))

    // An old pass of the same kind doesn't stand in for the new one.
    var old = report(makeSelfTestLog([(2, 0, 1000, 0), (1, 0x70, 5000, 3)]))
    #expect(old.summary.verdict == "watch")
    old.include(SelfTest(typeCode: 2, status: 0, hours: 0, lba: 0))
    #expect(old.summary.verdict == "healthy")
}

@Test func tellsNewLogEntriesFromOldOnes() throws {
    let one = logs(makeSelfTestLog([(1, 0, 100, 0)])), two = logs(makeSelfTestLog([(1, 0, 100, 0), (1, 0, 100, 0)]))
    #expect(one.newEntry(.short, since: one) == nil)
    #expect(two.newEntry(.short, since: one) != nil)
    #expect(two.newEntry(.extended, since: one) == nil)
    #expect(one.newEntry(.short, since: logs(makeSelfTestLog([]))) != nil)
}

@Test func aFailureInTheStatusByteAlwaysShows() {
    // The status byte still says how the last test ended.
    var damaged = makeSelfTestLog([(1, 0, 100, 0)]); damaged[3] ^= 1
    for log in [nil, damaged, makeSelfTestLog([])] {
        let r = report(log, status: 0x70)
        #expect(r.summary.verdict == "watch")
        #expect(r.summary.findings.contains { $0.message.contains("last self-test failed (read failure)") })
    }
    #expect(report(nil, status: 0x10).summary.verdict == "healthy")                       // aborted
    #expect(report(makeSelfTestLog([(2, 0, 9, 0)]), status: 0x70).summary.verdict == "watch")     // they disagree
}

@Test func noEstimateIsNotZeroMinutes() throws {
    var b = pages("crucial-m4").smartData!
    b[372] = 0; b[373] = 0
    #expect(SMARTData(sealed(b))?.estimatedMinutes(.short) == nil)
    #expect(SMARTData(sealed(b))?.estimatedMinutes(.extended) == nil)
    b[373] = 0xFF; b[375] = 0; b[376] = 0
    #expect(SMARTData(sealed(b))?.estimatedMinutes(.extended) == nil)
}

@Test func aStatusThatStaysChangedMeansTheTestRan() {
    // Too quick to be seen running, and no log: only the status byte moved, and it stays that way.
    var m = SelfTestMonitor(kind: .short, logsBefore: logs(nil), statusBefore: 0x10)
    #expect(m.observe(observed(0x10), logs: nil, elapsed: 1) == .running(percentLeft: nil))
    #expect(m.observe(observed(0), logs: nil, elapsed: 2) == .running(percentLeft: nil))
    #expect(m.observe(observed(0), logs: nil, elapsed: 7) == .running(percentLeft: nil))
    guard case .finished(let t) = m.observe(observed(0), logs: nil, elapsed: 12) else { Issue.record("not finished"); return }
    #expect(t.result == "passed")
}

@Test func aStatusClearedAtTheStartIsNotAPass() {
    // The drive clears the old result before it shows the new test running.
    for before in [logs(nil), logs(makeSelfTestLog([]))] {
        var m = SelfTestMonitor(kind: .short, logsBefore: before, statusBefore: 0x70)
        for t in stride(from: 0.3, to: 3, by: 0.3) {
            #expect(m.observe(observed(0), logs: before, elapsed: t) == .running(percentLeft: nil))
        }
        #expect(m.observe(observed(0xF9), logs: nil, elapsed: 3) == .running(percentLeft: 90))
    }
    // A value that changes again starts the wait again.
    var m = SelfTestMonitor(kind: .short, logsBefore: logs(nil), statusBefore: 0x70)
    #expect(m.observe(observed(0), logs: nil, elapsed: 1) == .running(percentLeft: nil))
    #expect(m.observe(observed(0x10), logs: nil, elapsed: 12) == .running(percentLeft: nil))
}
