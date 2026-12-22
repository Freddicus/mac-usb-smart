import Testing
@testable import MacSmartCore

// MARK: - CDB construction

@Test func identifyCDB() {
    let c = Commands.identifyDevice()
    #expect(c.cdb == [0x85, 0x08, 0x0E, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x40, 0xEC, 0])
    #expect(c.dataInLength == 512)
}

@Test func smartReadDataCDB() {
    let c = Commands.smartReadData()
    #expect(c.cdb[0] == 0x85)
    #expect(c.cdb[1] == 0x08)          // PIO data-in, not extended
    #expect(c.cdb[4] == 0xD0)          // feature
    #expect(c.cdb[6] == 1)             // one sector
    #expect(c.cdb[10] == 0x4F)         // LBA(15:8) = SMART signature
    #expect(c.cdb[12] == 0xC2)         // LBA(23:16)
    #expect(c.cdb[14] == 0xB0)
    #expect(c.dataInLength == 512)
}

@Test func smartReturnStatusCDB() {
    let c = Commands.smartReturnStatus()
    #expect(c.cdb[1] == 0x06)          // non-data
    #expect(c.cdb[2] == 0x20)          // CK_COND only, no transfer bits
    #expect(c.cdb[4] == 0xDA)
    #expect(c.dataInLength == 0)
}

@Test func readLogExtCDB() {
    let c = Commands.readLogExt(log: 0x04, page: 7)
    #expect(c.cdb[1] == 0x09)          // PIO data-in, extended (48-bit)
    #expect(c.cdb[8] == 0x04)          // LBA(7:0) = log address
    #expect(c.cdb[10] == 7)            // LBA(15:8) = page
    #expect(c.cdb[11] == 0)            // LBA(47:40) = page high byte
    #expect(c.cdb[14] == 0x2F)
    #expect(c.dataInLength == 512)
}

// MARK: - Read-only policy

@Test func policyAllowsEverythingWeBuild() throws {
    for c in [Commands.inquiry(), Commands.requestSense(), Commands.testUnitReady(), Commands.identifyDevice(),
              Commands.smartReadData(), Commands.smartReadThresholds(), Commands.smartReturnStatus(),
              Commands.readLogExt(log: 4, page: 1)] {
        try ReadOnlyPolicy.check(c)
    }
}

@Test func policyRefusesWrites() {
    // SCSI WRITE(10)
    #expect(throws: ReadOnlyPolicy.Violation.opcodeNotAllowed(0x2A)) {
        try ReadOnlyPolicy.check(Command(name: "WRITE(10)", cdb: [0x2A, 0, 0, 0, 0, 0, 0, 0, 1, 0], dataInLength: 0))
    }
    // ATA SECURITY ERASE UNIT through pass-through (non-data protocol so only the command check can stop it)
    var erase = Commands.smartReturnStatus().cdb
    erase[14] = 0xF4; erase[4] = 0
    #expect(throws: ReadOnlyPolicy.Violation.ataCommandNotAllowed(command: 0xF4, feature: 0)) {
        try ReadOnlyPolicy.check(Command(name: "erase", cdb: erase, dataInLength: 0))
    }
    // SMART EXECUTE OFFLINE IMMEDIATE (starts self-tests) is not allowed either
    var selfTest = Commands.smartReturnStatus().cdb
    selfTest[4] = 0xD4
    #expect(throws: ReadOnlyPolicy.Violation.ataCommandNotAllowed(command: 0xB0, feature: 0xD4)) {
        try ReadOnlyPolicy.check(Command(name: "self-test", cdb: selfTest, dataInLength: 0))
    }
    // PIO data-OUT protocol (5)
    var pioOut = Commands.identifyDevice().cdb
    pioOut[1] = 5 << 1
    #expect(throws: ReadOnlyPolicy.Violation.notDataInOrNonData(protocolField: 5)) {
        try ReadOnlyPolicy.check(Command(name: "pio out", cdb: pioOut, dataInLength: 0))
    }
    // PIO data-in protocol but T_DIR says host-to-device
    var wrongDir = Commands.identifyDevice().cdb
    wrongDir[2] &= ~0x08
    #expect(throws: ReadOnlyPolicy.Violation.notDataInOrNonData(protocolField: 4)) {
        try ReadOnlyPolicy.check(Command(name: "wrong dir", cdb: wrongDir, dataInLength: 512))
    }
    // Truncated pass-through CDB
    #expect(throws: ReadOnlyPolicy.Violation.badLength(12)) {
        try ReadOnlyPolicy.check(Command(name: "short", cdb: Array(Commands.identifyDevice().cdb.prefix(12)), dataInLength: 512))
    }
}

