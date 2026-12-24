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

    /// `tryingAgain`: also the places where the device dropped out, and what was left alone between them.
    public static func run(from source: ByteSource, map: inout CopyMap, tryingAgain: Bool = false, write: (_ offset: UInt64, _ bytes: [UInt8]) -> Written,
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
                map.interrupted.remove(r)
                return true
            case .unreadable:
                map.vanished.remove(r)
                map.interrupted.remove(r)
                if givingUp { map.failed.remove(r); map.unreadable.insert(r) } else { map.failed.insert(r) }
                return false
            case .gone:
                map.failed.remove(r)
                // Hanging up is how a read that hangs is stopped. The place comes last then, but the device did
                // nothing wrong that is known of.
                if cancelled() {
                    if !map.vanished.contains(r) { map.interrupted.insert(r) }
                    stop = .stopped
                    return false
                }
                map.interrupted.remove(r)
                map.vanished.insert(r)
                stop = .gone
                return false
            }
        }
        /// Where to go on after a dropout. One bad place often stands alone. Several close together are an area,
        /// and every step in it costs a replug: so the steps get longer, and after a few it is left for step 2.
        func beyond(_ r: Range<UInt64>) -> UInt64 {
            let before = map.dropouts(before: r.lowerBound)
            return before == 0 ? r.upperBound : before > 6 ? size : min(size, r.upperBound + chunk << UInt64(before))
        }

        // 1. Front to back, jumping ahead when it fails.
        var skip = chunk
        while map.frontier < size {
            guard let gap = map.untried(in: map.frontier..<size).first else { map.frontier = size; break }
            let r = gap.lowerBound..<min(gap.upperBound, (gap.lowerBound / chunk + 1) * chunk)
            let ok = fetch(r, givingUp: false)
            if ok { skip = chunk; map.frontier = r.upperBound }
            else if stop == .gone { skip = chunk; map.frontier = beyond(r) }
            else if stop == nil { map.frontier = min(size, r.upperBound + skip); skip = min(skip * 2, longestSkip) }
            if let stop { return stop }
        }
        // 2. What was jumped over, from the back, until that fails too. Not again where it ended in a dropout.
        for gap in map.untried(in: 0..<size).reversed() where !map.vanished.contains(gap.upperBound..<gap.upperBound + 1) {
            var end = gap.upperBound
            while end > gap.lowerBound {
                let r = max(gap.lowerBound, (end - 1) / chunk * chunk)..<end
                let ok = fetch(r, givingUp: false)
                if let stop { return stop }
                if !ok { break }
                end = r.lowerBound
            }
        }
        retrying = tryingAgain
        // Between dropouts: what is big, and the rest too if the user wants that. The biggest first, and from its
        // middle: another dropout then leaves two halves, and not almost all of it.
        while let gap = map.between.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }), tryingAgain || !map.leftAlone.contains(gap) {
            /// It drops out, or fails.
            func fails(_ r: Range<UInt64>) -> Bool {
                let ok = fetch(r, givingUp: false)
                if stop == .gone, tryingAgain { map.retried.insert(r) }
                return !ok
            }
            let middle = max(gap.lowerBound, (gap.lowerBound + (gap.upperBound - gap.lowerBound) / 2) / chunk * chunk)
            var at = middle, end = middle
            while at < gap.upperBound {
                let r = at..<min(gap.upperBound, (at / chunk + 1) * chunk), failed = fails(r)
                if let stop { return stop }
                if failed { break }
                at = r.upperBound
            }
            while end > gap.lowerBound {
                let r = max(gap.lowerBound, (end - 1) / chunk * chunk)..<end, failed = fails(r)
                if let stop { return stop }
                if failed { break }
                end = r.lowerBound
            }
        }
        retrying = true
        if tryingAgain {
            // These had their second chance just now. Another one would cost another replug for each.
            for s in map.retried.spans { map.vanished.remove(s.range); map.unreadable.insert(s.range) }
            map.retried = SpanSet()
        }
        // 3. The rest, but for the places where it disappeared. Small pieces show where exactly it fails, but
        // not in the thick of a dead area: there, a second failure is enough.
        var inTheThick = false, avoided = map.done.union(map.vanished).union(map.interrupted).union(map.unreadable)
        for g in map.leftAlone { avoided.insert(g) }
        /// At most a MiB.
        func finish(_ r: Range<UInt64>) {
            if inTheThick {
                if map.failed.contains(r) { map.failed.remove(r); map.unreadable.insert(r) } else { inTheThick = !fetch(r, givingUp: true) }
                return
            }
            var good = false, small = r.lowerBound
            while small < r.upperBound {
                let p = small..<min(r.upperBound, (small / piece + 1) * piece)
                small = p.upperBound
                if fetch(p, givingUp: true) { good = true }
                // The rest of this MiB would cost another replug, or many.
                if stop == .gone { map.failed.remove(r); map.vanished.insert(p.lowerBound..<r.upperBound) }
                if stop != nil { return }
            }
            inTheThick = !good
        }
        for area in avoided.gaps(in: 0..<size) {
            // Never in the direction that leads away from a dropout, because that means into the bad area, at one
            // replug for each MiB. The other way, the first one ends it. With one at both ends, something in here
            // only failed (or it would have been left alone), and from there it goes both ways.
            let afterDropout = area.lowerBound > 0 && map.vanished.contains(area.lowerBound - 1..<area.lowerBound)
            let beforeDropout = map.vanished.contains(area.upperBound..<area.upperBound + 1)
            let start = !afterDropout ? area.lowerBound : !beforeDropout ? area.upperBound
                : map.failed.spans.first { $0.offset < area.upperBound && $0.end > area.lowerBound }.map { max($0.offset, area.lowerBound) } ?? area.lowerBound
            var at = start, end = start
            while at < area.upperBound {
                let r = at..<min(area.upperBound, (at / chunk + 1) * chunk)
                finish(r)
                if let stop { return stop }
                at = r.upperBound
            }
            while end > area.lowerBound {
                let r = max(area.lowerBound, (end - 1) / chunk * chunk)..<end
                finish(r)
                if let stop { return stop }
                end = r.lowerBound
            }
        }
        // Where the user had enough of waiting the last time.
        for place in map.interrupted.spans {
            var at = place.offset
            while at < place.end {
                let end = min(place.end, (at / chunk + 1) * chunk), p = at..<min(end, (at / piece + 1) * piece)
                _ = fetch(p, givingUp: true)
                if stop == .gone { map.interrupted.remove(at..<end); map.vanished.insert(at..<end) }
                if let stop { return stop }
                at = p.upperBound
            }
        }
        // 4. Where it disappeared, once more, if the user wants that. If it does it again, the rest of that
        // place is given up.
        for place in tryingAgain ? map.vanished.spans : [] {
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
