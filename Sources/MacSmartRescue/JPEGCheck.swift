// Is a JPEG whole? Its markers alone don't tell. When a photo was stored in pieces and the table that said
// where is gone, its middle can be another photo's data, with markers and all. So this decodes the compressed
// data as far as counting the blocks of the picture, and at the end of each scan the count must be right.

import Foundation

enum JPEGCheck {
    enum Verdict: Equatable {
        /// `end`: where the picture ends. `checked`: its data was decoded, not just its markers followed.
        case whole(end: Int, checked: Bool)
        /// Makes no sense from here on.
        case broken(at: Int)
        /// It was fine up to the end of these bytes, and there must be more.
        case unfinished
    }

    /// The codes of one table, for looking them up bit by bit.
    private struct Codes {
        /// By the next 9 bits: length of the code << 8 | its symbol; 0 if it is longer.
        var fast = [UInt16](repeating: 0, count: 512)
        var most = [Int32](repeating: -1, count: 18), offset = [Int32](repeating: 0, count: 17), symbols: [UInt8] = []

        init?(counts: ArraySlice<UInt8>, symbols: [UInt8]) {
            self.symbols = symbols
            var code: Int32 = 0, k: Int32 = 0
            for length in 1...16 {
                let n = Int32(counts[counts.startIndex + length - 1])
                offset[length] = k - code
                guard code + n <= 1 << Int32(length) else { return nil }
                if length <= 9 {
                    for i in 0..<n {
                        let first = Int(code + i) << (9 - length)
                        for f in first..<first + 1 << (9 - length) { fast[f] = UInt16(length) << 8 | UInt16(symbols[Int(k + i)]) }
                    }
                }
                k += n
                code += n
                most[length] = n > 0 ? code - 1 : -1
                code <<= 1
            }
        }
    }

    static func check(_ bytes: [UInt8], from start: Int = 0) -> Verdict {
        bytes.withUnsafeBufferPointer { b -> Verdict in
            let end = b.count
            guard start + 4 <= end else { return .unfinished }
            guard b[start] == 0xFF, b[start + 1] == 0xD8 else { return .broken(at: start) }
            var at = start + 2
            var dc = [Codes?](repeating: nil, count: 4), ac = [Codes?](repeating: nil, count: 4)
            struct Part { var id: UInt8, h: Int, v: Int }
            var parts: [Part] = [], width = 0, height = 0, baseline = false, restart = 0, scans = 0, decoded = true
            while true {
                guard at + 2 <= end else { return .unfinished }
                guard b[at] == 0xFF else { return .broken(at: at) }
                let marker = b[at + 1]
                if marker == 0xFF { at += 1; continue }
                if marker == 0xD9 { return scans > 0 ? .whole(end: at + 2, checked: decoded) : .broken(at: at) }
                guard marker >= 0xC0, marker < 0xD0 || marker > 0xD9 else { return .broken(at: at) }
                guard at + 4 <= end else { return .unfinished }
                let length = Int(b[at + 2]) << 8 | Int(b[at + 3]), body = at + 4, next = at + 2 + length
                guard length >= 2 else { return .broken(at: at) }
                guard next <= end else { return .unfinished }
                switch marker {
                case 0xC4:
                    var i = body
                    while i < next {
                        guard i + 17 <= next else { return .broken(at: at) }
                        let kind = b[i], n = (1...16).reduce(0) { $0 + Int(b[i + $1]) }
                        guard kind & 0x0F < 4, kind >> 4 < 2, n <= 256, i + 17 + n <= next,
                              let codes = Codes(counts: Array(b[(i + 1)..<(i + 17)])[...], symbols: Array(b[(i + 17)..<(i + 17 + n)])) else { return .broken(at: at) }
                        if kind >> 4 == 0 { dc[Int(kind & 15)] = codes } else { ac[Int(kind & 15)] = codes }
                        i += 17 + n
                    }
                case 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
                    guard length >= 8, parts.isEmpty else { return .broken(at: at) }
                    baseline = marker <= 0xC1 && b[body] == 8
                    height = Int(b[body + 1]) << 8 | Int(b[body + 2])
                    width = Int(b[body + 3]) << 8 | Int(b[body + 4])
                    let n = Int(b[body + 5])
                    guard (1...4).contains(n), length >= 8 + 3 * n, width > 0 else { return .broken(at: at) }
                    for k in 0..<n {
                        let s = b[body + 7 + 3 * k]
                        guard (1...4).contains(s >> 4), (1...4).contains(s & 15) else { return .broken(at: at) }
                        parts.append(Part(id: b[body + 6 + 3 * k], h: Int(s >> 4), v: Int(s & 15)))
                    }
                case 0xDD:
                    guard length == 4 else { return .broken(at: at) }
                    restart = Int(b[body]) << 8 | Int(b[body + 1])
                case 0xDA:
                    let n = Int(b[body])
                    guard !parts.isEmpty, (1...4).contains(n), length == 6 + 2 * n else { return .broken(at: at) }
                    scans += 1
                    guard scans < 200 else { return .broken(at: at) }
                    guard baseline, height > 0 else {
                        // Progressive pictures are only followed from marker to marker.
                        decoded = false
                        var i = next
                        while i + 1 < end, !(b[i] == 0xFF && b[i + 1] != 0 && !(0xD0...0xD7).contains(b[i + 1])) { i += 1 }
                        guard i + 1 < end else { return .unfinished }
                        at = i
                        continue
                    }
                    var blocks: [(count: Int, dc: Codes, ac: Codes)] = []
                    let maxH = parts.map(\.h).max()!, maxV = parts.map(\.v).max()!
                    var units = ((width + 8 * maxH - 1) / (8 * maxH)) * ((height + 8 * maxV - 1) / (8 * maxV))
                    for k in 0..<n {
                        let id = b[body + 1 + 2 * k], t = b[body + 2 + 2 * k]
                        guard let p = parts.first(where: { $0.id == id }), t >> 4 < 4, t & 15 < 4, let d = dc[Int(t >> 4)], let a = ac[Int(t & 15)] else { return .broken(at: at) }
                        blocks.append((n == 1 ? 1 : p.h * p.v, d, a))
                        // A scan of one part goes block by block over its own size.
                        if n == 1 {
                            let w = (width * p.h + maxH - 1) / maxH, h = (height * p.v + maxV - 1) / maxV
                            units = ((w + 7) / 8) * ((h + 7) / 8)
                        }
                    }
                    switch scan(b, next, units: units, restart: restart, blocks) {
                    case .whole(let e, _): at = e
                    case let other: return other
                    }
                    continue
                default: break
                }
                at = next
            }
        }
    }

