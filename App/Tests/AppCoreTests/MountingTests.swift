import MacSmartDevices
import Testing
@testable import AppCore

// What macOS could mount, and what its answers mean.

private let efi = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
private func part(_ n: Int, _ content: String = "", isSystemPart: Bool = false) -> DiskInfo {
    DiskInfo(bsdName: "disk4s\(n)", content: content, isWhole: false, isVirtual: false, isSystemPart: isSystemPart)
}
private func stick(_ parts: [DiskInfo], mounted: [String] = [], waiting: [WaitingVolume]) -> DriveInfo {
    let a = AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: 1,
                        disks: [DiskInfo(bsdName: "disk4", content: "GUID_partition_scheme", isWhole: true, isVirtual: false, sizeBytes: 64)] + parts, kind: .flashDrive)
    return DriveList.groups(adapters: [a], mounted: Dictionary(uniqueKeysWithValues: mounted.map { ($0, MountedVolume(name: $0, path: "/Volumes/" + $0)) }),
                            waiting: Dictionary(uniqueKeysWithValues: waiting.map { ($0.disk, $0) }))[0].drives[0]
}
private func volume(_ disk: String, _ kind: String = "exfat", name: String? = nil, isEncrypted: Bool = false) -> WaitingVolume {
    WaitingVolume(disk: disk, kind: kind, name: name, isEncrypted: isEncrypted)
}

@Test func whatMacOSCouldMountIsListed() {
    let two = [volume("disk4s1", name: "A"), volume("disk4s2", "apfs")]
    #expect(stick([part(1), part(2)], waiting: two).waiting == two)
    // Without a partition table the whole disk is the volume.
    #expect(stick([], waiting: [volume("disk4")]).waiting == [volume("disk4")])
    // Another device's volume is none of its business.
    #expect(stick([part(1)], waiting: [volume("disk40s1")]).waiting.isEmpty)
}

@Test func whatNobodyWantsMountedIsNotOffered() {
    for content in [efi, "EFI", "0xEF", "Apple_Boot", "426F6F74-0000-11AA-AA11-00306543ECAC", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"] {
        #expect(stick([part(1, content), part(2)], waiting: [volume("disk4s1", "msdos", name: "EFI")]).waiting.isEmpty, "\(content)")
    }
    // macOS's own helpers on a disk that it can start from, like Preboot.
    #expect(stick([part(1, isSystemPart: true)], waiting: [volume("disk4s1", "apfs", name: "Preboot")]).waiting.isEmpty)
}

@Test func aMountedVolumeDoesNotWait() {
    #expect(stick([part(1), part(2)], mounted: ["disk4s1"], waiting: [volume("disk4s1"), volume("disk4s2")]).waiting.map(\.disk) == ["disk4s2"])
}

@Test func aLinuxPartitionIsNamed() {
    for content in ["0FC63DAF-8483-4772-8E79-3D69D8477DE4", "E6D6D379-F507-44C2-A23C-238F2A3DF928", "Linux", "Linux_LVM"] {
        #expect(stick([part(1, content)], waiting: []).partitionFormat == "Linux", "\(content)")
    }
    #expect(stick([part(1, "Windows_NTFS")], waiting: []).partitionFormat == nil)
    #expect(stick([], waiting: []).partitionFormat == nil)
}

@Test func formatsHaveTheirUsualNames() {
    #expect(["exfat", "msdos", "apfs", "hfs", "ntfs", "zfs"].map { volume("d", $0).format } == ["exFAT", "FAT", "APFS", "Mac OS Extended", "NTFS", "zfs"])
}

@Test func whatIsThereIsSaidPlainly() {
    #expect(MountText.waiting([volume("a", name: "TRIP")]) == "macOS recognizes “TRIP” (exFAT), but its files aren’t available right now.")
    #expect(MountText.waiting([volume("a")]) == "macOS recognizes its file system (exFAT), but its files aren’t available right now.")
    #expect(MountText.waiting([volume("a", name: "TRIP"), volume("b", "apfs", name: "Work")])
        == "macOS recognizes “TRIP” (exFAT) and “Work” (APFS), but their files aren’t available right now.")
    #expect(MountText.waiting([volume("a", "apfs", name: "Work", isEncrypted: true)]).hasSuffix("It’s encrypted, so you may have to unlock it in Disk Utility first."))
}

