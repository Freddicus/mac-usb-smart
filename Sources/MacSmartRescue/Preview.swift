// Files to look at, not to keep: what a picture of an item is made from.

import Darwin
import Foundation

extension Rescue {
    /// Puts the item in `folder`, which must be there, under its own name, and gives back where that is.
    /// `sketch`: only as much as a small picture needs. Of a big file that is its two ends, with nothing in
    /// between; of a camera clip its first seconds. Straight from a device this spares it most of the reading.
    public func preview(_ item: RescueItem, in folder: URL, sketch: Bool, cancelled: () -> Bool = { false }) throws -> URL {
        let url = folder.appendingPathComponent(Rescue.clean(item.name))
        switch item.place {
        case .file(let extents):
            let from = ExtentSource(source, extents, zeros: item.zeros), size = min(from.size, item.size), end = UInt64(8 << 20)
            let file = try NewFile(url)
            defer { file.discard() }
            func copy(_ r: Range<UInt64>) throws {
                var at = r.lowerBound
                while at < r.upperBound {
                    if cancelled() { throw SaveProblem.stopped }
                    // What was never written stays a hole here too.
                    if let next = from.afterHole(at) { at = min(next, r.upperBound); continue }
                    let n = min(1 << 20, r.upperBound - at), w = from.window(offset: at, length: Int(n))
                    if w.gone, isDirect { throw SaveProblem.gone }
                    try file.overwrite(at: at, w.bytes)
                    at += n
                }
            }
            if sketch, size > 4 * end {
                try copy(0..<end)
                try copy(size - end..<size)
            } else { try copy(0..<size) }
            try file.extend(to: size)
            try file.finish(modified: item.date)
        case .clip(let c):
            guard let card = CameraCard(source) else { throw SaveProblem.noPicture }
            try write(sketch ? Rescue.beginning(of: c) : c, from: card, to: url, cancelled: cancelled)
        case .recording(var r):
            guard let card = CameraCard(source) else { throw SaveProblem.noPicture }
            if sketch { r.area.length = min(r.area.length, Rescue.sketchLength) }
            guard let c = card.clips(in: r, cancelled: cancelled).first else {
                throw cancelled() ? SaveProblem.stopped : card.vanished && isDirect ? .gone : .nothingThere
            }
            try write(c, from: card, to: url, cancelled: cancelled)
        }
        return url
    }

    private static let sketchLength: UInt64 = 4 << 20

    private static func beginning(of c: CameraCard.Clip) -> CameraCard.Clip {
        var c = c
        c.area.length = min(c.area.length, sketchLength)
        return c
    }

    private func write(_ c: CameraCard.Clip, from card: CameraCard, to url: URL, cancelled: () -> Bool) throws {
        try MP4.write(c, from: card, to: url, cancelled: cancelled)
        if card.vanished, isDirect { unlink(url.path); throw SaveProblem.gone }
    }
}
