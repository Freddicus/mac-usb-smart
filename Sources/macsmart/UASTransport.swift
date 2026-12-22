// USB Attached SCSI (UAS) transport, one command at a time.
//
// References: the UAS spec (INCITS 471), Linux drivers/usb/storage/uas.c, and SeaBIOS
// src/hw/usb-uas.c (a simple polled host driver of the same shape as this one).
//
// Two modes, chosen from the endpoint descriptors:
// - SuperSpeed: USB 3 bulk streams. Tag == stream ID. Post the status read and the
//   data-in read on stream <tag> first, then send the Command IU (Linux does the same).
// - USB 2: no streams. Send the Command IU; the status pipe returns READ READY, then we
//   read the data-in pipe, then the status pipe again for the Sense IU.
//
// Read-only by construction: the data-out pipe is never opened, WRITE READY is treated as
// a protocol error, and every command must pass ReadOnlyPolicy.check.

import Foundation
import IOKit
import IOUSBHost
import MacSmartCore

/// One asynchronous transfer and its completion.
private final class PendingIO {
    let buffer: NSMutableData
    let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _status: IOReturn = 0
    private var _count = 0
    private var _completed = false

    init(length: Int) { buffer = NSMutableData(length: length)! }

    func complete(_ status: IOReturn, _ count: Int) {
        lock.withLock { _status = status; _count = count; _completed = true }
        done.signal()
    }

    var result: (completed: Bool, status: IOReturn, bytes: [UInt8]) {
        lock.withLock {
            (_completed, _status, _completed ? [UInt8](Data(referencing: buffer).prefix(_count)) : [])
        }
    }
}

final class UASTransport: Transport {
    let name: String
    private let adapter: CapturedAdapter
    private let layout: UASLayout
    private let interface: IOUSBHostInterface
    private let commandPipe: IOUSBHostPipe
    private let statusPipe: IOUSBHostPipe
    private let dataInPipe: IOUSBHostPipe
    private let usesStreams: Bool
    private var maxTag: UInt16 = 1
    private var nextTag: UInt16 = 1
    private var streams: [String: IOUSBHostStream] = [:]
    private var wedged = false

    var allowSelfTests = false
    var usable: Bool { !wedged && !interrupted }
    var timeout: TimeInterval {
        get { adapter.timeout }
        set { adapter.timeout = newValue }
    }
    var interrupted: Bool { adapter.interrupted }

    init(adapter: CapturedAdapter) throws {
        self.adapter = adapter
        guard let layout = Descriptors.uasLayout(adapter.settings) else { throw TransportError.noUASAltSetting }
        self.layout = layout
        interface = try adapter.openInterface(number: layout.interfaceNumber, alternate: layout.alternate)
        commandPipe = try interface.copyPipe(withAddress: Int(layout.command.address))
        statusPipe = try interface.copyPipe(withAddress: Int(layout.status.address))
        dataInPipe = try interface.copyPipe(withAddress: Int(layout.dataIn.address))
        // The data-out pipe is deliberately never opened.
        usesStreams = layout.usesStreams
        if usesStreams {
            do {
                try statusPipe.enableStreams()
                try dataInPipe.enableStreams()
            } catch {
                throw TransportError.pipe("enabling USB 3 streams", error)
            }
        } else {
            maxTag = 16
        }
        name = usesStreams ? "UAS (USB 3 streams)" : "UAS (USB 2, no streams)"
        if usesStreams {
            // The descriptor's MaxStreams is only the device's side; the host controller may
            // allow fewer (copyStream returns nil). Open them now, like Linux sizes its queue
            // from usb_alloc_streams, and use only the IDs that worked on both pipes.
            var usable: UInt16 = 0
            for t in 1...UInt16(min(layout.maxStreams, 16)) {
                guard (try? stream(statusPipe, t)) != nil, (try? stream(dataInPipe, t)) != nil else { break }
                usable = t
            }
            guard usable > 0 else {
                throw TransportError.protocolError("the host controller would not open stream 1 on the status and data-in pipes")
            }
            maxTag = usable
        }
        for p in [commandPipe, statusPipe, dataInPipe] { adapter.registerAbortable(p) }
        adapter.log(String(format: "%@: command 0x%02x, status 0x%02x, data-in 0x%02x; tags 1...%d",
                           name, layout.command.address, layout.status.address, layout.dataIn.address, maxTag))
    }

    func interrupt() { adapter.interrupt() }
    func close() { adapter.close() }

