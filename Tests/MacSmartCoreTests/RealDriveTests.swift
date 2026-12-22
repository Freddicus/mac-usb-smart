import Foundation
import Testing
@testable import MacSmartCore

// Raw pages read from a real Crucial m4 over UAS through an Insignia NS-PACS2B25(-C)
// on 2026-12-22. Expected values come from smartctl on the Pi, which read the same drive
// the day before (power-on hours and power cycles have since moved up slightly).

func fixture(_ name: String, drive: String = "crucial-m4") throws -> [UInt8] {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/\(drive)/\(name)", withExtension: "bin"))
    return [UInt8](try Data(contentsOf: url))
}

@Test func realInquiry() throws {
    let q = try #require(InquiryData(try fixture("inquiry")))
    #expect(q.vendor == "Insignia")
    #expect(q.product == "NS-PACS2B25(-C)")
}

@Test func realIdentify() throws {
    let id = try #require(IdentifyData(try fixture("identify")))
    #expect(id.model == "M4-CT256M4SSD2")
    #expect(id.serial == "FAKE-SERIAL-M4-00001")
    #expect(id.firmware == "0309")
    #expect(id.capacityBytes == 256_060_514_304)
    #expect(id.checksumValid != false)
    #expect(id.smartSupported && id.smartEnabled)
}

@Test func realReturnStatusSense() throws {
    let regs = try #require(Sense.ataRegisters(try fixture("return-status-sense")))
    #expect(Sense.health(from: regs) == .passed)
}

@Test func realSMART() throws {
    var d = try #require(SMARTData(try fixture("smart-data")))
    d.applyThresholds(try fixture("smart-thresholds"))
    #expect(d.checksumValid)
    let byID = Dictionary(uniqueKeysWithValues: d.attributes.map { ($0.id, $0) })
    #expect(d.attributes.count == 23)
    #expect(byID[5]?.raw == 0)
    #expect(byID[171]?.raw == 24)
    #expect(byID[173]?.raw == 219 && byID[173]?.current == 93 && byID[173]?.threshold == 10)
    #expect(byID[189]?.raw == 84)
    #expect(byID[195]?.raw == 643)
    #expect(byID[202]?.raw == 7 && byID[202]?.current == 93)
    #expect(byID[9]!.raw >= 78_562)
    #expect(d.attributes.allSatisfy { !$0.failingNow && !$0.failedInPast })
}

@Test func realDeviceStatistics() throws {
    let p1 = DeviceStatistics.parse(page: 1, try fixture("devstat-page1"))
    #expect(p1.first { $0.offset == 0x18 }?.value == 33_505_230_221)    // logical sectors written
    let p7 = DeviceStatistics.parse(page: 7, try fixture("devstat-page7"))
    #expect(p7.first { $0.offset == 0x08 }?.value == 4)                 // percentage used
}

// Transcend SSD220S through the other Insignia adapter, same day.
@Test func realTranscend() throws {
    let t = "transcend-ssd220s"
    let id = try #require(IdentifyData(try fixture("identify", drive: t)))
    #expect(id.model == "TS480GSSD220S")
    #expect(id.firmware == "P0624AA")
    #expect(id.capacityBytes == 480_103_981_056)
    #expect(Sense.health(from: try #require(Sense.ataRegisters(try fixture("return-status-sense", drive: t)))) == .passed)
    var d = try #require(SMARTData(try fixture("smart-data", drive: t)))
    d.applyThresholds(try fixture("smart-thresholds", drive: t))
    let byID = Dictionary(uniqueKeysWithValues: d.attributes.map { ($0.id, $0) })
    #expect(d.attributes.count == 29)
    #expect(byID[9]?.raw == 8499)
    #expect(byID[163]?.raw == 544)
    #expect(byID[177]?.raw == 873 && byID[177]?.threshold == 50)
    #expect(byID[194]?.threshold == 70)
    #expect(DeviceStatistics.parse(page: 7, try fixture("devstat-page7", drive: t)).first { $0.offset == 0x08 }?.value == 10)
}
