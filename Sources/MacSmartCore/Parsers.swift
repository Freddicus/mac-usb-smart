// Parsers for INQUIRY, ATA IDENTIFY DEVICE, SMART data/thresholds, the Device
// Statistics log, and SAT sense data. All take raw bytes and never touch hardware.

// MARK: - INQUIRY (SCSI, answered by the USB bridge chip itself)

public struct InquiryData: Equatable, Sendable {
    public let vendor: String
    public let product: String
    public let revision: String

    public init?(_ b: [UInt8]) {
        guard b.count >= 36 else { return nil }
        vendor = ascii(b[8..<16])
        product = ascii(b[16..<32])
        revision = ascii(b[32..<36])
    }
}

// MARK: - IDENTIFY DEVICE (ATA, answered by the drive)

public struct IdentifyData: Equatable, Sendable {
    public let model: String
    public let serial: String
    public let firmware: String
    /// Total user-addressable sectors (48-bit if supported, else 28-bit).
    public let sectors: UInt64
    public let logicalSectorSize: Int
    public let smartSupported: Bool
    public let smartEnabled: Bool
    public let gplSupported: Bool
    /// Word 217: 1 = solid state, 0 = not reported, else RPM.
    public let rotationRate: Int
    /// nil if the checksum signature (0xA5) is absent; true/false otherwise.
    public let checksumValid: Bool?

    /// Saturates instead of wrapping if a garbled sector claims an absurd size.
    public var capacityBytes: UInt64 {
        let (v, overflow) = sectors.multipliedReportingOverflow(by: UInt64(logicalSectorSize))
        return overflow ? .max : v
    }

    public init?(_ b: [UInt8]) {
        guard b.count == 512 else { return nil }
        func w(_ i: Int) -> UInt16 { UInt16(b[2 * i]) | (UInt16(b[2 * i + 1]) << 8) }
        serial = ataString(b, words: 10...19)
        firmware = ataString(b, words: 23...26)
        model = ataString(b, words: 27...46)

        let lba28 = UInt64(w(60)) | (UInt64(w(61)) << 16)
        let lba48Supported = w(83) & (1 << 10) != 0
        let lba48 = UInt64(w(100)) | (UInt64(w(101)) << 16) | (UInt64(w(102)) << 32) | (UInt64(w(103)) << 48)
        sectors = lba48Supported && lba48 > 0 ? lba48 : lba28

        // Word 106: bit 14 set & bit 15 clear = valid; bit 12 = logical sector > 256 words (size in words 117-118).
        // Only trust it if it's a sane power of two (512 B ... 64 KiB); garbage falls back to 512.
        let w106 = w(106)
        let wordsPerSector = UInt64(w(117)) | (UInt64(w(118)) << 16)
        let size = Int(wordsPerSector * 2)
        if w106 & 0xC000 == 0x4000, w106 & (1 << 12) != 0,
           (512...65536).contains(size), size & (size - 1) == 0 {
            logicalSectorSize = size
        } else {
            logicalSectorSize = 512
        }

        smartSupported = w(82) & 1 != 0
        smartEnabled = w(85) & 1 != 0
        gplSupported = w(84) & (1 << 5) != 0 || w(87) & (1 << 5) != 0
        rotationRate = Int(w(217))

        if b[510] == 0xA5 {
            checksumValid = b.reduce(UInt8(0)) { $0 &+ $1 } == 0
        } else {
            checksumValid = nil
        }
    }
}

/// ATA strings store two characters per 16-bit word, high byte first.
func ataString(_ b: [UInt8], words: ClosedRange<Int>) -> String {
    var chars: [UInt8] = []
    for i in words {
        chars.append(b[2 * i + 1])
        chars.append(b[2 * i])
    }
    return ascii(chars[...])
}

func ascii<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
    let printable = bytes.map { (0x20...0x7E).contains($0) ? $0 : 0x20 }
    return String(decoding: printable, as: UTF8.self).trimmingCharacters(in: .whitespaces)
}

// MARK: - SMART READ DATA / READ THRESHOLDS

