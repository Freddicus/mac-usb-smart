// Is a file whole? And, for one that was found without a file system: where does it end?

import Compression
import Foundation

public enum FileCheck {
    enum Verdict: Equatable {
        /// Its contents were gone through and add up.
        case whole
        /// Its outline adds up, but nothing in it would show if the middle belonged to another file.
        case outline
        case broken
        /// There is no check for this kind of file.
        case unknown
    }

    struct Result: Equatable {
        var verdict: Verdict
        /// How long it is, by its own account. For a broken file: how far it made sense.
        var length: UInt64
        /// From inside the file.
        var date: Date?
    }

    /// `length`: what the file system says, if there is one.
    static func check(_ s: ByteSource, _ type: FileType, length: UInt64? = nil) -> Result {
        var r: Result
        switch type.family {
        case .jpeg: r = jpeg(s)
        case .png: r = png(s)
        case .gif: r = gif(s)
        case .isoMedia: r = ISOMedia.check(s, endIsKnown: length != nil)
        case .riff: r = riff(s)
        case .asf: r = asf(s)
        case .mp3: r = MP3.check(s)
        case .aac: r = aac(s)
        case .pdf: r = pdf(s, length)
        case .zip: r = Zip.check(s, length)
        case .tiff: r = tiff(s)
        case .bmp:
            let h = s.window(offset: 0, length: 64).bytes
            r = Result(verdict: .unknown, length: UInt64(h.le32(2)))
        case .ole: r = OLE.check(s)
        case .mpeg: r = Result(verdict: .unknown, length: 0)
        }
        // Cut short: the file says that it is longer than it is.
        if let length, r.verdict != .unknown, r.length > length { r.verdict = .broken; r.length = length }
        // Sound that stops early, with something else after it that isn't a known kind of note.
        if let length, r.verdict == .whole, r.length < length, type == .mp3 || type == .aac {
            let rest = s.window(offset: r.length, length: Int(min(4096, length - r.length))).bytes
            if !rest.matches(0, "APETAGEX"), !rest.matches(0, "LYRICSBEGIN"), rest.contains(where: { $0 != rest[0] }) { r.verdict = .broken }
        }
        if r.length > s.size { r.length = s.size; if r.verdict != .unknown { r.verdict = .broken } }
        return r
    }

    // MARK: Pictures

    private static let biggestPhoto = 256 << 20

    private static func jpeg(_ s: ByteSource) -> Result {
        var n = 4 << 20, date: Date?
        while true {
            let w = s.window(offset: 0, length: Int(min(UInt64(n), s.size))).bytes
            if date == nil { date = photoDate(w) }
            switch JPEGCheck.check(w) {
            case .whole(let end, let checked): return Result(verdict: checked ? .whole : .outline, length: UInt64(end), date: date)
            case .broken(let at): return Result(verdict: .broken, length: UInt64(at), date: date)
            case .unfinished:
                if UInt64(w.count) >= s.size || n >= biggestPhoto { return Result(verdict: .broken, length: UInt64(w.count), date: date) }
                n *= 4
            }
        }
    }

