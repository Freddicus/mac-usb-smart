// USB Mass Storage Bulk-Only Transport (BOT) wrappers.
// Spec: "Universal Serial Bus Mass Storage Class Bulk-Only Transport", rev 1.0, section 5.

public enum BOT {
    public static let cbwSignature: UInt32 = 0x4342_5355  // "USBC", little-endian on the wire
    public static let cswSignature: UInt32 = 0x5342_5355  // "USBS"
    public static let cbwLength = 31
    public static let cswLength = 13

    /// Class-specific requests (sent on the default control pipe, recipient = interface).
    public static let requestMassStorageReset: UInt8 = 0xFF
    public static let requestGetMaxLUN: UInt8 = 0xFE

    /// Build a 31-byte Command Block Wrapper. Only data-in (or no data) is supported:
    /// this tool never sends data to the device.
    public static func commandBlockWrapper(tag: UInt32, command: Command, lun: UInt8 = 0) -> [UInt8] {
        precondition(command.cdb.count >= 1 && command.cdb.count <= 16, "CDB must be 1...16 bytes")
        var w = [UInt8](repeating: 0, count: cbwLength)
        put32(&w, 0, cbwSignature)
        put32(&w, 4, tag)
        put32(&w, 8, UInt32(command.dataInLength))
        w[12] = command.dataInLength > 0 ? 0x80 : 0x00   // bmCBWFlags: bit 7 = data-in
        w[13] = lun & 0x0F
        w[14] = UInt8(command.cdb.count)
        for (i, b) in command.cdb.enumerated() { w[15 + i] = b }
        return w
    }

    public enum CSWStatus: UInt8, Sendable {
        case passed = 0
        case failed = 1
        case phaseError = 2
    }

    public struct CommandStatusWrapper: Equatable, Sendable {
        public let tag: UInt32
        public let dataResidue: UInt32
        public let status: CSWStatus
    }

    public enum CSWError: Error, Equatable {
        case wrongLength(Int)
        case badSignature(UInt32)
        case tagMismatch(expected: UInt32, got: UInt32)
        case unknownStatus(UInt8)
    }

    /// Parse and validate a 13-byte Command Status Wrapper.
    public static func parseCSW(_ bytes: [UInt8], expectedTag: UInt32) throws -> CommandStatusWrapper {
        guard bytes.count == cswLength else { throw CSWError.wrongLength(bytes.count) }
        let sig = get32(bytes, 0)
        guard sig == cswSignature else { throw CSWError.badSignature(sig) }
        let tag = get32(bytes, 4)
        guard tag == expectedTag else { throw CSWError.tagMismatch(expected: expectedTag, got: tag) }
        guard let status = CSWStatus(rawValue: bytes[12]) else { throw CSWError.unknownStatus(bytes[12]) }
        return CommandStatusWrapper(tag: tag, dataResidue: get32(bytes, 8), status: status)
    }

    static func put32(_ a: inout [UInt8], _ off: Int, _ v: UInt32) {
        a[off] = UInt8(v & 0xFF); a[off + 1] = UInt8((v >> 8) & 0xFF)
        a[off + 2] = UInt8((v >> 16) & 0xFF); a[off + 3] = UInt8((v >> 24) & 0xFF)
    }

    static func get32(_ a: [UInt8], _ off: Int) -> UInt32 {
        UInt32(a[off]) | (UInt32(a[off + 1]) << 8) | (UInt32(a[off + 2]) << 16) | (UInt32(a[off + 3]) << 24)
    }
}
