import Foundation

/// One run of the `macsmart` command: passes its messages on as they come, and collects the result.
public final class CommandRun: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stopped = false
    /// It hands out a disk's bytes, and leaves Ctrl-C to whoever asks for them. It has nothing to clean up.
    private var serves = false

    public init() {}

    /// The same command, started inside a user's login session. A program that launchd starts for the
    /// whole system belongs to no session, so macOS has nobody to ask whether it may use a removable
    /// volume, and says no. `launchctl asuser` keeps the credentials and becomes the command, so
    /// interrupts still reach it.
    public static func inSession(of user: uid_t, _ command: URL, _ arguments: [String]) -> (URL, [String]) {
        (URL(fileURLWithPath: "/bin/launchctl"), ["asuser", String(user), command.path] + arguments)
    }

    /// Interrupts the command, as Ctrl-C would, and lets it clean up. Only the first call counts: to the
    /// command, a second Ctrl-C means "drop everything", and it might not get to stop the drive's self-test.
    public func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            if let process, process.isRunning { serves ? process.terminate() : process.interrupt() }
        }
    }

    /// Returns when the command has ended. `pages` is the folder that it was told to save its raw pages in.
    /// `socket`: its input and output, instead of nothing and the report.
    public func run(_ command: URL, arguments: [String], pages: URL, socket: FileHandle? = nil, progress: (String) -> Void) -> HelperReply {
        let p = Process()
        p.executableURL = command
        p.arguments = arguments
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        p.currentDirectoryURL = pages.deletingLastPathComponent()
        let output = Pipe(), errors = Pipe()
        if let socket {
            p.standardInput = socket
            p.standardOutput = socket
        } else {
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = output
        }
        p.standardError = errors
        do {
            let started: Bool = try lock.withLock {
                guard !stopped else { return false }
                try p.run()
                process = p
                serves = socket != nil
                return true
            }
            guard started else { return HelperReply(outcome: .stopped) }
            // Only the command may hold it now, or the app would never see it close.
            if let socket {
                try? socket.close()
                try? output.fileHandleForWriting.close()
            }
        } catch {
            return HelperReply(outcome: .failed, message: "The helper could not start the read: \(error.localizedDescription)")
        }

        // Both streams are read to their end, side by side, so neither can fill up and block the command.
        // On a thread of its own: macOS 15 has only as many shared ones as the Mac has cores while those
        // are blocked, as this one is, and then the read would never end.
        let report = Collected()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            report.data = output.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        var log = "", partial = Data()
        func line(_ d: Data) {
            let s = String(decoding: d, as: UTF8.self)
            log += s + "\n"
            progress(s)
        }
        while case let chunk = errors.fileHandleForReading.availableData, !chunk.isEmpty {
            partial.append(chunk)
            while let end = partial.firstIndex(of: 0x0A) {
                line(partial[partial.startIndex..<end])
                partial.removeSubrange(partial.startIndex...end)
            }
        }
        if !partial.isEmpty { line(partial) }
        done.wait()
        p.waitUntilExit()

        // Interrupted before it had touched anything, the command just ends on the signal.
        let early = p.terminationReason == .uncaughtSignal && p.terminationStatus == (socket == nil ? SIGINT : SIGTERM)
        let code = p.terminationReason == .exit ? p.terminationStatus : early ? 130 : -1
        let outcome = HelperReply.Outcome(exitCode: code)
        var files: [String: Data] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: pages.path)) ?? [] {
            files[name] = try? Data(contentsOf: pages.appendingPathComponent(name))
        }
        return HelperReply(outcome: outcome, report: outcome == .report ? report.data : nil, pages: files,
                           message: outcome == .failed ? HelperReply.errorMessage(in: log) ?? "The read ended unexpectedly (\(code))." : nil)
    }

    private final class Collected: @unchecked Sendable { var data = Data() }
}