    /// "2016:08:20 14:03:12", as cameras write it in the first part of the file.
    static func photoDate(_ b: [UInt8]) -> Date? {
        let end = min(b.count, 1 << 16) - 19
        guard end > 0 else { return nil }
        for i in 0..<end where b[i + 4] == 0x3A && b[i + 7] == 0x3A && b[i + 10] == 0x20 && b[i + 13] == 0x3A && b[i + 16] == 0x3A {
            func number(_ at: Int, _ n: Int) -> Int? {
                var v = 0
                for k in at..<at + n { guard (0x30...0x39).contains(b[k]) else { return nil }; v = v * 10 + Int(b[k] - 0x30) }
                return v
            }
            guard let y = number(i, 4), let m = number(i + 5, 2), let d = number(i + 8, 2), let h = number(i + 11, 2), let min = number(i + 14, 2), let sec = number(i + 17, 2),
                  (1980...2099).contains(y), (1...12).contains(m), (1...31).contains(d), h < 24, min < 60, sec < 61 else { continue }
            return Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: sec))
        }
        return nil
    }

    private static func png(_ s: ByteSource) -> Result {
        var at: UInt64 = 8, pictures = false
        while at < s.size, at < UInt64(biggestPhoto) {
            let h = s.window(offset: at, length: 8).bytes, n = Int(h.be32(0))
            guard n < biggestPhoto, h[4..<8].allSatisfy({ ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A }) else { return Result(verdict: .broken, length: at) }
            let body = s.window(offset: at + 4, length: n + 8)
            guard !body.missing, CRC32.of(body.bytes[0..<(n + 4)]) == body.bytes.be32(n + 4) else { return Result(verdict: .broken, length: at) }
            at += UInt64(n) + 12
            if h.matches(4, "IDAT") { pictures = true }
            if h.matches(4, "IEND") { return Result(verdict: pictures ? .whole : .broken, length: at) }
        }
        return Result(verdict: .broken, length: min(at, s.size))
    }

    private static func gif(_ s: ByteSource) -> Result {
        let b = s.window(offset: 0, length: Int(min(s.size, 64 << 20))).bytes
        guard b.count > 13 else { return Result(verdict: .broken, length: 0) }
        func table(_ flags: UInt8) -> Int { flags & 0x80 != 0 ? 3 << (Int(flags & 7) + 1) : 0 }
        var at = 13 + table(b[10])
        while at < b.count {
            switch b[at] {
            case 0x3B: return Result(verdict: .outline, length: UInt64(at + 1))
            case 0x21: at += 2
            case 0x2C:
                guard at + 10 < b.count else { return Result(verdict: .broken, length: UInt64(at)) }
                at += 10 + table(b[at + 9]) + 1
            default: return Result(verdict: .broken, length: UInt64(at))
            }
            while at < b.count, b[at] != 0 { at += Int(b[at]) + 1 }
            at += 1
        }
        return Result(verdict: .broken, length: UInt64(b.count))
    }

    /// Follows the list of pictures and finds the end of what they refer to.
    private static func tiff(_ s: ByteSource) -> Result {
        let h = s.window(offset: 0, length: 16).bytes, little = h[0] == 0x49
        func n16(_ b: [UInt8], _ at: Int) -> Int { little ? b.le16(at) : b.be16(at) }
        func n32(_ b: [UInt8], _ at: Int) -> UInt64 { UInt64(little ? b.le32(at) : b.be32(at)) }
        var queue = [n32(h, 4)], seen = Set<UInt64>(), end: UInt64 = 8, pictures = 0
        while let at = queue.popLast(), seen.count < 100 {
            guard at > 0, seen.insert(at).inserted else { continue }
            guard at + 2 <= s.size else { return Result(verdict: .broken, length: s.size) }
            let count = n16(s.window(offset: at, length: 2).bytes, 0)
            guard count > 0, count < 1000 else { return Result(verdict: .broken, length: end) }
            let w = s.window(offset: at + 2, length: count * 12 + 4)
            guard !w.missing else { return Result(verdict: .broken, length: end) }
            end = max(end, at + 2 + UInt64(w.bytes.count))
            var places: [UInt64] = [], lengths: [UInt64] = []
            for i in 0..<count {
                let e = i * 12, tag = n16(w.bytes, e), kind = n16(w.bytes, e + 2), n = n32(w.bytes, e + 4)
                guard kind > 0, kind < 14, n < 1 << 28 else { return Result(verdict: .broken, length: end) }
                let size = UInt64([0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4][kind]), value = n32(w.bytes, e + 8)
                if n * size > 4 { end = max(end, value + n * size) }
                func values() -> [UInt64] {
                    guard n <= 1 << 16 else { return [] }
                    let b = n * size > 4 ? s.window(offset: value, length: Int(n * size)).bytes : Array(w.bytes[(e + 8)..<(e + 12)])
                    return (0..<Int(n)).map { size == 2 ? UInt64(n16(b, $0 * 2)) : n32(b, $0 * 4) }
                }
                switch tag {
                case 0x111, 0x144, 0x201: places = values(); pictures += 1
                case 0x117, 0x145, 0x202: lengths = values()
                case 0x14A, 0x8769: queue += values()
                default: break
                }
            }
            for (p, l) in zip(places, lengths) { end = max(end, p + l) }
            queue.append(n32(w.bytes, count * 12))
        }
        return Result(verdict: pictures > 0 && end <= s.size ? .outline : .broken, length: end, date: photoDate(s.window(offset: 0, length: 1 << 16).bytes))
    }

    // MARK: Sound, film, documents

    private static func riff(_ s: ByteSource) -> Result {
        let total = UInt64(s.window(offset: 0, length: 8).bytes.le32(4)) + 8
        guard total <= s.size + 1 else { return Result(verdict: .broken, length: s.size) }
        var at: UInt64 = 12, chunks = 0
        var verdict = Verdict.outline
        while at + 8 <= total, chunks < 100_000 {
            let h = s.window(offset: at, length: 12).bytes
            guard h[0..<4].allSatisfy({ (0x20...0x7E).contains($0) }) else { return Result(verdict: .broken, length: at) }
            if h.matches(0, "LIST"), h.matches(8, "movi") {
                let end = at + 8 + UInt64(h.le32(4))
                guard end <= s.size, let bad = frames(s, at + 12, end) else { return Result(verdict: .broken, length: min(end, s.size)) }
                if bad < end { return Result(verdict: .broken, length: bad) }
                verdict = .whole
            }
            at += 8 + (UInt64(h.le32(4)) + 1) / 2 * 2
            chunks += 1
        }
        guard chunks > 0, at <= total + 1 else { return Result(verdict: .broken, length: min(at, s.size)) }
        // Films over 1 GB go on in further stretches.
        var end = total
        while end + 12 <= s.size, case let h = s.window(offset: end, length: 12).bytes, h.matches(0, "RIFF"), h.matches(8, "AVIX") { end += UInt64(h.le32(4)) + 8 }
        return Result(verdict: end > s.size + 1 ? .broken : end > total + 1 ? .outline : verdict, length: min(end, s.size))
    }

    /// From frame to frame of an AVI. Gives where it stops making sense, or the end. nil if there are none.
    private static func frames(_ s: ByteSource, _ start: UInt64, _ end: UInt64) -> UInt64? {
        var at = start, count = 0
        while at + 8 <= end {
            let h = s.window(offset: at, length: 8).bytes
            if h.matches(0, "LIST") { at += 12; continue }
            let numbered = (0x30...0x39).contains(h[0]) && (0x30...0x39).contains(h[1]) && [Array("dc".utf8), Array("db".utf8), Array("wb".utf8), Array("tx".utf8), Array("pc".utf8)].contains(Array(h[2..<4]))
            guard numbered || h.matches(0, "ix") || h.matches(0, "JUNK") || h.matches(0, "idx1") else { return at }
            at += 8 + (UInt64(h.le32(4)) + 1) / 2 * 2
            count += 1
        }
        return count == 0 ? nil : at > end + 1 ? start : end
    }

    private static func asf(_ s: ByteSource) -> Result {
        // The header, the data, and any indexes: each with its length.
        var at: UInt64 = 0, objects = 0
        let known: [[UInt8]] = [[0x30, 0x26, 0xB2, 0x75], [0x36, 0x26, 0xB2, 0x75], [0x90, 0x08, 0x00, 0x33], [0xD3, 0x29, 0xE2, 0xD6], [0xF8, 0x03, 0xB1, 0xFE], [0xD0, 0x3F, 0xB7, 0x3C]]
        while at + 24 <= s.size {
            let h = s.window(offset: at, length: 24).bytes, n = h.le64(16)
            guard known.contains(where: { h.matches(0, $0) }) else { break }
            guard n >= 24, n <= s.size - at else { return Result(verdict: .broken, length: s.size) }
            at += n
            objects += 1
        }
        return Result(verdict: objects >= 2 ? .outline : .broken, length: at)
    }

    private static func aac(_ s: ByteSource) -> Result {
        var at: UInt64 = 0, frames = 0
        while at + 7 <= s.size {
            let b = s.window(offset: at, length: Int(min(1 << 20, s.size - at))).bytes
            var i = 0
            while i + 7 <= b.count {
                guard b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 else { return Result(verdict: frames > 20 ? .whole : .broken, length: at + UInt64(i)) }
                let n = Int(b[i + 3] & 3) << 11 | Int(b[i + 4]) << 3 | Int(b[i + 5]) >> 5
                guard n > 7 else { return Result(verdict: .broken, length: at + UInt64(i)) }
                if i + n > b.count { break }
                i += n
                frames += 1
            }
            if i == 0 { break }
            at += UInt64(i)
        }
        return Result(verdict: frames > 20 && at == s.size ? .whole : .broken, length: at)
    }

    private static func pdf(_ s: ByteSource, _ length: UInt64?) -> Result {
        // Its end refers to a table in it by its place. A PDF that was added to has several ends.
        let most = min(s.size, length ?? 512 << 20)
        var at: UInt64 = 0, last: UInt64?
        let step = 4 << 20
        while at < most {
            let b = s.window(offset: at, length: Int(min(UInt64(step + 32), most - at))).bytes
            var from = 0
            while let i = b.firstIndex(of: Array("%%EOF".utf8), from: from) {
                from = i + 5
                let place = at + UInt64(i), before = s.window(offset: place > 64 ? place - 64 : 0, length: Int(min(64, place))).bytes
                guard let k = before.lastIndex(of: Array("startxref".utf8)) else { continue }
                let digits = before[(k + 9)...].drop { $0 == 10 || $0 == 13 || $0 == 32 }.prefix { (0x30...0x39).contains($0) }
                guard let table = UInt64(String(decoding: digits, as: UTF8.self)) else { continue }
                // A table of zero is what a file that is read from its start on has in its first end.
                guard table > 0 else { last = place + 5; continue }
                let t = s.window(offset: table, length: 32).bytes
                if table < place, t.matches(0, "xref") || String(decoding: t, as: UTF8.self).contains(" obj") { last = place + 5 } else if last == nil { return Result(verdict: .broken, length: place + 5) }
            }
            if length == nil, let last, last + UInt64(step) * 2 < at { break }
            // Another file has begun.
            if length == nil, last != nil, b.firstIndex(of: Array("%PDF-1".utf8), from: at == 0 ? 8 : 0) != nil { break }
            at += UInt64(step)
        }
        return last.map { Result(verdict: .outline, length: $0) } ?? Result(verdict: .broken, length: length ?? min(most, 1 << 20))
    }
}

