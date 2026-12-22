// The drive's own self-tests: the log of past ones, whether a new one can start, and following
// a running one to its result. Pure: the commands are in Commands.swift, and the loop that
// sends them is in the executable's SelfTestCommand.swift.

import Foundation

/// The self-tests this tool can start. Both only read the disk and add a line to the drive's log.
public enum SelfTestKind: String, Sendable, CaseIterable {
    case short, extended
    /// The self-test number, as it is sent in LBA(7:0) and stored in the log.
    var number: UInt8 { self == .short ? 0x01 : 0x02 }
}

/// One self-test, from the log.
public struct SelfTest: Codable, Equatable, Sendable {
    public var typeCode: Int
    /// "short", "extended", "conveyance", "selective", "off-line", "vendor-specific", or "captive ...".
    public var type: String
    /// "passed", "failed", "aborted", "interrupted", "running" or "unknown".
    public var result: String
    /// For a failure: what kind.
    public var detail: String?
    /// How much of the test was left when it ended, in steps of 10%.
    public var percentLeft: Int
    /// Power-on hours as logged: 16 bits, so it starts again at 0 after 65,535.
    public var loggedHours: Int
    /// The latest time `loggedHours` can mean, given the drive's power-on hours now.
    public var powerOnHours: UInt64?
    public var failingSector: UInt64?

    /// `status` is the self-test execution status byte: the result in the high nibble, tenths left in the low one.
    init(typeCode: UInt8, status: UInt8, hours: UInt16, lba: UInt64) {
        self.typeCode = Int(typeCode)
        let base: String? = switch typeCode & 0x7F {
        case 0x00 where typeCode == 0: "off-line"
        case 0x01: "short"
        case 0x02: "extended"
        case 0x03: "conveyance"
        case 0x04: "selective"
        default: nil
        }
        type = base.map { typeCode & 0x80 != 0 ? "captive " + $0 : $0 } ?? "vendor-specific"
        (result, detail) = switch status >> 4 {
        case 0x0: ("passed", nil)
        case 0x1: ("aborted", nil)
        case 0x2: ("interrupted", nil)
        case 0x3: ("failed", "the drive could not complete it")
        case 0x4: ("failed", "unknown element")
        case 0x5: ("failed", "electrical failure")
        case 0x6: ("failed", "servo or seek failure")
        case 0x7: ("failed", "read failure")
        case 0x8: ("failed", "suspected handling damage")
        case 0xF: ("running", nil)
        default: ("unknown", nil)
        }
        // All zeros would mean "off-line, passed", but it is also what a drive leaves when it kept
        // only the hours (the Transcend SSD220S does), so it proves nothing.
        if typeCode == 0 && status == 0 { result = "unknown" }
        percentLeft = Int(status & 0x0F) * 10
        loggedHours = Int(hours)
        // Zero, or all ones in the field's width, means no address.
        failingSector = result == "failed" && ![0, 0x0FFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF_FFFF].contains(lba) ? lba : nil
    }

    /// The latest hour up to `now` that has these low 16 bits.
    static func unwrap(loggedHours h: Int, now: UInt64?) -> UInt64 {
        let h = UInt64(h)
        guard let now, now > h else { return h }
        return h + (now - h) / 0x1_0000 * 0x1_0000
    }
}

/// One of the drive's self-test logs, a ring of entries. There are two with the same content:
/// the standard one (log address 0x06) and the extended one (0x07), which has room for 48-bit sectors.
public struct SelfTestLog: Equatable, Sendable {
    /// Newest first.
    public let tests: [SelfTest]
    /// The ring slot of each test, to tell a new entry from an identical old one.
    let slots: [Int]

    /// The standard log. nil if the page is incomplete, fails its checksum or makes no sense.
    public init?(_ b: [UInt8]) {
        guard b.count == 512 else { return nil }
        self.init(b, newest: Int(b[508]), first: 2, size: 24, count: 21, lbaBytes: 4)
    }

    /// The first sector of the extended log; nil as above, or if the newest entry is in a later sector.
    public init?(extended b: [UInt8]) {
        guard b.count == 512 else { return nil }
        self.init(b, newest: Int(b[2]) | Int(b[3]) << 8, first: 4, size: 26, count: 19, lbaBytes: 6)
    }

    /// `newest` is the 1-based slot of the latest test; 0 means none was ever logged.
    private init?(_ b: [UInt8], newest: Int, first: Int, size: Int, count: Int, lbaBytes: Int) {
        guard b.reduce(UInt8(0), { $0 &+ $1 }) == 0, newest <= count else { return nil }
        var tests: [SelfTest] = [], slots: [Int] = []
        for back in 0..<count where newest > 0 {
            let slot = (newest - 1 - back + count) % count
            let e = Array(b[(first + slot * size)..<(first + (slot + 1) * size)])
            guard e.contains(where: { $0 != 0 }) else { continue }
            var lba: UInt64 = 0
            for byte in e[5..<(5 + lbaBytes)].reversed() { lba = lba << 8 | UInt64(byte) }
            let hours = UInt16(e[2]) | UInt16(e[3]) << 8
            tests.append(SelfTest(typeCode: e[0], status: e[1], hours: hours, lba: lba))
            slots.append(slot)
        }
        self.tests = tests
        self.slots = slots
    }

    struct Entry: Equatable { let slot: Int; let test: SelfTest }

    func newest(_ kind: SelfTestKind) -> Entry? {
        tests.firstIndex { $0.typeCode == Int(kind.number) }.map { Entry(slot: slots[$0], test: tests[$0]) }
    }

}

