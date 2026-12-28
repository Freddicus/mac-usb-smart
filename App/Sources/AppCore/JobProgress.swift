import Foundation

/// Where a job is, from the command's progress lines.
public struct JobProgress: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        case starting
        case unmounting(String)
        case reading
        /// nil until the drive reports how far it is.
        case testing(percentDone: Int?)
        /// `macsmart check` reads it from end to end.
        case checking(percentDone: Int)
        case stopping
        case remounting(String)
    }
    public let operation: HelperRequest.Operation
    public private(set) var step = Step.starting
    /// How much of a self-test the drive reported last. It stays when the test ends, because the command's
    /// messages don't say whether it got to the end or was stopped.
    public private(set) var percentTested: Int?
    /// The drive's own estimate for the self-test.
    public private(set) var estimatedMinutes: Int?
    /// What the command said about volumes that stayed away.
    public private(set) var notBack: [String] = []
    /// What a check couldn't read so far.
    public private(set) var unreadableAreas = 0

    public init(operation: HelperRequest.Operation) { self.operation = operation }

    public mutating func take(_ line: String) {
        if let name = JobProgress.between("Unmounting ", " (/", in: line) {
            step = .unmounting(name)
        } else if line.hasPrefix("Holding the set's other drive") {
            step = .reading
        } else if line.hasPrefix("Starting the drive's ") {
            step = .testing(percentDone: nil)
            estimatedMinutes = JobProgress.between("It estimates ", " minute", in: line).flatMap { Int($0) }
        } else if line.hasSuffix("% left"), let left = Int(line.dropLast(6).trimmingCharacters(in: .whitespaces)),
                  (0...100).contains(left) {
            step = .testing(percentDone: 100 - left)
            percentTested = 100 - left
        } else if line.hasPrefix("Reading all of ") {
            step = .checking(percentDone: 0)
        } else if line.hasSuffix("% read"), let done = Int(line.dropLast(6).trimmingCharacters(in: .whitespaces)), (0...100).contains(done) {
            step = .checking(percentDone: done)
        } else if line.contains(" unreadable area"), let n = line.split(separator: " ").first.flatMap({ Int($0) }) {
            unreadableAreas = n
        } else if line.hasPrefix("Stopping the self-test") {
            step = .stopping
        } else if let names = JobProgress.between("Waiting for ", " to come back", in: line) {
            step = .remounting(names)
        } else if line.contains(" did not come back. ") {
            notBack.append(line.trimmingCharacters(in: .whitespaces))
        }
    }

    private static func between(_ start: String, _ end: String, in s: String) -> String? {
        guard let a = s.range(of: start), let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return nil }
        return String(s[a.upperBound..<b.lowerBound])
    }
}
