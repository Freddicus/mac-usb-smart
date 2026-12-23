import Foundation

/// Reads a whole device once, to see whether it can be read. It works on anything, and is all there is for
/// flash drives and memory cards. The caller does the reading; this decides what to read next and what to
/// make of it.
public enum ReadCheck {
    public enum Answer: Equatable { case data, unreadable, gone }

    public enum Ending: String, Codable, Sendable {
        case finished, stopped, disconnected
        /// Going on would take hours and wear out a dying device, to learn nothing new.
        case tooManyErrors
    }

    public struct Span: Codable, Equatable, Sendable {
        public var offset, length: UInt64
        public init(offset: UInt64, length: UInt64) { self.offset = offset; self.length = length }
        public var end: UInt64 { offset + length }
    }

    public struct Result: Codable, Equatable, Sendable {
        public var ending = Ending.finished
        public var bytesRead: UInt64 = 0
        public var seconds = 0.0
        /// In order, neighbours joined, and no finer than `piece`.
        public var unreadable: [Span] = []
        public var slow: [Span] = []
        /// Places that failed once and then could be read after all.
        public var retried = 0
        public init() {}
    }

    public struct Progress: Equatable, Sendable {
        public var percent: Int
        /// Unreadable areas so far.
        public var areas: Int
        public init(percent: Int, areas: Int) { self.percent = percent; self.areas = areas }
    }

    static let chunk = 1 << 20, piece = 1 << 16
    static let mostAreas = 100
    /// Seconds spent on reads that failed. macOS can try for minutes before it gives up on one.
    static let mostFailing = 600.0

    public static func run(size: UInt64, read: (_ offset: UInt64, _ length: Int) -> Answer, clock: () -> TimeInterval,
                           cancelled: () -> Bool, progress: (Progress) -> Void) -> Result {
        var r = Result()
        let start = clock()
        var candidates: [(span: Span, seconds: Double)] = []
        var goodSeconds = 0.0, goodReads = 0, failing = 0.0
        /// The chunk before this one was unreadable from end to end.
        var inTheThick = false
        var offset: UInt64 = 0
        /// The unreadable areas that had good data after them.
        var certain: [Span] = []

        func timed(_ at: UInt64, _ length: UInt64) -> (answer: Answer, seconds: Double) {
            let t = clock()
            let a = read(at, Int(length))
            return (a, clock() - t)
        }
        func lost(_ s: Span) {
            if let last = r.unreadable.last, last.end == s.offset { r.unreadable[r.unreadable.count - 1].length += s.length }
            else { r.unreadable.append(s) }
        }
        var tired: Bool { failing >= mostFailing || r.unreadable.count >= mostAreas }

        walk: while offset < size {
            if cancelled() { r.ending = .stopped; break }
            let span = Span(offset: offset, length: min(UInt64(chunk), size - offset))
            let (answer, seconds) = timed(span.offset, span.length)
            switch answer {
            case .gone:
                r.ending = .disconnected
                break walk
            case .data:
                certain = r.unreadable
                r.bytesRead += span.length
                goodSeconds += seconds
                goodReads += 1
                inTheThick = false
                if seconds >= 1 { candidates.append((span, seconds)) }
            case .unreadable where inTheThick:
                failing += seconds
                lost(span)
            case .unreadable:
                failing += seconds
                // Which part of it?
                var bad: UInt64 = 0, at = span.offset
                while at < span.end {
                    if cancelled() { r.ending = .stopped; break walk }
                    let part = Span(offset: at, length: min(UInt64(piece), span.end - at))
                    at = part.end
                    if tired { bad += part.length; lost(part); continue }
                    let (answer, seconds) = timed(part.offset, part.length)
                    switch answer {
                    case .data: r.bytesRead += part.length; certain = r.unreadable
                    case .unreadable: failing += seconds; bad += part.length; lost(part)
                    case .gone: r.ending = .disconnected; break walk
                    }
                }
                if bad == 0 { r.retried += 1 }
                inTheThick = bad == span.length
            }
            offset = span.end
            progress(Progress(percent: Int(Double(offset) / Double(size) * 100), areas: r.unreadable.count))
            if tired && offset < size { r.ending = .tooManyErrors; break }
        }
        // macOS fails a read or two before it takes away a disk that was pulled out. Those say nothing about it.
        if r.ending == .disconnected { r.unreadable = certain }
        r.seconds = clock() - start
        // Slow for this device, not just a slow device.
        let usual = goodReads > 0 ? goodSeconds / Double(goodReads) : 0
        for c in candidates where c.seconds >= usual * 10 {
            if let last = r.slow.last, last.end == c.span.offset { r.slow[r.slow.count - 1].length += c.span.length }
            else { r.slow.append(c.span) }
        }
        return r
    }
}

