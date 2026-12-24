// exFAT, which bigger cards and sticks have.

import Foundation

private extension FoundFile {
    /// The rest of its place was only set aside for it. What is there belonged to another file.
    mutating func keepOnly(_ written: UInt64) {
        var left = written, kept: [Span] = []
        for e in extents where left > 0 {
            kept.append(Span(offset: e.offset, length: min(e.length, left)))
            left -= min(e.length, left)
        }
        extents = kept
        cut = left > 0
        zeros = cut ? 0 : size - written
    }
}

enum ExFAT {
    struct Layout: Equatable {
        var table: UInt64, tableLength: UInt64
        var start: UInt64, clusterSize: UInt64
        var last, root: UInt32

        init?(_ b: [UInt8], offset: UInt64, size: UInt64) {
            guard b.count >= 512, b.matches(3, "EXFAT   "), b[510] == 0x55, b[511] == 0xAA else { return nil }
            let sectorShift = UInt64(b[108]), clusterShift = UInt64(b[109])
            guard (9...12).contains(sectorShift), sectorShift + clusterShift <= 25 else { return nil }
            table = offset + UInt64(b.le32(80)) << sectorShift
            tableLength = UInt64(b.le32(84)) << sectorShift
            start = offset + UInt64(b.le32(88)) << sectorShift
            clusterSize = 1 << (sectorShift + clusterShift)
            let count = b.le32(92)
            root = b.le32(96)
            guard count > 0, count < 0xFFFF_FFF0, start < size, UInt64(count) * 4 <= tableLength + 8, root >= 2, root <= count + 1 else { return nil }
            last = count + 1
        }
    }

    static func files(_ source: ByteSource, _ volume: Span) -> [FoundFile] {
        let boot = source.window(offset: volume.offset, length: 512).bytes, backup = source.window(offset: volume.offset + 12 * 512, length: 512).bytes
        guard let l = Layout(boot, offset: volume.offset, size: source.size) ?? Layout(backup, offset: volume.offset, size: source.size) else { return [] }
        let clusters = Clusters(source: source, start: l.start, size: l.clusterSize, last: l.last)
        // Most files are in one piece and don't use the table, so it is only read where it's needed.
        var pages: [UInt64: [UInt8]] = [:]
        func next(_ c: UInt32) -> UInt32 {
            let at = UInt64(c) * 4, page = at >> 16
            if pages[page] == nil {
                if pages.count > 1024 { pages = [:] }
                pages[page] = source.window(offset: l.table + page << 16, length: 1 << 16).bytes
            }
            return pages[page]!.le32(Int(at & 0xFFFF))
        }
        /// Not whole if it runs into something that can't be, or in circles.
        func chain(_ first: UInt32, most: Int) -> (clusters: [UInt32], whole: Bool) {
            guard clusters.exists(first) else { return ([], false) }
            var out = [first], c = first
            while out.count < most {
                c = next(c)
                if c == 0xFFFF_FFFF { break }
                guard clusters.exists(c), out.count <= Int(l.last) else { return (out, false) }
                out.append(c)
            }
            return (out, true)
        }

        var out: [FoundFile] = [], seen = Set<UInt32>()
        // Deleted folders wait until all others are done: one of those may have taken their place.
        var later: [(first: UInt32, length: UInt64, path: [String])] = []
        func contents(_ first: UInt32, length: UInt64?, inOnePiece: Bool) -> [UInt8] {
            let most = Int(min((length ?? 32 << 20) / l.clusterSize + 1, 65536))
            let list = inOnePiece ? (0..<UInt32(max(1, most - 1))).map { first &+ $0 }.filter(clusters.exists) : chain(first, most: most).clusters
            var b: [UInt8] = [], used = Set<UInt32>()
            for c in list where b.count < 32 << 20 {
                guard used.insert(c).inserted else { break }
                b += source.window(offset: clusters.offset(c), length: Int(l.clusterSize)).bytes
            }
            return b
        }
        func walk(_ b: [UInt8], _ path: [String], deleted: Bool) {
            guard path.count < Clusters.deepest else { return }
            var i = 0
            while i + 32 <= b.count, out.count < Clusters.mostFiles {
                let kind = b[i]
                if kind == 0 { break }
                guard kind & 0x7F == 0x05 else { i += 32; continue }
                // One line about the file, one about its place, and up to 17 with its name.
                let more = Int(b[i + 1]), live = kind & 0x80
                guard (2...18).contains(more), i + 32 * (more + 1) <= b.count, b[i + 32] == 0x40 | live else { i += 32; continue }
                let s = i + 32, gone = deleted || live == 0
                var name: [UInt16] = []
                for k in 2...more where b[i + k * 32] == 0x41 | live { for j in 0..<15 { name.append(UInt16(b.le16(i + k * 32 + 2 + j * 2))) } }
                let isFolder = b.le16(i + 4) & 0x10 != 0, first = b.le32(s + 20), size = b.le64(s + 24), written = b.le64(s + 8)
                let inOnePiece = b[s + 1] & 2 != 0, stamp = b.le32(i + 12)
                i += 32 * (more + 1)
                name = Array(name.prefix(Int(b[s + 3])))
                guard !name.isEmpty, !name.contains(0) else { continue }
                let text = String(decoding: name, as: UTF16.self)
                if isFolder {
                    guard clusters.exists(first), size < 256 << 20 else { continue }
                    if gone { if later.count < Clusters.mostFolders { later.append((first, size, path + [text])) }; continue }
                    guard seen.count < Clusters.mostFolders, seen.insert(first).inserted else { continue }
                    walk(contents(first, length: size, inOnePiece: inOnePiece), path + [text], deleted: false)
                    continue
                }
                var f = FoundFile(folder: path, name: text, size: size, modified: Clusters.date(Int(stamp >> 16), Int(stamp & 0xFFFF)), deleted: gone, extents: [], guessed: false, cut: false)
                if size > 0 {
                    guard size <= source.size else { f.cut = true; out.append(f); continue }
                    let needed = Int((size + l.clusterSize - 1) / l.clusterSize)
                    let c: (clusters: [UInt32], whole: Bool) = inOnePiece ? ([], false) : chain(first, most: needed)
                    if c.whole, c.clusters.count == needed {
                        (f.extents, f.cut) = clusters.extents(c.clusters, length: size)
                        // A deleted file's chain is only what is left of it.
                        f.guessed = gone
                    } else {
                        (f.extents, f.cut) = clusters.run(first, length: size)
                        f.guessed = !inOnePiece || gone
                    }
                    if written < size { f.keepOnly(written) }
                }
                out.append(f)
            }
        }
        seen.insert(l.root)
        walk(contents(l.root, length: nil, inOnePiece: false), [], deleted: false)
        // It may get longer meanwhile.
        var i = 0
        while i < later.count {
            let (first, length, path) = later[i]
            i += 1
            guard seen.count < Clusters.mostFolders, seen.insert(first).inserted else { continue }
            walk(contents(first, length: length, inOnePiece: true), path, deleted: true)
        }
        return out
    }
}
