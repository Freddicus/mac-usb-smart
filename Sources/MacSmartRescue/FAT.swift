// FAT12, FAT16 and FAT32, as cameras, phones and old computers write them, and what is left when they are
// damaged: a bad table, deleted files, or no beginning at all.

import Foundation

enum FAT {
    struct Layout: Equatable {
        var tables: [UInt64], tableLength: UInt64
        /// The root folder of FAT12 and FAT16 has a place of its own.
        var root: Span?
        var rootCluster: UInt32
        var start: UInt64, clusterSize: UInt64
        var last: UInt32
        var bits: Int

        /// From a boot sector. nil if it can't be one.
        init?(_ b: [UInt8], offset: UInt64, size: UInt64) {
            guard b.count >= 512, b[510] == 0x55, b[511] == 0xAA, b[0] == 0xEB || b[0] == 0xE9 || b[0] == 0 else { return nil }
            let sector = UInt64(b.le16(11)), perCluster = UInt64(b[13]), reserved = UInt64(b.le16(14)), count = Int(b[16])
            guard [512, 1024, 2048, 4096].contains(sector), perCluster > 0, perCluster & (perCluster - 1) == 0, reserved > 0,
                  count == 1 || count == 2, b[21] == 0xF0 || b[21] >= 0xF8 else { return nil }
            let rootEntries = UInt64(b.le16(17)), short = UInt64(b.le16(22))
            let length = (short > 0 ? short : UInt64(b.le32(36))) * sector
            let total = (b.le16(19) > 0 ? UInt64(b.le16(19)) : UInt64(b.le32(32))) * sector
            guard length > 0, total > 0 else { return nil }
            let first = offset + reserved * sector, rootAt = first + UInt64(count) * length
            let rootLength = (rootEntries * 32 + sector - 1) / sector * sector
            clusterSize = perCluster * sector
            start = rootAt + rootLength
            guard start < offset + total, start < size else { return nil }
            let clusters = (offset + total - start) / clusterSize
            guard clusters > 0, clusters < 0x0FFF_FFF0 else { return nil }
            bits = short == 0 ? 32 : clusters < 4085 ? 12 : 16
            guard bits == 32 ? rootEntries == 0 : rootEntries > 0 else { return nil }
            // The table must have room for them.
            last = UInt32(min(clusters + 1, length * 8 / UInt64(bits) - 1))
            guard last >= 2 else { return nil }
            tables = (0..<count).map { first + UInt64($0) * length }
            tableLength = min(length, (UInt64(last) + 1) * UInt64(bits) / 8 + 2)
            root = bits == 32 ? nil : Span(offset: rootAt, length: rootLength)
            rootCluster = bits == 32 ? b.le32(44) & 0x0FFF_FFFF : 0
        }
    }

    /// One line of a folder.
    struct Entry: Equatable {
        var name: String
        var isFolder: Bool
        var cluster: UInt32
        var size: UInt64
        var modified: Date?
        var deleted: Bool
    }