// MARK: - Bulk-Only Transport

@Test func cbwLayout() {
    let w = BOT.commandBlockWrapper(tag: 0x1122_3344, command: Commands.identifyDevice())
    #expect(w.count == 31)
    #expect(Array(w[0..<4]) == [0x55, 0x53, 0x42, 0x43])   // "USBC"
    #expect(Array(w[4..<8]) == [0x44, 0x33, 0x22, 0x11])
    #expect(Array(w[8..<12]) == [0x00, 0x02, 0x00, 0x00])  // 512
    #expect(w[12] == 0x80)                                 // data-in
    #expect(w[13] == 0)                                    // LUN 0
    #expect(w[14] == 16)
    #expect(Array(w[15..<31]) == Commands.identifyDevice().cdb)

    let noData = BOT.commandBlockWrapper(tag: 1, command: Commands.smartReturnStatus())
    #expect(noData[12] == 0x00)
    #expect(Array(noData[8..<12]) == [0, 0, 0, 0])
}

@Test func cswParsing() throws {
    let ok: [UInt8] = [0x55, 0x53, 0x42, 0x53, 7, 0, 0, 0, 0x10, 0, 0, 0, 0]
    let csw = try BOT.parseCSW(ok, expectedTag: 7)
    #expect(csw.status == .passed)
    #expect(csw.dataResidue == 16)

    var failed = ok; failed[12] = 1
    #expect(try BOT.parseCSW(failed, expectedTag: 7).status == .failed)

    #expect(throws: BOT.CSWError.tagMismatch(expected: 8, got: 7)) { try BOT.parseCSW(ok, expectedTag: 8) }
    var badSig = ok; badSig[3] = 0x43
    #expect(throws: BOT.CSWError.badSignature(0x4342_5355)) { try BOT.parseCSW(badSig, expectedTag: 7) }
    #expect(throws: BOT.CSWError.wrongLength(12)) { try BOT.parseCSW(Array(ok.prefix(12)), expectedTag: 7) }
    var weird = ok; weird[12] = 9
    #expect(throws: BOT.CSWError.unknownStatus(9)) { try BOT.parseCSW(weird, expectedTag: 7) }
}

// MARK: - IDENTIFY

/// Build a plausible IDENTIFY sector, with a valid checksum.
func makeIdentify(model: String, serial: String, firmware: String, sectors48: UInt64, smart: Bool = true) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 512)
    func setWord(_ i: Int, _ v: UInt16) { b[2 * i] = UInt8(v & 0xFF); b[2 * i + 1] = UInt8(v >> 8) }
    func setString(_ s: String, words: ClosedRange<Int>) {
        var chars = Array(s.utf8)
        chars += [UInt8](repeating: 0x20, count: words.count * 2 - chars.count)
        for (k, w) in words.enumerated() { b[2 * w] = chars[2 * k + 1]; b[2 * w + 1] = chars[2 * k] }
    }
    setString(serial, words: 10...19)
    setString(firmware, words: 23...26)
    setString(model, words: 27...46)
    setWord(60, 0xFFFF); setWord(61, 0x0FFF)       // 28-bit max
    setWord(82, smart ? 1 : 0)
    setWord(83, 1 << 10)                            // 48-bit supported
    setWord(84, 1 << 5)                             // GPL
    setWord(85, smart ? 1 : 0)
    for k in 0..<4 { setWord(100 + k, UInt16((sectors48 >> (16 * UInt64(k))) & 0xFFFF)) }
    setWord(217, 1)                                 // SSD
    b[510] = 0xA5
    let sum = b[0..<511].reduce(UInt8(0)) { $0 &+ $1 }
    b[511] = 0 &- sum
    return b
}

