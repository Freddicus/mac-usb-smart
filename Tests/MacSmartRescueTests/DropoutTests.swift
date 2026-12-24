import Foundation
import Testing
@testable import MacSmartRescue

// A device that keeps dropping out in one area. Every dropout costs somebody a replug, so they are counted.

private let MB: UInt64 = 1 << 20
private let stick = CopyMap.Device(name: "Test Stick", kind: "flash drive", key: "SERIAL-1")

/// As big as a real one, without the memory for it.
private final class BigStick: ByteSource {
    let size: UInt64
    var fatal: [Range<UInt64>] = [], bad: [Range<UInt64>] = []
    var isGone = false, reads: [Range<UInt64>] = []
    private static let full = [UInt8](repeating: 1, count: 1 << 20)
    init(_ size: UInt64) { self.size = size }
    func read(_ offset: UInt64, _ length: Int) -> Reading {
        if isGone { return .gone }
        let r = offset..<offset + UInt64(length)
        reads.append(r)
        if fatal.contains(where: { $0.overlaps(r) }) { isGone = true; return .gone }
        return bad.contains { $0.overlaps(r) } ? .unreadable : .data(length == 1 << 20 ? BigStick.full : [UInt8](repeating: 1, count: length))
    }
}

/// Replugs until it's finished, and says how often.
private func copyAll(_ d: BigStick, _ map: inout CopyMap, tryingAgain: Bool = false) -> Int {
    var replugs = 0
    while Copier.run(from: d, map: &map, tryingAgain: tryingAgain, write: { _, _ in .ok }) == .gone, replugs < 2000 {
        replugs += 1
        d.isGone = false
    }
    return replugs
}

@Test func aSingleDropoutSkipsOnlyItsOwnPlace() {
    let d = BigStick(300 * MB)
    d.fatal = [100 * MB..<100 * MB + 512]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) == 1)
    #expect(map.done.total == 299 * MB && map.dropouts == nil)
    #expect(map.vanished == SpanSet(100 * MB..<101 * MB))
}

@Test func twoDropoutsFarApartArentAnArea() {
    let d = BigStick(400 * MB)
    d.fatal = [100 * MB..<100 * MB + 1, 200 * MB..<200 * MB + 1, 300 * MB..<300 * MB + 1]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) == 3)
    #expect(map.done.total == 397 * MB && map.dropouts == nil)
}

@Test func aDeadAreaCostsAFewReplugsAndNotHundreds() {
    let d = BigStick(4000 * MB), dead = 1000 * MB..<3000 * MB
    d.fatal = [dead]
    var map = CopyMap(device: stick, size: d.size)
    let replugs = copyAll(d, &map)
    #expect(replugs <= 14)
    // Everything on both sides of it is there: the far one was read from the end.
    #expect(map.done.contains(0..<dead.lowerBound) && map.done.contains(dead.upperBound..<d.size))
    #expect(map.isSettled && !map.isComplete && map.unreadable.isEmpty)
    #expect(map.left == 2000 * MB)
}

@Test func whatWasJumpedOverIsReadFromBehind() {
    let d = BigStick(500 * MB)
    d.fatal = [100 * MB..<104 * MB]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) <= 4)
    #expect(map.done.contains(0..<100 * MB) && map.done.contains(104 * MB..<500 * MB))
}

@Test func anAreaAtTheEndIsLeftAloneSoon() {
    // Like a stick that failed at 91%: its map had four dropouts, made before there were any jumps.
    let d = BigStick(3840 * MB)
    d.fatal = [3565 * MB..<3840 * MB]
    var map = CopyMap(device: stick, size: d.size)
    map.done.insert(0..<3565 * MB)
    for at in [2345, 3504, 3532, 3563, 3564] as [UInt64] {
        map.done.remove(at * MB..<(at + 1) * MB)
        map.vanished.insert(at * MB..<(at + 1) * MB)
    }
    map.frontier = 3565 * MB
    #expect(map.dropouts == .init(count: 4, from: 3504 * MB, to: 3565 * MB))
    #expect(copyAll(d, &map) <= 6)
    #expect(map.isSettled && map.unreadable.isEmpty)
}

