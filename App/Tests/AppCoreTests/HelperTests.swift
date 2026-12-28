import Foundation
import Testing
@testable import AppCore

// The helper runs as root, so what it can be asked to run is pinned down exactly here.

@Test func aRequestBecomesExactlyTheseArguments() {
    let read = HelperRequest(operation: .read, location: 0x0120_0000, includeRAIDSet: false)
    #expect(read.arguments(dumpDirectory: "/x/pages") ==
        ["read", "--location", "0x01200000", "--json", "--no-drivedb", "--dump", "/x/pages"])
    let short = HelperRequest(operation: .shortTest, location: 1, includeRAIDSet: true)
    #expect(short.arguments(dumpDirectory: "/x/pages") ==
        ["selftest", "--location", "0x00000001", "--json", "--no-drivedb", "--dump", "/x/pages", "--allow-raid-member"])
    let long = HelperRequest(operation: .extendedTest, location: 0xFFFF_FFFF, includeRAIDSet: false)
    #expect(long.arguments(dumpDirectory: "/x/pages") ==
        ["selftest", "--location", "0xffffffff", "--json", "--no-drivedb", "--dump", "/x/pages", "--extended"])
}

@Test func aRequestCannotCarryAnythingElse() throws {
    // A caller controls these bytes. Unknown operations and out-of-range locations must not decode.
    func decode(_ s: String) -> HelperRequest? { try? HelperRequest(decoding: Data(s.utf8)) }
    #expect(decode(#"{"operation":"read","location":18874368,"includeRAIDSet":true}"#)?.location == 0x0120_0000)
    #expect(decode(#"{"operation":"erase","location":1,"includeRAIDSet":true}"#) == nil)
    #expect(decode(#"{"operation":"read","location":-1,"includeRAIDSet":true}"#) == nil)
    #expect(decode(#"{"operation":"read","location":4294967296,"includeRAIDSet":true}"#) == nil)
    #expect(decode(#"{"operation":"read","location":"1 --verbose","includeRAIDSet":true}"#) == nil)
    #expect(decode("") == nil)
    #expect((try? HelperRequest(decoding: Data(repeating: 0x20, count: 5000))) == nil)
}

@Test func requestsAndRepliesSurviveTheTrip() throws {
    let request = HelperRequest(operation: .extendedTest, location: 7, includeRAIDSet: true)
    #expect(try HelperRequest(decoding: request.encoded()) == request)
    let reply = HelperReply(outcome: .report, report: Data("{}".utf8), pages: ["identify.bin": Data([1, 2])], message: nil)
    #expect(try HelperReply(decoding: reply.encoded()) == reply)
}