@Test func identifyParsing() throws {
    let raw = makeIdentify(model: "M4-CT256M4SSD2", serial: "FAKE-SERIAL-M4-00001", firmware: "0309", sectors48: 500_118_192)
    let id = try #require(IdentifyData(raw))
    #expect(id.model == "M4-CT256M4SSD2")
    #expect(id.serial == "FAKE-SERIAL-M4-00001")
    #expect(id.firmware == "0309")
    #expect(id.sectors == 500_118_192)
    #expect(id.capacityBytes == 256_060_514_304)    // matches smartctl's "User Capacity" for the m4
    #expect(id.smartSupported && id.smartEnabled && id.gplSupported)
    #expect(id.rotationRate == 1)
    #expect(id.checksumValid == true)

    var corrupt = raw; corrupt[100] ^= 0xFF
    #expect(IdentifyData(corrupt)?.checksumValid == false)
    #expect(IdentifyData(Array(raw.prefix(511))) == nil)
}

// MARK: - SMART data

func makeSMART(_ entries: [(id: UInt8, flags: UInt16, cur: UInt8, worst: UInt8, raw: UInt64)]) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 512)
    b[0] = 0x10
    for (i, e) in entries.enumerated() {
        let o = 2 + i * 12
        b[o] = e.id; b[o + 1] = UInt8(e.flags & 0xFF); b[o + 2] = UInt8(e.flags >> 8)
        b[o + 3] = e.cur; b[o + 4] = e.worst
        for k in 0..<6 { b[o + 5 + k] = UInt8((e.raw >> (8 * UInt64(k))) & 0xFF) }
    }
    let sum = b[0..<511].reduce(UInt8(0)) { $0 &+ $1 }
    b[511] = 0 &- sum
    return b
}

func makeThresholds(_ t: [(UInt8, UInt8)]) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 512)
    for (i, (id, th)) in t.enumerated() { b[2 + i * 12] = id; b[3 + i * 12] = th }
    return b
}

@Test func smartParsing() throws {
    // Values from the m4's report on the Pi.
    let raw = makeSMART([
        (5, 0x0033, 100, 100, 0),
        (9, 0x0032, 100, 100, 78562),
        (173, 0x0033, 93, 93, 219),
        (194, 0x0022, 100, 100, 0x00_00_00_32_00_1E),   // 30 C now, other bytes vendor junk
    ])
    var smart = try #require(SMARTData(raw))
    #expect(smart.checksumValid)
    #expect(smart.attributes.map(\.id) == [5, 9, 173, 194])
    #expect(smart.attributes[1].raw == 78562)
    #expect(smart.attributes[0].isPrefailure)
    #expect(!smart.attributes[1].isPrefailure)
    #expect(smart.attributes[3].rawBytes[0] == 30)

    smart.applyThresholds(makeThresholds([(5, 10), (9, 1), (173, 95)]))
    #expect(smart.attributes[0].threshold == 10)
    #expect(smart.attributes[3].threshold == nil)
    #expect(!smart.attributes[0].failingNow)
    #expect(smart.attributes[2].failingNow)          // 93 <= 95
    #expect(smart.attributes[2].failedInPast)

    var corrupt = raw; corrupt[20] ^= 1
    #expect(SMARTData(corrupt)?.checksumValid == false)
}

@Test func zeroThresholdNeverFails() throws {
    var smart = try #require(SMARTData(makeSMART([(1, 0, 0, 0, 0)])))
    smart.applyThresholds(makeThresholds([(1, 0)]))
    #expect(!smart.attributes[0].failingNow)
}

// MARK: - Device statistics

