// The order in which a device is copied. A failing one may not last, so the easy parts come first, and the
// places that hurt come last and are tried as rarely as possible.

import Foundation

public enum Copier {
    public enum Written: Equatable, Sendable { case ok, noSpace, tooLarge, failed }
    public enum Ending: Equatable, Sendable {
        case finished, stopped
        /// The device disappeared. Plug it in again and run once more: it goes on elsewhere.
        case gone
        case noSpace
        /// The copy is on a disk that can't hold files this big.
        case tooLarge
        case writeFailed
    }
    public struct Progress: Equatable, Sendable {
        public var done, size: UInt64
        public var unreadable: UInt64
        /// Going over the places that failed before.
        public var retrying: Bool
    }

    static let chunk: UInt64 = 1 << 20, piece: UInt64 = 1 << 16, longestSkip: UInt64 = 64 << 20

    public static func run(from source: ByteSource, map: inout CopyMap, write: (_ offset: UInt64, _ bytes: [UInt8]) -> Written,
                           cancelled: () -> Bool = { false }, progress: (Progress) -> Void = { _ in },
                           checkpoint: (CopyMap) -> Void = { _ in }) -> Ending {
        let size = map.size
        var retrying = false
        var stop: Ending?

        /// True if it could be read and saved. Sets `stop` if that's the end of it for now.
        func fetch(_ r: Range<UInt64>, givingUp: Bool) -> Bool {
            if cancelled() { stop = .stopped; return false }
            defer {
                progress(Progress(done: map.done.total, size: size, unreadable: map.unreadable.total, retrying: retrying))
                checkpoint(map)
            }
            switch source.read(r.lowerBound, Int(r.upperBound - r.lowerBound)) {
            case .data(let d):
                switch write(r.lowerBound, d) {
                case .ok: break
                case .noSpace: stop = .noSpace; return false
                case .tooLarge: stop = .tooLarge; return false
                case .failed: stop = .writeFailed; return false
                }
                map.done.insert(r)
                map.failed.remove(r)
                map.vanished.remove(r)
                return true
            case .unreadable:
                map.vanished.remove(r)
                if givingUp { map.failed.remove(r); map.unreadable.insert(r) } else { map.failed.insert(r) }
                return false
            case .gone:
                map.failed.remove(r)
                map.vanished.insert(r)
                // Hanging up is how a read that hangs is stopped. The place comes last then, but isn't given up.
                if cancelled() { stop = .stopped; return false }
                stop = .gone
                return false
            }
        }
        func untried(_ r: Range<UInt64>) -> [Range<UInt64>] {
            map.done.union(map.failed).union(map.vanished).union(map.unreadable).gaps(in: r)
        }

        // 1. Front to back, jumping ahead when it fails.
        var skip = chunk
        while map.frontier < size {
            guard let gap = untried(map.frontier..<size).first else { map.frontier = size; break }
            let r = gap.lowerBound..<min(gap.upperBound, (gap.lowerBound / chunk + 1) * chunk)
            let ok = fetch(r, givingUp: false)
            if ok || stop == .gone { skip = chunk; map.frontier = r.upperBound }
            else if stop == nil { map.frontier = min(size, r.upperBound + skip); skip = min(skip * 2, longestSkip) }
            if let stop { return stop }
        }
        // 2. What was jumped over, from the back, until that fails too.
        for gap in untried(0..<size).reversed() {
            var end = gap.upperBound
            while end > gap.lowerBound {
                let r = max(gap.lowerBound, (end - 1) / chunk * chunk)..<end
                let ok = fetch(r, givingUp: false)
                if let stop { return stop }
                if !ok { break }
                end = r.lowerBound
            }
        }
        // 3. The rest, but for the places where it disappeared. Small pieces show where exactly it fails, but
        // not in the thick of a dead area: there, a second failure is enough.
        retrying = true
        var inTheThick = false
        for area in map.done.union(map.vanished).union(map.unreadable).gaps(in: 0..<size) {
            var at = area.lowerBound
            while at < area.upperBound {
                let r = at..<min(area.upperBound, (at / chunk + 1) * chunk)
                at = r.upperBound
                if inTheThick {
                    if map.failed.contains(r) { map.failed.remove(r); map.unreadable.insert(r); continue }
                    let ok = fetch(r, givingUp: true)
                    if let stop { return stop }
                    inTheThick = !ok
                    continue
                }
                var good = false, small = r.lowerBound
                while small < r.upperBound {
                    let p = small..<min(r.upperBound, (small / piece + 1) * piece)
                    small = p.upperBound
                    if fetch(p, givingUp: true) { good = true }
                    // If it disappeared, only this piece is put aside. The rest of this MiB is still to be tried.
                    if let stop { return stop }
                }
                inTheThick = !good
            }
        }
        // 4. Where it disappeared, once more. If it does it again, the rest of that place is given up:
        // each try costs somebody a replug.
        for place in map.vanished.spans {
            var at = place.offset
            while at < place.end {
                let end = min(place.end, (at / chunk + 1) * chunk), p = at..<min(end, (at / piece + 1) * piece)
                _ = fetch(p, givingUp: true)
                if stop == .gone {
                    map.vanished.remove(at..<end)
                    map.unreadable.insert(at..<end)
                }
                if let stop { return stop }
                at = p.upperBound
            }
        }
        return .finished
    }
}
