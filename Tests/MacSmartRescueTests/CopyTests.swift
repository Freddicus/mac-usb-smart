import Foundation
import Testing
@testable import MacSmartRescue

private let MB: UInt64 = 1 << 20, KB: UInt64 = 1 << 10

private func folder() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-copy-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
private let stick = CopyMap.Device(name: "Test Stick", kind: "flash drive", key: "SERIAL-1")

/// Runs until it's finished, replugging whenever the device disappears.
@discardableResult
private func copyAll(_ device: PretendDevice, _ map: inout CopyMap, write: @escaping (UInt64, [UInt8]) -> Copier.Written = { _, _ in .ok }) -> (ending: Copier.Ending, replugs: Int) {
    var replugs = 0
    while true {
        let e = Copier.run(from: device, map: &map, write: write)
        guard e == .gone, replugs < 100 else { return (e, replugs) }
        replugs += 1
        device.replug()
    }
}

@Test func spansJoinAndLeaveGaps() {
    var s = SpanSet()
    s.insert(10..<20); s.insert(30..<40); s.insert(20..<25)
    #expect(s.spans == [Span(10..<25), Span(30..<40)])
    #expect(s.gaps(in: 0..<50) == [0..<10, 25..<30, 40..<50])
    #expect(s.contains(12..<25) && !s.contains(12..<26) && s.contains(5..<5))
    s.insert(24..<31)
    #expect(s.spans == [Span(10..<40)])
    s.remove(15..<35)
    #expect(s.spans == [Span(10..<15), Span(35..<40)])
    #expect(s.total == 10)
}

@Test func aGoodDeviceIsReadOnceFrontToBack() {
    let d = PretendDevice(size: Int(5 * MB) + 512)
    var map = CopyMap(device: stick, size: d.size)
    var image = [UInt8](repeating: 0, count: d.bytes.count)
    let r = copyAll(d, &map) { image.replaceSubrange(Int($0)..<Int($0) + $1.count, with: $1); return .ok }
    #expect(r.ending == .finished && r.replugs == 0)
    #expect(d.reads.map(\.offset) == [0, MB, 2 * MB, 3 * MB, 4 * MB, 5 * MB])
    #expect(image == d.bytes)
    #expect(map.done.total == d.size && map.isComplete)
}

@Test func badPlacesAreSkippedFirstAndNarrowedDownLater() {
    let d = PretendDevice(size: Int(64 * MB))
    d.bad = [(10 * MB + 70 * KB)..<(10 * MB + 71 * KB)]
    var map = CopyMap(device: stick, size: d.size)
    #expect(copyAll(d, &map).ending == .finished)
    #expect(map.unreadable.spans == [Span(offset: 10 * MB + 64 * KB, length: 64 * KB)])
    #expect(map.done.total == d.size - 64 * KB)
    // After the failure at 10 MiB it first goes on elsewhere, and asks for the small pieces at the end.
    let i = d.reads.firstIndex { $0.offset == 10 * MB }!
    #expect(d.reads[i + 1].offset == 12 * MB)
    #expect(d.reads.suffix(16).allSatisfy { $0.length == 64 * Int(KB) })
}

@Test func theSkipDoublesWhileItKeepsFailing() {
    let d = PretendDevice(size: Int(256 * MB))
    d.bad = [(8 * MB)..<(200 * MB)]
    var map = CopyMap(device: stick, size: d.size)
    _ = Copier.run(from: d, map: &map, write: { _, _ in .ok })
    let forward = d.reads.map(\.offset).prefix { $0 < 250 * MB }.filter { $0 >= 8 * MB }.prefix(8)
    // 1, 2, 4, 8, 16, 32 and then 64 MiB between them.
    #expect(Array(forward) == [8, 10, 13, 18, 27, 44, 77, 142].map { $0 * MB })
}

@Test func aPlaceThatMakesItDisappearIsTriedAgainOnlyWhenAsked() {
    let d = PretendDevice(size: Int(32 * MB))
    d.fatal = [(12 * MB + 200 * KB)..<(12 * MB + 201 * KB)]
    var map = CopyMap(device: stick, size: d.size)
    let r = copyAll(d, &map)
    #expect(r.ending == .finished && r.replugs == 1)
    #expect(map.done.total == 31 * MB && map.vanished == SpanSet(12 * MB..<13 * MB) && map.unreadable.isEmpty)
    #expect(map.isSettled && !map.isComplete)
    #expect(d.reads.filter { $0.offset / MB == 12 }.count == 1)
    d.forgetReads()
    #expect(Copier.run(from: d, map: &map, tryingAgain: true, write: { _, _ in .ok }) == .gone)
    d.replug()
    #expect(Copier.run(from: d, map: &map, tryingAgain: true, write: { _, _ in .ok }) == .finished)
    // Everything before the fatal piece was saved, and what comes after it in that MiB is given up:
    // every further try would cost another replug.
    #expect(map.done.contains((12 * MB)..<(12 * MB + 192 * KB)))
    #expect(map.unreadable.spans == [Span(offset: 12 * MB + 192 * KB, length: MB - 192 * KB)])
    #expect(d.reads.allSatisfy { $0.offset / MB == 12 } && map.isComplete)
}

@Test func resumeReadsNothingTwice() {
    let d = PretendDevice(size: Int(20 * MB))
    var map = CopyMap(device: stick, size: d.size)
    var n = 0
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }, cancelled: { n += 1; return n > 7 }) == .stopped)
    let early = d.reads.map(\.offset)
    #expect(!early.isEmpty && !map.isComplete)
    d.forgetReads()
    map = try! JSONDecoder().decode(CopyMap.self, from: JSONEncoder().encode(map))
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }) == .finished)
    #expect(Set(early).isDisjoint(with: d.reads.map(\.offset)))
    #expect(map.done.total == d.size)
}

