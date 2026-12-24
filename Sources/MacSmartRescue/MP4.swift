// A camera clip as an MP4 file (ISO 14496-12 and -14). The pictures and the sound are the camera's own, not
// encoded again. Apple's AVAssetWriter can't be used for it: with a track for sound, it waits for some before
// it takes more pictures, and these clips can go without for minutes.

import Foundation

public enum MP4 {
    /// `url` must not exist yet. On failure nothing is left there.
    public static func write(_ clip: CameraCard.Clip, from card: CameraCard, to url: URL, cancelled: () -> Bool = { false }) throws {
        let file = try NewFile(url)
        defer { file.discard() }
        try file.append(box("ftyp", Array("isom".utf8) + n(0x200, 4) + Array("isomiso2avc1mp41".utf8)))
        let dataStart = file.length
        try file.append(n(1, 4) + Array("mdat".utf8) + n(0, 8))        // with room for its size in 8 bytes

        var video = Track(), audio = Track()
        var sps: [UInt8] = [], pps: [UInt8] = [], aac: AAC?
        /// The first picture that needs no other one. The clip starts there.
        var origin: UInt64?
        var problem: Error?
        card.chunks(of: clip) { chunk, bytes in
            if cancelled() { problem = SaveProblem.stopped; return false }
            do {
                switch chunk.kind {
                case .video:
                    var key = false
                    for u in units(bytes) {
                        switch bytes[u.lowerBound] & 0x1F {
                        case 5: key = true
                        case 7 where sps.isEmpty: sps = Array(bytes[u])
                        case 8 where pps.isEmpty: pps = Array(bytes[u])
                        default: break
                        }
                    }
                    if origin == nil {
                        guard key, sps.count > 3, !pps.isEmpty else { return true }
                        origin = chunk.time
                    }
                    let time = Int64(chunk.time - origin!)
                    // Two pictures can't be shown at the same moment.
                    if let last = video.samples.last, time <= last.time { return true }
                    video.samples.append(.init(offset: file.length, size: bytes.count, time: time, key: key))
                    try file.append(bytes)
                case .audio:
                    guard let origin, chunk.time >= origin else { return true }
                    for p in packets(bytes) {
                        if aac == nil { aac = AAC(header: bytes[p.header]) }
                        guard let aac else { break }
                        // The sound runs on by itself, unless some of it is missing.
                        let clock = Int64(chunk.time - origin) * Int64(aac.rate) / 1000
                        let next = audio.samples.last.map { $0.time + 1024 } ?? clock
                        audio.samples.append(.init(offset: file.length, size: p.data.count, time: clock > next + Int64(aac.rate) / 2 ? clock : next, key: true))
                        try file.append(bytes[p.data])
                    }
                }
                return true
            } catch {
                problem = error
                return false
            }
        }
        if let problem { throw problem }
        guard !video.samples.isEmpty else { throw SaveProblem.noPicture }

        let dataLength = file.length - dataStart
        let end = video.samples.last!.time + (video.samples.count > 1 ? video.samples.last!.time / Int64(video.samples.count - 1) : 66)
        // Seconds since 1904.
        let made = clip.start / 1000 + 2_082_844_800
        let size = SPS.size(sps) ?? (0, 0)
        var tracks = track(id: 1, video, scale: 1000, end: end, duration: end, made: made, size: size, handler: "vide",
                           media: box("vmhd", n(1, 4) + n(0, 8)), entry: avc1(size, sps, pps))
        if let aac, !audio.samples.isEmpty {
            let own = audio.samples.last!.time + 1024
            tracks += track(id: 2, audio, scale: UInt64(aac.rate), end: own, duration: own * 1000 / Int64(aac.rate), made: made, size: (0, 0), handler: "soun",
                            media: box("smhd", n(0, 8)), entry: aac.entry)
        }
        let matrix = n(0x10000, 4) + n(0, 12) + n(0x10000, 4) + n(0, 12) + n(0x4000_0000, 4)
        let head = n(1 << 24, 4) + n(made, 8) + n(made, 8) + n(1000, 4) + n(UInt64(end), 8) + n(0x10000, 4) + n(0x100, 2) + n(0, 10) + matrix + n(0, 24) + n(3, 4)
        try file.append(box("moov", box("mvhd", head) + tracks))
        try file.overwrite(at: dataStart + 8, n(dataLength, 8))
        try file.finish(modified: clip.startDate)
    }

    // MARK: Boxes

    static func n(_ v: UInt64, _ bytes: Int) -> [UInt8] { Wire.number(v, bytes: bytes) }
    static func box(_ name: String, _ body: [UInt8]) -> [UInt8] { n(UInt64(body.count + 8), 4) + Array(name.utf8) + body }

