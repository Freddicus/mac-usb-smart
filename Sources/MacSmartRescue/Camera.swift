// The format in which some security cameras fill their memory cards. macOS doesn't know it and calls such a
// card unreadable. Worked out from one card, without anybody's code or papers; see the design in
// docs/superpowers/specs. Four-letter tags are stored backwards, and numbers are big-endian.

import Foundation

public final class CameraCard {
    /// One slot, as the card's index has it. It can hold several clips.
    public struct Recording: Equatable, Sendable {
        public var slot: Int
        public var lowResolution: Bool
        /// nil if the index doesn't say: probably the slot that was being filled when the card was taken out.
        public var start, end: Date?
        public var area: Span
    }

    /// Without a break of more than two seconds.
    public struct Clip: Equatable, Sendable {
        public var recording: Recording
        /// Milliseconds since 1970.
        public var start, end: UInt64
        public var frames: Int
        /// Where its first chunk starts and its last one ends.
        public var area: Span
        /// Something between its chunks makes no sense, or a frame doesn't add up.
        public var damaged: Bool
        /// Part of it could not be read.
        public var missing: Bool
        public var startDate: Date { Date(timeIntervalSince1970: Double(start) / 1000) }
        public var seconds: Double { Double(end - start) / 1000 }
    }

    public struct Chunk: Equatable, Sendable {
        public enum Kind: Sendable { case video, audio }
        public var kind: Kind
        public var time: UInt64
        public var payload: Span
    }

    public let recordings: [Recording]
    /// Something could not be read because the device wasn't there.
    public internal(set) var vanished = false
    private let source: ByteSource
    static let longestPause: UInt64 = 2000, biggestChunk: UInt64 = 8 << 20
    private static let video = Array("462h".utf8), audio = Array(" caa".utf8), segment = Array("mges".utf8)

    /// nil if it isn't such a card.
    public init?(_ source: ByteSource) {
        self.source = source
        let head = source.window(offset: 0, length: 0x600).bytes
        guard head.matches(512, "toob"), head.matches(1024, "rots") else { return nil }
        let slot = UInt64(head.be32(1024 + 20))
        guard slot >= 4096, slot <= 1 << 32, slot * 2 < source.size else { return nil }
        // The first two slots hold the index.
        let claimed = UInt64(head.be32(1024 + 24)), fits = source.size / slot
        let count = Int(min(max(2, min(claimed, fits)) - 2, (2 * slot - 0x600) / 512, 1 << 16))
        var found: [Recording] = []
        let index = source.window(offset: 0x600, length: count * 512).bytes
        for i in 0..<count {
            let e = i * 512
            guard index.matches(e, "fnic") else { continue }
            let kind = index[e + 0x13]
            guard kind == 1 || kind == 2 else { continue }
            func date(_ at: Int) -> Date? {
                let ms = index.be(e + at, 6)
                return CameraCard.plausible(ms) ? Date(timeIntervalSince1970: Double(ms) / 1000) : nil
            }
            found.append(Recording(slot: i, lowResolution: kind == 2, start: date(36), end: date(42),
                                   area: Span(offset: UInt64(i + 2) * slot, length: slot)))
        }
        recordings = found
    }

    /// 2001 to 2100.
    private static func plausible(_ ms: UInt64) -> Bool { ms > 978_307_200_000 && ms < 4_102_444_800_000 }

