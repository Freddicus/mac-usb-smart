// What the user chose in Settings. The command has no settings: it runs under sudo, where it would find
// root's, not the user's. It has flags for the same choices (--drivedb, --no-drivedb, --dump).

import Foundation
import MacSmartCore
import MacSmartDevices

public final class Preferences: @unchecked Sendable {        // UserDefaults does its own locking
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// nil for the usual place.
    public var reportsFolder: URL? {
        get { defaults.string(forKey: "reportsFolder").map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set { defaults.set(newValue?.path, forKey: "reportsFolder") }
    }

    public var store: ReportStore { reportsFolder.map(ReportStore.init(directory:)) ?? .standard }

    /// The name of our folder inside the one that the user picks: that one can be full of other things.
    static let folderName = "macsmart Reports"
    public static func folder(in chosen: URL) -> URL {
        chosen.lastPathComponent == folderName ? chosen : chosen.appendingPathComponent(folderName, isDirectory: true)
    }

    /// A notification when a check or a self-test is over.
    public var announces: Bool {
        get { defaults.object(forKey: "announces") as? Bool ?? true }
        set { defaults.set(newValue as Any, forKey: "announces") }
    }

    /// Copies of devices that rescues made. They can be anywhere, so their places are kept, not their contents.
    public var copies: [URL] {
        get { (defaults.stringArray(forKey: "copies") ?? []).map { URL(fileURLWithPath: $0) } }
        set { defaults.set(newValue.map(\.path), forKey: "copies") }
    }
    /// Those whose device macOS mounted since, so that it may hold something else by now.
    public var changedCopies: [URL] {
        get { (defaults.stringArray(forKey: "changedCopies") ?? []).map { URL(fileURLWithPath: $0) } }
        set { defaults.set(newValue.map(\.path), forKey: "changedCopies") }
    }

    public var names: DriveDBChoice {
        get {
            switch defaults.string(forKey: "attributeNames") {
            case "off": return .off
            case "file": return defaults.string(forKey: "attributeNamesFile").map(DriveDBChoice.file) ?? .automatic
            default: return .automatic
            }
        }
        set {
            switch newValue {
            case .automatic: defaults.removeObject(forKey: "attributeNames")
            case .off: defaults.set("off", forKey: "attributeNames")
            case .file(let path):
                defaults.set("file", forKey: "attributeNames")
                defaults.set(path, forKey: "attributeNamesFile")
            }
        }
    }
}

extension Preferences {
    /// A chosen file that can't be read is no reason to go without names: the usual database will do.
    /// Settings says what is wrong with the file.
    public func loadNames() -> DriveReport.NameSource {
        (try? DriveDBLoader.load(names)) ?? (try? DriveDBLoader.load(.automatic)) ?? .generic(note: nil)
    }

    /// What Settings says about the choice, and whether something is wrong with it.
    public func describeNames() -> (text: String, isProblem: Bool) {
        do {
            switch try DriveDBLoader.load(names) {
            case .drivedb(let db, let path):
                return ("Using \(path)" + (db.version.map { ", version \($0)" } ?? "") + ".", false)
            case .generic where names == .off:
                return ("Attributes get the names that are the same on most drives.", false)
            case .generic:
                return ("smartmontools isn’t installed, so attributes get the names that are the same on most drives. “brew install smartmontools” adds the rest.", false)
            }
        } catch {
            return ("\(ReportText.sentence("\(error)")) The usual database is used instead.", true)
        }
    }
}
