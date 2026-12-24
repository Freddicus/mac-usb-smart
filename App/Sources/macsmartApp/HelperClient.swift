// Talks to the root helper: registers it, runs one job at a time, passes on its progress.

import AppCore
import Darwin
import Foundation
import MacSmartRescue
import Security
import ServiceManagement

enum HelperState: Equatable { case ready, needsApproval, notInstalled }

/// A line to a disk: `close` ends the root process at the other end.
struct DeviceLink {
    let source: ByteSource
    let close: () -> Void
}
enum LinkReply {
    case open(DeviceLink)
    case denied, stopped
    case failed(String)
}

/// What reads drives. The real one is the helper; the demo one makes screenshots possible.
@MainActor protocol DriveReader: AnyObject {
    var state: HelperState { get }
    /// Installs the helper, or updates it after the app was updated. macOS may then ask the user to approve it.
    func install() async throws
    func remove() async throws
    func openApprovalSettings()
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply
    func stop()
    /// For a rescue: the disk's bytes, until the link is closed. Nothing else can run meanwhile.
    func link(disk: UInt16) async -> LinkReply
    /// Gives up on a link that isn't there yet.
    func stopLinking()
}

@MainActor final class HelperClient: DriveReader {
    private let service = SMAppService.daemon(plistName: HelperNames.propertyList)
    private var connection: NSXPCConnection?
    private var stopped = false
    private var linksOpen = 0
    private var waitingLine: Int32?
    private var stoppedLine = false

    var state: HelperState {
        switch service.status {
        case .enabled: .ready
        case .requiresApproval: .needsApproval
        default: .notInstalled
        }
    }

    func openApprovalSettings() { SMAppService.openSystemSettingsLoginItems() }

    func install() async throws {
        if service.status == .enabled {
            // launchd keeps running the old helper until it's registered again.
            guard await installedVersion() != Bundle.main.build else { return }
            try await service.unregister()
        }
        try await register()
        // Registered but unable to start: say so here, or the read would wait for it forever.
        if service.status == .enabled, await installedVersion() == nil { throw HelperProblem.doesNotStart }
    }

    enum HelperProblem: LocalizedError {
        case doesNotStart
        var errorDescription: String? { "It doesn’t start. Move macsmart to the Applications folder, open it again and retry." }
    }

    private func register() async throws {
        for attempt in 1... {
            do { return try service.register() } catch {
                if service.status == .requiresApproval { return }
                // Right after unregistering, macOS can still be busy taking the old one down.
                guard attempt < 5 else { throw error }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func remove() async throws { try await service.unregister() }

    private func installedVersion() async -> String? {
        let c = connect(listener: nil)
        defer { c.invalidate() }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let helper = c.remoteObjectProxyWithErrorHandler { _ in once.resume(nil) } as? HelperService
            guard let helper else { return once.resume(nil) }
            helper.version { once.resume($0) }
            // launchd holds the message for a helper that can't start.
            DispatchQueue.global().asyncAfter(deadline: .now() + 8) { once.resume(nil) }
        }
    }

    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply {
        stopped = false
        await lastLinkToEnd()
        guard !stopped else { return HelperReply(outcome: .stopped) }
        let c = connect(listener: Listener(progress))
        connection = c
        defer { connection = nil; c.invalidate() }
        let answer: Data? = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            let helper = c.remoteObjectProxyWithErrorHandler { _ in once.resume(nil) } as? HelperService
            guard let helper, let message = try? request.encoded() else { return once.resume(nil) }
            helper.run(message) { once.resume($0) }
        }
        return answer.flatMap { try? HelperReply(decoding: $0) }
            ?? HelperReply(outcome: .failed, message: "macsmart lost contact with its helper. If a volume is missing, unplug the adapter and plug it back in.")
    }

    /// The app's end of a line to `macsmart serve`, which hands out the disk's bytes.
    func link(disk: UInt16) async -> LinkReply {
        stoppedLine = false
        // However long that takes: a read from a failing device can hang for minutes, and the helper refuses until it ends.
        while linksOpen > 0, !stoppedLine { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !stoppedLine else { return .stopped }
        var ends: [Int32] = [0, 0]
        guard let message = try? HelperRequest(serveDisk: disk).encoded(), socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else {
            return .failed("macsmart couldn’t open a line to its helper.")
        }
        for e in ends { _ = fcntl(e, F_SETFD, FD_CLOEXEC) }
        let mine = ends[0], theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        // For `stop`, while there is only somebody waiting at the other one.
        let handle = dup(mine)
        waitingLine = handle
        defer { waitingLine = nil; close(handle) }
        let c = connect(listener: nil)
        linksOpen += 1
        let ended = Task { () -> HelperReply? in
            let data: Data? = await withCheckedContinuation { continuation in
                let once = Once(continuation)
                let helper = c.remoteObjectProxyWithErrorHandler { _ in once.resume(nil) } as? HelperService
                if let helper { helper.serve(message, over: theirs) { once.resume($0) } } else { once.resume(nil) }
                // The helper has one of its own by now, and must be the only one, or nobody would notice its end.
                try? theirs.close()
            }
            c.invalidate()
            self.linksOpen -= 1
            return data.flatMap { try? HelperReply(decoding: $0) }
        }
        // The first time, this takes until the user has answered macOS's question.
        let source: ServedSource? = await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: ServedSource(fileDescriptor: mine)) }
        }
        if let source { return .open(DeviceLink(source: source) { source.close() }) }
        if stoppedLine { c.invalidate(); return .stopped }
        guard let reply = await ended.value else { return .failed("macsmart lost contact with its helper.") }
        switch reply.outcome {
        case .denied: return .denied
        case .stopped: return .stopped
        case .failed, .report: return .failed(ReportText.sentence(reply.message ?? "the reading part ended unexpectedly"))
        }
    }

    /// The helper does one thing at a time, and needs a moment after a line is closed.
    private func lastLinkToEnd() async {
        for _ in 0..<50 where linksOpen > 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    func stopLinking() {
        stoppedLine = true
        if let line = waitingLine { shutdown(line, SHUT_RDWR) }
    }

    func stop() {
        stopped = true
        (connection?.remoteObjectProxyWithErrorHandler { _ in } as? HelperService)?.stop()
    }

    private func connect(listener: Listener?) -> NSXPCConnection {
        let c = NSXPCConnection(machServiceName: HelperNames.service, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: HelperService.self)
        if let listener {
            c.exportedInterface = NSXPCInterface(with: HelperListener.self)
            c.exportedObject = listener
        }
        // Only believe a helper from the same maker.
        if let team = Bundle.main.signingTeam {
            c.setCodeSigningRequirement(HelperNames.requirement(identifier: HelperNames.service, team: team))
        }
        c.resume()
        return c
    }

    private final class Listener: NSObject, HelperListener {
        private let report: @MainActor (String) -> Void
        init(_ report: @escaping @MainActor (String) -> Void) { self.report = report }
        func progress(_ line: String) {
            let report = report
            DispatchQueue.main.async { MainActor.assumeIsolated { report(line) } }
        }
    }
}

/// The reply and the error handler can both come; only the first counts.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?
    init(_ c: CheckedContinuation<T?, Never>) { continuation = c }
    func resume(_ value: T?) {
        let c: CheckedContinuation<T?, Never>? = lock.withLock { defer { continuation = nil }; return continuation }
        c?.resume(returning: value)
    }
}

extension Bundle {
    /// Differs in every build, so that a new app never talks to an old helper.
    var build: String { object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    var signingTeam: String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
