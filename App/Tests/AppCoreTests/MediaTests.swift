import Foundation
import MacSmartCore
import MacSmartDevices
import Testing
@testable import AppCore

// Flash drives and memory cards: what they are, and how the read check reaches the window.

let stick = AdapterInfo(product: "Flash Drive FIT", vendorID: 0x090c, productID: 0x1000, serial: "S", locationID: 0x0020_0000,
                        disks: [DiskInfo(bsdName: "disk4", content: "", isWhole: true, isVirtual: false, sizeBytes: 64, isRemovable: true, errors: 2),
                                DiskInfo(bsdName: "disk4s1", content: "", isWhole: false, isVirtual: false, uuid: "U")],
                        kind: .flashDrive, vendor: "Samsung", linkSpeed: 5_000_000_000)
let reader = AdapterInfo(product: "USB3.0 Card Reader", vendorID: 1, productID: 2, serial: "R", locationID: 0x0220_0000,
                         disks: [DiskInfo(bsdName: "disk5", content: "", isWhole: true, isVirtual: false, sizeBytes: 31),
                                 DiskInfo(bsdName: "disk5s1", content: "", isWhole: false, isVirtual: false, uuid: "A"),
                                 DiskInfo(bsdName: "disk15", content: "", isWhole: true, isVirtual: false, sizeBytes: 32, unit: 1),
                                 DiskInfo(bsdName: "disk15s1", content: "", isWhole: false, isVirtual: false, uuid: "B")],
                         kind: .card, vendor: "Realtek")
let slot = AdapterInfo(product: "SD card slot", vendorID: 0, productID: 0, serial: "", locationID: 0,
                       disks: [DiskInfo(bsdName: "disk6", content: "", isWhole: true, isVirtual: false, sizeBytes: 63, isWritable: false)],
                       kind: .builtInCard, card: CardInfo(makerID: 3, product: "ACLCE", type: "SDXC", made: "2016-12", serial: 77, speedClass: 10, locked: true))

private func drives(_ a: [AdapterInfo], _ mounted: [String: MountedVolume] = [:]) -> [DriveInfo] {
    DriveList.groups(adapters: a, mounted: mounted).flatMap(\.drives)
}

@Test func everyCardInAReaderIsAnEntryOfItsOwn() {
    let d = drives([reader], ["disk15s1": MountedVolume(name: "Photos", path: "/Volumes/Photos")])
    #expect(d.map(\.disk) == ["disk5", "disk15"])
    #expect(d.map(\.key) == ["A@31", "B@32"])
    #expect(d.map(\.volumes) == [[], ["Photos"]])
    #expect(Set(d.map(\.id)).count == 2)
    #expect(d.allSatisfy { $0.location == 0x0220_0000 && $0.title == "Card in USB3.0 Card Reader" })
}

@Test func nothingThatIsConnectedSharesAnID() {
    let d = drives([adapter(0x0220_0000, disks: [disk("disk9", whole: true)]), slot, stick, reader])
    #expect(d.count == 5 && Set(d.map(\.id)).count == 5)
    #expect(d[0].id == 0x0220_0000)
}

@Test func aCardIsKnownByItsOwnSerialNumber() {
    let c = drives([slot])[0]
    #expect(c.key == "SD-3-ACLCE-77@63")
    #expect(c.title == "SanDisk SDXC card")
    #expect(c.errors == nil)                             // the slot's count is about every card that was in it
    #expect(drives([stick])[0].errors == 2)
    #expect(drives([stick])[0].title == "Samsung Flash Drive FIT")
}

@Test func aCheckIsPinnedToOneDiskNumber() throws {
    let r = HelperRequest(checkDisk: 36)
    #expect(r.arguments(dumpDirectory: "/x/pages") == ["check", "disk36", "--json"])
    #expect(try HelperRequest(decoding: r.encoded()) == r)
    // A caller controls these bytes.
    func decode(_ s: String) -> HelperRequest? { try? HelperRequest(decoding: Data(s.utf8)) }
    #expect(decode(#"{"operation":"check","location":0,"includeRAIDSet":false}"#) == nil)
    #expect(decode(#"{"operation":"check","location":0,"includeRAIDSet":false,"disk":-1}"#) == nil)
    #expect(decode(#"{"operation":"check","location":0,"includeRAIDSet":false,"disk":"36 --x"}"#) == nil)
}

@Test func askingAStickAnywayTakesAnExtraWord() {
    let r = HelperRequest(operation: .read, location: 1, includeRAIDSet: false, anyway: true)
    #expect(r.arguments(dumpDirectory: "/p") == ["read", "--location", "0x00000001", "--json", "--no-drivedb", "--dump", "/p", "--anyway"])
}

@Test func theChecksLinesBecomeProgress() {
    var p = JobProgress(operation: .check)
    p.take("Reading all of Example (disk4, 64.2 GB). Nothing is written or unmounted. Ctrl-C stops it.")
    #expect(p.step == .checking(percentDone: 0))
    p.take("  12% read")
    #expect(p.step == .checking(percentDone: 12))
    p.take("  3 unreadable areas so far")
    #expect(p.unreadableAreas == 3)
    p.take("  900% read")
    #expect(p.step == .checking(percentDone: 12))
}

private func check(_ change: (inout ReadCheck.Result) -> Void = { _ in }) -> ReadCheckReport {
    var r = ReadCheck.Result()
    r.bytesRead = 64_160_000_000
    r.seconds = 320
    change(&r)
    return ReadCheckReport(device: .init(kind: .flashDrive, name: "Example", disk: "disk4", capacityBytes: 64_160_000_000), result: r)
}