    func execute(_ command: Command) throws -> CommandResult {
        do { try ReadOnlyPolicy.check(command, selfTests: allowSelfTests) } catch let v as ReadOnlyPolicy.Violation { throw TransportError.policy(v) }
        guard !interrupted else { throw TransportError.interrupted }
        guard !wedged else { throw TransportError.wedged }

        let tag = nextTag
        nextTag = nextTag >= maxTag ? 1 : nextTag + 1
        adapter.log("-> \(command.name) tag=\(tag) cdb=\(hex(command.cdb)) in=\(command.dataInLength)")
        let iu = UAS.commandIU(tag: tag, cdb: command.cdb)
        do {
            return usesStreams ? try executeWithStreams(command, tag: tag, iu: iu)
                               : try executeWithoutStreams(command, tag: tag, iu: iu)
        } catch let e as TransportError {
            if case .interrupted = e {} else { wedged = true }
            throw e
        } catch {
            wedged = true
            throw error
        }
    }

    // MARK: SuperSpeed, streams

    private func executeWithStreams(_ command: Command, tag: UInt16, iu: [UInt8]) throws -> CommandResult {
        let statusStream = try stream(statusPipe, tag)
        let status = PendingIO(length: UAS.statusBufferLength)
        try enqueue(status, on: statusStream, what: "status read")

        var data: PendingIO? = nil
        if command.dataInLength > 0 {
            let d = PendingIO(length: command.dataInLength)
            try enqueue(d, on: try stream(dataInPipe, tag), what: "data-in read")
            data = d
        }

        try sendCommandIU(iu, command: command)

        guard wait(status, "status IU for \(command.name)") else {
            throw interrupted ? TransportError.interrupted : TransportError.timeout("the status IU for \(command.name)")
        }
        let st = status.result
        log("status", st)
        guard st.status == 0 else { throw TransportError.pipe("status read (\(command.name))", ioError(st.status)) }

        let (scsiStatus, sense) = try interpretFinalStatus(st.bytes, tag: tag, command: command)

        var bytes: [UInt8] = []
        if let data {
            // Data normally completes before the status. If the command failed, the device
            // may never send data; the task is over, so its stream is inactive and can be aborted.
            if scsiStatus != 0, data.result.completed == false {
                try? stream(dataInPipe, tag).abort(with: .asynchronous)
            }
            if wait(data, "data-in for \(command.name)", timeout: scsiStatus == 0 ? adapter.timeout : 2) {
                let r = data.result
                log("data-in", r)
                if r.status == 0 { bytes = r.bytes }
                else if isStall(r.status) { try? dataInPipe.clearStall() }
                else if scsiStatus == 0 { throw TransportError.pipe("data-in (\(command.name))", ioError(r.status)) }
            } else if interrupted {
                throw TransportError.interrupted
            } else if scsiStatus == 0 {
                throw TransportError.timeout("data-in for \(command.name)")
            } else {
                // The command failed and its data read is still queued on stream <tag>.
                // Reusing that stream could hand stale buffers to a later command, so stop here.
                adapter.log("   data-in read for failed tag \(tag) is still pending; no further commands")
                wedged = true
            }
        }
        return CommandResult(status: scsiStatus == 0 ? .passed : .failed, data: bytes, sense: sense)
    }

    private func stream(_ pipe: IOUSBHostPipe, _ tag: UInt16) throws -> IOUSBHostStream {
        let key = "\(pipe.endpointAddress):\(tag)"
        if let s = streams[key] { return s }
        do {
            let s = try pipe.copyStream(withStreamID: Int(tag))
            streams[key] = s
            return s
        } catch {
            throw TransportError.pipe(String(format: "opening stream %d on endpoint 0x%02x", tag, pipe.endpointAddress), error)
        }
    }

    private func enqueue(_ p: PendingIO, on s: IOUSBHostStream, what: String) throws {
        do {
            try s.enqueueIORequest(with: p.buffer) { status, n in p.complete(status, Int(n)) }
        } catch {
            throw TransportError.pipe(what, error)
        }
    }

    // MARK: USB 2, no streams