extension Array where Element == UInt8 {
    func firstIndex(of p: [UInt8], from: Int = 0) -> Int? {
        guard count - from >= p.count, from >= 0 else { return nil }
        return withUnsafeBytes { b in
            guard let hit = memmem(b.baseAddress! + from, count - from, p, p.count) else { return nil }
            return hit - UnsafeMutableRawPointer(mutating: b.baseAddress!)
        }
    }
    func lastIndex(of p: [UInt8]) -> Int? {
        var at = 0, last: Int?
        while let i = firstIndex(of: p, from: at) { last = i; at = i + 1 }
        return last
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ c >> 1 : c >> 1 } }
    static func of<C: Collection>(_ b: C) -> UInt32 where C.Element == UInt8 {
        ~table.withUnsafeBufferPointer { t in b.reduce(~0) { t[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] ^ $0 >> 8 } }
    }
}

/// Word, Excel and PowerPoint files from before 2007.
enum OLE {
    static func check(_ s: ByteSource) -> FileCheck.Result {
        let h = s.window(offset: 0, length: 512).bytes, shift = h.le16(30), tables = Int(h.le32(44))
        guard shift == 9 || shift == 12, tables > 0, tables <= 109 else { return .init(verdict: .unknown, length: 0) }
        // Which sectors are in use. The last one is the end of the file.
        var last = -1
        let each = (1 << shift) / 4
        for t in 0..<tables {
            let sector = UInt64(h.le32(76 + 4 * t))
            let w = s.window(offset: (sector + 1) << UInt64(shift), length: 1 << shift)
            guard !w.missing else { return .init(verdict: .broken, length: 0) }
            for i in 0..<each where w.bytes.le32(i * 4) != .max { last = t * each + i }
        }
        guard last > 0 else { return .init(verdict: .broken, length: 0) }
        return .init(verdict: .outline, length: UInt64(last + 2) << UInt64(shift))
    }
}