public struct SMARTAttribute: Equatable, Sendable {
    public let id: UInt8
    public let flags: UInt16
    public let current: UInt8
    public let worst: UInt8
    /// 48-bit little-endian raw value (bytes 5...10 of the entry).
    public let raw: UInt64
    /// The six raw bytes, for vendor-specific interpretations.
    public let rawBytes: [UInt8]
    public var threshold: UInt8?
    /// Byte 11 of the entry (some vendors use it; drivedb byte order "r").
    public var reserved: UInt8 = 0

    public var isPrefailure: Bool { flags & 0x0001 != 0 }
    /// smartctl's "FAILING_NOW": a threshold is set and the current value is at or below it.
    public var failingNow: Bool {
        guard let t = threshold, t > 0 else { return false }
        return current <= t
    }
    public var failedInPast: Bool {
        guard let t = threshold, t > 0 else { return false }
        return worst <= t
    }
}

public struct SMARTData: Equatable, Sendable {
    public var attributes: [SMARTAttribute]
    /// nil if the checksum byte doesn't make the sector sum to zero.
    public let checksumValid: Bool
    public let offlineCollectionStatus: UInt8
    /// How the last self-test ended, or how far the current one is (see SelfTest.swift).
    public let selfTestStatus: UInt8
    public let selfTestsSupported: Bool
    let shortTestMinutes: UInt8
    let extendedTestMinutes: UInt8
    let extendedTestMinutesWide: UInt16

    public init?(_ b: [UInt8]) {
        guard b.count == 512 else { return nil }
        var attrs: [SMARTAttribute] = []
        for i in 0..<30 {
            let o = 2 + i * 12
            let id = b[o]
            if id == 0 { continue }
            let rawBytes = Array(b[(o + 5)...(o + 10)])
            var raw: UInt64 = 0
            for (k, byte) in rawBytes.enumerated() { raw |= UInt64(byte) << (8 * UInt64(k)) }
            attrs.append(SMARTAttribute(id: id, flags: UInt16(b[o + 1]) | (UInt16(b[o + 2]) << 8),
                                        current: b[o + 3], worst: b[o + 4], raw: raw, rawBytes: rawBytes,
                                        threshold: nil, reserved: b[o + 11]))
        }
        attributes = attrs
        checksumValid = b.reduce(UInt8(0)) { $0 &+ $1 } == 0
        offlineCollectionStatus = b[362]
        selfTestStatus = b[363]
        selfTestsSupported = b[367] & 0x10 != 0
        shortTestMinutes = b[372]
        extendedTestMinutes = b[373]
        extendedTestMinutesWide = UInt16(b[375]) | UInt16(b[376]) << 8
    }

    /// Merge a SMART READ THRESHOLDS sector (same 12-byte layout: id, threshold, reserved).
    public mutating func applyThresholds(_ b: [UInt8]) {
        guard b.count == 512 else { return }
        var map: [UInt8: UInt8] = [:]
        for i in 0..<30 {
            let o = 2 + i * 12
            if b[o] != 0 { map[b[o]] = b[o + 1] }
        }
        for i in attributes.indices { attributes[i].threshold = map[attributes[i].id] }
    }
}

// MARK: - Device Statistics log (GPL log 0x04)

public struct DeviceStatistic: Equatable, Sendable {
    public let page: Int
    public let offset: Int
    public let name: String
    public let value: UInt64
}

public enum DeviceStatistics {
    /// Known entries we print: (page, byte offset, name, value width in bytes).
    static let known: [(Int, Int, String, Int)] = [
        (1, 0x08, "Lifetime Power-On Resets", 4),
        (1, 0x10, "Power-on Hours", 4),
        (1, 0x18, "Logical Sectors Written", 6),
        (1, 0x20, "Number of Write Commands", 6),
        (1, 0x28, "Logical Sectors Read", 6),
        (1, 0x30, "Number of Read Commands", 6),
        (4, 0x08, "Number of Reported Uncorrectable Errors", 4),
        (4, 0x10, "Resets Between Cmd Acceptance and Completion", 4),
        (7, 0x08, "Percentage Used Endurance Indicator", 1),
    ]