/// Both logs, as far as they were read. Drives don't always keep both properly: the Transcend
/// SSD220S writes garbage to the standard one and later loses the test types from the extended one,
/// and the Crucial m4 claims an absurd size for the extended one.
public struct SelfTestLogs: Equatable, Sendable {
    let standard, extended: SelfTestLog?

    public init(_ pages: RawPages) {
        standard = pages.selfTestLog.flatMap { SelfTestLog($0) }
        extended = pages.selfTestLogExtended.flatMap { SelfTestLog(extended: $0) }
    }

    public var hasExtended: Bool { extended != nil }

    /// The extended log is only worth reading when the standard one is unusable or empty.
    public var needsExtended: Bool { standard?.tests.isEmpty != false }

    /// The log to report, or nil if neither is usable.
    public var best: SelfTestLog? { needsExtended ? extended ?? standard : standard }

    /// The newest test of this kind, if it was logged since `earlier` was read. Each log is only
    /// compared with itself.
    public func newEntry(_ kind: SelfTestKind, since earlier: SelfTestLogs) -> SelfTest? {
        for (now, then) in [(standard, earlier.standard), (extended, earlier.extended)] {
            if let then, let entry = now?.newest(kind), entry != then.newest(kind) { return entry.test }
        }
        return nil
    }
}

extension SelfTestLog {
    /// The newest failure that no later test has cleared. An extended pass covers everything;
    /// a short pass covers only a short failure. Tests that were stopped prove nothing.
    static func standingFailure(_ tests: [SelfTest]) -> SelfTest? {
        var shortPassed = false
        for t in tests {
            let kind = t.typeCode & 0x7F
            if t.result == "passed" {
                if kind == 0x02 { return nil }
                if kind == 0x01 { shortPassed = true }
            } else if t.result == "failed", !(kind == 0x01 && shortPassed) {
                return t
            }
        }
        return nil
    }
}

extension SMARTData {
    public var selfTestRunning: Bool { selfTestStatus >> 4 == 0xF }
    public var selfTestPercentLeft: Int { Int(selfTestStatus & 0x0F) * 10 }

    /// The drive's own estimate; nil if it gives none.
    public func estimatedMinutes(_ kind: SelfTestKind) -> Int? {
        let minutes = switch kind {
        case .short: Int(shortTestMinutes)
        case .extended: extendedTestMinutes == 0xFF ? Int(extendedTestMinutesWide) : Int(extendedTestMinutes)
        }
        return minutes > 0 ? minutes : nil
    }
}

/// Follows a self-test that was just started, one SMART READ DATA (and log) at a time.
public struct SelfTestMonitor {
    public enum State: Equatable, Sendable {
        case running(percentLeft: Int?)
        case finished(SelfTest)
        case neverStarted
    }

    let kind: SelfTestKind
    let logsBefore: SelfTestLogs
    var hadLog: Bool { logsBefore.best != nil }
    let statusBefore: UInt8
    var seenRunning = false
    var endedWithoutEntry = 0
    /// A status byte that differs from `statusBefore`, and when it was first seen.
    var changed: (status: UInt8, since: TimeInterval)?

    /// `statusBefore` is the self-test status byte from before the start.
    public init(kind: SelfTestKind, logsBefore: SelfTestLogs, statusBefore: UInt8) {
        self.kind = kind
        self.statusBefore = statusBefore
        self.logsBefore = logsBefore
    }

    /// `logs` may be nil while the test runs. The status byte alone can't be trusted at first: until
    /// the test is under way it still shows how the previous one ended. So a result counts only
    /// from a new log entry, once the test was seen running, or if that byte changed and stayed so
    /// for 10 s: a drive may clear it before it shows the new test running.
    public mutating func observe(_ data: SMARTData, logs: SelfTestLogs?, elapsed: TimeInterval) -> State {
        if data.selfTestRunning {
            seenRunning = true
            endedWithoutEntry = 0
            return .running(percentLeft: data.selfTestPercentLeft)
        }
        if let test = logs?.newEntry(kind, since: logsBefore) {
            return test.result == "running" ? .running(percentLeft: test.percentLeft) : .finished(test)
        }
        let fromStatus = SelfTest(typeCode: kind.number, status: data.selfTestStatus, hours: 0, lba: 0)
        if seenRunning {
            // It ended; give the drive a moment to write its log, which says more.
            endedWithoutEntry += 1
            return hadLog && endedWithoutEntry < 3 ? .running(percentLeft: nil) : .finished(fromStatus)
        }
        if data.selfTestStatus != statusBefore {
            if let changed, changed.status == data.selfTestStatus {
                return elapsed - changed.since >= 10 ? .finished(fromStatus) : .running(percentLeft: nil)
            }
            changed = (data.selfTestStatus, elapsed)
            return .running(percentLeft: nil)
        }
        changed = nil
        return elapsed > 30 ? .neverStarted : .running(percentLeft: nil)
    }

    /// Why a self-test shouldn't be started, given what was just read; nil if it can be.
    public static func reasonNotToStart(_ pages: RawPages) -> String? {
        guard let data = pages.smartData.flatMap(SMARTData.init), data.checksumValid else {
            return "the drive's SMART data could not be read, so a self-test could not be followed"
        }
        guard data.selfTestsSupported else { return "this drive doesn't offer self-tests" }
        if data.selfTestRunning { return "a self-test is already running (\(data.selfTestPercentLeft)% left); let it finish first" }
        return nil
    }
}

extension DriveReport {
    /// Add a test that was just run but that the drive didn't log.
    public mutating func include(_ test: SelfTest) {
        var test = test
        test.powerOnHours = summary.powerOnHours            // it ended just now
        test.loggedHours = Int((summary.powerOnHours ?? 0) & 0xFFFF)
        selfTests = [test] + (selfTests ?? [])
        summary = DriveReport.assess(self)
    }
}