    /// Decodes a scan. `.whole` gives the place of the marker after it.
    private static func scan(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, units: Int, restart: Int, _ blocks: [(count: Int, dc: Codes, ac: Codes)]) -> Verdict {
        var at = start, hold: UInt64 = 0, held = 0
        let end = b.count
        var marker = false, short = false
        @inline(__always) func fill() {
            while held <= 48 {
                if marker || at >= end { short = short || at >= end; return }
                let x = b[at]
                if x == 0xFF {
                    guard at + 1 < end else { short = true; return }
                    if b[at + 1] != 0 { marker = true; return }
                    at += 1
                }
                at += 1
                hold = hold << 8 | UInt64(x)
                held += 8
            }
        }
        /// -1: there is no such code, or the data has ended.
        @inline(__always) func symbol(_ c: UnsafePointer<Codes>) -> Int {
            if held < 16 { fill() }
            // Past the end, ones are what a coder fills up with.
            let window = held >= 16 ? UInt32(truncatingIfNeeded: hold >> UInt64(held - 16)) & 0xFFFF
                : (UInt32(truncatingIfNeeded: hold & ((1 << UInt64(held)) - 1)) << UInt32(16 - held)) | ((1 << UInt32(16 - held)) - 1)
            let f = c.pointee.fast[Int(window >> 7)]
            var length = Int(f >> 8), value = Int(f & 0xFF)
            if length == 0 {
                length = 10
                while length <= 16, Int32(window >> UInt32(16 - length)) > c.pointee.most[length] { length += 1 }
                guard length <= 16 else { return -1 }
                let i = Int(Int32(window >> UInt32(16 - length)) + c.pointee.offset[length])
                guard i >= 0, i < c.pointee.symbols.count else { return -1 }
                value = Int(c.pointee.symbols[i])
            }
            guard length <= held else { return -1 }
            held -= length
            return value
        }
        @inline(__always) func skip(_ n: Int) -> Bool {
            if held < n { fill() }
            guard held >= n else { return false }
            held -= n
            return true
        }
        return withTables(blocks) { tables in
            var next = 0, untilRestart = restart
            for unit in 0..<units {
                if restart > 0, untilRestart == 0 {
                    // Less than a byte of filling, and then the right marker.
                    fill()
                    guard held < 8 || !marker else { return .broken(at: at) }
                    while at + 1 < end, b[at] == 0xFF, b[at + 1] == 0xFF { at += 1 }
                    guard at + 1 < end else { return .unfinished }
                    guard b[at] == 0xFF, b[at + 1] == 0xD0 + UInt8(next) else { return .broken(at: at) }
                    at += 2
                    next = (next + 1) & 7
                    hold = 0; held = 0; marker = false
                    untilRestart = restart
                }
                untilRestart -= 1
                for (count, dc, ac) in tables {
                    for _ in 0..<count {
                        let d = symbol(dc)
                        guard d >= 0, d <= 11, d == 0 || skip(d) else { return short ? .unfinished : .broken(at: at) }
                        var k = 1
                        while k < 64 {
                            let s = symbol(ac)
                            guard s >= 0 else { return short ? .unfinished : .broken(at: at) }
                            let bits = s & 15
                            if bits == 0 {
                                if s != 0xF0 { guard s == 0 else { return .broken(at: at) }; break }
                                k += 16
                                continue
                            }
                            k += (s >> 4) + 1
                            guard k <= 64, bits <= 10, skip(bits) else { return short ? .unfinished : .broken(at: at) }
                        }
                    }
                }
                _ = unit
            }
            // All blocks are there. What is left must be the filling of the last byte, and then a marker.
            fill()
            guard held < 8 else { return .broken(at: at) }
            guard marker else { return short || at >= end ? .unfinished : .broken(at: at) }
            return .whole(end: at, checked: true)
        }
    }

    /// Pointers, so that the tables aren't copied for every code.
    private static func withTables<R>(_ blocks: [(count: Int, dc: Codes, ac: Codes)], _ body: ([(Int, UnsafePointer<Codes>, UnsafePointer<Codes>)]) -> R) -> R {
        let p = UnsafeMutablePointer<Codes>.allocate(capacity: blocks.count * 2)
        for (i, x) in blocks.enumerated() {
            (p + i * 2).initialize(to: x.dc)
            (p + i * 2 + 1).initialize(to: x.ac)
        }
        defer { p.deinitialize(count: blocks.count * 2); p.deallocate() }
        var tables: [(Int, UnsafePointer<Codes>, UnsafePointer<Codes>)] = []
        for (i, x) in blocks.enumerated() {
            let dc = UnsafePointer<Codes>(p + i * 2)
            tables.append((x.count, dc, dc + 1))
        }
        return body(tables)
    }
}