enum MP3 {
    /// nil if it can't be the start of a frame.
    static func frameLength(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Int? {
        guard a == 0xFF, b & 0xE0 == 0xE0 else { return nil }
        let version = b >> 3 & 3, layer = b >> 1 & 3, rate = Int(c >> 4), frequency = Int(c >> 2 & 3)
        guard version != 1, layer == 1, rate > 0, rate < 15, frequency < 3 else { return nil }
        let kbit = version == 3 ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320][rate - 1] : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160][rate - 1]
        let hertz = [44100, 48000, 32000][frequency] >> (version == 3 ? 0 : version == 2 ? 1 : 2)
        return (version == 3 ? 144 : 72) * kbit * 1000 / hertz + Int(c >> 1 & 1)
    }

    static func check(_ s: ByteSource) -> FileCheck.Result {
        let h = s.window(offset: 0, length: 10).bytes
        var at: UInt64 = 0, frames = 0
        if h.matches(0, "ID3") { at = 10 + h[6..<10].reduce(0) { $0 << 7 | UInt64($1 & 0x7F) } }
        // Some leave room after the tag.
        let pad = s.window(offset: at, length: 1 << 16).bytes
        if let first = pad.firstIndex(where: { $0 != 0 }) { at += UInt64(first) }
        while at + 4 <= s.size {
            let b = s.window(offset: at, length: Int(min(1 << 20, s.size - at))).bytes
            var i = 0
            while i + 4 <= b.count {
                guard let n = frameLength(b[i], b[i + 1], b[i + 2]) else {
                    var end = at + UInt64(i)
                    if s.window(offset: end, length: 3).bytes.matches(0, "TAG") { end = min(s.size, end + 128) }
                    // Only notes and filling may come after the last frame.
                    return FileCheck.Result(verdict: frames > 20 ? .whole : .broken, length: end)
                }
                if i + n > b.count { break }
                i += n
                frames += 1
            }
            if i == 0 { break }
            at += UInt64(i)
        }
        // The last frame may be cut off by a few bytes: players don't mind.
        return FileCheck.Result(verdict: frames > 20 ? .whole : .broken, length: s.size)
    }
}

