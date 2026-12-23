import Foundation
import Testing
@testable import MacSmartCore

// The read check on a pretend disk: no hardware, no waiting.

private final class Disk {
    var size: UInt64 = 64 << 20
    var bad: [Range<UInt64>] = []
    /// Seconds that reads starting in a range take.
    var slow: [(Range<UInt64>, Double)] = []
    var goneAt: UInt64?
    var now = 0.0
    var reads: [(offset: UInt64, length: Int)] = []
    var badOnce = Set<UInt64>()
    var failCost = 0.0

    func read(_ offset: UInt64, _ length: Int) -> ReadCheck.Answer {
        reads.append((offset, length))
        now += slow.first { $0.0.contains(offset) }?.1 ?? 0.01
        if let g = goneAt, offset + UInt64(length) > g { return .gone }
        if badOnce.remove(offset) != nil { return .unreadable }
        let end = offset + UInt64(length)
        if bad.contains(where: { $0.lowerBound < end && offset < $0.upperBound }) { now += failCost; return .unreadable }
        return .data
    }
    func check(cancelled: @escaping () -> Bool = { false }, progress: @escaping (ReadCheck.Progress) -> Void = { _ in }) -> ReadCheck.Result {
        ReadCheck.run(size: size, read: read, clock: { self.now }, cancelled: cancelled, progress: progress)
    }
}
private let MB: UInt64 = 1 << 20

@Test func aGoodDiskIsReadOnceFromEndToEnd() {
    let d = Disk()
    d.size = 5 * MB + 512                                // the last piece is short
    let r = d.check()
    #expect(r.ending == .finished)
    #expect(r.bytesRead == d.size)
    #expect(r.unreadable.isEmpty && r.slow.isEmpty)
    #expect(d.reads.map(\.offset) == [0, MB, 2 * MB, 3 * MB, 4 * MB, 5 * MB])
    #expect(d.reads.last?.length == 512)
}

@Test func aBadSpotIsNarrowedDownAndTheRestIsStillRead() {
    let d = Disk()
    d.bad = [(10 * MB + 70_000)..<(10 * MB + 70_001)]
    let r = d.check()
    #expect(r.ending == .finished)
    #expect(r.unreadable == [.init(offset: 10 * MB + 65_536, length: 65_536)])
    #expect(r.bytesRead == d.size - 65_536)
}

@Test func neighbouringBadSpotsAreOneArea() {
    let d = Disk()
    d.bad = [(10 * MB)..<(13 * MB)]
    let r = d.check()
    #expect(r.unreadable == [.init(offset: 10 * MB, length: 3 * MB)])
    // Once a whole stretch is gone, the next one isn't tried sixteen times over.
    #expect(d.reads.filter { $0.offset >= 11 * MB && $0.offset < 13 * MB }.count == 2)
}

@Test func aSpotThatReadsTheSecondTimeIsNotCalledUnreadable() {
    let d = Disk()
    d.badOnce = [7 * MB]
    let r = d.check()
    #expect(r.unreadable.isEmpty)
    #expect(r.retried == 1)
    #expect(r.bytesRead == d.size)
}

@Test func aDyingDiskIsNotHammeredForHours() {
    let d = Disk()
    d.size = 100_000 * MB
    d.bad = [(50 * MB)..<d.size]
    d.failCost = 30
    let r = d.check()
    #expect(r.ending == .tooManyErrors)
    #expect(d.now < 1200)
}

@Test func manyScatteredBadSpotsEndItToo() {
    let d = Disk()
    d.size = 4000 * MB
    d.bad = (0..<2000).map { let o = UInt64($0) * 2 * MB; return o..<(o + 1) }
    let r = d.check()
    #expect(r.ending == .tooManyErrors)
    #expect(r.unreadable.count == ReadCheck.mostAreas)
}

@Test func pullingItOutEndsTheCheckWithoutBlamingTheDisk() {
    let d = Disk()
    d.goneAt = 20 * MB
    let r = d.check()
    #expect(r.ending == .disconnected)
    #expect(r.unreadable.isEmpty)
    #expect(r.bytesRead == 20 * MB)
}

@Test func itCanBeStopped() {
    let d = Disk()
    let r = d.check(cancelled: { d.reads.count >= 8 })
    #expect(r.ending == .stopped)
    #expect(r.bytesRead == 8 * MB)
}

@Test func onlyClearlySlowSpotsCount() {
    let d = Disk()
    d.slow = [(5 * MB..<6 * MB, 0.5), (9 * MB..<10 * MB, 3)]
    #expect(d.check().slow == [.init(offset: 9 * MB, length: MB)])
    // A device that is slow everywhere has no slow spots.
    let all = Disk()
    all.slow = [(0..<all.size, 2)]
    #expect(all.check().slow.isEmpty)
}

