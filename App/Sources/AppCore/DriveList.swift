// The sidebar's list: one entry per adapter with a drive in it, with the drives of an AppleRAID
// set together, because reading one takes the whole set offline. Flash drives and memory cards are
// in it too, one entry for each card.

import MacSmartCore
import MacSmartDevices

public struct MountedVolume: Equatable, Sendable {
    public let name, path: String
    public let uuid: String?
    /// macOS could mount it again by itself. Not what other software mounted.
    public let canReturn: Bool
    /// Then not even macOS changes it.
    public let isReadOnly: Bool
    public init(name: String, path: String, uuid: String? = nil, canReturn: Bool = true, isReadOnly: Bool = false) {
        self.isReadOnly = isReadOnly
        self.name = name
        self.path = path
        self.uuid = uuid
        self.canReturn = canReturn
    }
}

/// A connected drive. macOS doesn't know its model; only a read tells.
public struct DriveInfo: Equatable, Sendable, Identifiable {
    /// The USB location, for a drive. A reader can hold several cards, and the Mac's own slot has no
    /// location, so those have something in the upper half.
    public let id: UInt64
    /// Only a `.drive` has health data to read.
    public let kind: DeviceKind
    /// "disk36", which changes whenever it's plugged in.
    public let disk: String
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
    /// The BSD names of those.
    public let mountedDisks: Set<String>
    /// macOS can mount all of them again, and would show them: no EFI partition, and nothing that other software mounted.
    public let canReturn: Bool
    /// Those that macOS could mount, but hasn't.
    public let waiting: [WaitingVolume]
    /// "Linux", if the partition table says so.
    public let partitionFormat: String?
    public var volumes: [String] { mounts.map(\.name) }
    /// Nothing on it is mounted in a way that lets macOS write to it. Only then do all parts of a copy fit together.
    public var isAtRest: Bool { mounts.allSatisfy(\.isReadOnly) }
    public let inRAIDSet: Bool
    /// How many other connected drives are in the same set.
    public let partners: Int
    /// More than one for a dock with several bays. Only the first drive is read.
    public let drivesInAdapter: Int
    /// What to call it before its model is known: "Samsung Flash Drive FIT", "Drive in USB 3.0 Dock".
    public let title: String
    /// What the card says about itself, in the Mac's own slot.
    public let card: CardInfo?
    /// Bits per second; 0 if unknown.
    public let linkSpeed: UInt64
    /// Reads and writes that failed since it was plugged in. nil for the Mac's own slot, where macOS
    /// counts for all the cards that were in it.
    public let errors: UInt64?
    /// How a copy of it is known again: its name and, if it has one, its own serial number.
    public let name: String
    public let serial: String?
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
    public static func groups(adapters: [AdapterInfo], mounted: [String: MountedVolume], waiting: [String: WaitingVolume] = [:]) -> [DriveGroup] {
        func up(_ disks: [DiskInfo]) -> Set<String> { Set(disks.map(\.bsdName)).intersection(mounted.keys) }
        func back(_ disks: [DiskInfo]) -> Bool { disks.allSatisfy { d in mounted[d.bsdName].map { $0.canReturn && d.isForPeople } ?? true } }
        func ready(_ disks: [DiskInfo]) -> [WaitingVolume] { disks.filter { $0.isForPeople && mounted[$0.bsdName] == nil }.compactMap { waiting[$0.bsdName] } }
        let present = adapters.filter { a in a.disks.contains { $0.isWhole && !$0.isVirtual } }
        var order: [String] = []
        var members: [String: [DriveInfo]] = [:]
        var slots: UInt64 = 0
        for a in present where a.kind != .drive {
            for whole in a.wholeDisks {
                let several = a.wholeDisks.count > 1
                // What is stacked on a card, like an APFS container, has a number of its own, but the card's slot.
                let parts = a.disks.filter { d in
                    let own = d.isVirtual ? d.unit == whole.unit : d.bsdName == whole.bsdName || d.bsdName.hasPrefix(whole.bsdName + "s")
                    return !several || own
                }
                var mounts: [MountedVolume] = []
                for d in parts { if let v = mounted[d.bsdName], !mounts.contains(v) { mounts.append(v) } }
                let location = UInt32(truncatingIfNeeded: a.locationID)
                let builtIn = a.kind == .builtInCard
                if builtIn { slots += 1 }
                let id: UInt64 = builtIn ? slots << 48 : UInt64(location) | UInt64(whole.unit + 1) << 32
                let name = a.product.trimmingCharacters(in: " ")
                let drive = DriveInfo(
                    id: id, kind: a.kind, disk: whole.bsdName, location: location,
                    key: (a.card?.key).map { $0 + "@\(whole.sizeBytes)" } ?? key(parts, mounted, waiting, size: whole.sizeBytes),
                    adapter: name, usbID: DriveList.hex4(a.vendorID) + ":" + DriveList.hex4(a.productID),
                    capacity: whole.sizeBytes, mounts: mounts, mountedDisks: up(parts), canReturn: back(parts), waiting: ready(parts), partitionFormat: parts.contains(where: \.isLinux) ? "Linux" : nil, inRAIDSet: false, partners: 0, drivesInAdapter: 1,
                    title: a.kind == .card ? "Card in \(name)" : a.name, card: a.card, linkSpeed: a.linkSpeed,
                    errors: builtIn ? nil : whole.errors, name: a.name, serial: a.mediumSerial)
                let group = "disk-\(id)"
                order.append(group)
                members[group] = [drive]
            }
        }
        for a in present where a.kind == .drive {
            let physical = a.disks.filter { !$0.isVirtual }
            let whole = a.wholeDisks                     // the first one is the one that gets read, and rescued
            let first = whole.count < 2 ? a.disks : a.disks.filter { a.has(volume: $0.bsdName, on: whole[0]) }
            var mounts: [MountedVolume] = []
            for d in a.disks { if let v = mounted[d.bsdName], !mounts.contains(v) { mounts.append(v) } }
            let size = whole.first?.sizeBytes ?? 0
            let name = a.product.trimmingCharacters(in: " ")
            let id = a.raidSets.min().map { "set-" + $0 } ?? "location-\(a.locationID)"
            let location = UInt32(truncatingIfNeeded: a.locationID)
            let drive = DriveInfo(
                id: UInt64(location), kind: .drive, disk: whole.first?.bsdName ?? "", location: location,
                key: key(physical, mounted, waiting, size: size),
                adapter: name, usbID: DriveList.hex4(a.vendorID) + ":" + DriveList.hex4(a.productID),
                capacity: size, mounts: mounts, mountedDisks: up(a.disks), canReturn: back(a.disks), waiting: ready(first), partitionFormat: first.contains(where: \.isLinux) ? "Linux" : nil,
                // The same drives that the command refuses without --allow-raid-member.
                inRAIDSet: !a.raidSets.isEmpty || !a.raidMembers.isEmpty || a.disks.contains(where: \.isRAIDSlice),
                partners: present.filter { $0.locationID != a.locationID && !$0.raidSets.isDisjoint(with: a.raidSets) }.count,
                drivesInAdapter: whole.count,
                title: "Drive in \(name)", card: nil, linkSpeed: a.linkSpeed, errors: whole.first?.errors,
                name: a.name, serial: a.mediumSerial)
            if members[id] == nil { order.append(id) }
            members[id, default: []].append(drive)
        }
        // Drives first: they are what macsmart is for.
        order = order.filter { members[$0]!.first?.kind == .drive } + order.filter { members[$0]!.first?.kind != .drive }
        return order.map { id in
            let drives = members[id]!
            var names: [String] = []
            for n in drives.flatMap(\.volumes) where !names.contains(n) { names.append(n) }
            return DriveGroup(id: id, title: names.isEmpty ? "Not mounted" : names.joined(separator: ", "), drives: drives)
        }
    }