enum Zip {
    static func check(_ s: ByteSource, _ length: UInt64?) -> FileCheck.Result {
        let broken = FileCheck.Result(verdict: .broken, length: length ?? 0)
        guard let end = length.flatMap({ endRecord(s, before: $0) }) ?? (length == nil ? walk(s) : nil) else { return broken }
        let e = s.window(offset: end, length: 22).bytes
        let count = Int(e.le16(10)), size = Int(e.le32(12)), start = UInt64(e.le32(16)), total = end + 22 + UInt64(e.le16(20))
        // Very big ones have their numbers elsewhere.
        if count == 0xFFFF || e.le32(16) == .max { return FileCheck.Result(verdict: .unknown, length: total) }
        guard start + UInt64(size) <= end, size < 64 << 20 else { return broken }
        let c = s.window(offset: start, length: size).bytes
        var at = 0, budget: UInt64 = 256 << 20, all = true
        for _ in 0..<count {
            guard c.matches(at, [0x50, 0x4B, 1, 2]), c.has(at, 46) else { return broken }
            let flags = c.le16(at + 8), method = c.le16(at + 10), crc = c.le32(at + 16), extra = at + 46 + c.le16(at + 28)
            // The plain size, the packed one and the place. What doesn't fit is in a field of its own, in this order.
            var numbers = [c.le32(at + 24), c.le32(at + 20), c.le32(at + 42)].map(UInt64.init)
            if numbers.contains(UInt64(UInt32.max)) {
                guard c.has(extra, c.le16(at + 30)), let long = longField(Array(c[extra..<extra + c.le16(at + 30)])) else { return FileCheck.Result(verdict: .unknown, length: total) }
                var i = 0
                for k in 0..<3 where numbers[k] == UInt64(UInt32.max) {
                    guard long.has(i, 8) else { return FileCheck.Result(verdict: .unknown, length: total) }
                    numbers[k] = long.le64(i)
                    i += 8
                }
            }
            let plain = numbers[0], packed = numbers[1], place = numbers[2]
            guard packed <= start, place <= start else { return broken }
            at += 46 + c.le16(at + 28) + c.le16(at + 30) + c.le16(at + 32)
            let h = s.window(offset: place, length: 30).bytes
            guard h.matches(0, [0x50, 0x4B, 3, 4]) else { return broken }
            let data = place + 30 + UInt64(h.le16(26)) + UInt64(h.le16(28))
            guard data + packed <= start else { return broken }
            guard flags & 1 == 0, method == 0 || method == 8, max(packed, plain) <= budget else { all = false; continue }
            budget -= max(packed, plain)
            let w = s.window(offset: data, length: Int(packed))
            guard !w.missing else { return broken }
            let bytes = method == 0 ? w.bytes : inflate(w.bytes, Int(plain))
            guard bytes.count == Int(plain), CRC32.of(bytes) == crc else { return broken }
        }
        return FileCheck.Result(verdict: all ? .whole : .outline, length: total)
    }

    private static func inflate(_ b: [UInt8], _ size: Int) -> [UInt8] {
        guard size > 0, !b.isEmpty else { return [] }
        var out = [UInt8](repeating: 0, count: size)
        let n = compression_decode_buffer(&out, size, b, b.count, nil, COMPRESSION_ZLIB)
        return n == size ? out : []
    }

    /// The record that every ZIP ends with, before a place where the file is known to end.
    private static func endRecord(_ s: ByteSource, before end: UInt64) -> UInt64? {
        let n = min(end, 66_000), b = s.window(offset: end - n, length: Int(n)).bytes
        return b.lastIndex(of: [0x50, 0x4B, 5, 6]).map { end - n + UInt64($0) }
    }

