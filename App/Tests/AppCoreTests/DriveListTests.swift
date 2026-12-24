import Foundation
import MacSmartDevices
import Testing
@testable import AppCore

func adapter(_ location: Int, raid: Set<String> = [], disks: [DiskInfo]) -> AdapterInfo {
    AdapterInfo(product: "NS-PACS2B25(-C)", vendorID: 0x6655, productID: 0xa578, serial: "S\(location)", locationID: location,
                disks: disks, raidSets: raid)
}
func disk(_ name: String, whole: Bool = false, virtual: Bool = false, size: UInt64 = 0, uuid: String? = nil) -> DiskInfo {
    DiskInfo(bsdName: name, content: "", isWhole: whole, isVirtual: virtual, sizeBytes: size, uuid: uuid)
}
let raidPair = [
    adapter(1, raid: ["SET"], disks: [disk("disk4", whole: true, size: 256), disk("disk4s1", uuid: "EFI-A"), disk("disk4s2", uuid: "PART-A"),
                                      disk("disk6", whole: true, virtual: true, size: 700), disk("disk7s1", virtual: true, uuid: "VOL")]),
    adapter(2, raid: ["SET"], disks: [disk("disk5", whole: true, size: 480), disk("disk5s2", uuid: "PART-B"),
                                      disk("disk6", whole: true, virtual: true, size: 700), disk("disk7s1", virtual: true, uuid: "VOL")]),
]

@Test func drivesOfOneSetAreOneGroup() {
    let groups = DriveList.groups(adapters: raidPair, mounted: ["disk7s1": MountedVolume(name: "Jam Pool", path: "/Volumes/Jam Pool")])
    #expect(groups.count == 1)
    #expect(groups[0].title == "Jam Pool")
    #expect(groups[0].drives.map(\.capacity) == [256, 480])
    #expect(groups[0].drives.allSatisfy { $0.inRAIDSet && $0.volumes == ["Jam Pool"] && $0.partners == 1 })
}

@Test func aDriveIsKnownByItsPartitionsNotItsAdapter() {
    let a = DriveList.groups(adapters: raidPair, mounted: [:]).flatMap(\.drives)
    #expect(a[0].key != nil && a[0].key != a[1].key)
    let moved = DriveList.groups(adapters: [adapter(9, disks: raidPair[0].disks)], mounted: [:]).flatMap(\.drives)
    #expect(moved[0].key == a[0].key)
    // The set's volume is shared by both drives, so it must not identify either.
    #expect(a.allSatisfy { !$0.key!.contains("VOL") })
    // Without partition UUIDs nothing tells two drives in the same adapter apart.
    let blank = DriveList.groups(adapters: [adapter(3, disks: [disk("disk9", whole: true, size: 5)])], mounted: [:])
    #expect(blank[0].drives[0].key == nil)
}

@Test func separateDrivesAreSeparateGroups() {
    let two = [adapter(1, disks: [disk("disk4", whole: true), disk("disk4s1", uuid: "A")]),
               adapter(2, disks: [disk("disk5", whole: true), disk("disk5s1", uuid: "B")])]
    let groups = DriveList.groups(adapters: two, mounted: ["disk4s1": MountedVolume(name: "Photos", path: "/Volumes/Photos")])
    #expect(groups.map(\.title) == ["Photos", "Not mounted"])
}

@Test func adaptersWithoutADriveAreLeftOut() {
    #expect(DriveList.groups(adapters: [adapter(1, disks: [])], mounted: [:]).isEmpty)
}

@Test func aDockWithTwoDrivesSaysSo() {
    let dock = adapter(1, disks: [disk("disk4", whole: true), disk("disk5", whole: true)])
    #expect(DriveList.groups(adapters: [dock], mounted: [:])[0].drives[0].drivesInAdapter == 2)
}

@Test func aCopyOnABiggerDriveIsAnotherDrive() {
    // dd and hardware cloners copy the partition UUIDs too.
    func one(_ size: UInt64) -> String? {
        DriveList.groups(adapters: [adapter(1, disks: [disk("disk4", whole: true, size: size), disk("disk4s1", uuid: "A")])], mounted: [:])[0].drives[0].key
    }
    #expect(one(256) != one(480))
}

@Test func aVolumeKeepsItsOwnPath() {
    // Another disk may have a volume of the same name.
    let a = adapter(1, disks: [disk("disk4", whole: true), disk("disk4s1", uuid: "A")])
    let mounted = ["disk4s1": MountedVolume(name: "Backup", path: "/Volumes/Backup 1"), "disk3s1": MountedVolume(name: "Backup", path: "/Volumes/Backup")]
    #expect(DriveList.groups(adapters: [a], mounted: mounted)[0].drives[0].mounts.map(\.path) == ["/Volumes/Backup 1"])
}

@Test func aLeftoverRAIDPartitionCountsAsRAID() {
    // The command refuses such a drive unless told otherwise, even with no live set.
    let slice = DiskInfo(bsdName: "disk4s2", content: "Apple_RAID", isWhole: false, isVirtual: false)
    #expect(DriveList.groups(adapters: [adapter(1, disks: [disk("disk4", whole: true), slice])], mounted: [:])[0].drives[0].inRAIDSet)
}

@Test func aDriveWithAnMBRIsKnownByItsVolumes() {
    // macOS gives MBR partitions no UUID, but the file systems in them have one.
    let a = adapter(1, disks: [disk("disk4", whole: true, size: 9), disk("disk4s1")])
    func key(_ v: MountedVolume) -> String? { DriveList.groups(adapters: [a], mounted: ["disk4s1": v])[0].drives[0].key }
    #expect(key(MountedVolume(name: "Stick", path: "/Volumes/Stick", uuid: "V")) == "V@9")
    #expect(key(MountedVolume(name: "Stick", path: "/Volumes/Stick")) == nil)
}

@Test func aPlaceOnADiskIsFoundWhateverThePathLooksLike() {
    let own = diskHolding(path: NSTemporaryDirectory())
    #expect(own?.hasPrefix("disk") == true)
    for p in ["not/there/yet", "missing/../a.img", "missing/../../..//x/../.."] { #expect(diskHolding(path: NSTemporaryDirectory() + p)?.hasPrefix("disk") == true) }
    #expect(diskHolding(path: "/dev") == nil)
}

@Test func aVolumeBelongsToItsOwnSlot() {
    func disk(_ n: String, _ unit: Int, virtual: Bool = false) -> DiskInfo { DiskInfo(bsdName: n, content: "", isWhole: false, isVirtual: virtual, unit: unit) }
    let one = disk("disk4", 0), two = disk("disk40", 1)
    let dock = AdapterInfo(product: "Dock", vendorID: 1, productID: 1, serial: "", locationID: 1, disks: [one, disk("disk4s1", 0), disk("disk5s1", 0, virtual: true), two, disk("disk6s1", 1, virtual: true)])
    #expect(["disk4", "disk4s1", "disk5s1"].allSatisfy { dock.has(volume: $0, on: one) && !dock.has(volume: $0, on: two) })
    #expect(["disk40", "disk40s2", "disk6s1"].allSatisfy { dock.has(volume: $0, on: two) && !dock.has(volume: $0, on: one) })
}
