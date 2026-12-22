// SCSI commands and SAT ATA PASS-THROUGH(16) CDBs, plus the read-only allowlist.
//
// Every command this tool can send is built here, and `ReadOnlyPolicy.check`
// must approve a CDB before the transport will send it. The transport also has
// no data-out path, so nothing can ever be written to the drive. The only commands
// that are more than a read start or stop a self-test, and they need extra permission.

/// A SCSI command descriptor block plus how many bytes the device should return.
public struct Command: Equatable, Sendable {
    public let name: String
    public let cdb: [UInt8]
    /// Bytes expected in the data-in phase (0 = no data phase).
    public let dataInLength: Int

    public init(name: String, cdb: [UInt8], dataInLength: Int) {
        self.name = name
        self.cdb = cdb
        self.dataInLength = dataInLength
    }
}

public enum SCSIOp {
    public static let testUnitReady: UInt8 = 0x00
    public static let requestSense: UInt8 = 0x03
    public static let inquiry: UInt8 = 0x12
    public static let ataPassThrough16: UInt8 = 0x85
}

public enum ATACmd {
    public static let identifyDevice: UInt8 = 0xEC
    public static let smart: UInt8 = 0xB0
    public static let readLogExt: UInt8 = 0x2F
}

public enum SMARTFeature {
    public static let readData: UInt8 = 0xD0
    public static let readThresholds: UInt8 = 0xD1
    public static let executeOffline: UInt8 = 0xD4
    public static let readLog: UInt8 = 0xD5
    public static let returnStatus: UInt8 = 0xDA
}

/// SAT protocol field values (SAT-3, table "PROTOCOL field").
enum SATProtocol: UInt8 {
    case nonData = 3
    case pioDataIn = 4
}

public enum Commands {
    public static func inquiry(allocation: UInt8 = 36) -> Command {
        Command(name: "INQUIRY", cdb: [SCSIOp.inquiry, 0, 0, 0, allocation, 0], dataInLength: Int(allocation))
    }

    public static func requestSense(allocation: UInt8 = 32) -> Command {
        Command(name: "REQUEST SENSE", cdb: [SCSIOp.requestSense, 0, 0, 0, allocation, 0], dataInLength: Int(allocation))
    }

    public static func testUnitReady() -> Command {
        Command(name: "TEST UNIT READY", cdb: [SCSIOp.testUnitReady, 0, 0, 0, 0, 0], dataInLength: 0)
    }

    /// ATA IDENTIFY DEVICE: 512 bytes in.
    public static func identifyDevice() -> Command {
        ataPassThrough16(name: "IDENTIFY DEVICE", proto: .pioDataIn, extend: false, checkCondition: false,
                         features: 0, count: 1, lba: 0, command: ATACmd.identifyDevice)
    }

    /// SMART READ DATA: 512 bytes in. LBA mid/high must carry the 0x4F/0xC2 SMART signature.
    public static func smartReadData() -> Command {
        ataPassThrough16(name: "SMART READ DATA", proto: .pioDataIn, extend: false, checkCondition: false,
                         features: UInt16(SMARTFeature.readData), count: 1, lba: smartSignatureLBA, command: ATACmd.smart)
    }

    /// SMART READ THRESHOLDS (obsolete in ACS but still widely supported): 512 bytes in.
    public static func smartReadThresholds() -> Command {
        ataPassThrough16(name: "SMART READ THRESHOLDS", proto: .pioDataIn, extend: false, checkCondition: false,
                         features: UInt16(SMARTFeature.readThresholds), count: 1, lba: smartSignatureLBA, command: ATACmd.smart)
    }

    /// SMART RETURN STATUS: no data. CK_COND is set so the device reports the ATA
    /// registers back in sense data; LBA mid/high then say whether a threshold was exceeded.
    public static func smartReturnStatus() -> Command {
        ataPassThrough16(name: "SMART RETURN STATUS", proto: .nonData, extend: false, checkCondition: true,
                         features: UInt16(SMARTFeature.returnStatus), count: 0, lba: smartSignatureLBA, command: ATACmd.smart)
    }