    /// Goes through chunk after chunk. After something that isn't one, it goes on at the next one that is.
    private func walk(_ area: Span, _ body: (_ chunk: Chunk, _ total: Span, _ afterJunk: Bool, _ missing: Bool, _ bytes: ArraySlice<UInt8>) -> Bool) {
        let step = 4 << 20
        var window: [UInt8] = [], start = area.offset, holes = false
        var at = area.offset, junk = false, missing = false
        /// Makes sure that `n` bytes from `at` are in the window, if the area has them.
        func need(_ n: Int) -> Bool {
            guard UInt64(n) <= area.end - at else { return false }
            if at >= start, at + UInt64(n) <= start + UInt64(window.count) { return true }
            let w = source.window(offset: at, length: Int(min(UInt64(max(step, n)), area.end - at)))
            window = w.bytes
            holes = w.missing
            vanished = vanished || w.gone
            start = at
            return window.count >= n
        }
        while at < area.end, need(20) {
            var i = Int(at - start)
            missing = missing || holes
            if window.matches(i, CameraCard.segment) {
                at = min(area.end, at + 512)
                continue
            }
            let isVideo = window.matches(i, CameraCard.video)
            if isVideo || window.matches(i, CameraCard.audio) {
                let n = window.be(i + 4, 4), time = window.be(i + 8, 6)
                if n > 0, n < CameraCard.biggestChunk, CameraCard.plausible(time), need(20 + Int(n)) {
                    i = Int(at - start)
                    let chunk = Chunk(kind: isVideo ? .video : .audio, time: time, payload: Span(offset: at + 20, length: n))
                    let whole = Span(offset: at, length: 20 + n)
                    guard body(chunk, whole, junk, missing || holes, window[(i + 20)..<(i + 20 + Int(n))]) else { return }
                    at = whole.end
                    junk = false
                    missing = false
                    continue
                }
            }
            // Each stretch of video is filled up to a whole sector, with whatever was there before.
            let aligned = (at + 511) / 512 * 512
            if aligned > at, need(Int(aligned - at) + 20) {
                i = Int(aligned - start)
                if window.matches(i, CameraCard.segment) { at = aligned; continue }
            }
            // To the next tag. They all have an "h", "a" or "e" somewhere; looking for each is quick enough.
            junk = true
            i = Int(at - start) + 1
            while i + 4 <= window.count, !(window[i] == 0x34 && window.matches(i, CameraCard.video)),
                  !(window[i] == 0x20 && window.matches(i, CameraCard.audio)), !(window[i] == 0x6D && window.matches(i, CameraCard.segment)) { i += 1 }
            at = start + UInt64(min(i, window.count - 3))
            if window.count < 4 { return }
        }
    }

    /// Every unit of the frame has its length before it, in 4 bytes.
    private static func addsUp(_ p: ArraySlice<UInt8>) -> Bool {
        var at = p.startIndex
        while at < p.endIndex {
            guard at + 4 < p.endIndex else { return false }
            let n = p[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= p.endIndex - at - 4 else { return false }
            at += 4 + n
        }
        return true
    }

    /// Reads all of the slot.
    public func clips(in recording: Recording, cancelled: () -> Bool = { false }) -> [Clip] {
        var out: [Clip] = [], current: Clip?
        var trouble = false, holes = false
        walk(recording.area) { chunk, whole, junk, missing, bytes in
            if junk { trouble = true }
            if missing { holes = true }
            guard chunk.kind == .video else {
                // Sound belongs to the clip that it falls into.
                if let c = current, chunk.time >= c.start, chunk.time <= c.end + 1000 { current!.area = Span(c.area.offset..<whole.end) }
                return !cancelled()
            }
            guard CameraCard.addsUp(bytes) else { trouble = true; return !cancelled() }
            if var c = current, chunk.time >= c.end, chunk.time - c.end <= CameraCard.longestPause {
                c.end = chunk.time
                c.frames += 1
                c.area = Span(c.area.offset..<whole.end)
                c.damaged = c.damaged || trouble
                c.missing = c.missing || holes
                current = c
            } else {
                if let c = current { out.append(c) }
                current = Clip(recording: recording, start: chunk.time, end: chunk.time, frames: 1, area: whole, damaged: false, missing: holes)
            }
            trouble = false
            holes = false
            return !cancelled()
        }
        if let c = current { out.append(c) }
        // A single frame is no clip.
        return out.filter { $0.frames > 1 }
    }

    /// The clip's frames and sound, in the order in which the camera wrote them. `body` returns false to stop.
    public func chunks(of clip: Clip, _ body: (Chunk, ArraySlice<UInt8>) -> Bool) {
        walk(clip.area) { chunk, _, _, _, bytes in
            guard chunk.time >= clip.start, chunk.time <= clip.end + 1000 else { return true }
            guard chunk.kind == .audio || CameraCard.addsUp(bytes) else { return true }
            return body(chunk, bytes)
        }
    }
}
