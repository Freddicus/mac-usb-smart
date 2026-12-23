import Foundation
import Testing
@testable import AppCore

// The helper's way of running a command, tried with shell scripts instead of `macsmart`.

private func run(_ script: String, _ job: CommandRun = CommandRun(), onLine: @escaping (String) -> Void = { _ in }) -> HelperReply {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-run-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let pages = folder.appendingPathComponent("pages")
    return job.run(URL(fileURLWithPath: "/bin/bash"), arguments: ["-c", script, "x", pages.path], pages: pages, progress: onLine)
}

@Test func aReportComesBackWithItsPages() {
    let r = run(#"mkdir "$1"; printf abc > "$1/identify.bin"; echo '{"a":1}'; exit 3"#)
    #expect(r.outcome == .report)
    #expect(r.report == Data("{\"a\":1}\n".utf8))
    #expect(r.pages == ["identify.bin": Data("abc".utf8)])
    #expect(r.message == nil)
}

@Test func aFailureBringsTheCommandsMessage() {
    let r = run("echo 'macsmart: it went wrong.' >&2; echo half; exit 1")
    #expect(r.outcome == .failed)
    #expect(r.message == "it went wrong.")
    #expect(r.report == nil)
    #expect(run("exit 9").message == "The read ended unexpectedly (9).")
}

@Test func linesArriveWhole() {
    var lines: [String] = []
    _ = run("printf 'one\\ntw' >&2; sleep 0.1; printf 'o\\nlast' >&2; exit 0") { lines.append($0) }
    #expect(lines == ["one", "two", "last"])
}

@Test func muchOutputOnBothStreamsDoesNotHang() {
    let r = run("for i in {1..3000}; do echo 0123456789012345678901234567890123456789; echo 0123456789012345678901234567890123456789 >&2; done")
    #expect(r.report?.count == 3000 * 41)
}

@Test func aBusyMacDoesNotKeepACommandWaiting() {
    // With every shared thread taken, the command's output must still be read. On a Mac with few cores,
    // macOS 15 has none to spare after three blocked ones.
    let gate = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0), busy = 600
    for _ in 0..<busy { DispatchQueue.global().async { gate.wait() } }
    Thread.detachNewThread { _ = run("echo done"); ended.signal() }
    let result = ended.wait(timeout: .now() + 5)
    for _ in 0..<busy { gate.signal() }
    #expect(result == .success)
}

@Test func stoppingInterruptsOnceAndWaitsForTheCleanup() {
    // Like the real command: the first interrupt stops the drive's test, a second would cut that short.
    let job = CommandRun()
    var lines: [String] = []
    let r = run("n=0; trap 'n=$((n+1))' INT; echo ready >&2; while [ $n = 0 ]; do sleep 0.05; done; sleep 0.5; echo \"interrupts $n\" >&2; exit 130", job) {
        lines.append($0)
        if $0 == "ready" { job.stop(); usleep(100_000); job.stop() }
    }
    #expect(r.outcome == .stopped)
    #expect(lines == ["ready", "interrupts 1"])
}

@Test func stoppingBeforeTheStartMeansItNeverRuns() {
    let job = CommandRun()
    job.stop()
    var lines: [String] = []
    #expect(run("echo ran >&2", job) { lines.append($0) }.outcome == .stopped)
    #expect(lines.isEmpty)
}

@Test func anInterruptBeforeTheCommandIsReadyCountsAsStopped() {
    #expect(run("trap - INT; kill -INT $$; sleep 1").outcome == .stopped)
}

@Test func aCommandInTheUsersSessionStillStopsAndTalks() {
    // How the helper starts the command, so that macOS can ask the user for permission.
    let job = CommandRun()
    let folder = FileManager.default.temporaryDirectory
    let (tool, start) = CommandRun.inSession(of: getuid(), URL(fileURLWithPath: "/bin/bash"),
                                             ["-c", "trap 'echo stopped >&2; exit 130' INT; echo ready >&2; for i in {1..100}; do sleep 0.05; done"])
    var lines: [String] = []
    let r = job.run(tool, arguments: start, pages: folder.appendingPathComponent("none")) {
        lines.append($0)
        if $0 == "ready" { job.stop() }
    }
    #expect(r.outcome == .stopped)
    #expect(lines == ["ready", "stopped"])
}