    /// Whether two keys can be the same device. On disks without partition UUIDs a key has the volumes that were
    /// mounted at the time, so one in common will do.
    public static func sameDevice(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard !a.hasPrefix("SD-"), !b.hasPrefix("SD-") else { return false }
        func parts(_ k: String) -> (ids: Set<Substring>, size: Substring?) {
            let p = k.split(separator: "@")
            return (Set((p.first ?? "").split(separator: "+")), p.last)
        }
        let x = parts(a), y = parts(b)
        return x.size == y.size && !x.ids.isDisjoint(with: y.ids)
    }

    private static func key(_ physical: [DiskInfo], _ mounted: [String: MountedVolume], _ waiting: [String: WaitingVolume], size: UInt64) -> String? {
        var uuids = physical.filter { !$0.isWhole && !$0.isVirtual }.compactMap(\.uuid).sorted()
        if uuids.isEmpty { uuids = physical.compactMap { mounted[$0.bsdName]?.uuid }.sorted() }
        // With nothing mounted, it's still known by what macOS could mount.
        if uuids.isEmpty { uuids = physical.filter(\.isForPeople).compactMap { waiting[$0.bsdName]?.uuid }.sorted() }
        return uuids.isEmpty ? nil : uuids.joined(separator: "+") + "@\(size)"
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
