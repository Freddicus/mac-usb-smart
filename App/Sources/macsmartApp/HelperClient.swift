// Talks to the root helper: registers it, runs one job at a time, passes on its progress.

import AppCore
import Foundation
import Security
import ServiceManagement

enum HelperState: Equatable { case ready, needsApproval, notInstalled }

/// What reads drives. The real one is the helper; the demo one makes screenshots possible.
@MainActor protocol DriveReader: AnyObject {
    var state: HelperState { get }
    /// Installs the helper, or updates it after the app was updated. macOS may then ask the user to approve it.
    func install() async throws
    func remove() async throws
    func openApprovalSettings()
    func run(_ request: HelperRequest, progress: @escaping @MainActor (String) -> Void) async -> HelperReply
    func stop()
}

@MainActor final class HelperClient: DriveReader {
    private let service = SMAppService.daemon(plistName: HelperNames.propertyList)
    private var connection: NSXPCConnection?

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

    func stop() { (connection?.remoteObjectProxyWithErrorHandler { _ in } as? HelperService)?.stop() }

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