    private func executeWithoutStreams(_ command: Command, tag: UInt16, iu: [UInt8]) throws -> CommandResult {
        let first = PendingIO(length: UAS.statusBufferLength)
        do {
            try statusPipe.enqueueIORequest(with: first.buffer, completionTimeout: adapter.timeout) { s, n in first.complete(s, Int(n)) }
        } catch {
            throw TransportError.pipe("status read", error)
        }
        try sendCommandIU(iu, command: command)
        guard wait(first, "first status IU for \(command.name)") else {
            throw interrupted ? TransportError.interrupted : TransportError.timeout("the status pipe for \(command.name)")
        }
        let r1 = first.result
        log("status", r1)
        guard r1.status == 0 else { throw TransportError.pipe("status read (\(command.name))", ioError(r1.status)) }

        switch UAS.parseStatusPipe(r1.bytes) {
        case .readReady(let t):
            guard t == tag else { throw TransportError.protocolError("READ READY for tag \(t), expected \(tag)") }
            guard command.dataInLength > 0 else { throw TransportError.protocolError("READ READY for a command with no data") }
            let buf = NSMutableData(length: command.dataInLength)!
            var n = 0
            do {
                try dataInPipe.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: adapter.timeout)
            } catch where isStall(error) {
                // The bridge refused the data phase; clear it and still collect the Sense IU.
                adapter.log("   data-in stalled; clearing")
                try? dataInPipe.clearStall()
                n = 0
            } catch {
                if interrupted { throw TransportError.interrupted }
                throw TransportError.pipe("data-in (\(command.name))", error)
            }
            let bytes = [UInt8](Data(referencing: buf).prefix(n))
            adapter.log("   data-in: \(n) bytes  \(hex(Array(bytes.prefix(16))))\(n > 16 ? " ..." : "")")
            let sbuf = NSMutableData(length: UAS.statusBufferLength)!
            var sn = 0
            do {
                try statusPipe.__sendIORequest(with: sbuf, bytesTransferred: &sn, completionTimeout: adapter.timeout)
            } catch {
                throw TransportError.pipe("final status read (\(command.name))", error)
            }
            let sbytes = [UInt8](Data(referencing: sbuf).prefix(sn))
            adapter.log("   status: \(sn) bytes  \(hex(sbytes))")
            let (scsiStatus, sense) = try interpretFinalStatus(sbytes, tag: tag, command: command)
            return CommandResult(status: scsiStatus == 0 ? .passed : .failed, data: bytes, sense: sense)
        case .writeReady:
            throw TransportError.protocolError("device asked for data-out; this tool never sends data")
        default:
            let (scsiStatus, sense) = try interpretFinalStatus(r1.bytes, tag: tag, command: command)
            return CommandResult(status: scsiStatus == 0 ? .passed : .failed, data: [], sense: sense)
        }
    }

    // MARK: Shared

    private func sendCommandIU(_ iu: [UInt8], command: Command) throws {
        let buf = NSMutableData(data: Data(iu))
        var n = 0
        do {
            try commandPipe.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: adapter.timeout)
        } catch {
            if interrupted { throw TransportError.interrupted }
            throw TransportError.pipe("command IU (\(command.name))", error)
        }
        adapter.log("   command IU: \(n) of \(iu.count) bytes")
    }

    /// The status pipe's last word for a command must be a Sense IU for our tag.
    private func interpretFinalStatus(_ bytes: [UInt8], tag: UInt16, command: Command) throws -> (UInt8, [UInt8]) {
        switch UAS.parseStatusPipe(bytes) {
        case .sense(let t, let qual, let status, let sense):
            guard t == tag else { throw TransportError.protocolError("Sense IU for tag \(t), expected \(tag)") }
            adapter.log(String(format: "<- SCSI status 0x%02x qualifier 0x%04x, %d bytes of sense", status, qual, sense.count))
            return (status, sense)
        case .response(let t, let code):
            throw TransportError.protocolError("Response IU for tag \(t): \(UAS.responseCodeName(code))")
        case .readReady, .writeReady:
            throw TransportError.protocolError("unexpected READ/WRITE READY in \(UAS.parseStatusPipe(bytes))")
        case .unknown(let id):
            throw TransportError.protocolError(String(format: "unknown IU 0x%02x on the status pipe", id))
        case .truncated(let n):
            throw TransportError.protocolError("status IU only \(n) bytes")
        }
    }

    /// Wait in short slices so Ctrl-C is noticed promptly. Streams have no built-in timeout.
    private func wait(_ p: PendingIO, _ what: String, timeout: TimeInterval? = nil) -> Bool {
        let deadline = Date().addingTimeInterval(timeout ?? adapter.timeout)
        while Date() < deadline {
            if p.done.wait(timeout: .now() + 0.2) == .success { return true }
            if interrupted { return false }
        }
        adapter.log("   timed out waiting for \(what)")
        return false
    }

    private func log(_ what: String, _ r: (completed: Bool, status: IOReturn, bytes: [UInt8])) {
        adapter.log("   \(what): \(r.bytes.count) bytes, \(ioReturnName(r.status))  \(hex(Array(r.bytes.prefix(32))))\(r.bytes.count > 32 ? " ..." : "")")
    }

    private func ioError(_ status: IOReturn) -> NSError {
        NSError(domain: "IOReturn", code: Int(status), userInfo: [NSLocalizedDescriptionKey: ioReturnName(status)])
    }
}
