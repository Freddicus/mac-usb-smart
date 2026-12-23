// What the app and its root helper say to each other. The helper only ever starts the bundled
// `macsmart` command, with arguments built here from a request that can't hold anything else.

import Foundation

public enum HelperNames {
    /// The launchd label, the Mach service, and the name of the property list in the app.
    public static let service = "com.freddicusgames.macsmart.helper"
    public static let propertyList = service + ".plist"
    public static let appIdentifier = "com.freddicusgames.macsmart.app"
    public static let commandIdentifier = "com.freddicusgames.macsmart"

    /// A code requirement for one of our programs: a Developer ID signature (the two certificate
    /// extensions say so) from the same team as the caller.
    public static func requirement(identifier: String, team: String) -> String {
        "anchor apple generic and identifier \"\(identifier)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]"
            + " and certificate leaf[subject.OU] = \"\(team)\""
    }
}

@objc public protocol HelperService {
    /// Runs one job. Only one runs at a time.
    func run(_ request: Data, reply: @escaping (Data) -> Void)
    /// Stops the running job, as Ctrl-C would. Its `run` still replies, once everything is back in place.
    func stop()
    func version(reply: @escaping (String) -> Void)
}

/// The app's end: gets the command's progress lines while a job runs.
@objc public protocol HelperListener {
    func progress(_ line: String)
}

public struct HelperRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case read, shortTest, extendedTest }
    public var operation: Operation
    /// The adapter's USB location, from `massStorageAdapters()`.
    public var location: UInt32
    /// The user agreed to take the drive's AppleRAID set offline for this.
    public var includeRAIDSet: Bool

    public init(operation: Operation, location: UInt32, includeRAIDSet: Bool) {
        self.operation = operation
        self.location = location
        self.includeRAIDSet = includeRAIDSet
    }

    struct TooLong: Error {}

    public init(decoding message: Data) throws {
        guard message.count <= 1024 else { throw TooLong() }
        self = try JSONDecoder().decode(HelperRequest.self, from: message)
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// `--no-drivedb`: root has no business parsing a file that users can edit. The app adds the names.
    public func arguments(dumpDirectory: String) -> [String] {
        var a = [operation == .read ? "read" : "selftest", "--location", String(format: "0x%08x", location),
                 "--json", "--no-drivedb", "--dump", dumpDirectory]
        if operation == .extendedTest { a.append("--extended") }
        if includeRAIDSet { a.append("--allow-raid-member") }
        return a
    }
}

public struct HelperReply: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        /// `denied`: macOS's privacy protection said no. Nothing was touched.
        case report, stopped, failed, denied
        /// `macsmart`'s exit codes: 0, 3, 4 and 5 are verdicts, 77 is a denial, 130 is Ctrl-C.
        public init(exitCode: Int32) {
            switch exitCode {
            case 0, 3, 4, 5: self = .report
            case 77: self = .denied
            case 130: self = .stopped
            default: self = .failed
            }
        }
    }
    public var outcome: Outcome
    /// The command's JSON report.
    public var report: Data?
    /// The raw pages it saved, by file name.
    public var pages: [String: Data]
    public var message: String?

    public init(outcome: Outcome, report: Data? = nil, pages: [String: Data] = [:], message: String? = nil) {
        self.outcome = outcome
        self.report = report
        self.pages = pages
        self.message = message
    }

    public init(decoding message: Data) throws { self = try JSONDecoder().decode(HelperReply.self, from: message) }
    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// The command's own words for what went wrong: the last line that starts with its name.
    public static func errorMessage(in log: String) -> String? {
        let prefix = "macsmart: "
        return log.split(separator: "\n").last { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }
}
