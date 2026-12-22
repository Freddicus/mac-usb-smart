import Testing
@testable import USBSmartCore

// MARK: - Descriptor fixtures shaped like the Insignia NS-PACS2B25(-C)

/// Endpoint descriptor (+ optional SuperSpeed companion, + optional UAS pipe usage).
func ep(_ addr: UInt8, mps: UInt16, streamsExp: UInt8? = nil, pipe: UInt8? = nil) -> [UInt8] {
    var d: [UInt8] = [7, 0x05, addr, 0x02, UInt8(mps & 0xFF), UInt8(mps >> 8), 0]
    if let e = streamsExp { d += [6, 0x30, 15, e, 0, 0] }
    if let p = pipe { d += [4, 0x24, p, 0] }
    return d
}

func iface(_ num: UInt8, alt: UInt8, proto: UInt8, endpoints: Int) -> [UInt8] {
    [9, 0x04, num, alt, UInt8(endpoints), 0x08, 0x06, proto, 0]
}

func config(_ body: [UInt8]) -> [UInt8] {
    let total = 9 + body.count
    return [9, 0x02, UInt8(total & 0xFF), UInt8(total >> 8), 1, 1, 0, 0x80, 50] + body
}

/// SuperSpeed: companions everywhere, streams on status/data pipes (2^5 = 32).
let insigniaSuperSpeed = config(
    iface(0, alt: 0, proto: 0x50, endpoints: 2) + ep(0x81, mps: 1024, streamsExp: 0) + ep(0x02, mps: 1024, streamsExp: 0) +
    iface(0, alt: 1, proto: 0x62, endpoints: 4) +
        ep(0x01, mps: 1024, streamsExp: 0, pipe: 1) +
        ep(0x82, mps: 1024, streamsExp: 5, pipe: 2) +
        ep(0x83, mps: 1024, streamsExp: 5, pipe: 3) +
        ep(0x04, mps: 1024, streamsExp: 5, pipe: 4))

/// The same adapter at USB 2 speed (as on the Pi through a C-to-A converter): no companions.
let insigniaHighSpeed = config(
    iface(0, alt: 0, proto: 0x50, endpoints: 2) + ep(0x81, mps: 512) + ep(0x02, mps: 512) +
    iface(0, alt: 1, proto: 0x62, endpoints: 4) +
        ep(0x01, mps: 512, pipe: 1) + ep(0x82, mps: 512, pipe: 2) + ep(0x83, mps: 512, pipe: 3) + ep(0x04, mps: 512, pipe: 4))

@Test func parsesSuperSpeedLayout() throws {
    let s = Descriptors.parse(configuration: insigniaSuperSpeed)
    #expect(s.count == 2)
    #expect(s[0].isBulkOnly && s[1].isUAS)
    let bot = try #require(Descriptors.bulkOnlyLayout(s))
    #expect(bot.bulkIn.address == 0x81 && bot.bulkOut.address == 0x02 && bot.alternate == 0)
    let uas = try #require(Descriptors.uasLayout(s))
    #expect(uas.alternate == 1)
    #expect(uas.command.address == 0x01)
    #expect(uas.status.address == 0x82)
    #expect(uas.dataIn.address == 0x83)
    #expect(uas.dataOut.address == 0x04)
    #expect(uas.usesStreams)
    #expect(uas.maxStreams == 32)
}

@Test func parsesHighSpeedLayout() throws {
    let uas = try #require(Descriptors.uasLayout(Descriptors.parse(configuration: insigniaHighSpeed)))
    #expect(!uas.usesStreams)
    #expect(uas.status.maxPacketSize == 512)
}

@Test func uasNeedsAllFourPipesWithRightDirections() {
    // Status pipe marked as OUT: invalid.
    let bad = config(iface(0, alt: 1, proto: 0x62, endpoints: 4) +
        ep(0x01, mps: 512, pipe: 1) + ep(0x02, mps: 512, pipe: 2) + ep(0x83, mps: 512, pipe: 3) + ep(0x04, mps: 512, pipe: 4))
    #expect(Descriptors.uasLayout(Descriptors.parse(configuration: bad)) == nil)
    // Missing data-out pipe.
    let missing = config(iface(0, alt: 1, proto: 0x62, endpoints: 3) +
        ep(0x01, mps: 512, pipe: 1) + ep(0x82, mps: 512, pipe: 2) + ep(0x83, mps: 512, pipe: 3))
    #expect(Descriptors.uasLayout(Descriptors.parse(configuration: missing)) == nil)
}

