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
    /// The device disappeared when these were read. They are tried again last of all.
    public var vanished = SpanSet()
    /// Given up.
    public var unreadable = SpanSet()

    public init(device: Device, size: UInt64) { self.device = device; self.size = size }

    /// Nothing is left to try.
    public var isComplete: Bool { done.union(unreadable).contains(0..<size) }

    /// Contents don't count: a failing stick can give different ones each time.
    public func compare(_ other: Device, size: UInt64) -> Comparison {
        guard size == self.size, other.name == device.name, other.kind == device.kind else { return .different }
        guard let a = device.key, let b = other.key else { return .unsure }
        return a == b ? .same : .different
    }
}
