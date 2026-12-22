// macsmart selftest: start one of the drive's own self-tests, hold the adapter until it ends,
// and report. The adapter can't be given back in between: that resets it, which may stop the test.

import Foundation
import MacSmartCore

func cmdSelfTest(_ o: ReadOptions) {
    let kind: SelfTestKind = o.extended ? .extended : .short
    let names = DriveDBLoader.load(o.driveDB)
    let (transport, unreadDrives) = openDrive(o)
    func release() { transport.close(); releaseHeldAdapters() }
    func exitIfInterrupted() {
        guard transport.interrupted || cancellation.cancelled else { return }
        release()
        status("interrupted; adapter released")
        restoreVolumes()
        exit(130)
    }

    let (before, readProblems) = collect(transport)
    exitIfInterrupted()
    if let why = SelfTestMonitor.reasonNotToStart(before) {
        release()
        fail(([why] + readProblems).joined(separator: "\n  "))
    }
    guard transport.usable else {
        release()
        fail((["the adapter stopped answering while the drive was being read, so no self-test was started"] + readProblems).joined(separator: "\n  "))
    }
    let dataBefore = before.smartData.flatMap(SMARTData.init)!       // reasonNotToStart checked it
    let logsBefore = SelfTestLogs(before)

    // An idle Mac going to sleep would reset the adapter.
    let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "drive self-test")
    // From here Ctrl-C must leave the adapter usable, to send the stop command.
    cancellation.hold()
    let end = runSelfTest(kind, on: transport, before: dataBefore, logsBefore: logsBefore)
    cancellation.resume()
    ProcessInfo.processInfo.endActivity(awake)

    switch end {
    case .cancelled:
        exitIfInterrupted()
    case .failed(let why):
        release()
        fail(why)
    case .finished(let test) where test.result != "passed" && test.result != "failed":
        release()
        fail("the self-test did not finish: \(test.result)")
    case .finished:
        break
    }

    // Read everything again: the log now has this test, and the counters may have moved.
    var (pages, problems) = collect(transport)
    exitIfInterrupted()
    release()
    restoreVolumes()
    if let unreadDrives { problems.append(unreadDrives) }
    if let d = o.dumpDir { save(pages, to: d) }
    var report = DriveReport.build(transport: transport.name, pages: pages, problems: problems, names: names)
    if case .finished(let test) = end, SelfTestLogs(pages).newEntry(kind, since: logsBefore) == nil { report.include(test) }
    finish(report, o.format)
}

private enum SelfTestEnd { case finished(SelfTest), cancelled, failed(String) }

/// Start the test and follow it to its end. On every other way out, the test is stopped first.
private func runSelfTest(_ kind: SelfTestKind, on transport: Transport, before: SMARTData, logsBefore: SelfTestLogs) -> SelfTestEnd {
    let hasLog = logsBefore.best != nil
    guard !cancellation.cancelled else { return .cancelled }
    transport.allowSelfTests = true
    defer { transport.allowSelfTests = false }

    func read(_ c: Command) throws -> [UInt8]? {
        let r = try transport.execute(c)
        return r.status == .passed ? r.data : nil
    }
    /// Stop the test and check that it did. Says so either way. Quick even if the adapter hangs:
    /// the volumes are waiting.
    func stop() {
        guard transport.usable else {
            status("The adapter no longer answers, so the self-test could not be stopped. That's harmless: it ends by itself, or when the adapter resets.")
            return
        }
        status("Stopping the self-test...")
        transport.timeout = min(transport.timeout, 5)
        var stopped = false
        do {
            _ = try transport.execute(Commands.abortSelfTest())
            for _ in 0..<10 where !stopped {
                Thread.sleep(forTimeInterval: 0.5)
                if let d = try read(Commands.smartReadData()).flatMap(SMARTData.init), d.checksumValid { stopped = !d.selfTestRunning }
            }
        } catch {}
        status(stopped ? "Self-test stopped." : "Could not confirm that it stopped. That's harmless: it ends by itself, or when the adapter resets.")
    }

    let minutes = before.estimatedMinutes(kind)
    let estimate = minutes.map { "It estimates \($0) minute\($0 == 1 ? "" : "s")." } ?? "It gives no estimate of how long that takes."
    status("Starting the drive's \(kind.rawValue) self-test. \(estimate) Ctrl-C stops it and puts everything back.")
    let started = Date()
    do {
        guard try transport.execute(Commands.startSelfTest(kind)).status == .passed else {
            return .failed("the drive or its adapter refused to start a self-test")
        }
    } catch {
        stop()                                        // it may have started all the same
        return .failed("could not start the self-test: \(error)")
    }

    var monitor = SelfTestMonitor(kind: kind, logsBefore: logsBefore, statusBefore: before.selfTestStatus)
    // Generous, and no limit at all for an extended test without an estimate: it may need days.
    // Kept in small typed steps: as one expression, this is too much for Xcode 16.4's compiler.
    let assumed: Int? = kind == .short ? 2 : nil
    let expected: Int? = minutes ?? assumed
    var limit: TimeInterval = .infinity
    if let expected {
        let seconds = TimeInterval(expected * 60)
        limit = max(seconds * 3, seconds + 600)
    }
    let interval: TimeInterval = (expected ?? 60) <= 5 ? 5 : 30
    // SSDs can be quick. Without a log, the test has to be caught running, so look often at first.
    let firstLooks: TimeInterval = hasLog ? 2 : 0.3
    var wait = firstLooks
    var shown: Int? = nil
    var misses = 0
    while true {
        let next = Date().addingTimeInterval(wait)
        while Date() < next && !cancellation.cancelled { Thread.sleep(forTimeInterval: 0.2) }
        if cancellation.cancelled { stop(); return .cancelled }
        let elapsed = Date().timeIntervalSince(started)
        wait = !hasLog && elapsed < 5 ? firstLooks : interval
        if elapsed > limit {
            stop()
            return .failed("the self-test was not done after \(Int(elapsed / 60)) minutes, far past the drive's estimate")
        }
        var data: SMARTData? = nil
        var logs: SelfTestLogs? = nil
        var problem = "the drive did not return valid SMART data"
        do {
            data = try read(Commands.smartReadData()).flatMap(SMARTData.init).flatMap { $0.checksumValid ? $0 : nil }
            if let data, !data.selfTestRunning, hasLog {
                // The same pages as before the start.
                var p = RawPages()
                p.selfTestLog = try read(Commands.smartReadSelfTestLog())
                if logsBefore.hasExtended { p.selfTestLogExtended = try read(Commands.readLogExt(log: 0x07, page: 0)) }
                logs = SelfTestLogs(p)
            }
        } catch { problem = "\(error)"; data = nil }
        guard let data else {
            misses += 1
            if misses < 3 && transport.usable { continue }
            stop()
            return .failed("lost track of the self-test: \(problem)")
        }
        misses = 0

        switch monitor.observe(data, logs: logs, elapsed: elapsed) {
        case .running(let left):
            if let left, left != shown { status("  \(left)% left"); shown = left }
        case .finished(let test):
            return .finished(test)
        case .neverStarted:
            stop()
            return .failed(hasLog ? "the drive accepted the self-test but never ran it"
                           : "the drive accepted the self-test, but without its log there is no sign that it ran")
        }
    }
}
