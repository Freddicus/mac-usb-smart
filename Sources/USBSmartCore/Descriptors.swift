// Parse a raw USB configuration descriptor into interfaces, alternate settings and
// endpoints, including the two extras UAS needs: the SuperSpeed endpoint companion
// (MaxStreams) and the UAS pipe-usage descriptor (which endpoint is which pipe).

public struct EndpointInfo: Equatable, Sendable {
    public let address: UInt8
    public let attributes: UInt8
    public let maxPacketSize: UInt16
    /// From the SuperSpeed companion descriptor, bulk endpoints only: the endpoint supports
    /// 2^maxStreamsExponent streams. nil when there is no companion (USB 2 speeds).
    public var maxStreamsExponent: UInt8?
    /// From the UAS pipe-usage descriptor: 1 command, 2 status, 3 data-in, 4 data-out.
    public var pipeID: UInt8?

    public var isIn: Bool { address & 0x80 != 0 }
    public var isBulk: Bool { attributes & 0x03 == 0x02 }
    public var maxStreams: Int { maxStreamsExponent.map { $0 == 0 ? 0 : 1 << Int($0) } ?? 0 }
}

public struct InterfaceSetting: Equatable, Sendable {
    public let number: UInt8
    public let alternate: UInt8
    public let interfaceClass: UInt8
    public let subclass: UInt8
    public let interfaceProtocol: UInt8
    public var endpoints: [EndpointInfo]

    public var isMassStorageSCSI: Bool { interfaceClass == 0x08 && subclass == 0x06 }
    public var isBulkOnly: Bool { isMassStorageSCSI && interfaceProtocol == 0x50 }
    public var isUAS: Bool { isMassStorageSCSI && interfaceProtocol == 0x62 }
}

public enum UASPipe: UInt8, Sendable {
    case command = 1, status = 2, dataIn = 3, dataOut = 4
}

public struct UASLayout: Equatable, Sendable {
    public let interfaceNumber: UInt8
    public let alternate: UInt8
    public let command: EndpointInfo
    public let status: EndpointInfo
    public let dataIn: EndpointInfo
    public let dataOut: EndpointInfo

    /// Streams are used when the status and data-in endpoints both advertise them
    /// (i.e. the device is running at SuperSpeed). Otherwise the USB 2 READ READY flow.
    public var usesStreams: Bool { status.maxStreams > 0 && dataIn.maxStreams > 0 }
    public var maxStreams: Int { min(status.maxStreams, dataIn.maxStreams) }
}

public struct BulkOnlyLayout: Equatable, Sendable {
    public let interfaceNumber: UInt8
    public let alternate: UInt8
    public let bulkIn: EndpointInfo
    public let bulkOut: EndpointInfo
}

public enum DescriptorType {
    public static let interface: UInt8 = 0x04
    public static let endpoint: UInt8 = 0x05
    public static let pipeUsage: UInt8 = 0x24
    public static let superSpeedCompanion: UInt8 = 0x30
}

public enum Descriptors {
    /// Walk a configuration descriptor (as returned by GET_DESCRIPTOR(CONFIGURATION)).
    /// Malformed trailing data is ignored rather than trapping.
    public static func parse(configuration b: [UInt8]) -> [InterfaceSetting] {
        guard b.count >= 4 else { return [] }
        let total = min(b.count, Int(b[2]) | (Int(b[3]) << 8))
        var out: [InterfaceSetting] = []
        var off = 0
        while off + 2 <= total {
            let len = Int(b[off]), type = b[off + 1]
            if len < 2 || off + len > total { break }
            switch type {
            case DescriptorType.interface where len >= 9:
                out.append(InterfaceSetting(number: b[off + 2], alternate: b[off + 3], interfaceClass: b[off + 5],
                                            subclass: b[off + 6], interfaceProtocol: b[off + 7], endpoints: []))
            case DescriptorType.endpoint where len >= 7 && !out.isEmpty:
                out[out.count - 1].endpoints.append(EndpointInfo(
                    address: b[off + 2], attributes: b[off + 3],
                    maxPacketSize: UInt16(b[off + 4]) | (UInt16(b[off + 5]) << 8),
                    maxStreamsExponent: nil, pipeID: nil))
            case DescriptorType.superSpeedCompanion where len >= 6:
                if var ep = out.last?.endpoints.last, ep.isBulk {
                    ep.maxStreamsExponent = b[off + 3] & 0x1F
                    out[out.count - 1].endpoints[out[out.count - 1].endpoints.count - 1] = ep
                }
            case DescriptorType.pipeUsage where len >= 3:
                if var ep = out.last?.endpoints.last {
                    ep.pipeID = b[off + 2]
                    out[out.count - 1].endpoints[out[out.count - 1].endpoints.count - 1] = ep
                }
            default:
                break
            }
            off += len
        }
        return out
    }

    /// The first Bulk-Only alternate setting with one bulk IN and one bulk OUT endpoint.
    public static func bulkOnlyLayout(_ settings: [InterfaceSetting]) -> BulkOnlyLayout? {
        for s in settings where s.isBulkOnly {
            if let i = s.endpoints.first(where: { $0.isBulk && $0.isIn }),
               let o = s.endpoints.first(where: { $0.isBulk && !$0.isIn }) {
                return BulkOnlyLayout(interfaceNumber: s.number, alternate: s.alternate, bulkIn: i, bulkOut: o)
            }
        }
        return nil
    }

    /// The first UAS alternate setting whose four pipes are all identified, with the
    /// right directions (Linux's uas_find_endpoints requires all four too).
    public static func uasLayout(_ settings: [InterfaceSetting]) -> UASLayout? {
        for s in settings where s.isUAS {
            func pipe(_ p: UASPipe) -> EndpointInfo? { s.endpoints.first { $0.pipeID == p.rawValue && $0.isBulk } }
            guard let c = pipe(.command), !c.isIn,
                  let st = pipe(.status), st.isIn,
                  let di = pipe(.dataIn), di.isIn,
                  let dout = pipe(.dataOut), !dout.isIn else { continue }
            return UASLayout(interfaceNumber: s.number, alternate: s.alternate, command: c, status: st, dataIn: di, dataOut: dout)
        }
        return nil
    }
}