@Test func onceSettledNothingIsAskedOfTheDevice() {
    let d = BigStick(1000 * MB)
    d.fatal = [300 * MB..<600 * MB]
    var map = CopyMap(device: stick, size: d.size)
    _ = copyAll(d, &map)
    #expect(map.isSettled)
    d.reads = []
    map = try! JSONDecoder().decode(CopyMap.self, from: JSONEncoder().encode(map))
    #expect(copyAll(d, &map) == 0 && d.reads.isEmpty)
}

@Test func tryingAgainGetsWhatCanBeReadByNow() {
    let d = BigStick(1000 * MB)
    d.fatal = [300 * MB..<600 * MB]
    var map = CopyMap(device: stick, size: d.size)
    _ = copyAll(d, &map)
    // It has cooled down, and only one spot is still bad.
    d.fatal = [450 * MB + 200..<450 * MB + 300]
    #expect(copyAll(d, &map, tryingAgain: true) <= 2)
    #expect(map.isComplete && map.done.total >= 999 * MB && map.unreadable.total <= MB)
}

@Test func tryingAgainEndsAndAsksForEachPlaceOnlyOnceMore() {
    let d = BigStick(200 * MB)
    d.fatal = [80 * MB..<120 * MB]
    var map = CopyMap(device: stick, size: d.size)
    _ = copyAll(d, &map)
    #expect(copyAll(d, &map, tryingAgain: true) <= 40)
    #expect(map.isComplete && map.unreadable == SpanSet(80 * MB..<120 * MB))
}

@Test func aFailingAreaWithADropoutBehindItIsStillTried() {
    // Jumping over what can't be read, it lands on a place that makes it drop out.
    let d = BigStick(400 * MB)
    d.bad = [100 * MB..<104 * MB]
    d.fatal = [105 * MB..<106 * MB]
    var map = CopyMap(device: stick, size: d.size)
    let replugs = copyAll(d, &map)
    #expect(replugs <= 3)
    #expect(map.isSettled && map.done.contains(104 * MB..<105 * MB) && map.done.contains(106 * MB..<400 * MB))
    #expect(map.unreadable == SpanSet(100 * MB..<104 * MB))
}

@Test func neverMoreThanTwoDropoutsForAGapThatWasJumpedOver() {
    // Failing and dropping out, side by side, over and over.
    let d = BigStick(600 * MB)
    for i in 0..<100 as Range<UInt64> {
        if i % 2 == 0 { d.bad.append((200 + i) * MB..<(201 + i) * MB) } else { d.fatal.append((200 + i) * MB..<(201 + i) * MB) }
    }
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) <= 30)
    #expect(map.isSettled && map.done.contains(0..<200 * MB) && map.done.contains(300 * MB..<600 * MB))
}

@Test func whereItDropsOutInWords() {
    let hundred = 100 * MB
    #expect(CopyMap.Dropouts(count: 3, from: 91 * MB, to: 92 * MB).place(of: hundred) == "around 91%")
    #expect(CopyMap.Dropouts(count: 3, from: 91 * MB, to: 95 * MB).place(of: hundred) == "between 91% and 94%")
    #expect(CopyMap.Dropouts(count: 3, from: 0, to: 0).place(of: 0) == "around 0%")
}

@Test func aGoodPartBetweenTwoBadPlacesIsNotLeftOut() {
    // After many dropouts at 10% it reads from the end, and then there is one at 90% too.
    let d = BigStick(4000 * MB)
    d.fatal = [400 * MB..<700 * MB, 3600 * MB..<3600 * MB + 512]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) <= 14)
    #expect(map.isSettled && map.done.contains(700 * MB..<3600 * MB) && map.done.contains(3601 * MB..<4000 * MB))
}

