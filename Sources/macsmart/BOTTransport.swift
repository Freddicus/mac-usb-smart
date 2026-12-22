// USB Mass Storage Bulk-Only Transport. Proven on a Realtek USB3 card reader (0bda:0306).
//
// Read-only by construction: no data-out path, and every command must pass
// ReadOnlyPolicy.check before its CBW is sent.

import Foundation
import IOKit
import IOUSBHost
import MacSmartCore

struct BOTOptions {
    /// Skip the Bulk-Only Mass Storage Reset at start.
    var skipReset = false
}

final class BOTTransport: Transport {
    let name = "Bulk-Only"
    private let adapter: CapturedAdapter
    private let interface: IOUSBHostInterface
    private let interfaceNumber: UInt8
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    private var tag: UInt32 = 0x5553_0001

    var allowSelfTests = false
    var usable: Bool { !interrupted }
    var timeout: TimeInterval {
        get { adapter.timeout }
        set { adapter.timeout = newValue }
    }
    var interrupted: Bool { adapter.interrupted }

    init(adapter: CapturedAdapter, options: BOTOptions) throws {
        self.adapter = adapter
        guard let layout = Descriptors.bulkOnlyLayout(adapter.settings) else { throw TransportError.noBulkOnlyAltSetting }
        interfaceNumber = layout.interfaceNumber
        interface = try adapter.openInterface(number: layout.interfaceNumber, alternate: layout.alternate)
        bulkIn = try interface.copyPipe(withAddress: Int(layout.bulkIn.address))
        bulkOut = try interface.copyPipe(withAddress: Int(layout.bulkOut.address))
        adapter.registerAbortable(bulkIn)
        adapter.registerAbortable(bulkOut)
        adapter.log(String(format: "Bulk-Only: bulk IN 0x%02x OUT 0x%02x", layout.bulkIn.address, layout.bulkOut.address))
        if options.skipReset { adapter.log("skipping initial reset recovery") } else { try resetRecovery() }
    }

    func interrupt() { adapter.interrupt() }
    func close() { adapter.close() }

    /// Run one command: CBW out, optional data in, CSW in.
    func execute(_ command: Command) throws -> CommandResult {
        do { try ReadOnlyPolicy.check(command, selfTests: allowSelfTests) } catch let v as ReadOnlyPolicy.Violation { throw TransportError.policy(v) }
        guard !interrupted else { throw TransportError.interrupted }

        tag &+= 1
        let cbw = BOT.commandBlockWrapper(tag: tag, command: command)
        adapter.log("-> \(command.name) cdb=\(hex(command.cdb)) in=\(command.dataInLength)")
        do {
            _ = try transfer(bulkOut, NSMutableData(data: Data(cbw)))
        } catch {
            try? resetRecovery()
            throw TransportError.pipe("command (\(command.name))", error)
        }

        var data: [UInt8] = []
        if command.dataInLength > 0 {
            let buf = NSMutableData(length: command.dataInLength)!
            do {
                let n = try transfer(bulkIn, buf)
                data = [UInt8](Data(referencing: buf).prefix(n))
            } catch where isStall(error) {
                // Device stalled the data phase; clear it and go on to read the status.
                adapter.log("   data phase stalled; clearing")
                try? bulkIn.clearStall()
            } catch {
                try? resetRecovery()
                throw TransportError.pipe("data-in (\(command.name))", error)
            }
        }

        let csw = try readCSW(command: command.name)
        adapter.log("<- status=\(csw.status) residue=\(csw.dataResidue) got=\(data.count)")
        if csw.status == .phaseError {
            try? resetRecovery()
            throw TransportError.phaseError(command.name)
        }
        return CommandResult(status: csw.status, data: data, sense: nil)
    }

    private func readCSW(command: String) throws -> BOT.CommandStatusWrapper {
        for attempt in 0..<2 {
            let buf = NSMutableData(length: BOT.cswLength)!
            do {
                let n = try transfer(bulkIn, buf)
                let bytes = [UInt8](Data(referencing: buf).prefix(n))
                do {
                    return try BOT.parseCSW(bytes, expectedTag: tag)
                } catch let e as BOT.CSWError {
                    try? resetRecovery()
                    throw TransportError.csw(e)
                }
            } catch let e as TransportError {
                throw e
            } catch where isStall(error) && attempt == 0 {
                adapter.log("   status phase stalled; clearing and retrying")
                try? bulkIn.clearStall()
            } catch {
                try? resetRecovery()
                throw TransportError.pipe("status (\(command))", error)
            }
        }
        try? resetRecovery()
        throw TransportError.protocolError("status phase for \(command) stalled twice")
    }

    /// Bulk-Only Mass Storage Reset, then clear both bulk endpoints (BOT spec 5.3.4).
    func resetRecovery() throws {
        guard !interrupted else { throw TransportError.interrupted }
        adapter.log("reset recovery")
        var req = IOUSBDeviceRequest()
        req.bmRequestType = 0x21   // host-to-device, class, interface
        req.bRequest = BOT.requestMassStorageReset
        req.wValue = 0
        req.wIndex = UInt16(interfaceNumber)
        req.wLength = 0
        do {
            try interface.__send(req, data: nil, bytesTransferred: nil, completionTimeout: 5)
            try bulkIn.clearStall()
            try bulkOut.clearStall()
        } catch {
            throw TransportError.pipe("reset recovery", error)
        }
    }

    private func transfer(_ pipe: IOUSBHostPipe, _ buf: NSMutableData) throws -> Int {
        guard !interrupted else { throw TransportError.interrupted }
        var n = 0
        let addr = UInt8(truncatingIfNeeded: pipe.endpointAddress)
        let t0 = Date()
        do {
            try pipe.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: adapter.timeout)
        } catch {
            adapter.log(String(format: "   ep 0x%02x: %d of %d bytes, %.0f ms, ERROR %@", addr, n, buf.length,
                               Date().timeIntervalSince(t0) * 1000, describe(error)))
            if interrupted { throw TransportError.interrupted }
            throw error
        }
        adapter.log(String(format: "   ep 0x%02x: %d of %d bytes, %.0f ms%@", addr, n, buf.length, Date().timeIntervalSince(t0) * 1000,
                           addr & 0x80 != 0 && n > 0 ? "  " + hex(Array([UInt8](Data(referencing: buf)).prefix(min(n, 16)))) + (n > 16 ? " ..." : "") : ""))
        return n
    }
}
