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
    #expect(p.step == .stopping)
    p.take("Waiting for Jam Pool to come back...")
    #expect(p.step == .remounting("Jam Pool"))
    p.take("  Jam Pool did not come back. Unplug and replug all of the AppleRAID set's drives.")
    #expect(p.notBack == ["Jam Pool did not come back. Unplug and replug all of the AppleRAID set's drives."])
}

@Test func progressIgnoresNoise() {
    var p = JobProgress(operation: .read)
    for line in ["", "  900% left", "  -5% left", "Unmounting", "note: something"] { p.take(line) }
    #expect(p.step == .starting)
    #expect(p.estimatedMinutes == nil)
}
