// What of a device has been read so far. It is kept beside the copy, so that copying can go on after a
// disconnect, or another day.

import Foundation

/// Stretches in order, with neighbours joined.
public struct SpanSet: Codable, Equatable, Sendable {
    public private(set) var spans: [Span] = []
    public init() {}
    public init(_ range: Range<UInt64>) { insert(range) }

    public init(from decoder: Decoder) throws {
        // Whatever a changed file says, the result is in order and without overlaps.
        for s in try decoder.singleValueContainer().decode([Span].self) {
            guard !s.offset.addingReportingOverflow(s.length).overflow else { continue }
            insert(s.range)
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(spans)
    }

    public var isEmpty: Bool { spans.isEmpty }
    public var total: UInt64 { spans.reduce(0) { $0 + $1.length } }

    /// The first stretch that ends after `offset`.
    private func index(after offset: UInt64) -> Int {
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if spans[mid].end > offset { high = mid } else { low = mid + 1 }
        }
        return low
    }

    public mutating func insert(_ r: Range<UInt64>) {
        guard !r.isEmpty else { return }
        var first = index(after: r.lowerBound)
        if first > 0, spans[first - 1].end == r.lowerBound { first -= 1 }
        var last = first, merged = r
        while last < spans.count, spans[last].offset <= r.upperBound {
            merged = min(merged.lowerBound, spans[last].offset)..<max(merged.upperBound, spans[last].end)
            last += 1
        }
        spans.replaceSubrange(first..<last, with: [Span(merged)])
    }

    public mutating func insert(_ s: Span) { insert(s.range) }

    public mutating func remove(_ r: Range<UInt64>) {
        guard !r.isEmpty else { return }
        let first = index(after: r.lowerBound)
        var last = first, rest: [Span] = []
        while last < spans.count, spans[last].offset < r.upperBound {
            let s = spans[last]
            if s.offset < r.lowerBound { rest.append(Span(s.offset..<r.lowerBound)) }
            if s.end > r.upperBound { rest.append(Span(r.upperBound..<s.end)) }
            last += 1
        }
        spans.replaceSubrange(first..<last, with: rest)
    }

    public func contains(_ r: Range<UInt64>) -> Bool {
        guard !r.isEmpty else { return true }
        let i = index(after: r.lowerBound)
        return i < spans.count && spans[i].offset <= r.lowerBound && spans[i].end >= r.upperBound
    }

    public func overlaps(_ r: Range<UInt64>) -> Bool {
        let i = index(after: r.lowerBound)
        return !r.isEmpty && i < spans.count && spans[i].offset < r.upperBound
    }

    /// How much of `r` is in it.
    public func total(in r: Range<UInt64>) -> UInt64 {
        gaps(in: r).reduce(r.upperBound - r.lowerBound) { $0 - ($1.upperBound - $1.lowerBound) }
    }

    /// What of `r` isn't in it.
    public func gaps(in r: Range<UInt64>) -> [Range<UInt64>] {
        var out: [Range<UInt64>] = [], at = r.lowerBound
        var i = index(after: r.lowerBound)
        while i < spans.count, spans[i].offset < r.upperBound {
            if spans[i].offset > at { out.append(at..<spans[i].offset) }
            at = max(at, spans[i].end)
            i += 1
        }
        if at < r.upperBound { out.append(at..<r.upperBound) }
        return out
    }

    public func union(_ other: SpanSet) -> SpanSet {
        var u = self
        for s in other.spans { u.insert(s) }
        return u
    }
}

public struct CopyMap: Codable, Equatable, Sendable {
    /// Enough to know the device again. `key` is its serial number, if it has one: that's why the map stays
    /// in the user's own folder and in no report.
    public struct Device: Codable, Equatable, Sendable {
        public var name: String
        public var kind: String
        public var key: String?
        public init(name: String, kind: String, key: String?) { self.name = name; self.kind = kind; self.key = key }
    }
    public enum Comparison: Sendable { case same, different, unsure }

    public private(set) var schemaVersion = 1
    public var device: Device
    public var size: UInt64
    /// How far the first pass, front to back, has come.
    public var frontier: UInt64 = 0
    public var done = SpanSet()
    /// Failed once. They are tried again, in small pieces, when everything else is done.
    public var failed = SpanSet()
    /// The device disappeared when these were read. They are tried again only when the user asks for it:
    /// each try can cost another replug.
    public var vanished = SpanSet()
    /// Of those, the ones that did it again while the user had them tried again.
    var retried = SpanSet()
    /// The user stopped while these were being read, which can take minutes. They come last the next time.
    var interrupted = SpanSet()
    /// Given up.
    public var unreadable = SpanSet()
    /// macOS could write to the device between two parts of this copy, so they may not fit together.
    public internal(set) var isMixed = false
    /// Volumes were unmounted for it, and are mounted again whenever the copying ends.
    public internal(set) var comesBack = false

