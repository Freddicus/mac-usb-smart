import Testing
@testable import MacSmartCore

// A stick or card has no health data, and saying so of a real drive would be the worse mistake.

private func kind(_ names: String..., removable: Bool = true, uas: Bool = false, slots: Int = 1) -> DeviceKind {
    DeviceKind.classify(names: names, removable: removable, uas: uas, slots: slots)
}

@Test func aFixedDiskIsADriveWhateverItsName() {
    #expect(kind("NS-PACS2B25(-C)", removable: false, uas: true) == .drive)
    #expect(kind("Flash Drive FIT", removable: false) == .drive)       // some fast sticks are SSDs, with SMART
    #expect(kind("Dual SATA dock", removable: false, slots: 2) == .drive)
}

@Test func whatSpeaksUASIsMoreThanAStick() {
    #expect(kind("Portable", removable: true, uas: true) == .drive)
    #expect(kind("UHS-II Card Reader", removable: true, uas: true) == .card)
}

@Test func sticksAndReadersAreToldApart() {
    #expect(kind("Flash Drive FIT", "Samsung") == .flashDrive)
    #expect(kind("USB3.0 Card Reader", "USB3.0 CRW   -SD", slots: 2) == .card)
    #expect(kind("Mass Storage", "SD/MMC") == .card)
    #expect(kind("Mass Storage Device", slots: 4) == .card)
    #expect(kind("SanDisk Ultra") == .flashDrive)                      // "SanDisk" is not "SD"
}

@Test func aReaderWithoutACardIsStillAReader() {
    #expect(DeviceKind.classify(names: ["USB3.0 Card Reader", "Generic"], removable: nil, uas: false, slots: 2) == .card)
    // An adapter or dock without a drive in it stays what it is.
    #expect(DeviceKind.classify(names: ["USB 3.0 Dock", "Example"], removable: nil, uas: false, slots: 2) == .drive)
}

@Test func aCardSaysWhatItIs() {
    let c = CardInfo(characteristics: ["Manufacturer ID": 3, "Product Name": "EXMPL ", "Card Type": "SDXC", "Manufacturing Date": "2016-12",
                                       "Serial Number": 42, "Speed Class": 4, "Write Protect Enabled": true], speedMode: "UHS: SDR104")
    #expect(c.name == "SanDisk SDXC card")
    #expect(c.product == "EXMPL" && c.made == "2016-12" && c.speedClass == 10 && c.locked)
    #expect(c.key == "SD-3-EXMPL-42")
}

@Test func aCardThatSaysLittleIsNotGivenAMaker() {
    let c = CardInfo(characteristics: ["Manufacturer ID": 0xEE, "Serial Number": 0, "Speed Class": 9], speedMode: nil)
    #expect(c.name == "SD card" && c.maker == nil && c.speedClass == nil && !c.locked)
    #expect(c.key == nil)
}