@Test func theWindowNeverCallsAPassHealthy() {
    let t = CheckText(check())
    #expect(t.headline == "All of it could be read")
    #expect(!(t.headline + t.explanation).lowercased().contains("healthy"))
    #expect(t.facts.map(\.value) == ["200 MB/s", "5 min 20 s", "None"])
    #expect(t.notes.contains { $0.hasPrefix("A fake that claims more room") })
    let bad = CheckText(check { $0.unreadable = [.init(offset: 0, length: 65_536)]; $0.ending = .tooManyErrors })
    #expect(bad.headline == "Copy your files off it now")
    #expect(bad.explanation.contains("1 area"))
    #expect(CheckText(check { $0.ending = .disconnected }).headline == "The check didn’t finish")
}

@Test func checksAreKeptPerDevice() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-checks-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = ReportStore(directory: folder)
    try store.save(check(), date: Date(timeIntervalSince1970: 1), driveKey: "K")
    try store.save(check { $0.retried = 1 }, date: Date(timeIntervalSince1970: 2), driveKey: "K")
    #expect(store.checks().map(\.report.result.retried) == [1, 0])
    #expect(store.all().isEmpty)                         // they aren't health reports
    let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("Checks").path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
}

@Test func aCardKeepsItsIDWhenItsNeighbourLeaves() {
    let both = drives([reader])
    let one = AdapterInfo(product: reader.product, vendorID: 1, productID: 2, serial: "R", locationID: reader.locationID,
                          disks: reader.disks.filter { $0.bsdName.hasPrefix("disk15") }, kind: .card)
    #expect(drives([one])[0].id == both[1].id)
}

@Test func aDiskNameMustBeTheDriveThatIsRead() {
    func disk(_ name: String, whole: Bool = true, virtual: Bool = false, unit: Int = 0) -> DiskInfo {
        DiskInfo(bsdName: name, content: "", isWhole: whole, isVirtual: virtual, unit: unit)
    }
    func holding(_ d: [DiskInfo], sets: Set<String> = []) -> AdapterInfo {
        AdapterInfo(product: "Dock", vendorID: 1, productID: 2, serial: "", locationID: 1, disks: d, raidSets: sets)
    }
    // In any order.
    let dock = holding([disk("disk5", unit: 1), disk("disk5s1", whole: false, unit: 1), disk("disk4"), disk("disk4s1", whole: false), disk("disk9", virtual: true)])
    #expect(dock.reads("disk4") && dock.reads("disk4s1"))
    #expect(!dock.reads("disk5") && !dock.reads("disk5s1") && !dock.reads("disk9"))
    // The APFS container of the only drive is fine; an AppleRAID volume is on several.
    let single = [disk("disk4"), disk("disk7", virtual: true)]
    #expect(holding(single).reads("disk7"))
    #expect(!holding(single, sets: ["S"]).reads("disk7") && holding(single, sets: ["S"]).reads("disk4"))
}

@Test func aKeyIsStillTheSameDeviceWithAnotherVolumeMounted() {
    #expect(DriveList.sameDevice("A@9", "A+B@9") && DriveList.sameDevice("A@9", "A@9"))
    #expect(!DriveList.sameDevice("A@9", "B@9") && !DriveList.sameDevice("A@9", "A@8"))
    // A card's own key counts only whole: its product name can hold anything.
    #expect(!DriveList.sameDevice("SD-3-X+Y-1@9", "SD-3-X+Y-2@9"))
}

@Test func aMakerThatIsNoNameIsLeftOut() {
    func stick(_ vendor: String, _ product: String, serial: String = "S") -> AdapterInfo {
        AdapterInfo(product: product, vendorID: 1, productID: 2, serial: serial, locationID: 1, disks: [], kind: .flashDrive, vendor: vendor)
    }
    #expect(stick(" USB", " SanDisk 3.2Gen1").name == "SanDisk 3.2Gen1")
    #expect(stick("Generic", "Flash Disk").name == "Flash Disk")
    #expect(stick("Samsung", "Flash Drive FIT").name == "Samsung Flash Drive FIT")
    // Some sticks have a serial number that fills two lines.
    #expect(stick("", "A", serial: String(repeating: "0123456789", count: 12)).shortSerial == "0123456789012345…")
    #expect(stick("", "A", serial: "0123456789012345").shortSerial == "0123456789012345")
}

@Test func aVolumeInAContainerBelongsToTheCardItIsOn() {
    func whole(_ n: Int, _ unit: Int) -> DiskInfo { DiskInfo(bsdName: "disk\(n)", content: "", isWhole: true, isVirtual: false, sizeBytes: 9, unit: unit) }
    let reader = AdapterInfo(product: "Reader", vendorID: 1, productID: 2, serial: "S", locationID: 3, disks: [
        whole(4, 0), whole(5, 1),
        DiskInfo(bsdName: "disk6s1", content: "", isWhole: false, isVirtual: true, unit: 1),
    ], kind: .card)
    let d = drives([reader], ["disk6s1": MountedVolume(name: "V", path: "/Volumes/V")])
    #expect(d.map(\.volumes) == [[], ["V"]])
    // The reader's number says nothing about a card.
    #expect(d.map(\.serial) == [nil, nil] && d.map(\.name) == ["Reader", "Reader"])
}
