// IORegistry helpers: find USB mass-storage adapters, the disks under them,
// and whether any of those disks are mounted or part of an AppleRAID set.

import Foundation
import IOKit
import MacSmartCore

public func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

public func registryClass(_ entry: io_registry_entry_t) -> String {
    var name = [CChar](repeating: 0, count: 128)
    IOObjectGetClass(entry, &name)
    return String(cString: name)
}

/// Visit every descendant of `entry` in the IOService plane.
public func forEachDescendant(of entry: io_registry_entry_t, _ body: (io_registry_entry_t) -> Void) {
    var iter: io_iterator_t = 0
    guard IORegistryEntryCreateIterator(entry, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iter) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iter) }
    while case let e = IOIteratorNext(iter), e != 0 {
        body(e)
        IOObjectRelease(e)
    }
}

/// Direct children only (works for services that were never registered for matching).
public func forEachChild(of entry: io_registry_entry_t, _ body: (io_registry_entry_t) -> Void) {
    var iter: io_iterator_t = 0
    guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &iter) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iter) }
    while case let e = IOIteratorNext(iter), e != 0 {
        body(e)
        IOObjectRelease(e)
    }
}

public struct AdapterInfo: Equatable, Sendable {
    public let product: String
    public let vendorID: Int
    public let productID: Int
    public let serial: String
    public let locationID: Int
    public let disks: [DiskInfo]
    /// AppleRAID sets this adapter's drive belongs to (from AppleRAIDMember objects,
    /// which exist even while the set is offline).
    public let raidSets: Set<String>
    /// Member UUIDs of this adapter's drive in those sets.
    public let raidMembers: Set<String>
    public let kind: DeviceKind
    /// The maker's name, if the device gives one.
    public let vendor: String
    /// Bits per second, as negotiated; 0 if unknown.
    public let linkSpeed: UInt64
    /// For a card in the Mac's own slot, which isn't a USB device: the IDs and the location are 0.
    public let card: CardInfo?

    public init(product: String, vendorID: Int, productID: Int, serial: String, locationID: Int,
                disks: [DiskInfo], raidSets: Set<String> = [], raidMembers: Set<String> = [],
                kind: DeviceKind = .drive, vendor: String = "", linkSpeed: UInt64 = 0, card: CardInfo? = nil) {
        self.product = product
        self.vendorID = vendorID
        self.productID = productID
        self.serial = serial
        self.locationID = locationID
        self.disks = disks
        self.raidSets = raidSets
        self.raidMembers = raidMembers
        self.kind = kind
        self.vendor = vendor
        self.linkSpeed = linkSpeed
        self.card = card
    }

    /// The disks themselves, by slot, without partitions and what is stacked on them.
    public var wholeDisks: [DiskInfo] { disks.filter { $0.isWhole && !$0.isVirtual }.sorted { $0.unit < $1.unit } }

    /// Whether `read` would be about the drive that this disk is on. Only the first drive in an adapter can be
    /// asked, and a disk that is stacked on several (AppleRAID) is no single one of them.
    public func reads(_ bsdName: String) -> Bool {
        let whole = wholeDisks
        guard let first = whole.first, first.unit == 0, let named = disks.first(where: { $0.bsdName == bsdName }) else { return false }
        if named.isVirtual { return whole.count == 1 && raidSets.isEmpty }
        return bsdName == first.bsdName || bsdName.hasPrefix(first.bsdName + "s")
    }

    /// Whether a volume, by its BSD name, is on this disk of the device, also in a container stacked on it.
    public func has(volume: String, on disk: DiskInfo) -> Bool {
        volume == disk.bsdName || volume.hasPrefix(disk.bsdName + "s") || disks.contains { $0.bsdName == volume && $0.isVirtual && $0.unit == disk.unit }
    }

    /// For showing. Some flash drives have 120 characters of it; those are easier to name by disk or location.
    public var shortSerial: String { serial.count > 40 ? serial.prefix(16) + "…" : serial }

    /// "Samsung Flash Drive FIT", "SanDisk SDXC card". Some makers put their name in both fields.
    public var name: String {
        if let card { return card.name }
        let p = product.trimmingCharacters(in: .whitespaces), v = vendor.trimmingCharacters(in: .whitespaces)
        // What some put there instead of a name.
        let isNoName = ["", "usb", "generic", "general", "vendor"].contains(v.lowercased())
        return kind != .flashDrive || isNoName || p.lowercased().hasPrefix(v.lowercased()) ? p : v + " " + p
    }
}