/// What a read check found, and of what.
public struct ReadCheckReport: Codable, Equatable, Sendable {
    public struct Device: Codable, Equatable, Sendable {
        public var kind: DeviceKind
        public var name: String
        /// "disk36". Only good while it stays plugged in.
        public var disk: String
        public var capacityBytes: UInt64
        public init(kind: DeviceKind, name: String, disk: String, capacityBytes: UInt64) {
            self.kind = kind
            self.name = name
            self.disk = disk
            self.capacityBytes = capacityBytes
        }
    }
    public enum Outcome: String, Codable, Sendable { case passed, errors, incomplete }

    public private(set) var schemaVersion = 1
    public var device: Device
    public var outcome: Outcome
    public var result: ReadCheck.Result

    public init(device: Device, result: ReadCheck.Result) {
        self.device = device
        self.result = result
        outcome = !result.unreadable.isEmpty ? .errors : result.ending == .finished ? .passed : .incomplete
    }

    public init(json: Data) throws { self = try JSONDecoder().decode(ReadCheckReport.self, from: json) }

    public func renderJSON() -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The same meaning as after `read`: 4 is bad news, 5 is no answer.
    public var exitCode: Int32 {
        switch outcome {
        case .passed: return 0
        case .errors: return 4
        case .incomplete: return 5
        }
    }

    public var unreadableBytes: UInt64 { result.unreadable.reduce(0) { $0 + $1.length } }
    public var bytesPerSecond: Double? { result.seconds >= 1 ? Double(result.bytesRead) / result.seconds : nil }

    /// Why it isn't about the whole device; nil if it is.
    public var cutShort: String? {
        switch result.ending {
        case .finished: return nil
        case .stopped: return "It was stopped before the end."
        case .disconnected: return "The device was disconnected before the end. If nobody unplugged it, that is a bad sign: copy what you need off it."
        case .tooManyErrors: return "It ended early, because there were too many errors to go on."
        }
    }

    /// Only writing to all of it would tell, and macsmart never writes.
    public var capacityCaveat: String? {
        guard outcome == .passed, device.kind != .drive else { return nil }
        return "A fake that claims more room than it has can pass too. Its missing part may just read as empty, and macsmart can’t tell."
    }

    /// "5 min 20 s"
    public static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min \(s % 60) s" }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }

    public func render() -> String {
        var lines = ["\(device.name)  \(Fmt.bytes(device.capacityBytes)) \(device.kind.noun)  (\(device.disk))", ""]
        func row(_ label: String, _ value: String) { lines.append(label.padding(toLength: 20, withPad: " ", startingAt: 0) + value) }
        let areas = result.unreadable.count
        switch outcome {
        case .passed: row("Read check:", "PASSED, all of it could be read")
        case .errors: row("Read check:", "ERRORS, \(areas) area\(areas == 1 ? "" : "s") can't be read (up to \(Fmt.bytes(unreadableBytes)))")
        case .incomplete: row("Read check:", "NOT FINISHED")
        }
        let speed = bytesPerSecond.map { ", \(Fmt.bytes(UInt64($0)))/s on average" } ?? ""
        row("Read:", "\(Fmt.bytes(result.bytesRead)) in \(ReadCheckReport.duration(result.seconds))\(speed)")
        if !result.slow.isEmpty { row("Slow spots:", ReadCheckReport.places(result.slow)) }
        if areas > 0 { row("Unreadable:", ReadCheckReport.places(result.unreadable)) }
        lines.append("")
        if let cutShort { lines.append("  [note] " + cutShort + (outcome == .incomplete ? " What it did read was fine." : "")) }
        if outcome == .errors {
            lines.append("  [warning] Copy what you need off this \(device.kind.noun) now, and stop using it. Files in the unreadable areas may be damaged.")
        }
        if result.retried > 0 {
            lines.append("  [note] \(result.retried) place\(result.retried == 1 ? "" : "s") could only be read at the second try. Run the check again to see if that grows.")
        }
        if !result.slow.isEmpty {
            lines.append("  [note] Slow spots can be early signs of wear, or just the \(device.kind.noun) or the Mac being busy.")
        }
        if let capacityCaveat { lines.append("  [note] " + capacityCaveat.replacingOccurrences(of: "’", with: "'")) }
        if outcome != .errors {
            lines.append("  [note] " + (device.kind.noHealthData.map { $0 + " This one can fail without warning, even after a pass. " }
                ?? "This only shows that it can be read. ") + "Keep a copy of anything that matters.")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func places(_ spans: [ReadCheck.Span]) -> String {
        let shown = spans.prefix(5).map { "at \(Fmt.bytes($0.offset))" }.joined(separator: ", ")
        return spans.count > 5 ? shown + " and \(spans.count - 5) more" : shown
    }
}
