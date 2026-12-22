// USB Attached SCSI (UAS) information units. Layouts follow the UAS spec and Linux's
// include/linux/usb/uas.h. Multi-byte fields are big-endian.

public enum UAS {
    public enum IUID {
        public static let command: UInt8 = 0x01
        public static let sense: UInt8 = 0x03      // "Status IU" in Linux, "Sense IU" in the spec
        public static let response: UInt8 = 0x04
        public static let taskManagement: UInt8 = 0x05
        public static let readReady: UInt8 = 0x06
        public static let writeReady: UInt8 = 0x07
    }

    /// Sense IU header is 16 bytes; Linux allocates room for 96 bytes of sense data.
    public static let statusBufferLength = 16 + 96
    public static let commandIULength = 32

    /// Build a 32-byte Command IU for a CDB of up to 16 bytes, LUN 0, SIMPLE task attribute.
    public static func commandIU(tag: UInt16, cdb: [UInt8]) -> [UInt8] {
        precondition(!cdb.isEmpty && cdb.count <= 16, "CDB must be 1...16 bytes")
        precondition(tag != 0, "UAS tags are 1-based (tag == stream ID)")
        var iu = [UInt8](repeating: 0, count: commandIULength)
        iu[0] = IUID.command
        iu[2] = UInt8(tag >> 8); iu[3] = UInt8(tag & 0xFF)
        iu[4] = 0          // priority 0, task attribute SIMPLE
        iu[6] = 0          // additional CDB length (dwords << 2): none
        // bytes 8...15: LUN 0
        for (i, b) in cdb.enumerated() { iu[16 + i] = b }
        return iu
    }

    public enum StatusPipeIU: Equatable, Sendable {
        /// Command finished. `status` is the SCSI status (0 GOOD, 2 CHECK CONDITION, ...).
        case sense(tag: UInt16, statusQualifier: UInt16, status: UInt8, senseData: [UInt8])
        /// Task-management answer or a transport-level error (e.g. invalid IU, wrong LUN).
        case response(tag: UInt16, responseCode: UInt8)
        /// USB 2 (no streams) only: the device is ready to send data-in for this tag.
        case readReady(tag: UInt16)
        case writeReady(tag: UInt16)
        case unknown(id: UInt8)
        case truncated(Int)
    }

    /// Decode whatever arrived on the status pipe.
    public static func parseStatusPipe(_ b: [UInt8]) -> StatusPipeIU {
        guard b.count >= 4 else { return .truncated(b.count) }
        let tag = UInt16(b[2]) << 8 | UInt16(b[3])
        switch b[0] {
        case IUID.sense:
            guard b.count >= 16 else { return .truncated(b.count) }
            let qual = UInt16(b[4]) << 8 | UInt16(b[5])
            let declared = Int(UInt16(b[14]) << 8 | UInt16(b[15]))
            // Like Linux: if the declared length disagrees with what arrived, trust the smaller.
            let n = max(0, min(declared, b.count - 16))
            return .sense(tag: tag, statusQualifier: qual, status: b[6], senseData: Array(b[16..<(16 + n)]))
        case IUID.response:
            guard b.count >= 8 else { return .truncated(b.count) }
            return .response(tag: tag, responseCode: b[7])
        case IUID.readReady:
            return .readReady(tag: tag)
        case IUID.writeReady:
            return .writeReady(tag: tag)
        default:
            return .unknown(id: b[0])
        }
    }

    public static func responseCodeName(_ c: UInt8) -> String {
        switch c {
        case 0x00: return "TMF complete"
        case 0x02: return "invalid information unit"
        case 0x04: return "TMF not supported"
        case 0x05: return "TMF failed"
        case 0x08: return "TMF succeeded"
        case 0x09: return "incorrect LUN"
        case 0x0A: return "overlapped tag"
        default: return String(format: "response code 0x%02X", c)
        }
    }
}

import Foundation // String(format:)
