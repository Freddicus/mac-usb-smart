import Foundation
import Testing
@testable import MacSmartRescue

/// Makes a small card in the camera's format. Slots are 64 KiB here: the card itself says how big they are.
struct MadeCamera {
    static let slotSize = 1 << 16
    var slots = 6
    var bytes: [UInt8]
    init(slots: Int = 6) {
        self.slots = slots
        bytes = [UInt8](repeating: 0, count: 512 + (slots + 2) * MadeCamera.slotSize)
        put(446 + 4, [0x20]); put(446 + 8, [1, 0, 0, 0]); putLE32(446 + 12, UInt32((slots + 2) * MadeCamera.slotSize / 512))
        put(510, [0x55, 0xAA])
        put(512, Array("toob".utf8))
        put(1024, Array("rots".utf8))
        putBE(1024 + 20, UInt64(MadeCamera.slotSize), 4); putBE(1024 + 24, UInt64(slots + 2), 4)
        putBE(1024 + 28, UInt64((slots + 2) * MadeCamera.slotSize), 8)
        for i in 0..<slots { put(0x600 + i * 512, Array("fnic".utf8)); put(0x600 + i * 512 + 0x13, [0xFF]) }
    }
    mutating func put(_ at: Int, _ b: [UInt8]) { bytes.replaceSubrange(at..<at + b.count, with: b) }
    mutating func putBE(_ at: Int, _ v: UInt64, _ n: Int) { put(at, Wire.number(v, bytes: n)) }
    mutating func putLE32(_ at: Int, _ v: UInt32) { put(at, Wire.number(UInt64(v), bytes: 4).reversed()) }
    mutating func entry(_ i: Int, kind: UInt8, start: UInt64, end: UInt64) {
        put(0x600 + i * 512 + 0x13, [kind]); putBE(0x600 + i * 512 + 36, start, 6); putBE(0x600 + i * 512 + 42, end, 6)
    }
    static func chunk(_ tag: String, time: UInt64, _ payload: [UInt8]) -> [UInt8] {
        joined(Array(tag.utf8.reversed()), Wire.number(UInt64(payload.count), bytes: 4), Wire.number(time, bytes: 6), [0, 0, 1, 0, 0, 0], payload)
    }
    static func frame(time: UInt64, key: Bool = false) -> [UInt8] {
        let unit: [UInt8] = [key ? 0x65 : 0x41] + [UInt8](repeating: UInt8(time & 0x7F), count: 40)
        return chunk("h264", time: time, Wire.number(UInt64(unit.count), bytes: 4) + unit)
    }
    mutating func fill(_ i: Int, _ chunks: [[UInt8]]) {
        put((i + 2) * MadeCamera.slotSize, [UInt8](repeating: 0, count: 0x600) + Array("mges".utf8) + [UInt8](repeating: 0, count: 508) + chunks.flatMap { $0 })
    }
    var card: CameraCard? { CameraCard(PretendDevice(bytes)) }
}
private let t0: UInt64 = 1_800_000_000_000

@Test func theCardSaysHowItIsLaidOut() throws {
    var m = MadeCamera()
    m.entry(0, kind: 1, start: t0, end: t0 + 5000)
    m.entry(2, kind: 2, start: t0 + 9000, end: t0 + 12000)
    m.entry(3, kind: 1, start: 0, end: 0)
    let c = try #require(m.card)
    #expect(c.recordings.map(\.slot) == [0, 2, 3])
    #expect(c.recordings.map(\.lowResolution) == [false, true, false])
    #expect(c.recordings[0].start == Date(timeIntervalSince1970: 1_800_000_000) && c.recordings[0].end == Date(timeIntervalSince1970: 1_800_000_005))
    #expect(c.recordings[2].start == nil)
    #expect(c.recordings[1].area == Span(offset: UInt64(4 * MadeCamera.slotSize), length: UInt64(MadeCamera.slotSize)))
}