public struct DiskInfo: Equatable, Sendable {
    public let bsdName: String
    public let content: String
    public let isWhole: Bool
    /// Stacked on top of the physical drive (an AppleRAID set, an APFS container, ...).
    public let isVirtual: Bool
    public let sizeBytes: UInt64
    /// The partition's own UUID, which stays with the drive when it moves to another adapter.
    public let uuid: String?
    /// A Time Machine volume (APFS). macOS keeps apps out of those unless they have Full Disk Access.
    public let isBackup: Bool
    /// An APFS volume that macOS keeps for itself on a disk that it can start from, like Preboot or Recovery.
    public let isSystemPart: Bool
    /// The device says that its medium can be taken out. Flash drives say it too.
    public let isRemovable: Bool
    public let isWritable: Bool
    /// Reads and writes that failed for good, as counted by macOS since the device was plugged in. For the
    /// Mac's own slot it's since the Mac started, for every card that was in it. Whole disks only.
    public let errors: UInt64
    /// Which slot or bay of the device it is in (the SCSI logical unit number).
    public let unit: Int

    public init(bsdName: String, content: String, isWhole: Bool, isVirtual: Bool, sizeBytes: UInt64 = 0, uuid: String? = nil,
                isBackup: Bool = false, isSystemPart: Bool = false, isRemovable: Bool = false, isWritable: Bool = true, errors: UInt64 = 0, unit: Int = 0) {
        self.bsdName = bsdName
        self.content = content
        self.isWhole = isWhole
        self.isVirtual = isVirtual
        self.sizeBytes = sizeBytes
        self.uuid = uuid
        self.isBackup = isBackup
        self.isSystemPart = isSystemPart
        self.isRemovable = isRemovable
        self.isWritable = isWritable
        self.errors = errors
        self.unit = unit
    }

    /// Partition types macOS uses for AppleRAID members (MBR/APM names and GPT GUIDs,
    /// including the "offline" RAID GUID).
    public static let raidContents: Set<String> = [
        "Apple_RAID", "Apple_Boot_RAID",
        "52414944-0000-11AA-AA11-00306543ECAC",
        "52414944-5F4F-11AA-AA11-00306543ECAC",
    ]
    public var isRAIDSlice: Bool { DiskInfo.raidContents.contains(content) }
}

/// Every BSD disk node (whole disks and slices) anywhere under `entry`. This includes
/// virtual disks stacked on top, like an AppleRAID set and its APFS container.
public func disks(under entry: io_registry_entry_t) -> [DiskInfo] {
    var out: [DiskInfo] = []
    forEachDescendant(of: entry) { e in
        guard let bsd = registryProperty(e, "BSD Name") as? String, bsd.hasPrefix("disk") else { return }
        let roles = registryProperty(e, "Role") as? [String] ?? []
        out.append(DiskInfo(bsdName: bsd,
                            content: registryProperty(e, "Content") as? String ?? "",
                            isWhole: registryProperty(e, "Whole") as? Bool ?? false,
                            isVirtual: hasAncestor(e, below: entry) { $0.hasPrefix("AppleRAID") || $0.hasPrefix("AppleAPFS") || $0.hasPrefix("CoreStorage") },
                            sizeBytes: (registryProperty(e, "Size") as? NSNumber)?.uint64Value ?? 0,
                            uuid: registryProperty(e, "UUID") as? String,
                            isBackup: roles.contains("Backup"),
                            // The others are for people: none, Data, Backup, and System, which is the disk's own name.
                            isSystemPart: !roles.isEmpty && Set(roles).isDisjoint(with: ["Data", "Backup", "System", "User"]),
                            isRemovable: registryProperty(e, "Removable") as? Bool ?? false,
                            isWritable: registryProperty(e, "Writable") as? Bool ?? true,
                            errors: ioErrors(above: e),
                            unit: (IORegistryEntrySearchCFProperty(e, kIOServicePlane, "SCSI Logical Unit Number" as CFString, kCFAllocatorDefault,
                                                                   IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? NSNumber)?.intValue ?? 0))
    }
    return out
}

/// From the statistics that macOS keeps in the driver right above a whole disk; 0 for anything else.
private func ioErrors(above media: io_registry_entry_t) -> UInt64 {
    var parent: io_registry_entry_t = 0
    guard IORegistryEntryGetParentEntry(media, kIOServicePlane, &parent) == KERN_SUCCESS else { return 0 }
    defer { IOObjectRelease(parent) }
    guard let s = registryProperty(parent, "Statistics") as? [String: Any] else { return 0 }
    return ["Errors (Read)", "Errors (Write)"].reduce(0) { $0 + ((s[$1] as? NSNumber)?.uint64Value ?? 0) }
}

public func raidSetUUIDs(under entry: io_registry_entry_t) -> Set<String> {
    var out = Set<String>()
    forEachDescendant(of: entry) { e in
        if registryClass(e) == "AppleRAIDMember", let u = registryProperty(e, "AppleRAID-SetUUID") as? String { out.insert(u) }
    }
    return out
}

public func raidMemberUUIDs(under entry: io_registry_entry_t) -> Set<String> {
    var out = Set<String>()
    forEachDescendant(of: entry) { e in
        if registryClass(e) == "AppleRAIDMember", let u = registryProperty(e, "AppleRAID-MemberUUID") as? String { out.insert(u) }
    }
    return out
}

/// The member UUIDs an AppleRAID set expects ("AppleRAID-Members" on the set object),
/// or nil if the set object can't be found.
public func raidSetMemberList(_ setUUID: String) -> Set<String>? {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleRAIDSet"), &it) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(it) }
    var found: Set<String>? = nil
    while case let e = IOIteratorNext(it), e != 0 {
        if registryProperty(e, "AppleRAID-SetUUID") as? String == setUUID,
           let list = registryProperty(e, "AppleRAID-Members") as? [String] {
            found = Set(list)
        }
        IOObjectRelease(e)
    }
    return found
}

/// True if any registry object under `entry` is part of AppleRAID (e.g. AppleRAIDMember).
/// Independent of partition-type naming, so it still works if Apple changes those.
public func hasAppleRAIDObjects(under entry: io_registry_entry_t) -> Bool {
    var found = false
    forEachDescendant(of: entry) { e in
        if registryClass(e).hasPrefix("AppleRAID") { found = true }
    }
    return found
}

/// Walk up from `e` toward `top`, testing each ancestor's class name.
public func hasAncestor(_ e: io_registry_entry_t, below top: io_registry_entry_t, where match: (String) -> Bool) -> Bool {
    var topID: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(top, &topID)
    var current = e
    IOObjectRetain(current)
    defer { IOObjectRelease(current) }
    for _ in 0..<64 {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return false }
        IOObjectRelease(current)
        current = parent
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(current, &id)
        if id == topID { return false }
        if match(registryClass(current)) { return true }
    }
    return false
}