@Test func resumeRefusesAnotherDevice() {
    let map = CopyMap(device: stick, size: 64 * MB)
    #expect(map.compare(stick, size: 64 * MB) == .same)
    #expect(map.compare(.init(name: "Test Stick", kind: "flash drive", key: "SERIAL-2"), size: 64 * MB) == .different)
    #expect(map.compare(stick, size: 64 * MB + 512) == .different)
    #expect(map.compare(.init(name: "Test Stick", kind: "flash drive", key: nil), size: 64 * MB) == .unsure)
    #expect(map.compare(.init(name: "Other", kind: "flash drive", key: nil), size: 64 * MB) == .different)
}

@Test func fullDiskStopsAndKeepsTheMap() {
    let d = PretendDevice(size: Int(8 * MB))
    var map = CopyMap(device: stick, size: d.size), room = 3
    #expect(Copier.run(from: d, map: &map, write: { _, _ in room -= 1; return room >= 0 ? .ok : .noSpace }) == .noSpace)
    #expect(map.done.spans == [Span(offset: 0, length: 3 * MB)])
    room = 100
    #expect(Copier.run(from: d, map: &map, write: { _, _ in .ok }) == .finished)
    #expect(map.isComplete)
}

@Test func aCopyIsSparseAndCanBeReadAndContinued() throws {
    let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("card.img")
    let d = PretendDevice([UInt8](repeating: 0, count: Int(32 * MB)))
    for i in Int(20 * MB)..<Int(20 * MB) + 5000 { d.bytes[i] = 7 }
    do {
        let copy = try DeviceCopy.create(at: file, device: stick, size: d.size)
        var n = 0
        #expect(copy.fill(from: d, cancelled: { n += 1; return n > 10 }) == .stopped)
    }
    let copy = try DeviceCopy.open(file)
    #expect(copy.map.device == stick && !copy.map.isComplete)
    #expect(copy.fill(from: d) == .finished)
    copy.close()
    #expect(try Data(contentsOf: file) == Data(d.bytes))
    var st = stat()
    #expect(stat(file.path, &st) == 0 && st.st_blocks * 512 < 4 << 20)
    #expect(st.st_mode & 0o777 == 0o600)
    #expect(stat(file.path + ".macsmart", &st) == 0 && st.st_mode & 0o777 == 0o600)
}

@Test func unreadAreasAreNotData() throws {
    let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let d = PretendDevice(size: Int(4 * MB))
    d.bad = [(2 * MB)..<(2 * MB + 1)]
    let copy = try DeviceCopy.create(at: dir.appendingPathComponent("a.img"), device: stick, size: d.size)
    #expect(copy.read(0, 512) == .gone)                       // nothing there yet, and no device to ask
    #expect(copy.fill(from: d) == .finished)
    #expect(copy.read(2 * MB, 512) == .unreadable)
    #expect(copy.read(2 * MB - 512, 1024) == .unreadable)
    #expect(copy.read(2 * MB + 64 * KB, 512) == .data(Array(d.bytes[Int(2 * MB + 64 * KB)..<Int(2 * MB + 64 * KB) + 512])))
    // What can be had of a stretch, and what is missing from it.
    let w = copy.window(offset: 2 * MB - 100, length: 200)
    #expect(w.missing && Array(w.bytes[0..<100]) == Array(d.bytes[Int(2 * MB) - 100..<Int(2 * MB)]) && w.bytes[100...].allSatisfy { $0 == 0 })
}

@Test func anImageFromElsewhereCountsAsReadToItsEnd() throws {
    let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("dd.img")
    try Data([UInt8](repeating: 9, count: 5000)).write(to: file)
    let copy = try DeviceCopy.open(file)
    #expect(copy.size == 5000 && copy.map.isComplete)
    #expect(copy.read(4990, 10) == .data([UInt8](repeating: 9, count: 10)))
    #expect(copy.read(4990, 11) == .unreadable)
    #expect(!FileManager.default.fileExists(atPath: file.path + ".macsmart"))
}

@Test func directReadingKeepsWhatItReadAndNeverAsksForItAgain() throws {
    let dir = folder(); defer { try? FileManager.default.removeItem(at: dir) }
    let d = PretendDevice(size: Int(8 * MB))
    d.bad = [(3 * MB)..<(3 * MB + 1)]
    let copy = try DeviceCopy.create(at: dir.appendingPathComponent("direct.img"), device: stick, size: d.size, live: d, limit: 2 * MB)
    #expect(copy.read(1000, 50) == .data(Array(d.bytes[1000..<1050])))
    let n = d.reads.count
    #expect(copy.read(1020, 50) == .data(Array(d.bytes[1020..<1070])))
    #expect(d.reads.count == n)
    #expect(copy.read(3 * MB, 512) == .unreadable)
    let m = d.reads.count
    #expect(copy.read(3 * MB, 512) == .unreadable)            // a place that failed isn't asked again
    #expect(d.reads.count == m)
    // Over the limit it still reads, but keeps no more.
    for i in 4..<8 as Range<UInt64> { #expect(copy.read(i * MB, Int(MB)) == .data(Array(d.bytes[Int(i * MB)..<Int((i + 1) * MB)]))) }
    #expect(copy.map.done.total <= 2 * MB + 128 * KB)
    // Changing over to a whole copy starts from what is there.
    let had = copy.map.done
    d.forgetReads()
    #expect(copy.fill(from: d) == .finished)
    #expect(!d.reads.contains { had.contains($0.offset..<$0.offset + 1) })
    #expect(copy.read(5 * MB, 512) == .data(Array(d.bytes[Int(5 * MB)..<Int(5 * MB) + 512])))
}