@Test func otherCardsAreNotTakenForOne() {
    #expect(CameraCard(PretendDevice(size: 1 << 20)) == nil)
    #expect(CameraCard(PretendDevice([])) == nil)
    var m = MadeCamera(); m.putBE(1024 + 20, 0, 4)
    #expect(m.card == nil)
    m = MadeCamera(); m.putBE(1024 + 20, 0xFFFF_FFFF, 4)
    #expect(m.card == nil)
    // It claims far more slots than fit: only those that are there count.
    m = MadeCamera(); m.putBE(1024 + 24, 0xFFFF_FFFF, 4); m.entry(5, kind: 1, start: t0, end: t0 + 1)
    #expect(m.card?.recordings.map(\.slot) == [5])
}

@Test func aGapStartsANewClipAndJunkIsSkipped() throws {
    var m = MadeCamera()
    m.entry(0, kind: 1, start: t0, end: t0 + 20000)
    m.fill(0, [MadeCamera.frame(time: t0, key: true), MadeCamera.frame(time: t0 + 66), [1, 2, 3, 4, 5, 6, 7],
               MadeCamera.frame(time: t0 + 133), MadeCamera.chunk("aac ", time: t0 + 140, [0xFF, 0xF1, 9]),
               MadeCamera.frame(time: t0 + 133 + 2001, key: true), MadeCamera.frame(time: t0 + 2200),
               // What an older recording left behind.
               MadeCamera.frame(time: t0 - 90_000, key: true), MadeCamera.frame(time: t0 - 89_900)])
    let c = try #require(m.card)
    let clips = c.clips(in: c.recordings[0])
    #expect(clips.map(\.frames) == [3, 2, 2])
    #expect(clips.map(\.start) == [t0, t0 + 2134, t0 - 90_000])
    #expect(clips.map(\.end) == [t0 + 133, t0 + 2200, t0 - 89_900])
    #expect(clips.map(\.damaged) == [true, false, false])
    var seen: [(CameraCard.Chunk.Kind, UInt64)] = []
    c.chunks(of: clips[0]) { chunk, _ in seen.append((chunk.kind, chunk.time)); return true }
    #expect(seen.map(\.1) == [t0, t0 + 66, t0 + 133, t0 + 140])
    #expect(seen.map(\.0) == [.video, .video, .video, .audio])
}

@Test func anEntryWithoutTimesIsSearchedAndNonsenseEndsQuietly() throws {
    var m = MadeCamera()
    m.entry(1, kind: 1, start: 0, end: 0)
    var liar = MadeCamera.frame(time: t0 + 500)
    liar.replaceSubrange(4..<8, with: [0xFF, 0xFF, 0xFF, 0xFF])             // a frame of 4 GB
    m.fill(1, [MadeCamera.frame(time: t0, key: true), MadeCamera.frame(time: t0 + 60), liar])
    let c = try #require(m.card)
    #expect(c.clips(in: c.recordings[0]).map(\.frames) == [2])
    // Not a single frame in it.
    m.entry(2, kind: 1, start: t0, end: t0 + 1)
    #expect(m.card!.clips(in: m.card!.recordings[1]).isEmpty)
}

@Test func aFrameWhoseUnitsDontAddUpIsLeftOut() throws {
    var m = MadeCamera()
    m.entry(0, kind: 1, start: t0, end: t0 + 100)
    var bad = MadeCamera.frame(time: t0 + 66)
    bad[23] = 200                                                            // the unit's length
    m.fill(0, [MadeCamera.frame(time: t0, key: true), bad, MadeCamera.frame(time: t0 + 133)])
    let c = try #require(m.card)
    let clips = c.clips(in: c.recordings[0])
    #expect(clips.map(\.frames) == [2] && clips[0].damaged)
}

@Test func theFillingBeforeASegmentIsNoDamage() throws {
    var m = MadeCamera()
    m.entry(0, kind: 1, start: t0, end: t0 + 200)
    let first = MadeCamera.frame(time: t0, key: true)
    let filling = [UInt8](repeating: 0x5A, count: 512 - first.count)
    let segment = Array("mges".utf8) + [UInt8](repeating: 3, count: 508)
    m.fill(0, [first, filling, segment, MadeCamera.frame(time: t0 + 66)])
    let c = try #require(m.card)
    let clips = c.clips(in: c.recordings[0])
    #expect(clips.map(\.frames) == [2] && !clips[0].damaged)
}