@Test func aStoppedReadIsNoDropout() {
    // The app's Stop hangs up on a read that takes too long.
    let d = BigStick(100 * MB)
    d.fatal = [10 * MB..<11 * MB]
    var map = CopyMap(device: stick, size: d.size)
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }, cancelled: { d.isGone }) == .stopped)
    #expect(map.vanished.isEmpty && !map.isSettled && map.dropouts == nil)
    map = try! JSONDecoder().decode(CopyMap.self, from: JSONEncoder().encode(map))
    // This time it answers. The place comes last, but nobody has to ask for it.
    d.isGone = false; d.fatal = []; d.reads = []
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }) == .finished)
    #expect(map.isComplete && map.done.total == d.size && d.reads.last.map { $0.lowerBound / MB } == 10)
}

@Test func onlyADropoutLeavesSomethingToTryAgain() {
    let d = BigStick(50 * MB)
    d.bad = [10 * MB..<10 * MB + 512]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) == 0 && map.isSettled && !map.canTryAgain)
    d.fatal = [20 * MB..<20 * MB + 512]
    map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map) == 1 && map.canTryAgain)
}

@Test func notesFromBeforeStillWork() throws {
    let old = #"{"vanished":[{"offset":1048576,"length":1048576}],"unreadable":[],"done":[{"offset":0,"length":1048576}],"failed":[],"frontier":2097152,"size":4194304,"schemaVersion":1,"device":{"name":"S","kind":"flashDrive"}}"#
    var map = try JSONDecoder().decode(CopyMap.self, from: Data(old.utf8))
    #expect(map.vanished.total == MB && map.device.key == nil && map.schemaVersion == 1)
    #expect(copyAll(BigStick(4 * MB), &map) == 0 && map.done.total == 3 * MB)
}

/// The same numbers every time.
private struct Dice: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
        return z ^ z >> 31
    }
}

@Test(arguments: 0..<20) func whateverIsBrokenTheCopyKeepsItsPromises(_ part: UInt64) {
    for seed in part * 15..<part * 15 + 15 {
        var dice = Dice(s: seed)
        let d = BigStick(UInt64.random(in: 1...1500, using: &dice) * MB + UInt64.random(in: 0...3, using: &dice) * 512)
        func places(_ most: Int) -> [Range<UInt64>] {
            (0..<Int.random(in: 0...most, using: &dice)).map { _ in
                let at = UInt64.random(in: 0..<d.size, using: &dice)
                let length: UInt64 = Bool.random(using: &dice) ? 512 : UInt64.random(in: 1...200, using: &dice) * MB
                return at..<min(d.size, at + length)
            }
        }
        d.bad = places(4)
        d.fatal = places(4)
        var map = CopyMap(device: stick, size: d.size), last = SpanSet(), wrong: [String] = []
        for again in [false, true] {
            var replugs = 0
            while true {
                d.reads = []
                let e = Copier.run(from: d, map: &map, tryingAgain: again, write: { _, _ in .ok })
                // What was copied or given up stays that way, and is never read again.
                let settled = last
                if d.reads.contains(where: { settled.overlaps($0) }) { wrong.append("read twice") }
                if last.spans.contains(where: { !map.done.union(map.unreadable).contains($0.range) }) { wrong.append("forgot something") }
                last = map.done.union(map.unreadable)
                map = try! JSONDecoder().decode(CopyMap.self, from: JSONEncoder().encode(map))
                d.isGone = false
                guard e == .gone, replugs < 3000 else { if e != .finished { wrong.append("no end") }; break }
                replugs += 1
            }
            if !map.isSettled { wrong.append("finished, but not settled") }
            if again { if !map.isComplete { wrong.append("something is left after trying again") } }
            // Every area may take some, but never one for each MiB.
            else if replugs > 15 * max(1, d.fatal.count) { wrong.append("\(replugs) replugs for \(d.fatal.count) areas") }
        }
        for r in d.bad + d.fatal where map.done.overlaps(r) { wrong.append("copied what can't be read, at \(r)") }
        #expect(wrong.isEmpty, "seed \(seed): \(Set(wrong))")
    }
}