    /// Parse one 512-byte page. Each entry is a little-endian qword: bit 63 = supported,
    /// bit 62 = valid, low bits = value. Unsupported or invalid entries are skipped.
    public static func parse(page: Int, _ b: [UInt8]) -> [DeviceStatistic] {
        guard b.count == 512, Int(b[2]) == page else { return [] }
        var out: [DeviceStatistic] = []
        for (p, off, name, width) in known where p == page {
            var q: UInt64 = 0
            for k in 0..<8 { q |= UInt64(b[off + k]) << (8 * UInt64(k)) }
            let supported = q & (1 << 63) != 0, valid = q & (1 << 62) != 0
            guard supported, valid else { continue }
            let mask: UInt64 = width >= 8 ? .max : (1 << (8 * UInt64(width))) - 1
            out.append(DeviceStatistic(page: page, offset: off, name: name, value: q & mask))
        }
        return out
    }
}

// MARK: - Sense data and SMART RETURN STATUS

public struct ATARegisters: Equatable, Sendable {
    public let error: UInt8
    public let status: UInt8
    public let lbaMid: UInt8    // LBA(15:8)
    public let lbaHigh: UInt8   // LBA(23:16)
}

public enum SMARTHealth: Equatable, Sendable {
    case passed
    case failing
    case unknown(lbaMid: UInt8, lbaHigh: UInt8)
}

public enum Sense {
    /// Pull the ATA return registers out of REQUEST SENSE data after an ATA PASS-THROUGH
    /// with CK_COND=1. Handles descriptor format (0x72/0x73, ATA Status Return descriptor
    /// 0x09) and fixed format (0x70/0x71, SAT "ATA PASS-THROUGH INFORMATION AVAILABLE").
    public static func ataRegisters(_ s: [UInt8]) -> ATARegisters? {
        guard let first = s.first else { return nil }
        let code = first & 0x7F
        if code == 0x72 || code == 0x73 {
            guard s.count >= 8 else { return nil }
            let addl = Int(s[7])
            var i = 8
            let end = min(s.count, 8 + addl)
            while i + 1 < end {
                let type = s[i], len = Int(s[i + 1])
                if type == 0x09, len >= 0x0C, i + 13 < s.count {
                    // SAT ATA Status Return descriptor: [2]=EXTEND [3]=ERROR [4]=COUNT(15:8) [5]=COUNT(7:0)
                    // [6]=LBA(31:24) [7]=LBA(7:0) [8]=LBA(39:32) [9]=LBA(15:8) [10]=LBA(47:40) [11]=LBA(23:16) [12]=DEVICE [13]=STATUS
                    return ATARegisters(error: s[i + 3], status: s[i + 13], lbaMid: s[i + 9], lbaHigh: s[i + 11])
                }
                i += 2 + len
            }
            return nil
        }
        if code == 0x70 || code == 0x71 {
            // Only ASC/ASCQ 00/1D ("ATA PASS-THROUGH INFORMATION AVAILABLE") carries registers;
            // anything else (e.g. ILLEGAL REQUEST) would be misread as registers 00/00.
            guard s.count >= 14, s[12] == 0x00, s[13] == 0x1D else { return nil }
            // INFORMATION: [3]=error [4]=status [5]=device [6]=count; COMMAND-SPECIFIC: [9]=LBA(7:0) [10]=LBA(15:8) [11]=LBA(23:16)
            return ATARegisters(error: s[3], status: s[4], lbaMid: s[10], lbaHigh: s[11])
        }
        return nil
    }

    public static func health(from regs: ATARegisters) -> SMARTHealth {
        switch (regs.lbaMid, regs.lbaHigh) {
        case (0x4F, 0xC2): return .passed
        case (0xF4, 0x2C): return .failing
        default: return .unknown(lbaMid: regs.lbaMid, lbaHigh: regs.lbaHigh)
        }
    }

    /// Sense key / ASC / ASCQ for error messages, from either format.
    public static func keyCodes(_ s: [UInt8]) -> (key: UInt8, asc: UInt8, ascq: UInt8)? {
        guard let first = s.first else { return nil }
        switch first & 0x7F {
        case 0x72, 0x73:
            guard s.count >= 4 else { return nil }
            return (s[1] & 0x0F, s[2], s[3])
        case 0x70, 0x71:
            guard s.count >= 14 else { return nil }
            return (s[2] & 0x0F, s[12], s[13])
        default:
            return nil
        }
    }
}

import Foundation // trimmingCharacters