    /// The end of one whose length isn't known: from entry to entry.
    private static func walk(_ s: ByteSource) -> UInt64? {
        var at: UInt64 = 0, steps = 0
        while at + 30 <= s.size, steps < 200_000 {
            steps += 1
            let h = s.window(offset: at, length: 46).bytes
            if h.matches(0, [0x50, 0x4B, 3, 4]) {
                let after = at + 30 + UInt64(h.le16(26)) + UInt64(h.le16(28))
                let packed = h.le32(18)
                if h.le16(6) & 8 != 0, packed == 0 || packed == .max {
                    // The length comes after the data. Look for the mark there, with a sensible length in it. It has 4 bytes or 8,
                    // and what comes next shows which.
                    var from = after, found: UInt64?
                    while found == nil, from < s.size, from - after < 512 << 20 {
                        let b = s.window(offset: from, length: Int(min((1 << 20) + 32, s.size - from))).bytes
                        var i = 0
                        while let k = b.firstIndex(of: [0x50, 0x4B, 7, 8], from: i) {
                            let n = from + UInt64(k) - after
                            func ends(_ length: Int) -> Bool { b.matches(k + length, [0x50, 0x4B, 3, 4]) || b.matches(k + length, [0x50, 0x4B, 1, 2]) }
                            if UInt64(b.le32(k + 8)) == n, ends(16) { found = from + UInt64(k) + 16; break }
                            if b.le64(k + 8) == n, ends(24) { found = from + UInt64(k) + 24; break }
                            i = k + 1
                        }
                        from += 1 << 20
                    }
                    guard let found else { return nil }
                    at = found
                } else if packed == .max {
                    // In front of a file it has both sizes, the plain one first.
                    guard let long = longField(s.window(offset: after - UInt64(h.le16(28)), length: h.le16(28)).bytes), long.has(8, 8),
                          case let n = long.le64(8), n <= s.size - min(s.size, after) else { return nil }
                    at = after + n
                } else { at = after + UInt64(packed) }
            } else if h.matches(0, [0x50, 0x4B, 1, 2]) {
                at += 46 + UInt64(h.le16(28)) + UInt64(h.le16(30)) + UInt64(h.le16(32))
            } else if h.matches(0, [0x50, 0x4B, 6, 6]) {
                // The long form of the end, and the note where it is. The usual one follows.
                guard h.le64(4) < 1 << 20 else { return nil }
                at += 12 + h.le64(4)
            } else if h.matches(0, [0x50, 0x4B, 6, 7]) { at += 20 } else { return h.matches(0, [0x50, 0x4B, 5, 6]) ? at : nil }
        }
        return nil
    }

    /// The ZIP64 field, with numbers of 8 bytes.
    private static func longField(_ extra: [UInt8]) -> [UInt8]? {
        var i = 0
        while extra.has(i, 4) {
            let n = extra.le16(i + 2)
            if extra.le16(i) == 1 { return extra.has(i + 4, n) ? Array(extra[(i + 4)..<(i + 4 + n)]) : nil }
            i += 4 + n
        }
        return nil
    }
}