    struct Track {
        struct Sample { var offset: UInt64, size: Int, time: Int64, key: Bool }
        var samples: [Sample] = []
    }

    /// `end` in the track's own time, `duration` in milliseconds.
    private static func track(id: UInt64, _ t: Track, scale: UInt64, end: Int64, duration: Int64, made: UInt64, size: (Int, Int),
                              handler: String, media: [UInt8], entry: [UInt8]) -> [UInt8] {
        let s = t.samples, first = s[0].time
        var durations: [(count: UInt64, length: UInt64)] = [], keys: [UInt8] = [], keyCount: UInt64 = 0
        var chunks: [UInt8] = [], sizes: [UInt8] = []
        sizes.reserveCapacity(s.count * 4)
        chunks.reserveCapacity(s.count * 8)
        for i in s.indices {
            let length = UInt64(max(1, (i + 1 < s.count ? s[i + 1].time : end) - s[i].time))
            if durations.last?.length == length { durations[durations.count - 1].count += 1 } else { durations.append((1, length)) }
            if s[i].key { keys += n(UInt64(i + 1), 4); keyCount += 1 }
            sizes += n(UInt64(s[i].size), 4)
            chunks += n(s[i].offset, 8)
        }
        let count = n(UInt64(s.count), 4)
        var table = box("stsd", n(0, 4) + n(1, 4) + entry)
        table += box("stts", n(0, 4) + n(UInt64(durations.count), 4) + durations.flatMap { n($0.count, 4) + n($0.length, 4) })
        if keyCount < s.count { table += box("stss", n(0, 4) + n(keyCount, 4) + keys) }
        table += box("stsc", n(0, 4) + n(1, 4) + n(1, 4) + n(1, 4) + n(1, 4))       // every sample is a chunk
        table += box("stsz", n(0, 4) + n(0, 4) + count + sizes)
        table += box("co64", n(0, 4) + count + chunks)
        let reference = box("dinf", box("dref", n(0, 4) + n(1, 4) + box("url ", n(1, 4))))
        let mdhd = box("mdhd", n(1 << 24, 4) + n(made, 8) + n(made, 8) + n(scale, 4) + n(UInt64(end - first), 8) + n(0x55C4, 2) + n(0, 2))
        let hdlr = box("hdlr", n(0, 8) + Array(handler.utf8) + n(0, 12) + [0])
        let mdia = box("mdia", mdhd + hdlr + box("minf", media + reference + box("stbl", table)))
        let isSound = handler == "soun"
        var tkhd = n(1 << 24 | 3, 4) + n(made, 8) + n(made, 8) + n(id, 4) + n(0, 4) + n(UInt64(duration), 8) + n(0, 8) + n(0, 4)
        tkhd += n(isSound ? 0x100 : 0, 2) + n(0, 2)
        tkhd += n(0x10000, 4) + n(0, 12) + n(0x10000, 4) + n(0, 12) + n(0x4000_0000, 4)
        tkhd += n(UInt64(size.0) << 16, 4) + n(UInt64(size.1) << 16, 4)
        // Sound that starts later than the picture: an empty stretch first.
        var edits: [UInt8] = []
        let delay = first * 1000 / Int64(scale)
        if delay > 0 {
            let empty = n(UInt64(delay), 8) + n(.max, 8) + n(0x10000, 4)
            let rest = n(UInt64(max(1, duration - delay)), 8) + n(0, 8) + n(0x10000, 4)
            edits = box("edts", box("elst", n(1 << 24, 4) + n(2, 4) + empty + rest))
        }
        return box("trak", box("tkhd", tkhd) + edits + mdia)
    }

