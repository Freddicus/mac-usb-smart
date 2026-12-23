// IORegistry helpers: find USB mass-storage adapters, the disks under them,
// and whether any of those disks are mounted or part of an AppleRAID set.

import Foundation
import IOKit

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

    public init(product: String, vendorID: Int, productID: Int, serial: String, locationID: Int,
                disks: [DiskInfo], raidSets: Set<String> = [], raidMembers: Set<String> = []) {
        self.product = product
        self.vendorID = vendorID
        self.productID = productID
        self.serial = serial
        self.locationID = locationID
        self.disks = disks
        self.raidSets = raidSets
        self.raidMembers = raidMembers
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

    public init(bsdName: String, content: String, isWhole: Bool, isVirtual: Bool, sizeBytes: UInt64 = 0, uuid: String? = nil,
                isBackup: Bool = false) {
        self.bsdName = bsdName
        self.content = content
        self.isWhole = isWhole
        self.isVirtual = isVirtual
        self.sizeBytes = sizeBytes
        self.uuid = uuid
        self.isBackup = isBackup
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
        out.append(DiskInfo(bsdName: bsd,
                            content: registryProperty(e, "Content") as? String ?? "",
                            isWhole: registryProperty(e, "Whole") as? Bool ?? false,
                            isVirtual: hasAncestor(e, below: entry) { $0.hasPrefix("AppleRAID") || $0.hasPrefix("AppleAPFS") || $0.hasPrefix("CoreStorage") },
                            sizeBytes: (registryProperty(e, "Size") as? NSNumber)?.uint64Value ?? 0,
                            uuid: registryProperty(e, "UUID") as? String,
                            isBackup: (registryProperty(e, "Role") as? [String])?.contains("Backup") ?? false))
    }
    return out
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
        out.append(AdapterInfo(
            product: registryProperty(dev, "USB Product Name") as? String ?? "?",
            vendorID: registryProperty(dev, "idVendor") as? Int ?? 0,
            productID: registryProperty(dev, "idProduct") as? Int ?? 0,
            serial: registryProperty(dev, "USB Serial Number") as? String ?? "",
            locationID: registryProperty(dev, "locationID") as? Int ?? 0,
            disks: disks(under: dev),
            raidSets: raidSetUUIDs(under: dev),
            raidMembers: raidMemberUUIDs(under: dev)))
    }
    return out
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