@Test func progressCountsWhatWasTriedAndNeverGoesBack() {
    let d = Disk()
    d.bad = [(10 * MB)..<(11 * MB)]
    var seen: [Int] = [], areas = 0
    _ = d.check { seen.append($0.percent); areas = $0.areas }
    #expect(seen == seen.sorted() && seen.last == 100)
    #expect(areas == 1)
}

// MARK: The report

private func report(_ change: (inout ReadCheck.Result) -> Void = { _ in }, kind: DeviceKind = .flashDrive) -> ReadCheckReport {
    var r = ReadCheck.Result()
    r.ending = .finished
    r.bytesRead = 64_160_000_000
    r.seconds = 320
    change(&r)
    return ReadCheckReport(device: .init(kind: kind, name: "Example Stick", disk: "disk9", capacityBytes: 64_160_000_000), result: r)
}

@Test func aPassDoesNotPromiseHealth() {
    let r = report()
    #expect(r.outcome == .passed && r.exitCode == 0)
    #expect(r.render().contains("PASSED"))
    #expect(!r.render().uppercased().contains("HEALTHY"))
    #expect(r.render().contains("Keep a copy"))
    #expect(r.render().contains("64.2 GB in 5 min 20 s"))
}

@Test func unreadableAreasAreAFailureEvenIfItWasCutShort() {
    for ending in [ReadCheck.Ending.finished, .stopped, .disconnected, .tooManyErrors] {
        let r = report { $0.ending = ending; $0.unreadable = [.init(offset: 1_000_000_000, length: 65_536)] }
        #expect(r.outcome == .errors && r.exitCode == 4)
        #expect(r.render().contains("Copy"))
    }
}

@Test func anUnfinishedCheckIsNoPass() {
    for ending in [ReadCheck.Ending.stopped, .disconnected] {
        let r = report { $0.ending = ending; $0.bytesRead = 5 }
        #expect(r.outcome == .incomplete && r.exitCode == 5)
        #expect(!r.render().contains("PASSED"))
    }
}

@Test func theReportSurvivesTheTripAsJSON() throws {
    let r = report { $0.unreadable = [.init(offset: 4096, length: 65_536)] }
    let back = try ReadCheckReport(json: Data(r.renderJSON().utf8))
    #expect(back == r)
    #expect(r.renderJSON().contains("\"schemaVersion\""))
}

@Test func pullingItOutIsNotAnUnreadableArea() {
    // macOS fails a read or two before it takes the disk away.
    let mib: UInt64 = 1 << 20
    func run(goneAt: UInt64, bad: @escaping (UInt64) -> Bool) -> ReadCheck.Result {
        ReadCheck.run(size: 10 * mib, read: { at, _ in at >= goneAt ? .gone : bad(at) ? .unreadable : .data },
                      clock: { 0 }, cancelled: { false }, progress: { _ in })
    }
    let pulled = run(goneAt: 5 * mib, bad: { $0 >= 4 * mib })
    #expect(pulled.ending == .disconnected && pulled.unreadable.isEmpty)
    #expect(pulled.bytesRead == 4 * mib)
    // One with good data after it was real.
    let both = run(goneAt: 5 * mib, bad: { $0 >= 4 * mib || $0 / mib == 1 })
    #expect(both.unreadable == [.init(offset: mib, length: mib)])
}

@Test func aDeviceThatVanishedByItselfIsNotWavedThrough() {
    var r = ReadCheck.Result()
    r.ending = .disconnected
    let report = ReadCheckReport(device: .init(kind: .flashDrive, name: "Example", disk: "disk4", capacityBytes: 9), result: r)
    #expect(report.outcome == .incomplete)
    #expect(report.render().contains("If nobody unplugged it"))
}

@Test func aPassSaysThatItDoesNotRuleOutAFake() {
    func report(_ kind: DeviceKind, _ change: (inout ReadCheck.Result) -> Void = { _ in }) -> ReadCheckReport {
        var r = ReadCheck.Result()
        r.bytesRead = 1_000_000
        change(&r)
        return ReadCheckReport(device: .init(kind: kind, name: "Example", disk: "disk4", capacityBytes: 1_000_000), result: r)
    }
    for kind in [DeviceKind.flashDrive, .card, .builtInCard] {
        #expect(report(kind).render().contains("[note] A fake that claims more room than it has can pass too."))
    }
    #expect(report(.drive).capacityCaveat == nil)
    #expect(report(.card) { $0.unreadable = [.init(offset: 0, length: 512)] }.capacityCaveat == nil)
    #expect(report(.card) { $0.ending = .stopped }.capacityCaveat == nil)
}