@Test func everyAnswerHasItsText() {
    func text(_ status: UInt32, isEncrypted: Bool = false) -> MountText.Refusal? {
        MountText.refusal([(volume("disk4s1", name: "TRIP", isEncrypted: isEncrypted), status)], noun: "flash drive")
    }
    for status: UInt32 in [0xD001, 0xC005, 0xF8DA_0001, 0x1234_5678] {
        let r = text(status)
        #expect(r?.title == "macOS couldn’t mount this flash drive")
        #expect(r?.text.contains("The flash drive may be damaged") == true && r?.mayBeDamaged == true, "\(status)")
    }
    // It is encrypted, but was unlocked already, or this macOS has another code for it.
    let either = text(0xD001, isEncrypted: true)
    #expect(either?.text.contains("may have to be unlocked in Disk Utility") == true && either?.mayBeDamaged == true && either?.isLocked == false)
    let locked = text(0xC04D, isEncrypted: true)
    #expect(locked?.text.contains("Unlock it in Disk Utility") == true && locked?.mayBeDamaged == false && locked?.isLocked == true)
    for status: UInt32 in [0xF8DA_0008, 0xF8DA_0009, 0xC001, 0xC00D] {
        #expect(text(status)?.text.contains("isn’t allowed") == true && text(status)?.mayBeDamaged == false, "\(status)")
    }
    for status: UInt32 in [0xF8DA_0002, 0xF8DA_0004, 0xC010] {
        #expect(text(status)?.text.contains("is using it") == true && text(status)?.mayBeDamaged == false, "\(status)")
    }
    // "Not found", from a device that is still connected: whoever asks has looked.
    for status: UInt32 in [0xF8DA_0006, 0xC006, 0xC013] { #expect(text(status)?.mayBeDamaged == true, "\(status)") }
    #expect(MountText.refusal([], noun: "flash drive") == nil)
}

@Test func theWorstOfSeveralAnswersCounts() {
    let a = volume("a", name: "TRIP"), b = volume("b", name: "Work")
    let r = MountText.refusal([(a, 0xF8DA_0002), (b, 0xD001)], noun: "drive")
    #expect(r?.mayBeDamaged == true && r?.isLocked == false)
    #expect(MountText.refusal([(a, 0xF8DA_0008), (b, 0xF8DA_0002)], noun: "drive")?.mayBeDamaged == false)
    // The rest of the device came up, so it's about these volumes only.
    let some = MountText.refusal([(a, 0xD001), (b, 0xD001)], noun: "drive", others: true)
    #expect(some?.title == "macOS couldn’t mount all of it")
    #expect(some?.text.hasPrefix("“TRIP” and “Work” didn’t come up.") == true)
}

@Test func aDockOffersOnlyWhatIsOnItsFirstDrive() {
    // The rescue, the check and the copies are about that one too.
    func whole(_ n: Int, _ unit: Int) -> DiskInfo { DiskInfo(bsdName: "disk\(n)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, unit: unit) }
    func part(_ n: Int, _ unit: Int, _ content: String = "") -> DiskInfo { DiskInfo(bsdName: "disk\(n)s1", content: content, isWhole: false, isVirtual: false, unit: unit) }
    let dock = AdapterInfo(product: "Dock", vendorID: 1, productID: 2, serial: "", locationID: 1, disks: [whole(4, 0), part(4, 0), whole(5, 1), part(5, 1, "Linux")])
    func drive(_ disks: String...) -> DriveInfo {
        DriveList.groups(adapters: [dock], mounted: [:], waiting: Dictionary(uniqueKeysWithValues: disks.map { ($0, volume($0)) }))[0].drives[0]
    }
    #expect(drive("disk5s1").waiting.isEmpty && drive().partitionFormat == nil)
    #expect(drive("disk4s1", "disk5s1").waiting.map(\.disk) == ["disk4s1"])
}

@Test func aDeviceWithoutPartitionUUIDsIsKnownBeforeItIsMounted() {
    let a = AdapterInfo(product: "Stick", vendorID: 1, productID: 2, serial: "", locationID: 1,
                        disks: [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: 64), part(1), part(2)], kind: .flashDrive)
    func key(mounted: [String: MountedVolume], waiting: [String: WaitingVolume]) -> String? { DriveList.groups(adapters: [a], mounted: mounted, waiting: waiting)[0].drives[0].key }
    let up = ["disk4s1": MountedVolume(name: "TRIP", path: "/Volumes/TRIP", uuid: "U")]
    let down = ["disk4s1": WaitingVolume(disk: "disk4s1", kind: "exfat", name: "TRIP", uuid: "U")]
    #expect(key(mounted: up, waiting: [:]) == "U@64" && key(mounted: [:], waiting: down) == "U@64")
    // What it was known by before stays: a volume that isn't mounted doesn't change the key.
    #expect(key(mounted: up, waiting: ["disk4s2": WaitingVolume(disk: "disk4s2", kind: "apfs", name: nil, uuid: "V")]) == "U@64")
}