@Test func cardReaderHasNoUAS() throws {
    let reader = config(iface(0, alt: 0, proto: 0x50, endpoints: 2) + ep(0x82, mps: 1024, streamsExp: 0) + ep(0x01, mps: 1024, streamsExp: 0))
    let s = Descriptors.parse(configuration: reader)
    #expect(Descriptors.uasLayout(s) == nil)
    let bot = try #require(Descriptors.bulkOnlyLayout(s))
    #expect(bot.bulkIn.address == 0x82 && bot.bulkOut.address == 0x01)   // matches the real reader
}

@Test func malformedDescriptorsDontTrap() {
    #expect(Descriptors.parse(configuration: []).isEmpty)
    #expect(Descriptors.parse(configuration: [9, 2, 0xFF, 0xFF]).isEmpty)          // claims 65535 bytes
    #expect(Descriptors.parse(configuration: config([0, 0, 0, 0])).isEmpty)        // zero-length descriptor
    var truncated = insigniaSuperSpeed
    truncated.removeLast(5)
    _ = Descriptors.parse(configuration: truncated)                                  // just must not trap
}

// MARK: - Information units

@Test func commandIULayout() {
    let iu = UAS.commandIU(tag: 0x0102, cdb: Commands.identifyDevice().cdb)
    #expect(iu.count == 32)
    #expect(iu[0] == 0x01)
    #expect(iu[2] == 0x01 && iu[3] == 0x02)              // big-endian tag
    #expect(iu[4] == 0 && iu[6] == 0)                    // SIMPLE, no extra CDB bytes
    #expect(Array(iu[8..<16]) == [0, 0, 0, 0, 0, 0, 0, 0])
    #expect(Array(iu[16..<32]) == Commands.identifyDevice().cdb)

    let short = UAS.commandIU(tag: 1, cdb: Commands.inquiry().cdb)
    #expect(Array(short[16..<22]) == Commands.inquiry().cdb)
    #expect(short[22...].allSatisfy { $0 == 0 })
}

func senseIU(tag: UInt16, status: UInt8, sense: [UInt8], declaredLength: Int? = nil) -> [UInt8] {
    let len = declaredLength ?? sense.count
    return [0x03, 0, UInt8(tag >> 8), UInt8(tag & 0xFF), 0, 0, status, 0, 0, 0, 0, 0, 0, 0, UInt8(len >> 8), UInt8(len & 0xFF)] + sense
}

@Test func parsesSenseIU() {
    let ataSense: [UInt8] = [0x72, 0x01, 0x00, 0x1D, 0, 0, 0, 14, 0x09, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0x4F, 0, 0xC2, 0, 0x50]
    let iu = senseIU(tag: 3, status: 0x02, sense: ataSense)
    guard case .sense(let tag, let qual, let status, let sense) = UAS.parseStatusPipe(iu) else {
        Issue.record("expected a Sense IU"); return
    }
    #expect(tag == 3 && qual == 0 && status == 0x02)
    #expect(sense == ataSense)
    // And the sense data decodes to a PASSED health verdict.
    #expect(Sense.health(from: Sense.ataRegisters(sense)!) == .passed)

    // GOOD status, no sense.
    #expect(UAS.parseStatusPipe(senseIU(tag: 1, status: 0, sense: [])) == .sense(tag: 1, statusQualifier: 0, status: 0, senseData: []))
}

@Test func senseLengthMismatchTrustsTheSmaller() {
    // Declares 96 bytes but only 4 arrived.
    let iu = senseIU(tag: 1, status: 2, sense: [0x70, 0, 5, 0], declaredLength: 96)
    #expect(UAS.parseStatusPipe(iu) == .sense(tag: 1, statusQualifier: 0, status: 2, senseData: [0x70, 0, 5, 0]))
    // Declares 2 bytes but 4 arrived.
    let iu2 = senseIU(tag: 1, status: 2, sense: [0x70, 0, 5, 0], declaredLength: 2)
    #expect(UAS.parseStatusPipe(iu2) == .sense(tag: 1, statusQualifier: 0, status: 2, senseData: [0x70, 0]))
}

@Test func parsesOtherIUs() {
    #expect(UAS.parseStatusPipe([0x06, 0, 0, 7]) == .readReady(tag: 7))
    #expect(UAS.parseStatusPipe([0x07, 0, 0, 7]) == .writeReady(tag: 7))
    #expect(UAS.parseStatusPipe([0x04, 0, 0, 2, 0, 0, 0, 0x09]) == .response(tag: 2, responseCode: 0x09))
    #expect(UAS.parseStatusPipe([0x04, 0, 0, 2]) == .truncated(4))
    #expect(UAS.parseStatusPipe([0x03, 0, 0, 1, 0, 0]) == .truncated(6))
    #expect(UAS.parseStatusPipe([0x99, 0, 0, 1]) == .unknown(id: 0x99))
    #expect(UAS.parseStatusPipe([0x03]) == .truncated(1))
}