/// MP4, QuickTime, HEIC: boxes in boxes.
enum ISOMedia {
    private struct Box { var name: String; var body: Range<UInt64> }
    private static let outer: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "uuid", "meta", "pnot", "udta", "moof", "mfra", "sidx", "styp", "PICT", "inst", "thum", "junk", "idat", "camm", "prft", "emsg", "ssix", "pdin", "meco", "mere", "imda"]

    private static func box(_ s: ByteSource, _ at: UInt64, _ end: UInt64) -> Box? {
        guard at + 8 <= end else { return nil }
        let h = s.window(offset: at, length: 16).bytes
        var n = UInt64(h.be32(0)), head: UInt64 = 8
        if n == 1 { n = h.be(8, 8); head = 16 } else if n == 0 { n = end - at }
        guard n >= head, n <= end - at else { return nil }
        return Box(name: String(decoding: h[4..<8], as: UTF8.self), body: at + head..<at + n)
    }

    /// `endIsKnown`: `s` is the file. If not, it's all that comes after its start.
    static func check(_ s: ByteSource, endIsKnown: Bool) -> FileCheck.Result {
        var at: UInt64 = 0, moov: Range<UInt64>?, data = false, meta: Range<UInt64>?, isOpen = false
        while at + 8 <= s.size {
            let name = String(decoding: s.window(offset: at + 4, length: 4).bytes, as: UTF8.self)
            guard outer.contains(name) else {
                // To be skipped, whatever it is. Without a known end it may as well be the start of something else.
                guard endIsKnown, name.utf8.count == 4, name.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }),
                      s.window(offset: at, length: 4).bytes.contains(where: { $0 != 0 }), let b = box(s, at, s.size) else { break }
                at = b.body.upperBound
                continue
            }
            guard let b = box(s, at, s.size) else { return .init(verdict: .broken, length: s.size) }
            // Without a size it reaches to the end of the file. The tables may say where that is.
            if !endIsKnown, name != "moov", s.window(offset: at, length: 4).bytes.allSatisfy({ $0 == 0 }) {
                if name == "mdat" { data = true; isOpen = true }
                break
            }
            // A second start is another file.
            if name == "ftyp" && at > 0 { break }
            if name == "moov" { moov = b.body } else if name == "mdat" { data = true } else if name == "meta" { meta = b.body }
            at = b.body.upperBound
        }
        guard data, moov != nil || meta != nil else { return .init(verdict: .broken, length: at) }
        guard let moov else {
            guard isOpen, let meta else { return .init(verdict: .outline, length: at) }
            guard let end = lastItem(s, meta), end > at, end <= s.size else { return .init(verdict: .broken, length: at) }
            return .init(verdict: .outline, length: end)
        }
        guard moov.upperBound - moov.lowerBound < 256 << 20 else { return .init(verdict: .outline, length: at) }
        let w = s.window(offset: moov.lowerBound, length: Int(moov.upperBound - moov.lowerBound))
        guard !w.missing else { return .init(verdict: .broken, length: at) }
        let m = w.bytes
        var date: Date?, verdict = FileCheck.Verdict.outline, reach = (end: at, isSure: true)
        for (name, r) in children(m, 0..<m.count) {
            if name == "mvhd" {
                let made = m.has(r.lowerBound, 12) ? (m[r.lowerBound] == 1 ? m.be(r.lowerBound + 4, 8) : m.be(r.lowerBound + 4, 4)) : 0
                // Seconds since 1904. Cameras without a clock leave it at 0.
                if made > 2_500_000_000, made < 6_000_000_000 { date = Date(timeIntervalSince1970: Double(made) - 2_082_844_800) }
            } else if name == "trak" {
                switch track(s, m, r, fileEnd: isOpen ? s.size : at, reach: &reach) {
                case .broken: return .init(verdict: .broken, length: at, date: date)
                case .whole: verdict = .whole
                default: break
                }
            }
        }
        if isOpen { return .init(verdict: reach.isSure ? verdict : .outline, length: reach.end, date: date) }
        return .init(verdict: verdict, length: at, date: date)
    }

    /// Where the last part of a HEIC photo ends, by its own list. nil if the list doesn't say.
    private static func lastItem(_ s: ByteSource, _ meta: Range<UInt64>) -> UInt64? {
        let length = meta.upperBound - meta.lowerBound
        guard length > 4, length < 16 << 20 else { return nil }
        let m = s.window(offset: meta.lowerBound, length: Int(length)).bytes
        guard let list = child(m, 4..<m.count, "iloc"), list.count >= 10 else { return nil }
        let version = m[list.lowerBound], sizes = m.be16(list.lowerBound + 4)
        let place = sizes >> 12, long = sizes >> 8 & 15, base = sizes >> 4 & 15, index = version == 0 ? 0 : sizes & 15
        var at = list.lowerBound + (version < 2 ? 8 : 10), end: UInt64 = 0
        var items = version < 2 ? m.be16(list.lowerBound + 6) : Int(m.be32(list.lowerBound + 6))
        while items > 0, at + 6 <= list.upperBound {
            items -= 1
            at += version < 2 ? 2 : 4
            // Some parts are kept in the list itself.
            let isInFile = version == 0 || m.be16(at) & 15 == 0
            at += version == 0 ? 2 : 4
            let from = m.be(at, base)
            var parts = m.be16(at + base)
            at += base + 2
            while parts > 0, at + index + place + long <= list.upperBound {
                parts -= 1
                let (start, a) = from.addingReportingOverflow(m.be(at + index, place))
                let n = m.be(at + index + place, long), (stop, b) = start.addingReportingOverflow(n)
                at += index + place + long
                guard isInFile else { continue }
                // Without a length it is all of the file.
                guard !a, !b, n > 0 else { return nil }
                end = max(end, stop)
            }
        }
        return end > 0 ? end : nil
    }

    private static func children(_ m: [UInt8], _ r: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = [], at = r.lowerBound
        while at + 8 <= r.upperBound, out.count < 10_000 {
            var n = Int(m.be32(at)), head = 8
            if n == 1 { n = Int(truncatingIfNeeded: m.be(at + 8, 8)); head = 16 } else if n == 0 { n = r.upperBound - at }
            guard n >= head, n <= r.upperBound - at else { break }
            out.append((String(decoding: m[(at + 4)..<(at + 8)], as: UTF8.self), at + head..<at + n))
            at += n
        }
        return out
    }
    private static func child(_ m: [UInt8], _ r: Range<Int>?, _ name: String) -> Range<Int>? { r.flatMap { r in children(m, r).first { $0.0 == name }?.1 } }

    /// Goes to every picture of a film and follows the lengths of its parts. A piece from elsewhere doesn't
    /// survive that. Other tracks are only looked at for places beyond the end. `reach`: the end of the last part.
    private static func track(_ s: ByteSource, _ m: [UInt8], _ r: Range<Int>, fileEnd: UInt64, reach: inout (end: UInt64, isSure: Bool)) -> FileCheck.Verdict {
        let table = child(m, child(m, child(m, r, "mdia"), "minf"), "stbl")
        guard let table, let stsd = child(m, table, "stsd"), let stsz = child(m, table, "stsz"), let stsc = child(m, table, "stsc") else { return .outline }
        let wide = child(m, table, "co64"), places = wide ?? child(m, table, "stco")
        guard let places else { return .outline }
        let codec = String(decoding: m[min(m.count, stsd.lowerBound + 12)..<min(m.count, stsd.lowerBound + 16)], as: UTF8.self)
        let parts = ["avc1", "avc3", "hvc1", "hev1"].contains(codec)
        let pictures = ["jpeg", "mjpa", "mjpb"].contains(codec)
        // The lengths themselves are 4 bytes long, or fewer in small films. The first entry says it.
        var prefix = 4
        if parts, let entry = children(m, min(stsd.lowerBound + 8, stsd.upperBound)..<stsd.upperBound).first?.1, entry.count > 78 {
            let boxes = entry.lowerBound + 78..<entry.upperBound
            if let c = child(m, boxes, "avcC"), c.count > 4 { prefix = Int(m[c.lowerBound + 4] & 3) + 1 }
            else if let c = child(m, boxes, "hvcC"), c.count > 21 { prefix = Int(m[c.lowerBound + 21] & 3) + 1 }
        }
        let same = Int(m.be32(stsz.lowerBound + 4)), samples = Int(m.be32(stsz.lowerBound + 8)), chunks = Int(m.be32(places.lowerBound + 4)), runs = Int(m.be32(stsc.lowerBound + 4))
        guard samples > 0, chunks > 0 else { return .outline }              // a film in fragments has its tables elsewhere
        guard samples < 50_000_000, places.count >= 8 + chunks * (wide == nil ? 4 : 8), same > 0 || stsz.count >= 12 + samples * 4,
              stsc.count >= 8 + runs * 12, runs > 0 else { return .broken }
        var sample = 0, run = 0
        for c in 0..<chunks where sample < samples {
            while run + 1 < runs, Int(m.be32(stsc.lowerBound + 8 + (run + 1) * 12)) <= c + 1 { run += 1 }
            let n = min(Int(m.be32(stsc.lowerBound + 8 + run * 12 + 4)), samples - sample)
            let at = wide == nil ? UInt64(m.be32(places.lowerBound + 8 + c * 4)) : m.be(places.lowerBound + 8 + c * 8, 8)
            if same > 0 {
                // Sound without compression counts its samples in other units, so the size means little.
                guard at <= fileEnd else { return .broken }
                reach = (max(reach.end, min(fileEnd, at + UInt64(n * same))), false)
                sample += n
                continue
            }
            let sizes = (sample..<sample + n).map { Int(m.be32(stsz.lowerBound + 12 + $0 * 4)) }
            sample += n
            let total = sizes.reduce(0, +)
            guard at <= fileEnd, UInt64(total) <= fileEnd - at else { return .broken }
            reach.end = max(reach.end, at + UInt64(total))
            guard parts || pictures, total > 0 else { continue }
            guard total < 256 << 20 else { return .broken }
            let w = s.window(offset: at, length: total)
            guard !w.missing else { return .broken }
            var start = 0
            for size in sizes {
                // Each picture is a JPEG, sometimes with a few bytes before it.
                if pictures {
                    guard size > 16, (0..<16).contains(where: { w.bytes[start + $0] == 0xFF && w.bytes[start + $0 + 1] == 0xD8 }) else { return .broken }
                    start += size
                    continue
                }
                var i = start
                while i < start + size {
                    guard i + prefix < start + size else { return .broken }
                    let length = Int(w.bytes.be(i, prefix))
                    guard length > 0, length <= start + size - i - prefix, w.bytes[i + prefix] & 0x80 == 0 else { return .broken }
                    i += prefix + length
                }
                start += size
            }
        }
        return parts || pictures ? .whole : .outline
    }
}