    public init(device: Device, size: UInt64) { self.device = device; self.size = size }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        device = try c.decode(Device.self, forKey: .device)
        size = try c.decode(UInt64.self, forKey: .size)
        frontier = try c.decode(UInt64.self, forKey: .frontier)
        done = try c.decode(SpanSet.self, forKey: .done)
        failed = try c.decode(SpanSet.self, forKey: .failed)
        vanished = try c.decode(SpanSet.self, forKey: .vanished)
        unreadable = try c.decode(SpanSet.self, forKey: .unreadable)
        // Copies from before these have none.
        isMixed = try c.decodeIfPresent(Bool.self, forKey: .isMixed) ?? false
        comesBack = try c.decodeIfPresent(Bool.self, forKey: .comesBack) ?? false
        retried = try c.decodeIfPresent(SpanSet.self, forKey: .retried) ?? SpanSet()
        interrupted = try c.decodeIfPresent(SpanSet.self, forKey: .interrupted) ?? SpanSet()
    }

    /// Nothing is left to try.
    public var isComplete: Bool { done.union(unreadable).contains(0..<size) }

    // MARK: Dropping out

    /// Nobody has tried these yet.
    func untried(in r: Range<UInt64>) -> [Range<UInt64>] { done.union(failed).union(vanished).union(interrupted).union(unreadable).gaps(in: r) }

    /// Jumped over after a dropout, and there was one at the other end too.
    var between: [Range<UInt64>] {
        untried(in: 0..<size).filter { $0.lowerBound > 0 && vanished.contains($0.lowerBound - 1..<$0.lowerBound) && vanished.contains($0.upperBound..<$0.upperBound + 1) }
    }

    /// More than this between two dropouts can hold a lot that is fine, so it is looked into. In a dead area,
    /// that costs a few replugs at most.
    private var small: UInt64 { max(CopyMap.near, size / 8) }

    /// Of what is between dropouts, what is most likely part of the same bad area. Left alone, like `vanished`.
    var leftAlone: [Range<UInt64>] { between.filter { $0.upperBound - $0.lowerBound <= small } }

    /// Everything was read that can be had without risking another dropout. More takes the user's word.
    public var isSettled: Bool { failed.isEmpty && interrupted.isEmpty && untried(in: 0..<size).count == leftAlone.count }

    /// It dropped out somewhere, and that is all that is missing now.
    public var canTryAgain: Bool { isSettled && left > 0 }

    /// Neither copied nor given up.
    public var left: UInt64 { size - min(size, done.union(unreadable).total) }

    /// Several dropouts with little that could be read between them.
    public struct Dropouts: Equatable, Sendable {
        public var count: Int
        public var from, to: UInt64
        /// "around 91%"
        public func place(of size: UInt64) -> String {
            func percent(_ at: UInt64) -> Int { size == 0 ? 0 : Int(Double(min(at, size)) / Double(size) * 100) }
            let first = percent(from), last = percent(max(from, to == 0 ? 0 : to - 1))
            return first == last ? "around \(first)%" : "between \(first)% and \(last)%"
        }
    }

    /// Two dropouts with less than this between them belong together.
    static let near: UInt64 = 64 << 20

    /// The places where it dropped out, in groups.
    private var groups: [Dropouts] {
        var out: [Dropouts] = []
        for s in vanished.spans {
            for i in s.offset / Copier.chunk...(s.end - 1) / Copier.chunk {
                let at = i * Copier.chunk, end = min(size, at + Copier.chunk)
                if let last = out.last, last.to >= end { continue }
                if let last = out.last, done.total(in: last.to..<at) < CopyMap.near {
                    out[out.count - 1].count += 1
                    out[out.count - 1].to = end
                } else {
                    out.append(Dropouts(count: 1, from: at, to: end))
                }
            }
        }
        return out
    }

    /// The area where it keeps dropping out, if there is one.
    public var dropouts: Dropouts? { groups.filter { $0.count >= 3 }.max { $0.count < $1.count } }

    /// How many dropouts there were lately, seen from `offset`.
    func dropouts(before offset: UInt64) -> Int {
        var earlier = self
        earlier.vanished.remove(offset..<max(offset, size))
        guard let last = earlier.groups.last, last.to <= offset, done.total(in: last.to..<offset) < CopyMap.near else { return 0 }
        return last.count
    }

    /// Contents don't count: a failing stick can give different ones each time.
    public func compare(_ other: Device, size: UInt64) -> Comparison {
        guard size == self.size, other.name == device.name, other.kind == device.kind else { return .different }
        guard let a = device.key, let b = other.key else { return .unsure }
        return a == b ? .same : .different
    }
}
