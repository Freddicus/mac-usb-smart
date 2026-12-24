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
    /// Runs a job that hands out a disk's bytes: `socket` becomes the command's input and output, and the
    /// app keeps the other end. Replies when it's over, which is when the app closes its end.
    func serve(_ request: Data, over socket: FileHandle, reply: @escaping (Data) -> Void)
    /// Stops the running job, as Ctrl-C would. Its `run` still replies, once everything is back in place.
    func stop()
    func version(reply: @escaping (String) -> Void)
}

/// The app's end: gets the command's progress lines while a job runs.
@objc public protocol HelperListener {
    func progress(_ line: String)
}

public struct HelperRequest: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case read, shortTest, extendedTest, check, serve }
    public var operation: Operation
    /// The adapter's USB location, from `massStorageAdapters()`.
    public var location: UInt32
    /// The user agreed to take the drive's AppleRAID set offline for this.
    public var includeRAIDSet: Bool
    /// For a check or a rescue, which go by the disk's number: a card in the Mac's own slot has no USB location.
    public private(set) var disk: UInt16?
    /// Ask for health data even if it looks like a flash drive.
    public private(set) var anyway: Bool?

    public init(operation: Operation, location: UInt32, includeRAIDSet: Bool, anyway: Bool = false) {
        self.operation = operation
        self.location = location
        self.includeRAIDSet = includeRAIDSet
        self.anyway = anyway ? true : nil
    }

    public init(checkDisk disk: UInt16) {
        self.init(operation: .check, location: 0, includeRAIDSet: false)
        self.disk = disk
    }

    public init(serveDisk disk: UInt16) {
        self.init(operation: .serve, location: 0, includeRAIDSet: false)
        self.disk = disk
    }

    struct TooLong: Error {}
    struct NoDisk: Error {}

    public init(decoding message: Data) throws {
        guard message.count <= 1024 else { throw TooLong() }
        self = try JSONDecoder().decode(HelperRequest.self, from: message)
        if operation == .check || operation == .serve, disk == nil { throw NoDisk() }
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    /// `--no-drivedb`: root has no business parsing a file that users can edit. The app adds the names.
    public func arguments(dumpDirectory: String) -> [String] {
        // The command itself refuses anything that isn't a USB storage device or a memory card.
        if operation == .check { return ["check", "disk\(disk ?? .max)", "--json"] }
        if operation == .serve { return ["serve", "disk\(disk ?? .max)"] }
        var a = [operation == .read ? "read" : "selftest", "--location", String(format: "0x%08x", location),
                 "--json", "--no-drivedb", "--dump", dumpDirectory]
        if operation == .extendedTest { a.append("--extended") }
        if includeRAIDSet { a.append("--allow-raid-member") }
        if anyway == true { a.append("--anyway") }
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
    /// The command's JSON report; a `ReadCheckReport` after a check.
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