@Test func deviceStatisticsParsing() {
    var p = [UInt8](repeating: 0, count: 512)
    p[0] = 1; p[2] = 1                               // revision 1, page 1
    func put(_ off: Int, _ v: UInt64, valid: Bool = true) {
        let q = v | (1 << 63) | (valid ? (1 << 62) : 0)
        for k in 0..<8 { p[off + k] = UInt8((q >> (8 * UInt64(k))) & 0xFF) }
    }
    put(0x08, 200)
    put(0x10, 8499)
    put(0x18, 4_186_480_764)
    put(0x28, 999, valid: false)                      // supported but not valid: skipped
    let s = DeviceStatistics.parse(page: 1, p)
    #expect(s.map(\.name) == ["Lifetime Power-On Resets", "Power-on Hours", "Logical Sectors Written"])
    #expect(s[1].value == 8499)
    #expect(s[2].value == 4_186_480_764)
    #expect(DeviceStatistics.parse(page: 7, p).isEmpty)  // page number mismatch
}

// MARK: - Sense data / health

@Test func senseDescriptorFormat() throws {
    var s = [UInt8](repeating: 0, count: 22)
    s[0] = 0x72; s[1] = 0x01; s[2] = 0x00; s[3] = 0x1D; s[7] = 14
    s[8] = 0x09; s[9] = 0x0C
    s[8 + 9] = 0x4F; s[8 + 11] = 0xC2; s[8 + 13] = 0x50
    let regs = try #require(Sense.ataRegisters(s))
    #expect(Sense.health(from: regs) == .passed)
    #expect(regs.status == 0x50)
    #expect(Sense.keyCodes(s)! == (1, 0x00, 0x1D))

    s[8 + 9] = 0xF4; s[8 + 11] = 0x2C
    #expect(Sense.health(from: Sense.ataRegisters(s)!) == .failing)
}

@Test func senseFixedFormat() throws {
    var s = [UInt8](repeating: 0, count: 18)
    s[0] = 0x70; s[2] = 0x01; s[3] = 0x00; s[4] = 0x50; s[7] = 10
    s[10] = 0x4F; s[11] = 0xC2; s[12] = 0x00; s[13] = 0x1D
    let regs = try #require(Sense.ataRegisters(s))
    #expect(Sense.health(from: regs) == .passed)
    #expect(Sense.keyCodes(s)! == (1, 0x00, 0x1D))
}

@Test func senseGarbage() {
    #expect(Sense.ataRegisters([]) == nil)
    #expect(Sense.ataRegisters([0x7F, 0, 0]) == nil)
    #expect(Sense.ataRegisters([0x72, 0, 0, 0, 0, 0, 0, 0]) == nil)   // no descriptors
}

// MARK: - Strings

@Test func inquiryParsing() throws {
    var b = [UInt8](repeating: 0x20, count: 36)
    for (i, c) in "Insignia".utf8.enumerated() { b[8 + i] = c }
    for (i, c) in "NS-PACS2B25(-C)".utf8.enumerated() { b[16 + i] = c }
    for (i, c) in "7001".utf8.enumerated() { b[32 + i] = c }
    let inq = try #require(InquiryData(b))
    #expect(inq.vendor == "Insignia")
    #expect(inq.product == "NS-PACS2B25(-C)")
    #expect(inq.revision == "7001")
}

// MARK: - Garbage resistance (review finding: overflow traps while the adapter is captured)

@Test func identifyGarbageDoesNotTrap() throws {
    var b = makeIdentify(model: "X", serial: "Y", firmware: "Z", sectors48: .max)
    // Claim a "long logical sector" with absurd words 117-118.
    b[2 * 106] = 0x00; b[2 * 106 + 1] = 0x50          // bits 14 and 12
    b[2 * 117] = 0xFF; b[2 * 117 + 1] = 0xFF
    b[2 * 118] = 0xFF; b[2 * 118 + 1] = 0xFF
    let id = try #require(IdentifyData(b))
    #expect(id.logicalSectorSize == 512)
    #expect(id.capacityBytes == .max)                   // saturates, no trap
}

@Test func identifyLongSectorAccepted() throws {
    var b = makeIdentify(model: "X", serial: "Y", firmware: "Z", sectors48: 1000)
    b[2 * 106] = 0x00; b[2 * 106 + 1] = 0x50
    b[2 * 117] = 0x00; b[2 * 117 + 1] = 0x08            // 2048 words = 4096 bytes
    let id = try #require(IdentifyData(b))
    #expect(id.logicalSectorSize == 4096)
    #expect(id.capacityBytes == 4_096_000)
}