@Test func exitCodesBecomeOutcomes() {
    for code: Int32 in [0, 3, 4, 5] { #expect(HelperReply.Outcome(exitCode: code) == .report) }
    #expect(HelperReply.Outcome(exitCode: 130) == .stopped)
    #expect(HelperReply.Outcome(exitCode: 77) == .denied)
    for code: Int32 in [1, 2, 9, -1, 255] { #expect(HelperReply.Outcome(exitCode: code) == .failed) }
}

@Test func theErrorShownIsTheCommandsOwn() {
    let log = """
    Unmounting Jam Pool (/Volumes/Jam Pool)...
    macsmart: could not unmount Jam Pool: it is in use by an app. Close anything using it and try again.
    Waiting for Jam Pool to come back...
      Jam Pool is back
    """
    #expect(HelperReply.errorMessage(in: log) ==
        "could not unmount Jam Pool: it is in use by an app. Close anything using it and try again.")
    let long = """
    macsmart: refusing: this drive is a member of an AppleRAID set (disk35, disk35s1).
    Reading it unmounts the set's volume.
    Waiting for X to come back...
    """
    #expect(HelperReply.errorMessage(in: long)?.hasPrefix("refusing: this drive is a member") == true)
    #expect(HelperReply.errorMessage(in: "nothing useful") == nil)
}

@Test func progressLinesBecomeSteps() {
    var p = JobProgress(operation: .shortTest)
    #expect(p.step == .starting)
    p.take("Unmounting Jam Pool (/Volumes/Jam Pool)...")
    #expect(p.step == .unmounting("Jam Pool"))
    p.take("Holding the set's other drive (ABC) so the set comes back whole...")
    #expect(p.step == .reading)
    p.take("Starting the drive's short self-test. It estimates 2 minutes. Ctrl-C stops it and puts everything back.")
    #expect(p.step == .testing(percentDone: nil))
    #expect(p.estimatedMinutes == 2)
    p.take("  90% left")
    #expect(p.step == .testing(percentDone: 10))
    p.take("Stopping the self-test...")
    #expect(p.step == .stopping && p.percentTested == 10)
    p.take("Waiting for Jam Pool to come back...")
    #expect(p.step == .remounting("Jam Pool"))
    #expect(p.percentTested == 10, "a test that was stopped never came further")
    p.take("  Jam Pool did not come back. Unplug and replug all of the AppleRAID set's drives.")
    #expect(p.notBack == ["Jam Pool did not come back. Unplug and replug all of the AppleRAID set's drives."])
}

@Test func progressIgnoresNoise() {
    var p = JobProgress(operation: .read)
    for line in ["", "  900% left", "  -5% left", "Unmounting", "note: something"] { p.take(line) }
    #expect(p.step == .starting)
    #expect(p.estimatedMinutes == nil)
}

@Test func servingADiskBecomesExactlyTheseArguments() throws {
    let r = HelperRequest(serveDisk: 26)
    #expect(r.arguments(dumpDirectory: "/x/pages") == ["serve", "disk26"])
    #expect(try HelperRequest(decoding: r.encoded()) == r)
    #expect((try? HelperRequest(decoding: Data(#"{"operation":"serve","location":0,"includeRAIDSet":false}"#.utf8))) == nil)
    #expect((try? HelperRequest(decoding: Data(#"{"operation":"serve","location":0,"includeRAIDSet":false,"disk":"4 --x"}"#.utf8))) == nil)
}

/// Stands in for the helper: writes to the socket that comes with the request.
private final class Echo: NSObject, HelperService, NSXPCListenerDelegate {
    func listener(_ l: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: HelperService.self)
        c.exportedObject = self
        c.resume()
        return true
    }
    func run(_ request: Data, reply: @escaping (Data) -> Void) { reply(Data()) }
    func serve(_ request: Data, over socket: FileHandle, reply: @escaping (Data) -> Void) {
        let job = CommandRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-no-pages")
        let answer = job.run(URL(fileURLWithPath: "/bin/cat"), arguments: [], pages: folder, socket: socket) { _ in }
        reply((try? answer.encoded()) ?? Data())
    }
    func stop() {}
    func version(reply: @escaping (String) -> Void) { reply("") }
}

@Test func aSocketSurvivesTheTripToTheHelperAndBecomesTheCommandsInputAndOutput() async throws {
    let echo = Echo(), listener = NSXPCListener.anonymous()
    listener.delegate = echo
    listener.resume()
    defer { listener.invalidate() }
    let c = NSXPCConnection(listenerEndpoint: listener.endpoint)
    c.remoteObjectInterface = NSXPCInterface(with: HelperService.self)
    c.resume()
    defer { c.invalidate() }
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    let mine = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
    let theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
    let reply: Data = try await withCheckedThrowingContinuation { done in
        let helper = c.remoteObjectProxyWithErrorHandler { done.resume(throwing: $0) } as? HelperService
        helper?.serve(Data(), over: theirs) { done.resume(returning: $0) }
        try? theirs.close()
        Thread.detachNewThread {
            try? mine.write(contentsOf: Data("sectors".utf8))
            let back = try? mine.read(upToCount: 7)
            // `cat` ends only if nobody but us still holds the socket.
            if back == Data("sectors".utf8) { try? mine.close() }
        }
    }
    #expect(try HelperReply(decoding: reply).outcome == .report)
}

@Test func aStoppedJobThatHandsOutBytesEnds() async throws {
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    let job = CommandRun(), theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("macsmart-no-pages")
    // Like `serve`, it doesn't end on an interrupt.
    async let answer = Task.detached {
        job.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "trap '' INT; echo; exec cat"], pages: folder, socket: theirs) { _ in }
    }.value
    var byte: UInt8 = 0
    while read(ends[0], &byte, 1) < 0 && errno == EINTR {}
    job.stop()
    #expect(await answer.outcome == .stopped)
    close(ends[0])
}
