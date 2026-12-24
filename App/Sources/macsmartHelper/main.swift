// macsmart's root helper. launchd starts it when the app asks for it, once the user has approved it
// in System Settings. It does one thing: run the `macsmart` command that ships in the same app, with
// arguments that HelperRequest builds, and hand back the result.
//
// - Only our app can connect: macOS checks its code signature on every message.
// - The command is copied to a folder only root can write, and the copy's signature is checked before
//   it runs, because the app itself may sit in a folder that users can change.
// - The command does its own cleanup. Stopping a job is an interrupt, exactly like Ctrl-C.

import AppCore
import Foundation
import Security

func log(_ s: String) { NSLog("%@", s) }

/// The team that signed this helper, or nil if nobody did.
func ownTeam() -> String? {
    var code: SecCode?
    var still: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &still) == errSecSuccess, let still,
          SecCodeCopySigningInformation(still, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), !team.isEmpty else { return nil }
    return team
}

func isSigned(_ url: URL, as requirement: String) -> Bool {
    var code: SecStaticCode?
    var wanted: SecRequirement?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(requirement as CFString, [], &wanted) == errSecSuccess, let wanted else { return false }
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
    return SecStaticCodeCheckValidity(code, flags, wanted) == errSecSuccess
}

/// Runs the command in a private folder, and removes the folder afterwards.
func runCommand(_ request: HelperRequest, for user: uid_t, job: CommandRun, team: String, socket: FileHandle?, progress: (String) -> Void) -> HelperReply {
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: "/var/root/macsmart-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: folder) }
    let command = folder.appendingPathComponent("macsmart")
    let pages = folder.appendingPathComponent("pages", isDirectory: true)
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/macsmart"), to: command)
    } catch {
        return HelperReply(outcome: .failed, message: "The helper could not prepare the read: \(error.localizedDescription)")
    }
    // A link would be checked now and followed later, when it may lead somewhere else.
    guard (try? fm.attributesOfItem(atPath: command.path))?[.type] as? FileAttributeType == .typeRegular,
          isSigned(command, as: HelperNames.requirement(identifier: HelperNames.commandIdentifier, team: team)) else {
        return HelperReply(outcome: .failed, message: "Part of the app was changed after it was signed. Reinstall macsmart.")
    }
    // A downloaded app is quarantined, and so is the copy. The user has already let the app run, and this is
    // the program that came with it, so macOS needn't judge it again as a loose file from the internet.
    removexattr(command.path, "com.apple.quarantine", XATTR_NOFOLLOW)
    let (tool, arguments) = CommandRun.inSession(of: user, command, request.arguments(dumpDirectory: pages.path))
    return job.run(tool, arguments: arguments, pages: pages, socket: socket, progress: progress)
}

final class Helper: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let team: String
    private let lock = NSLock()
    private var current: (job: CommandRun, owner: ObjectIdentifier)?
    private var terminating = false
    private var lastUse = Date()

    init(team: String) { self.team = team }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(HelperNames.requirement(identifier: HelperNames.appIdentifier, team: team))
        connection.exportedInterface = NSXPCInterface(with: HelperService.self)
        connection.exportedObject = Session(helper: self, connection: connection)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperListener.self)
        // If the app quits or crashes, put the drive back.
        let owner = ObjectIdentifier(connection)
        connection.invalidationHandler = { [weak self] in self?.stop(owner: owner) }
        connection.interruptionHandler = { [weak self] in self?.stop(owner: owner) }
        lock.withLock { lastUse = Date() }
        connection.resume()
        return true
    }

    /// Takes the one job slot at once, so a `stop` sent right after `run` finds the job; then runs it
    /// off the connection's queue, so that `stop` can come in at all.
    func run(_ message: Data, socket: FileHandle? = nil, for user: uid_t, owner: ObjectIdentifier, progress: @escaping (String) -> Void, reply: @escaping (HelperReply) -> Void) {
        // Only a disk's bytes go over a socket, and nothing else does.
        guard let request = try? HelperRequest(decoding: message), (request.operation == .serve) == (socket != nil) else {
            return reply(HelperReply(outcome: .failed, message: "The helper didn’t understand the request."))
        }
        let job = CommandRun()
        let free: Bool = lock.withLock {
            guard current == nil, !terminating else { return false }
            current = (job, owner)
            return true
        }
        guard free else { return reply(HelperReply(outcome: .failed, message: "Another read is still running.")) }
        DispatchQueue.global().async { [self] in
            let result = runCommand(request, for: user, job: job, team: team, socket: socket, progress: progress)
            lock.withLock { current = nil; lastUse = Date() }
            reply(result)
        }
    }

    func stop(owner: ObjectIdentifier) {
        let job: CommandRun? = lock.withLock { current?.owner == owner ? current?.job : nil }
        job?.stop()
    }

    /// launchd wants us gone (shutdown, or the helper was turned off): stop the job and let it clean up.
    func terminate() {
        let job: CommandRun? = lock.withLock { terminating = true; return current?.job }
        job?.stop()
        DispatchQueue.global().async { [self] in
            while lock.withLock({ current != nil }) { Thread.sleep(forTimeInterval: 0.1) }
            exit(0)
        }
    }

    /// Nothing to do: leave. launchd starts the helper again when it's needed.
    func exitIfIdle() {
        lock.withLock { if current == nil && Date().timeIntervalSince(lastUse) > 60 { exit(0) } }
    }
}

/// What one connection can call.
final class Session: NSObject, HelperService {
    private let helper: Helper
    private weak var connection: NSXPCConnection?
    private let owner: ObjectIdentifier

    init(helper: Helper, connection: NSXPCConnection) {
        self.helper = helper
        self.connection = connection
        owner = ObjectIdentifier(connection)
    }

    func run(_ request: Data, reply: @escaping (Data) -> Void) {
        // macOS knows who is calling; the app doesn't get to say.
        guard let user = connection?.effectiveUserIdentifier else { return }
        let app = connection?.remoteObjectProxyWithErrorHandler { _ in } as? HelperListener
        helper.run(request, for: user, owner: owner, progress: { app?.progress($0) }) { reply((try? $0.encoded()) ?? Data()) }
    }

    func serve(_ request: Data, over socket: FileHandle, reply: @escaping (Data) -> Void) {
        guard let user = connection?.effectiveUserIdentifier else { return }
        helper.run(request, socket: socket, for: user, owner: owner, progress: { _ in }) { reply((try? $0.encoded()) ?? Data()) }
    }

    func stop() { helper.stop(owner: owner) }

    func version(reply: @escaping (String) -> Void) {
        reply(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
    }
}

guard getuid() == 0 else { log("macsmart helper: must be started by launchd"); exit(1) }
guard let team = ownTeam() else { log("macsmart helper: not signed, so it can't tell who is calling"); exit(1) }
signal(SIGPIPE, SIG_IGN)
let helper = Helper(team: team)
signal(SIGTERM, SIG_IGN)
let terminated = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
terminated.setEventHandler { helper.terminate() }
terminated.resume()
let idle = DispatchSource.makeTimerSource(queue: .global())
idle.schedule(deadline: .now() + 60, repeating: 30)
idle.setEventHandler { helper.exitIfIdle() }
idle.resume()
let listener = NSXPCListener(machServiceName: HelperNames.service)
listener.delegate = helper
listener.resume()
dispatchMain()