    private static func avc1(_ size: (Int, Int), _ sps: [UInt8], _ pps: [UInt8]) -> [UInt8] {
        // In steps, because older compilers give up on long sums.
        var config: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1]
        config += n(UInt64(sps.count), 2) + sps
        config.append(1)
        config += n(UInt64(pps.count), 2) + pps
        let head = n(0, 6) + n(1, 2) + n(0, 16) + n(UInt64(size.0), 2) + n(UInt64(size.1), 2)
        return box("avc1", head + n(0x480000, 4) + n(0x480000, 4) + n(0, 4) + n(1, 2) + n(0, 32) + n(0x18, 2) + n(0xFFFF, 2) + box("avcC", config))
    }

    struct AAC {
        let rate: Int
        let entry: [UInt8]
        init?(header h: ArraySlice<UInt8>) {
            let b = Array(h)
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            guard b.count >= 7 else { return nil }
            let object = Int(b[2] >> 6) + 1, index = Int(b[2] >> 2 & 15), channels = Int(b[2] & 1) << 2 | Int(b[3] >> 6)
            guard index < rates.count, (1...2).contains(channels) else { return nil }
            rate = rates[index]
            let config: [UInt8] = [UInt8(object << 3 | index >> 1), UInt8((index & 1) << 7 | channels << 3)]
            let decoder: [UInt8] = [0x40, 0x15, 0, 0, 0] + n(0, 8) + [5, 2] + config
            let length = UInt8(decoder.count)
            var descriptor: [UInt8] = [3, length + 8, 0, 2, 0, 4, length]
            descriptor += decoder
            descriptor += [6, 1, 2] as [UInt8]
            entry = box("mp4a", n(0, 6) + n(1, 2) + n(0, 8) + n(UInt64(channels), 2) + n(16, 2) + n(0, 4) + n(UInt64(rate) << 16, 4) + box("esds", n(0, 4) + descriptor))
        }
    }

    // MARK: What is in the chunks

    /// The units of a frame, without the lengths before them.
    static func units(_ p: ArraySlice<UInt8>) -> [Range<Int>] {
        var out: [Range<Int>] = [], at = p.startIndex
        while at + 4 < p.endIndex {
            let n = p[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= p.endIndex - at - 4 else { break }
            out.append(at + 4..<at + 4 + n)
            at += 4 + n
        }
        return out
    }

    /// The AAC packets in a stretch of ADTS.
    static func packets(_ p: ArraySlice<UInt8>) -> [(header: Range<Int>, data: Range<Int>)] {
        var out: [(Range<Int>, Range<Int>)] = [], at = p.startIndex
        while at + 7 <= p.endIndex, p[at] == 0xFF, p[at + 1] & 0xF6 == 0xF0 {
            let length = Int(p[at + 3] & 3) << 11 | Int(p[at + 4]) << 3 | Int(p[at + 5]) >> 5
            let header = p[at + 1] & 1 == 1 ? 7 : 9
            guard length > header, length <= p.endIndex - at else { break }
            out.append((at..<at + header, at + header..<at + length))
            at += length
        }
        return out
    }
}

/// The size of the picture, from an H.264 sequence parameter set.
enum SPS {
    static func size(_ sps: [UInt8]) -> (Int, Int)? {
        // Without the bytes that keep a start code from turning up inside.
        var raw: [UInt8] = [], zeros = 0
        for b in sps.dropFirst() {
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            zeros = b == 0 ? zeros + 1 : 0
            raw.append(b)
        }
        var at = 24                                              // profile, constraints, level
        func bit() -> Int {
            guard at / 8 < raw.count else { at += 1; return 0 }
            defer { at += 1 }
            return Int(raw[at / 8] >> UInt8(7 - at % 8)) & 1
        }
        func bits(_ n: Int) -> Int { (0..<n).reduce(0) { v, _ in v << 1 | bit() } }
        func ue() -> Int {
            var zeros = 0
            while bit() == 0 { zeros += 1; if zeros > 31 || at / 8 >= raw.count { return 0 } }
            return (1 << zeros) - 1 + bits(zeros)
        }
        func se() -> Int { let v = ue(); return v & 1 == 1 ? (v + 1) / 2 : -v / 2 }
        guard raw.count > 4 else { return nil }
        _ = ue()
        var chroma = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134].contains(Int(raw[0])) {
            chroma = ue()
            if chroma == 3 { _ = bit() }
            _ = ue(); _ = ue(); _ = bit()
            if bit() == 1 {
                for i in 0..<(chroma == 3 ? 12 : 8) where bit() == 1 {
                    var last = 8, next = 8
                    for _ in 0..<(i < 6 ? 16 : 64) {
                        if next != 0 { next = (last + se() + 256) % 256 }
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = ue()
        let order = ue()
        if order == 0 { _ = ue() } else if order == 1 {
            _ = bit(); _ = se(); _ = se()
            for _ in 0..<min(256, ue()) { _ = se() }
        }
        _ = ue(); _ = bit()
        let width = (ue() + 1) * 16, mapHeight = ue() + 1
        let frameOnly = bit()
        if frameOnly == 0 { _ = bit() }
        _ = bit()
        var w = width, h = mapHeight * 16 * (2 - frameOnly)
        if bit() == 1 {
            let x = chroma == 1 || chroma == 2 ? 2 : 1, y = (chroma == 1 ? 2 : 1) * (2 - frameOnly)
            let left = ue(), right = ue(), top = ue(), bottom = ue()
            w -= (left + right) * x
            h -= (top + bottom) * y
        }
        guard w > 0, h > 0, w <= 16384, h <= 16384, at <= raw.count * 8 else { return nil }
        return (w, h)
    }
}
