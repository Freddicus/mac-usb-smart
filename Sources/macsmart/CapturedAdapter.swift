// Captures a USB mass-storage adapter away from macOS and opens its storage interface.
// Shared by both transports (Bulk-Only and UAS): capture, descriptor parsing, interface
// lookup, alternate-setting selection, interruption and release.

import Foundation
import IOKit
import IOUSBHost
import MacSmartCore
import MacSmartDevices

enum TransportError: Error, CustomStringConvertible {
    case notRoot
    case captureFailed(Error)
    case noMassStorageInterface
    case noBulkOnlyAltSetting
    case noUASAltSetting
    case pipe(String, Error)
    case csw(BOT.CSWError)
    case phaseError(String)
    case policy(ReadOnlyPolicy.Violation)
    case interrupted
    case timeout(String)
    case protocolError(String)
    case wedged

    var description: String {
        switch self {
        case .notRoot: return "must run as root (sudo) to capture the adapter"
        case .captureFailed(let e): return "could not capture the adapter: \(describe(e))"
        case .noMassStorageInterface: return "the adapter has no usable mass-storage interface"
        case .noBulkOnlyAltSetting: return "the adapter has no Bulk-Only alternate setting"
        case .noUASAltSetting: return "the adapter has no UAS alternate setting with all four pipes"
        case .pipe(let what, let e): return "USB \(what) failed: \(describe(e))"
        case .csw(let e): return "bad status wrapper from the adapter: \(e)"
        case .phaseError(let cmd): return "the adapter reported a phase error on \(cmd)"
        case .policy(let v): return "refused by the read-only policy: \(v)"
        case .interrupted: return "interrupted"
        case .timeout(let what): return "timed out waiting for \(what)"
        case .protocolError(let what): return "protocol error: \(what)"
        case .wedged: return "an earlier command timed out; not sending more to this adapter"
        }
    }
}

/// "Unable to send IO. [IOUSBHostErrorDomain 0xe00002d6 kIOReturnTimeout]"
func describe(_ error: Error) -> String {
    let e = error as NSError
    return String(format: "%@ [%@ %@]", e.localizedDescription, e.domain, ioReturnName(Int32(truncatingIfNeeded: e.code)))
}

func ioReturnName(_ r: Int32) -> String {
    let code = UInt32(bitPattern: r)
    let names: [UInt32: String] = [
        0x0000_0000: "kIOReturnSuccess",
        0xE000_02D6: "kIOReturnTimeout", 0xE000_02EB: "kIOReturnAborted", 0xE000_02ED: "kIOReturnNotResponding",
        0xE000_02C5: "kIOReturnExclusiveAccess", 0xE000_02C0: "kIOReturnNoDevice", 0xE000_02C2: "kIOReturnBadArgument",
        0xE000_02BC: "kIOReturnError", 0xE000_02CD: "kIOReturnNotOpen", 0xE000_02D8: "kIOReturnUnderrun",
        0xE000_02E8: "kIOReturnOverrun", 0xE000_02C7: "kIOReturnUnsupported",
        0xE000_404F: "kIOUSBPipeStalled", 0xE000_4051: "kIOUSBTransactionTimeout",
        0xE000_4061: "kIOUSBNotSent1Err", 0xE000_4057: "kIOUSBNotSent2Err",
        0xE000_5000: "kUSBHostReturnPipeStalled",
    ]
    return String(format: "0x%08x", code) + (names[code].map { " " + $0 } ?? "")
}

/// IOUSBHost reports stalls as kUSBHostReturnPipeStalled (0xE0005000); the older USB
/// family used kIOUSBPipeStalled (0xE000404F). Accept both.
func isStall(_ code: Int32) -> Bool {
    let c = UInt32(bitPattern: code)
    return c == 0xE000_5000 || c == 0xE000_404F
}

func isStall(_ error: Error) -> Bool { isStall(Int32(truncatingIfNeeded: (error as NSError).code)) }

struct CaptureOptions {
    var timeout: TimeInterval = 60
    /// Re-select the USB configuration after capture (SET_CONFIGURATION, no driver matching).
    var reconfigure = false
}

final class CapturedAdapter {
    let device: IOUSBHostDevice
    let settings: [InterfaceSetting]
    let configurationBytes: [UInt8]
    private(set) var interface: IOUSBHostInterface?
    private var openInterfaceNumber: UInt8?
    private let lock = NSLock()
    private var destroyed = false
    private var _interrupted = false
    private var abortables: [IOUSBHostPipe] = []
    let verbose: Bool
    /// Per transfer. Main thread only.
    var timeout: TimeInterval

    var interrupted: Bool { lock.withLock { _interrupted } }