    /// `strict`: stop at the first line that can't be one, because nothing says that this is a folder.
    /// `wide`: the cluster's number has an upper half. Where 16 bits are enough, other systems keep other things there.
    static func entries(_ b: [UInt8], strict: Bool = false, wide: Bool = true) -> (entries: [Entry], ended: Bool) {
        var out: [Entry] = [], long: [UInt16] = [], longSum: UInt8?
        for i in stride(from: 0, to: b.count - 31, by: 32) {
            if b[i] == 0 { return (out, true) }
            let attributes = b[i + 11], deleted = b[i] == 0xE5
            if attributes & 0x3F == 0x0F {
                var part: [UInt16] = []
                for k in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] { part.append(UInt16(b.le16(i + k))) }
                if let end = part.firstIndex(of: 0) { part.removeSubrange(end...) }
                // The last part comes first. In a deleted file nothing marks it but the change of the sum.
                if (!deleted && b[i] & 0x40 != 0) || longSum != b[i + 13] { long = [] }
                longSum = b[i + 13]
                if long.count < 260 { long = part + long }
                continue
            }
            let short = Array(b[i..<i + 11])
            defer { long = []; longSum = nil }
            guard attributes & 0xC0 == 0, short.dropFirst().allSatisfy({ $0 >= 0x20 }) else {
                if strict { return (out, true) }
                continue
            }
            if attributes & 0x08 != 0 || b[i] == 0x2E { continue }                       // the volume's name; "." and ".."
            var name = ""
            if let sum = longSum, !long.isEmpty, deleted || sum == checksum(short) {
                name = String(decoding: long, as: UTF16.self)
            } else {
                var base = short[0..<8].map { $0 }, ext = short[8..<11].map { $0 }
                if deleted { base[0] = 0x5F } else if base[0] == 0x05 { base[0] = 0xE5 }
                while base.last == 0x20 { base.removeLast() }
                while ext.last == 0x20 { ext.removeLast() }
                let lower = b[i + 12]
                func text(_ x: [UInt8], _ small: Bool) -> String {
                    let s = String(bytes: x, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosLatin1.rawValue))))
                        ?? String(decoding: x, as: UTF8.self)
                    return small ? s.lowercased() : s
                }
                name = text(base, lower & 0x08 != 0) + (ext.isEmpty ? "" : "." + text(ext, lower & 0x10 != 0))
            }
            out.append(Entry(name: name, isFolder: attributes & 0x10 != 0, cluster: (wide ? UInt32(b.le16(i + 20)) << 16 : 0) | UInt32(b.le16(i + 26)),
                             size: UInt64(b.le32(i + 28)), modified: Clusters.date(b.le16(i + 24), b.le16(i + 22)), deleted: deleted))
        }
        return (out, false)
    }

    static func checksum(_ short: [UInt8]) -> UInt8 { short.reduce(0) { ($0 >> 1 | $0 << 7) &+ $1 } }

    // MARK: A volume that still has its beginning

    static func files(_ source: ByteSource, _ volume: Span) -> [FoundFile] {
        let boot = source.window(offset: volume.offset, length: 512).bytes, backup = source.window(offset: volume.offset + 6 * 512, length: 512).bytes
        guard let l = Layout(boot, offset: volume.offset, size: source.size) ?? Layout(backup, offset: volume.offset, size: source.size) else { return [] }
        let table = Table(source, l)
        let clusters = Clusters(source: source, start: l.start, size: l.clusterSize, last: l.last)
        var out: [FoundFile] = [], seen = Set<UInt32>()
        // Deleted folders wait until all others are done: one of those may have taken their place.
        var later: [(cluster: UInt32, path: [String])] = []

        func folder(_ first: UInt32, deleted: Bool) -> [UInt8] {
            var bytes: [UInt8] = [], used = Set<UInt32>()
            // Up to a bad link, it is a folder like any other.
            for c in deleted ? [first] : table.chain(first, most: 65536).clusters where bytes.count < 32 << 20 {
                guard used.insert(c).inserted else { break }
                let b = source.window(offset: clusters.offset(c), length: Int(clusters.size)).bytes
                bytes += b
                // The rest is never used, and a damaged chain may lead anywhere.
                if entries(b, strict: true).ended { break }
            }
            return bytes
        }
        func walk(_ own: UInt32, _ bytes: [UInt8], _ path: [String], deleted: Bool) {
            guard path.count < Clusters.deepest else { return }
            var near = own
            for e in entries(bytes, strict: deleted, wide: l.bits == 32).entries where out.count < Clusters.mostFiles {
                let gone = deleted || e.deleted
                if e.isFolder {
                    if gone { if later.count < Clusters.mostFolders { later.append((e.cluster, path + [e.name])) }; continue }
                    guard clusters.exists(e.cluster), seen.count < Clusters.mostFolders, seen.insert(e.cluster).inserted else { continue }
                    walk(e.cluster, folder(e.cluster, deleted: false), path + [e.name], deleted: false)
                    continue
                }
                var f = FoundFile(folder: path, name: e.name, size: e.size, modified: e.modified, deleted: gone, extents: [], guessed: false, cut: false)
                if e.size > 0 {
                    let needed = Int((e.size + clusters.size - 1) / clusters.size)
                    var first = e.cluster
                    if gone, l.bits == 32, first >> 16 == 0 { first = withHighHalf(first, name: e.name, near: near, clusters) { table.next($0) == 0 } }
                    if !gone || first >> 16 > 0 { near = first }
                    let chain: (clusters: [UInt32], whole: Bool) = gone ? ([], false) : table.chain(first, most: needed)
                    if chain.whole, chain.clusters.count == needed {
                        (f.extents, f.cut) = clusters.extents(chain.clusters, length: e.size)
                    } else if gone, let free = table.free(from: first, count: needed) {
                        // What was written since then lies between its pieces.
                        (f.extents, f.cut) = clusters.extents(free, length: e.size)
                        f.guessed = true
                    } else {
                        (f.extents, f.cut) = clusters.run(first, length: e.size)
                        f.guessed = true
                    }
                }
                out.append(f)
            }
        }
        if let root = l.root {
            walk(2, source.window(offset: root.offset, length: Int(root.length)).bytes, [], deleted: false)
        } else if clusters.exists(l.rootCluster) {
            seen.insert(l.rootCluster)
            walk(l.rootCluster, folder(l.rootCluster, deleted: false), [], deleted: false)
        }
        // It may get longer meanwhile.
        var i = 0
        while i < later.count {
            let (c, path) = later[i]
            i += 1
            guard clusters.exists(c), seen.count < Clusters.mostFolders, seen.insert(c).inserted else { continue }
            let b = folder(c, deleted: true)
            // Its place may hold something else by now.
            if b.count > 64, b[0] == 0x2E, b[32] == 0x2E { walk(c, b, path, deleted: true) }
        }
        return out
    }

    /// Windows clears the upper half of the cluster number when it deletes a file. The start of the file shows
    /// which one it was, if its kind is known; the one nearest to its neighbours, if there are several.
    static func withHighHalf(_ low: UInt32, name: String, near: UInt32, _ clusters: Clusters, isFree: (UInt32) -> Bool = { _ in true }) -> UInt32 {
        guard let type = FileType(name: name), clusters.last >> 16 > 0 else { return low }
        var best: (UInt32, UInt32)?
        for high in 0...min(clusters.last >> 16, 0xFFF) {
            let c = high << 16 | low
            guard clusters.exists(c), isFree(c), clusters.offset(c) + 64 <= clusters.source.size else { continue }
            guard case .data(let head) = clusters.source.read(clusters.offset(c), 64), FileType(start: head)?.family == type.family else { continue }
            let distance = c > near ? c - near : near - c
            if distance < best?.1 ?? .max { best = (c, distance) }
        }
        return best?.0 ?? low
    }

    private struct Table {
        let bytes: [UInt8], bits: Int, last: UInt32

        /// The first copy, with the second one's sectors where the first can't be read, or if it's no table.
        init(_ source: ByteSource, _ l: Layout) {
            bits = l.bits
            last = l.last
            func good(_ b: [UInt8]) -> Bool { b[0] >= 0xF0 && b[1] == 0xFF }
            let n = Int(min(l.tableLength, 1 << 30))
            var w = source.window(offset: l.tables[0], length: n)
            if l.tables.count > 1, w.missing || !good(w.bytes) {
                let second = source.window(offset: l.tables[1], length: n)
                if good(second.bytes), !second.missing || !good(w.bytes) { w = second }
                else if good(second.bytes) {
                    // Each has holes: an entry that is 0 in one may be there in the other.
                    for i in 0..<n where w.bytes[i] == 0 { w.bytes[i] = second.bytes[i] }
                }
            }
            bytes = w.bytes
        }

        func next(_ c: UInt32) -> UInt32 {
            let i = Int(c)
            switch bits {
            case 32: return bytes.le32(i * 4) & 0x0FFF_FFFF
            case 16: let v = UInt32(bytes.le16(i * 2)); return v >= 0xFFF0 ? v | 0x0FFF_0000 : v
            default:
                let pair = bytes.le16(i * 3 / 2), v = UInt32(i & 1 == 1 ? pair >> 4 : pair & 0xFFF)
                return v >= 0xFF0 ? v | 0x0FFF_F000 : v
            }
        }

        /// Not whole if it runs into something that can't be, or in circles.
        func chain(_ first: UInt32, most: Int) -> (clusters: [UInt32], whole: Bool) {
            guard first >= 2, first <= last else { return ([], false) }
            var out = [first], c = first
            while out.count < most {
                c = next(c)
                if c >= 0x0FFF_FFF8 { break }
                guard c >= 2, c <= last, out.count <= Int(last) else { return (out, false) }
                out.append(c)
            }
            return (out, true)
        }

        /// The next clusters that no file has now. nil if the first one is taken.
        func free(from first: UInt32, count: Int) -> [UInt32]? {
            guard first >= 2, first <= last, next(first) == 0 else { return nil }
            var out: [UInt32] = [], c = first
            while out.count < count, c <= last {
                if next(c) == 0 { out.append(c) }
                c += 1
            }
            return out.count == count ? out : nil
        }
    }

    // MARK: A volume whose beginning is gone

    /// A sector that starts a folder: "." with the folder's own cluster, then ".." with its parent's.
    struct Marker: Equatable { var offset: UInt64; var own, parent: UInt32 }

    static func marker(_ b: UnsafeRawBufferPointer, _ at: Int, offset: UInt64) -> Marker? {
        guard b[at] == 0x2E, at + 64 <= b.count, b[at + 32] == 0x2E, b[at + 33] == 0x2E, b[at + 11] & 0x3F == 0x10, b[at + 43] & 0x3F == 0x10 else { return nil }
        for i in 1..<11 where b[at + i] != 0x20 { return nil }
        for i in 2..<11 where b[at + 32 + i] != 0x20 { return nil }
        func cluster(_ e: Int) -> UInt32 { UInt32(b[e + 26]) | UInt32(b[e + 27]) << 8 | UInt32(b[e + 20]) << 16 | UInt32(b[e + 21]) << 24 }
        return Marker(offset: offset, own: cluster(at), parent: cluster(at + 32))
    }

    /// Two folders in known places give the size of a cluster and where the clusters start. Leftovers of older
    /// volumes disagree, so the answer that most of them share wins.
    static func layout(_ markers: [Marker]) -> (start: UInt64, size: UInt64)? {
        struct Key: Hashable { var start: Int64, size: Int64 }
        let m = markers.filter { $0.own >= 2 && $0.own < 0x0FFF_FFF0 }.sorted { $0.offset < $1.offset }
        var votes: [Key: Int] = [:]
        for i in m.indices {
            for j in (i + 1)..<min(m.count, i + 12) where i + 1 < m.count && m[j].own != m[i].own {
                let d = Int64(m[j].offset) - Int64(m[i].offset), c = Int64(m[j].own) - Int64(m[i].own)
                guard d % c == 0, case let size = d / c, size >= 512, size <= 1 << 18, size & (size - 1) == 0 else { continue }
                votes[Key(start: Int64(m[i].offset) - Int64(m[i].own - 2) * size, size: size), default: 0] += 1
            }
        }
        // It can start before the first byte, when the beginning of the device itself is missing.
        guard let best = votes.max(by: { ($0.value, $1.key.start) < ($1.value, $0.key.start) }), best.key.start >= 0 else { return nil }
        return (UInt64(best.key.start), UInt64(best.key.size))
    }

    /// All folders that can be found by their markers, with their names where the parent is there too.
    static func files(_ source: ByteSource, markers: [Marker], layout: (start: UInt64, size: UInt64)) -> [FoundFile] {
        guard layout.start < source.size else { return [] }
        let count = (source.size - layout.start) / layout.size
        let clusters = Clusters(source: source, start: layout.start, size: layout.size, last: UInt32(min(count + 1, 0x0FFF_FFEF)))
        struct Folder { var parent: UInt32; var entries: [Entry]; var name: String?; var up: UInt32? }
        var folders: [UInt32: Folder] = [:]
        func contents(_ first: UInt32) -> [Entry] {
            var out: [Entry] = [], c = first
            while clusters.exists(c), clusters.offset(c) + clusters.size <= source.size, c - first < 4096 {
                let b = source.window(offset: clusters.offset(c), length: Int(clusters.size)).bytes
                // Without a table, the next cluster belongs to the folder if it looks as if it did.
                if c > first, b[0] == 0x2E || b[0] == 0 || b[11] & 0xC0 != 0 || !plausible(b) { break }
                let (e, ended) = entries(b, strict: true, wide: clusters.last > 0xFFFF)
                out += e
                if ended { break }
                c += 1
            }
            return out
        }
        for m in markers where folders.count < Clusters.mostFolders && clusters.exists(m.own) && clusters.offset(m.own) == m.offset {
            folders[m.own] = Folder(parent: m.parent, entries: contents(m.own))
        }
        // The root folder has no marker. It is usually the first cluster.
        if folders[2] == nil, clusters.offset(2) + clusters.size <= source.size,
           plausible(source.window(offset: clusters.offset(2), length: Int(clusters.size)).bytes) {
            let e = contents(2)
            if e.contains(where: { $0.isFolder && folders[$0.cluster]?.parent == 0 }) { folders[2] = Folder(parent: 2, entries: e, name: "") }
        }
        let numbers = folders.keys.sorted()
        for c in numbers {
            for e in folders[c]!.entries where e.isFolder {
                var candidates = [e.cluster]
                if e.deleted && e.cluster >> 16 == 0 { candidates = numbers.filter { $0 & 0xFFFF == e.cluster } }
                let isParent = { (k: UInt32) in folders[k].map { $0.name == nil && ($0.parent == c || c == 2 && $0.parent == 0) } ?? false }
                guard let child = candidates.filter(isParent).min(by: { $0.distance(to: c).magnitude < $1.distance(to: c).magnitude }) else { continue }
                folders[child]!.name = e.name
                folders[child]!.up = c
            }
        }
        func path(_ c: UInt32) -> [String] {
            var out: [String] = [], at = c, steps = 0
            while steps < Clusters.deepest, let f = folders[at] {
                guard let name = f.name else { out.insert("Folder \(at)", at: 0); break }
                if name.isEmpty { break }
                out.insert(name, at: 0)
                guard let up = f.up else { break }
                at = up
                steps += 1
            }
            return out
        }
        var out: [FoundFile] = []
        for c in numbers {
            let folder = path(c)
            var near = c
            for e in folders[c]!.entries where !e.isFolder && out.count < Clusters.mostFiles {
                var first = e.cluster
                if e.deleted, first >> 16 == 0 { first = withHighHalf(first, name: e.name, near: near, clusters) }
                if first >> 16 > 0 || !e.deleted { near = first }
                let (spans, cut) = clusters.run(first, length: e.size)
                out.append(FoundFile(folder: folder, name: e.name, size: e.size, modified: e.modified, deleted: e.deleted, extents: spans, guessed: true, cut: cut))
            }
        }
        return out
    }

    /// Could this be a folder? Its first lines must all be possible ones.
    private static func plausible(_ b: [UInt8]) -> Bool {
        var lines = 0
        for i in stride(from: 0, to: min(b.count, 512) - 31, by: 32) {
            if b[i] == 0 { break }
            if b[i + 11] & 0x3F == 0x0F { guard b.le16(i + 26) == 0, b[i + 12] == 0 else { return false }; lines += 1; continue }
            guard b[i + 11] & 0xC0 == 0, b[i] == 0xE5 || b[i] == 5 || b[i] > 0x20, b[(i + 1)..<(i + 11)].allSatisfy({ $0 >= 0x20 && $0 != 0x7F }),
                  b.le16(i + 24) == 0 || Clusters.date(b.le16(i + 24), b.le16(i + 22)) != nil else { return false }
            lines += 1
        }
        return lines > 0
    }
}