    /// SMART READ LOG for the self-test log (address 0x06): 512 bytes in.
    public static func smartReadSelfTestLog() -> Command {
        ataPassThrough16(name: "SMART READ LOG 0x06 (self-tests)", proto: .pioDataIn, extend: false, checkCondition: false,
                         features: UInt16(SMARTFeature.readLog), count: 1, lba: smartSignatureLBA | 0x06, command: ATACmd.smart)
    }

    /// SMART EXECUTE OFF-LINE IMMEDIATE: start a self-test. It runs inside the drive (off-line
    /// mode, never captive), and the drive keeps answering commands meanwhile.
    public static func startSelfTest(_ kind: SelfTestKind) -> Command {
        executeOffline(name: "START \(kind.rawValue.uppercased()) SELF-TEST", subcommand: kind.number)
    }

    /// SMART EXECUTE OFF-LINE IMMEDIATE: stop the running self-test.
    public static func abortSelfTest() -> Command { executeOffline(name: "ABORT SELF-TEST", subcommand: 0x7F) }

    private static func executeOffline(name: String, subcommand: UInt8) -> Command {
        ataPassThrough16(name: name, proto: .nonData, extend: false, checkCondition: false,
                         features: UInt16(SMARTFeature.executeOffline), count: 0, lba: smartSignatureLBA | UInt64(subcommand),
                         command: ATACmd.smart)
    }

    /// READ LOG EXT for one 512-byte page of a General Purpose Log (e.g. 0x04 Device Statistics).
    public static func readLogExt(log: UInt8, page: UInt16) -> Command {
        // LBA(7:0) = log address, LBA(15:8) = page(7:0), LBA(47:40) = page(15:8).
        let lba = UInt64(log) | (UInt64(page & 0xFF) << 8) | (UInt64(page >> 8) << 40)
        return ataPassThrough16(name: String(format: "READ LOG EXT 0x%02X page %d", log, page), proto: .pioDataIn,
                                extend: true, checkCondition: false, features: 0, count: 1, lba: lba,
                                command: ATACmd.readLogExt)
    }

    /// SMART commands put 0x4F in LBA(15:8) and 0xC2 in LBA(23:16).
    static let smartSignatureLBA: UInt64 = (0xC2 << 16) | (0x4F << 8)

    /// Build a SAT ATA PASS-THROUGH(16) CDB (opcode 0x85).
    static func ataPassThrough16(name: String, proto: SATProtocol, extend: Bool, checkCondition: Bool,
                                 features: UInt16, count: UInt16, lba: UInt64, command: UInt8) -> Command {
        var c = [UInt8](repeating: 0, count: 16)
        c[0] = SCSIOp.ataPassThrough16
        c[1] = (proto.rawValue << 1) | (extend ? 1 : 0)
        // byte 2: OFF_LINE(7:6)=0, CK_COND(5), T_TYPE(4)=0, T_DIR(3), BYT_BLOK(2), T_LENGTH(1:0)
        var b2: UInt8 = checkCondition ? 0x20 : 0
        if proto == .pioDataIn {
            b2 |= 0x08          // T_DIR = from device
            b2 |= 0x04          // BYT_BLOK = length is in 512-byte blocks
            b2 |= 0x02          // T_LENGTH = length is in the COUNT field
        }
        c[2] = b2
        c[3] = UInt8(features >> 8);  c[4] = UInt8(features & 0xFF)
        c[5] = UInt8(count >> 8);     c[6] = UInt8(count & 0xFF)
        c[7] = UInt8((lba >> 24) & 0xFF); c[8] = UInt8(lba & 0xFF)          // LBA(31:24), LBA(7:0)
        c[9] = UInt8((lba >> 32) & 0xFF); c[10] = UInt8((lba >> 8) & 0xFF)  // LBA(39:32), LBA(15:8)
        c[11] = UInt8((lba >> 40) & 0xFF); c[12] = UInt8((lba >> 16) & 0xFF) // LBA(47:40), LBA(23:16)
        c[13] = 0x40            // DEVICE: bit 6 (LBA) set, as smartmontools does
        c[14] = command
        c[15] = 0               // CONTROL
        let dataIn = proto == .pioDataIn ? Int(count) * 512 : 0
        return Command(name: name, cdb: c, dataInLength: dataIn)
    }
}