    init(service: io_service_t, verbose: Bool, options: CaptureOptions) throws {
        self.verbose = verbose
        self.timeout = options.timeout
        guard getuid() == 0 else { throw TransportError.notRoot }
        do {
            device = try IOUSBHostDevice(__ioService: service, options: [.deviceCapture], queue: nil, interestHandler: nil)
        } catch {
            throw TransportError.captureFailed(error)
        }
        guard let cfg = device.configurationDescriptor else {
            device.destroy()
            throw TransportError.noMassStorageInterface
        }
        configurationBytes = [UInt8](UnsafeRawBufferPointer(start: UnsafeRawPointer(cfg), count: Int(cfg.pointee.wTotalLength)))
        settings = Descriptors.parse(configuration: configurationBytes)
        if verbose {
            log("captured; configuration descriptor (\(configurationBytes.count) bytes): \(hex(configurationBytes))")
            for s in settings {
                log(String(format: "  interface %d alt %d class %02x/%02x/%02x", s.number, s.alternate, s.interfaceClass, s.subclass, s.interfaceProtocol))
                for e in s.endpoints {
                    log(String(format: "    ep 0x%02x %@ mps %d streams %d pipe %@", e.address, e.isBulk ? "bulk" : "other",
                               e.maxPacketSize, e.maxStreams, e.pipeID.map { "\($0)" } ?? "-"))
                }
            }
        }
        if options.reconfigure {
            log("re-selecting configuration \(cfg.pointee.bConfigurationValue) without driver matching")
            do { try device.__configure(withValue: Int(cfg.pointee.bConfigurationValue), matchInterfaces: false) } catch {
                device.destroy()
                throw TransportError.pipe("SET_CONFIGURATION", error)
            }
        }
    }

    deinit { close() }

    /// Open the interface and select an alternate setting. Always sends SET_INTERFACE, which
    /// also resets the endpoints.
    func openInterface(number: UInt8, alternate: UInt8) throws -> IOUSBHostInterface {
        // Already open (e.g. falling back from UAS to Bulk-Only): just switch alternate setting.
        if let iface = interface, openInterfaceNumber == number {
            try iface.selectAlternateSetting(Int(alternate))
            log("interface \(number) alt \(alternate) selected")
            return iface
        }
        func find() -> io_service_t? {
            var svc: io_service_t? = nil
            forEachChild(of: device.ioService) { child in
                if svc == nil, registryClass(child) == "IOUSBHostInterface",
                   (registryProperty(child, "bInterfaceNumber") as? Int) == Int(number) {
                    IOObjectRetain(child)
                    svc = child
                }
            }
            return svc
        }
        var svc = find()
        if svc == nil {
            // Capture normally leaves interface objects in place; if not, re-select the
            // configuration without driver matching and wait for them to appear.
            log("interface \(number) not found; re-selecting the configuration")
            if let cfg = device.configurationDescriptor {
                try device.__configure(withValue: Int(cfg.pointee.bConfigurationValue), matchInterfaces: false)
            }
            for _ in 0..<20 where svc == nil {
                Thread.sleep(forTimeInterval: 0.1)
                svc = find()
            }
        }
        guard var svc else { throw TransportError.noMassStorageInterface }
        defer { IOObjectRelease(svc) }
        // Right after capture, macOS may still be tearing down its own drivers on this interface
        // (for example while an AppleRAID set above it is dismantled); creating ours then fails.
        // Retry for a few seconds, looking the interface up again each time.
        var iface: IOUSBHostInterface? = nil
        var lastError: Error? = nil
        for attempt in 0..<10 where iface == nil {
            if attempt > 0 {
                if interrupted { throw TransportError.interrupted }
                Thread.sleep(forTimeInterval: 0.3)
                if let fresh = find() { IOObjectRelease(svc); svc = fresh }
            }
            do { iface = try IOUSBHostInterface(__ioService: svc, options: [], queue: nil, interestHandler: nil) } catch {
                lastError = error
                log("opening interface \(number) failed (attempt \(attempt + 1)): \(describe(error))")
            }
        }
        guard let iface else { throw TransportError.pipe("opening the USB interface", lastError ?? TransportError.noMassStorageInterface) }
        interface = iface
        openInterfaceNumber = number
        try iface.selectAlternateSetting(Int(alternate))
        log("interface \(number) alt \(alternate) selected")
        return iface
    }

    /// Pipes registered here get aborted on Ctrl-C.
    func registerAbortable(_ pipe: IOUSBHostPipe) { lock.withLock { abortables.append(pipe) } }

    /// Release the adapter. macOS resets it and re-attaches its own drivers. Main thread only;
    /// safe to call more than once.
    func close() {
        let first: Bool = lock.withLock {
            if destroyed { return false }
            destroyed = true
            return true
        }
        guard first else { return }
        interface?.destroy()
        device.destroy()
        log("released")
    }

    /// From the SIGINT handler: flag and abort in-flight transfers; the main thread tears down.
    func interrupt() {
        let pipes: [IOUSBHostPipe]? = lock.withLock {
            _interrupted = true
            return destroyed ? nil : abortables
        }
        for p in pipes ?? [] { try? p.__abort(with: .asynchronous) }
    }

    func log(_ s: String) {
        if verbose { status("  [usb] " + s) }   // write(2): safe even if the terminal is gone
    }
}

func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// What every transport returns for one command.
struct CommandResult {
    /// Bulk-Only CSW status or UAS SCSI status mapped onto passed / failed.
    let status: BOT.CSWStatus
    let data: [UInt8]
    /// UAS delivers sense data with the status; Bulk-Only needs a separate REQUEST SENSE.
    let sense: [UInt8]?
}

protocol Transport: AnyObject {
    var name: String { get }
    var interrupted: Bool { get }
    /// Let commands that start or stop a self-test through ReadOnlyPolicy. Off unless `selftest` is running one.
    var allowSelfTests: Bool { get set }
    /// False once the adapter can't take more commands until it is released (UAS can't recover from a timeout).
    var usable: Bool { get }
    /// Per transfer, in seconds.
    var timeout: TimeInterval { get set }
    func execute(_ command: Command) throws -> CommandResult
    func interrupt()
    func close()
}
