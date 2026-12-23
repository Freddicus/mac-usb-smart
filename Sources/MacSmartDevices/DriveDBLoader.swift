// Find and load smartmontools' drive database at runtime. Optional: without it the report
// uses generic attribute names and says so. An error only if the user named a file.

import Foundation
import MacSmartCore

public enum DriveDBChoice: Equatable, Sendable {
    case automatic
    case file(String)
    case off
}

public enum DriveDBLoader {
    /// Where smartmontools installs drivedb.h (Homebrew on Apple silicon and Intel, MacPorts).
    static let databasePaths = [
        "/opt/homebrew/share/smartmontools/drivedb.h",
        "/usr/local/share/smartmontools/drivedb.h",
        "/opt/local/share/smartmontools/drivedb.h",
    ]
    /// Local additions, which smartctl also reads first (same format).
    static let additionsPaths = [
        "/opt/homebrew/etc/smart_drivedb.h",
        "/usr/local/etc/smart_drivedb.h",
        "/opt/local/etc/smart_drivedb.h",
    ]

    /// The file the user asked for could not be read.
    public struct Unreadable: Error, CustomStringConvertible {
        public let description: String
    }

    /// `note` gets anything worth telling the user that isn't an error.
    public static func load(_ choice: DriveDBChoice, note: (String) -> Void = { _ in }) throws -> DriveReport.NameSource {
        switch choice {
        case .off:
            return .generic(note: "--no-drivedb")
        case .file(let path):
            // The user asked for this file: failing to read it is an error, not a silent fallback.
            do { return .drivedb(try parse(path), path: path) } catch {
                throw Unreadable(description: "could not read drive database \(path): \(message(error))")
            }
        case .automatic:
            guard let path = databasePaths.first(where: { FileManager.default.isReadableFile(atPath: $0) }) else {
                return .generic(note: "smartmontools' drivedb.h not found; install smartmontools for drive-specific names")
            }
            var db: DriveDB
            do { db = try parse(path) } catch {
                note("note: could not parse \(path) (\(message(error))); using generic attribute names")
                return .generic(note: "could not parse \(path)")
            }
            if let extra = additionsPaths.first(where: { FileManager.default.isReadableFile(atPath: $0) }) {
                if let add = try? parse(extra) { db = db.adding(add) }
                else { note("note: ignoring \(extra): could not parse it") }
            }
            return .drivedb(db, path: path)
        }
    }

    static func message(_ error: Error) -> String {
        if let e = error as? DriveDB.ParseError { return e.description }
        if let e = error as? LoadError { return e.description }
        return (error as NSError).localizedDescription
    }

    /// drivedb.h is about 260 KB; anything far bigger isn't one.
    static let maxSize = 8 << 20

    enum LoadError: Error, CustomStringConvertible {
        case notRegularFile, tooLarge(Int)
        var description: String {
            switch self {
            case .notRegularFile: return "not a regular file"
            case .tooLarge(let n): return "too large (\(n) bytes) to be a drive database"
            }
        }
    }

    static func parse(_ path: String) throws -> DriveDB {
        // Runs as root under sudo, on a file in a user-writable prefix: refuse devices, FIFOs
        // and huge files (a symlink to /dev/zero must not hang us), and read with a cap.
        let url = URL(fileURLWithPath: path)
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard v.isRegularFile == true else { throw LoadError.notRegularFile }
        if let n = v.fileSize, n > maxSize { throw LoadError.tooLarge(n) }
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let data = try h.read(upToCount: maxSize + 1) ?? Data()
        guard data.count <= maxSize else { throw LoadError.tooLarge(data.count) }
        // drivedb.h is ASCII in practice; decode leniently rather than refuse on a stray byte.
        return try DriveDB.parse(String(decoding: data, as: UTF8.self))
    }
}