/// The only commands this tool is allowed to send. Anything else is refused before it
/// reaches the USB pipe.
public enum ReadOnlyPolicy {
    public enum Violation: Error, Equatable, CustomStringConvertible {
        case opcodeNotAllowed(UInt8)
        case ataCommandNotAllowed(command: UInt8, feature: UInt8)
        case notDataInOrNonData(protocolField: UInt8)
        case badLength(Int)

        public var description: String {
            switch self {
            case .opcodeNotAllowed(let op): return String(format: "SCSI opcode 0x%02X is not on the read-only allowlist", op)
            case .ataCommandNotAllowed(let c, let f): return String(format: "ATA command 0x%02X feature 0x%02X is not on the read-only allowlist", c, f)
            case .notDataInOrNonData(let p): return "SAT protocol \(p) is not PIO data-in or non-data"
            case .badLength(let n): return "CDB length \(n) is wrong"
            }
        }
    }

    /// `selfTests` also allows starting and stopping a self-test. Only `macsmart selftest` passes it.
    public static func check(_ cmd: Command, selfTests: Bool = false) throws {
        guard let op = cmd.cdb.first else { throw Violation.badLength(0) }
        switch op {
        case SCSIOp.testUnitReady, SCSIOp.requestSense, SCSIOp.inquiry:
            guard cmd.cdb.count == 6 else { throw Violation.badLength(cmd.cdb.count) }
        case SCSIOp.ataPassThrough16:
            guard cmd.cdb.count == 16 else { throw Violation.badLength(cmd.cdb.count) }
            let proto = (cmd.cdb[1] >> 1) & 0x0F
            guard proto == SATProtocol.pioDataIn.rawValue || proto == SATProtocol.nonData.rawValue else {
                throw Violation.notDataInOrNonData(protocolField: proto)
            }
            if proto == SATProtocol.pioDataIn.rawValue {
                // Data must flow from the device (T_DIR = 1).
                guard cmd.cdb[2] & 0x08 != 0 else { throw Violation.notDataInOrNonData(protocolField: proto) }
            }
            let ata = cmd.cdb[14], feature = cmd.cdb[4]
            let allowed: Bool
            switch ata {
            case ATACmd.identifyDevice, ATACmd.readLogExt:
                allowed = true
            case ATACmd.smart where feature == SMARTFeature.readLog:
                let log = Commands.smartReadSelfTestLog()
                allowed = cmd.cdb == log.cdb && cmd.dataInLength == log.dataInLength
            case ATACmd.smart where feature == SMARTFeature.executeOffline:
                // The neighbours of these run captive or vendor tests, so only exact copies pass.
                allowed = selfTests && [Commands.startSelfTest(.short), Commands.startSelfTest(.extended), Commands.abortSelfTest()]
                    .contains { $0.cdb == cmd.cdb && $0.dataInLength == cmd.dataInLength }
            case ATACmd.smart:
                allowed = [SMARTFeature.readData, SMARTFeature.readThresholds, SMARTFeature.returnStatus].contains(feature)
            default:
                allowed = false
            }
            guard allowed else { throw Violation.ataCommandNotAllowed(command: ata, feature: feature) }
        default:
            throw Violation.opcodeNotAllowed(op)
        }
    }
}

import Foundation // String(format:)
