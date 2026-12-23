// The sidebar's list: one entry per adapter with a drive in it, with the drives of an AppleRAID
// set together, because reading one takes the whole set offline.

import MacSmartDevices

public struct MountedVolume: Equatable, Sendable {
    public let name, path: String
    public let uuid: String?
    public init(name: String, path: String, uuid: String? = nil) {
        self.name = name
        self.path = path
        self.uuid = uuid
    }
}

/// A connected drive. macOS doesn't know its model; only a read tells.
public struct DriveInfo: Equatable, Sendable, Identifiable {
    public var id: UInt32 { location }
    /// The USB location, which is how the command finds the adapter.
    public let location: UInt32
    /// The drive's partition UUIDs and its size. They stay with the drive when it moves to another
    /// adapter. Partitions in an MBR have no UUIDs, so there it's the mounted volumes'. nil if it has
    /// neither, and then an earlier report can't be matched to it.
    /// A block-by-block copy on a drive of the same size has the same key.
    public let key: String?
    public let adapter, usbID: String
    public let capacity: UInt64
    /// Its mounted volumes, including those of a set it belongs to.
    public let mounts: [MountedVolume]
    public var volumes: [String] { mounts.map(\.name) }
    public let inRAIDSet: Bool
    /// How many other connected drives are in the same set.
    public let partners: Int
    /// More than one for a dock with several bays. Only the first drive is read.
    public let drivesInAdapter: Int
}

public struct DriveGroup: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let drives: [DriveInfo]
    public init(id: String, title: String, drives: [DriveInfo]) {
        self.id = id
        self.title = title
        self.drives = drives
    }
}

public enum DriveList {
    /// `mounted`: volumes by BSD name.
    public static func groups(adapters: [AdapterInfo], mounted: [String: MountedVolume]) -> [DriveGroup] {
        let present = adapters.filter { a in a.disks.contains { $0.isWhole && !$0.isVirtual } }
        var order: [String] = []
        var members: [String: [DriveInfo]] = [:]
        for a in present {
            let physical = a.disks.filter { !$0.isVirtual }
            let whole = physical.filter(\.isWhole)
            var uuids = physical.filter { !$0.isWhole }.compactMap(\.uuid).sorted()
            if uuids.isEmpty { uuids = physical.compactMap { mounted[$0.bsdName]?.uuid }.sorted() }
            var mounts: [MountedVolume] = []
            for d in a.disks { if let v = mounted[d.bsdName], !mounts.contains(v) { mounts.append(v) } }
            let size = whole.first?.sizeBytes ?? 0
            let id = a.raidSets.min().map { "set-" + $0 } ?? "location-\(a.locationID)"
            let drive = DriveInfo(
                location: UInt32(truncatingIfNeeded: a.locationID),
                key: uuids.isEmpty ? nil : uuids.joined(separator: "+") + "@\(size)",
                adapter: a.product.trimmingCharacters(in: " "), usbID: DriveList.hex4(a.vendorID) + ":" + DriveList.hex4(a.productID),
                capacity: size, mounts: mounts,
                // The same drives that the command refuses without --allow-raid-member.
                inRAIDSet: !a.raidSets.isEmpty || !a.raidMembers.isEmpty || a.disks.contains(where: \.isRAIDSlice),
                partners: present.filter { $0.locationID != a.locationID && !$0.raidSets.isDisjoint(with: a.raidSets) }.count,
                drivesInAdapter: whole.count)
            if members[id] == nil { order.append(id) }
            members[id, default: []].append(drive)
        }
        return order.map { id in
            let drives = members[id]!
            var names: [String] = []
            for n in drives.flatMap(\.volumes) where !names.contains(n) { names.append(n) }
            return DriveGroup(id: id, title: names.isEmpty ? "Not mounted" : names.joined(separator: ", "), drives: drives)
        }
    }

    private static func hex4(_ v: Int) -> String {
        let s = String(v, radix: 16)
        return String(repeating: "0", count: max(0, 4 - s.count)) + s
    }
}

private extension String {
    func trimmingCharacters(in c: Character) -> String {
        var s = Substring(self)
        while s.first == c { s = s.dropFirst() }
        while s.last == c { s = s.dropLast() }
        return String(s)
    }
}