/// True if this USB device has a mass-storage interface (class 0x08) of its own.
public func isMassStorage(_ device: io_service_t) -> Bool {
    var found = false
    forEachChild(of: device) { child in
        if (registryProperty(child, "bInterfaceClass") as? Int) == 8 { found = true }
    }
    return found
}

/// USB devices that expose a mass-storage interface.
public func massStorageAdapters() -> [AdapterInfo] {
    var out: [AdapterInfo] = []
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS else { return out }
    defer { IOObjectRelease(iter) }
    while case let dev = IOIteratorNext(iter), dev != 0 {
        defer { IOObjectRelease(dev) }
        guard isMassStorage(dev) else { continue }
        let product = registryProperty(dev, "USB Product Name") as? String ?? "?"
        let vendor = registryProperty(dev, "USB Vendor Name") as? String ?? ""
        let found = disks(under: dev)
        let units = logicalUnits(under: dev)
        let media = found.filter { $0.isWhole && !$0.isVirtual }
        let removable: Bool? = media.isEmpty ? nil : media.contains(where: \.isRemovable)
        out.append(AdapterInfo(
            product: product,
            vendorID: registryProperty(dev, "idVendor") as? Int ?? 0,
            productID: registryProperty(dev, "idProduct") as? Int ?? 0,
            serial: registryProperty(dev, "USB Serial Number") as? String ?? "",
            locationID: registryProperty(dev, "locationID") as? Int ?? 0,
            disks: found,
            raidSets: raidSetUUIDs(under: dev),
            raidMembers: raidMemberUUIDs(under: dev),
            kind: DeviceKind.classify(names: [product, vendor] + units.names, removable: removable, uas: units.uas, slots: units.count),
            vendor: vendor,
            linkSpeed: (registryProperty(dev, "UsbLinkSpeed") as? NSNumber)?.uint64Value ?? 0))
    }
    return out
}

/// The SCSI logical units of a USB storage device: a card reader has one for each slot, card or no card.
private func logicalUnits(under dev: io_registry_entry_t) -> (count: Int, names: [String], uas: Bool) {
    var count = 0, names: [String] = [], uas = false
    forEachDescendant(of: dev) { e in
        let kind = registryClass(e)
        if kind.contains("UAS") { uas = true }
        guard kind == "IOBlockStorageServices" else { return }
        count += 1
        let c = registryProperty(e, "Device Characteristics") as? [String: Any]
        names += ["Vendor Name", "Product Name"].compactMap { c?[$0] as? String }
    }
    return (count, names, uas)
}

