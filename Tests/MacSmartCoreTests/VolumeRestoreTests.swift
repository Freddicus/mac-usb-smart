import Foundation
import Testing
@testable import MacSmartCore

/// A pretend Mac with one volume and a clock that only moves when something waits.
final class FakeMac {
    let volume = Volume(bsdName: "disk4s1", name: "Data", uuid: "U", mountPoint: "/Volumes/Data")
    var clock: TimeInterval = 0
    var appearsAt: TimeInterval = 0
    var mounted = false
    var mountTakes: TimeInterval = 0
    /// How long our mount call waits before giving up; the mount itself still finishes.
    var mountCallWaits: TimeInterval = 30
    var mountFinishesAt: TimeInterval?
    var unmountFinishesAt: TimeInterval?
    var mountCalls = 0
    var messages: [String] = []

    func tick() {
        if let t = unmountFinishesAt, clock >= t { mounted = false; unmountFinishesAt = nil }
        if let t = mountFinishesAt, clock >= t { mounted = true; mountFinishesAt = nil }
    }

    func restore() -> [Volume] {
        VolumeRestorer(
            find: { [self] _ in tick(); return clock >= appearsAt ? ("disk9s1", mounted ? "/Volumes/Data" : nil) : nil },
            unmountPending: { [self] _ in tick(); return unmountFinishesAt != nil },
            mount: { [self] _ in
                mountCalls += 1
                mountFinishesAt = clock + mountTakes
                clock += min(mountTakes, mountCallWaits)
                tick()
                return mountTakes > mountCallWaits ? "timed out" : nil
            },
            now: { [self] in Date(timeIntervalSince1970: clock) },
            sleep: { [self] in clock += $0 }
        ).restore([volume], timeout: 45) { messages.append($0) }
    }
}

@Test func volumeThatMacOSMountsIsBack() {
    let mac = FakeMac(); mac.mounted = true; mac.appearsAt = 5
    #expect(mac.restore().isEmpty)
    #expect(mac.mountCalls == 0)
    #expect(mac.messages == ["Data is back at /Volumes/Data"])
}

@Test func volumeThatMacOSDoesNotMountIsMountedOnce() {
    let mac = FakeMac(); mac.appearsAt = 5; mac.mountTakes = 1
    #expect(mac.restore().isEmpty)
    #expect(mac.mountCalls == 1)
}

@Test func volumeThatNeverReappearsIsMissing() {
    let mac = FakeMac(); mac.appearsAt = 1000
    #expect(mac.restore() == [mac.volume])
}

@Test func mountThatFinishesAfterTheDeadlineStillCounts() {
    // Reappears at 35 s; the mount (a file system check) runs past the 45 s deadline.
    let mac = FakeMac(); mac.appearsAt = 35; mac.mountTakes = 10
    #expect(mac.restore().isEmpty)
    #expect(mac.messages == ["Data is back at /Volumes/Data"])
}

@Test func mountIsCheckedOnceMoreAfterTheDeadline() {
    // Our call gives up at 30 s, but the volume is mounted by the time the deadline has passed.
    let mac = FakeMac(); mac.appearsAt = 14.5; mac.mountTakes = 30.2
    #expect(mac.restore().isEmpty)
    #expect(mac.mounted)
}

@Test func unfinishedUnmountIsNotMistakenForBack() {
    // Ctrl-C during an unmount: still mounted now, gone in two seconds.
    let mac = FakeMac(); mac.mounted = true; mac.unmountFinishesAt = 2
    #expect(mac.restore().isEmpty)
    #expect(mac.mounted)
    #expect(mac.mountCalls == 1)
}

@Test func unmountThatNeverFinishesIsReported() {
    let mac = FakeMac(); mac.mounted = true; mac.unmountFinishesAt = 1000
    #expect(mac.restore() == [mac.volume])
    #expect(mac.messages.contains { $0.contains("still unmounting Data") })
}
