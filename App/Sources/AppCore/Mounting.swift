// Volumes that aren't mounted although macOS knows their file system, and what its answer means when it
// was asked to mount them. It never says why it refused, so nothing here claims to know.

import Foundation
import MacSmartDevices

public struct WaitingVolume: Equatable, Sendable {
    /// "disk4s1"
    public let disk: String
    /// macOS's name for the file system, like "exfat".
    public let kind: String
    public let name: String?
    /// Also when it is unlocked.
    public let isEncrypted: Bool
    public let uuid: String?

    public init(disk: String, kind: String, name: String?, isEncrypted: Bool = false, uuid: String? = nil) {
        self.disk = disk
        self.kind = kind
        self.name = name.flatMap { $0.isEmpty ? nil : $0 }
        self.isEncrypted = isEncrypted
        self.uuid = uuid
    }

    public var format: String {
        ["exfat": "exFAT", "msdos": "FAT", "apfs": "APFS", "hfs": "Mac OS Extended", "ntfs": "NTFS"][kind] ?? kind
    }
}

extension DiskInfo {
    /// Partitions for starting a computer or repairing its system. macOS could mount them, but leaves them alone too.
    private static let machinery: Set<String> = [
        "EFI", "0xEF", "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",
        "Apple_Boot", "426F6F74-0000-11AA-AA11-00306543ECAC",
        "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC",                      // Windows' recovery
    ]
    private static let linux: Set<String> = [
        "0FC63DAF-8483-4772-8E79-3D69D8477DE4",
        "E6D6D379-F507-44C2-A23C-238F2A3DF928",                      // LVM
        "CA7D7CCB-63ED-4C53-861C-1742536059CC",                      // LUKS
    ]
    var isForPeople: Bool { !isSystemPart && !DiskInfo.machinery.contains(content.uppercased()) && !DiskInfo.machinery.contains(content) }
    var isLinux: Bool { content.hasPrefix("Linux") || DiskInfo.linux.contains(content.uppercased()) }
}

public enum MountText {
    public struct Refusal: Equatable, Sendable {
        public let title, text: String
        /// Then a rescue is what to do next.
        public let mayBeDamaged: Bool
        /// Then a rescue can't open it either.
        public let isLocked: Bool
    }

    private static func list(_ volumes: [WaitingVolume], format: Bool) -> String {
        volumes.map { v in
            let name = v.name.map { "“\($0)”" }
            return format ? name.map { "\($0) (\(v.format))" } ?? "a volume without a name (\(v.format))" : name ?? "A volume without a name"
        }.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    /// Before anybody clicked.
    public static func waiting(_ volumes: [WaitingVolume]) -> String {
        let one = volumes.count == 1
        let what = one && volumes[0].name == nil ? "its file system (\(volumes[0].format))" : list(volumes, format: true)
        let text = "macOS recognizes \(what), but \(one ? "its" : "their") files aren’t available right now."
        guard volumes.contains(where: \.isEncrypted) else { return text }
        return text + (one ? " It’s encrypted, so you may have to unlock it in Disk Utility first." : " Something on it is encrypted, so you may have to unlock that in Disk Utility first.")
    }

    /// After an unmount that macOS refused.
    public static func stillMounted(_ names: [String], statuses: [UInt32], noun: String, lost: [String] = []) -> (title: String, text: String) {
        func list(_ n: [String]) -> String { n.map { "“\($0)”" }.formatted(.list(type: .and).locale(Locale(identifier: "en_US"))) }
        let what = list(names), also = lost.isEmpty ? "" : " macOS also couldn’t mount \(list(lost)) again. It comes back when you plug the \(noun) in again."
        let inUse = statuses.allSatisfy { $0 == 0xF8DA_0002 || $0 == 0xC010 }
        return inUse ? ("\(what) \(names.count == 1 ? "is" : "are") still in use", "Close the files and apps that use it, then try again. Don’t unplug the \(noun) yet." + also)
            : ("macOS couldn’t unmount \(what)", "macOS didn’t say why. Try again in a moment, and don’t unplug the \(noun) yet." + also)
    }

    private enum Reason: Int { case inUse, notAllowed, locked, encrypted, other }

    /// Disk Arbitration's own codes, or an errno with 0xC000 in front. File systems have more of their own.
    private static func reason(_ status: UInt32, _ v: WaitingVolume) -> Reason {
        switch status {
        case 0xF8DA_0002, 0xF8DA_0004, 0xC010: .inUse                         // busy, exclusive access, EBUSY
        case 0xF8DA_0008, 0xF8DA_0009, 0xC001, 0xC00D: .notAllowed            // not permitted, not privileged, EPERM, EACCES
        case 0xC04D where v.isEncrypted: .locked                              // seen for locked APFS on macOS 27
        default: v.isEncrypted ? .encrypted : .other
        }
    }

    /// Of a device that is still connected, so a "not found" is as bad as any. nil if nothing failed. `others`: something else on it did mount.
    public static func refusal(_ failed: [(volume: WaitingVolume, status: UInt32)], noun: String, others: Bool = false) -> Refusal? {
        let reasons = failed.map { reason($0.status, $0.volume) }
        guard let worst = reasons.max(by: { $0.rawValue < $1.rawValue }) else { return nil }
        let still = failed.map(\.volume)
        let why: String
        switch worst {
        case .inUse: why = "Something else is using it. Try again in a moment."
        case .notAllowed: why = "macOS says it isn’t allowed. A setting or another program on this Mac may keep \(noun)s from being mounted."
        case .locked: why = "It’s encrypted. Unlock it in Disk Utility with its password, and macOS mounts it then."
        case .encrypted: why = "It’s encrypted, so it may have to be unlocked in Disk Utility first. If that isn’t it, it may be damaged."
        case .other: why = "macOS didn’t say why. \(others ? "The file system" : "The \(noun)") may be damaged, and the files may still be there."
        }
        return Refusal(title: others ? "macOS couldn’t mount all of it" : "macOS couldn’t mount this \(noun)",
                       text: others ? "\(list(still, format: false)) didn’t come up. \(why)" : why, mayBeDamaged: worst == .other || worst == .encrypted, isLocked: worst == .locked)
    }
}