/// The Mac's own SD slot, if there is a card in it. Older Macs have a USB reader inside instead, which
/// `massStorageAdapters` finds.
public func builtInCards() -> [AdapterInfo] {
    var out: [AdapterInfo] = []
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDevice"), &iter) == KERN_SUCCESS else { return out }
    defer { IOObjectRelease(iter) }
    while case let slot = IOIteratorNext(iter), slot != 0 {
        defer { IOObjectRelease(slot) }
        let how = registryProperty(slot, "Protocol Characteristics") as? [String: Any]
        guard how?["Physical Interconnect"] as? String == "Secure Digital" else { continue }
        let found = disks(under: slot)
        guard found.contains(where: \.isWhole) else { continue }
        func above(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(slot, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        let card = (above("Card Characteristics") as? [String: Any]).map { CardInfo(characteristics: $0, speedMode: above("Speed Mode") as? String) }
        out.append(AdapterInfo(product: "SD card slot", vendorID: 0, productID: 0, serial: "", locationID: 0, disks: found,
                               kind: .builtInCard, card: card ?? CardInfo()))
    }
    return out
}

/// Everything macsmart can do something with, drives first.
public func storageDevices() -> [AdapterInfo] {
    let all = massStorageAdapters()
    return all.filter { $0.kind == .drive } + builtInCards() + all.filter { $0.kind != .drive }
}

/// Whether a disk is still there. After it was pulled out, reads fail like those of a bad one.
public func diskExists(_ bsdName: String) -> Bool {
    let e = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
    guard e != 0 else { return false }
    IOObjectRelease(e)
    return true
}

/// macOS's own number for a disk that is connected now. Unlike `disk4`, it is never given to another one.
public func diskID(_ bsdName: String) -> UInt64? {
    let e = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
    guard e != 0 else { return nil }
    defer { IOObjectRelease(e) }
    var id: UInt64 = 0
    return IORegistryEntryGetRegistryEntryID(e, &id) == KERN_SUCCESS ? id : nil
}

public enum DeviceMatch {
    case none
    case ambiguous(Int)
    case found(io_service_t)   // caller releases
}

/// The IOUSBHostDevice with this USB serial number and/or locationID. Refuses to guess
/// when several devices match (identical cheap bridges often share a serial).
public func findUSBDevice(serial: String?, location: Int?) -> DeviceMatch {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS else { return .none }
    defer { IOObjectRelease(iter) }
    var matches: [io_service_t] = []
    while case let s = IOIteratorNext(iter), s != 0 {
        let serialOK = serial.map { (registryProperty(s, "USB Serial Number") as? String) == $0 } ?? true
        let locationOK = location.map { (registryProperty(s, "locationID") as? Int) == $0 } ?? true
        if serialOK && locationOK { matches.append(s) } else { IOObjectRelease(s) }
    }
    switch matches.count {
    case 0: return .none
    case 1: return .found(matches[0])
    default:
        matches.forEach { IOObjectRelease($0) }
        return .ambiguous(matches.count)
    }
}

/// The disk of the volume that a file or folder is on, or would be on. nil if it's not on a disk, but on a server.
public func diskHolding(path: String) -> String? {
    // As text: a URL never gets past a ".." when it goes up.
    var at = URL(fileURLWithPath: path).path, st = statfs()
    while statfs(at, &st) != 0 {
        let up = (at as NSString).deletingLastPathComponent
        guard up.count < at.count, !up.isEmpty else { return nil }
        at = up
    }
    let from = withUnsafePointer(to: st.f_mntfromname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
    return from.hasPrefix("/dev/") ? String(from.dropFirst(5)) : nil
}

/// BSD names ("disk36", "disk38s1", ...) that currently have a mounted file system.
public func mountedBSDNames() -> Set<String> {
    var mounts: UnsafeMutablePointer<statfs>? = nil
    let n = getmntinfo(&mounts, MNT_NOWAIT)
    guard n > 0, let mounts else { return [] }
    var out = Set<String>()
    for i in 0..<Int(n) {
        let from = withUnsafePointer(to: mounts[i].f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        if from.hasPrefix("/dev/") { out.insert(String(from.dropFirst(5))) }
    }
    return out
}

extension AdapterInfo {
    /// A number that belongs to the medium itself. A card reader's own serial number says nothing about the
    /// card in it, nor an adapter's about its drive, and some makers give every device the same one.
    public var mediumSerial: String? {
        switch kind {
        case .builtInCard: return card?.serial.map { String($0) }
        case .card, .drive: return nil
        case .flashDrive:
            let s = serial.trimmingCharacters(in: .whitespaces)
            let isPlaceholder = s.count < 4 || Set(s).count < 3 || "0123456789ABCDEF0123456789ABCDEF".contains(s.uppercased())
            return isPlaceholder ? nil : s
        }
    }
}
