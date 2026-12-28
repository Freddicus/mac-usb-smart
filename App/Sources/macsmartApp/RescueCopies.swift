// Copies of cards and drives, made to get files off them. They take up a lot of room, so nobody should have
// to remember where they are.

import AppCore
import Foundation
import MacSmartRescue

struct RescueCopy: Identifiable, Equatable {
    let url: URL
    let map: CopyMap
    /// What it takes up. Empty parts of the device take no room.
    let used: UInt64
    let changed: Date
    var id: URL { url }

    /// How much of the device was read, in percent. 100 only if nothing is missing.
    var percent: Int { map.size == 0 ? 100 : map.done.total >= map.size ? 100 : min(99, Int(map.done.total * 100 / map.size)) }

    init?(_ url: URL) {
        guard let data = try? Data(contentsOf: DeviceCopy.mapURL(for: url)), let map = try? JSONDecoder().decode(CopyMap.self, from: data),
              let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.totalFileAllocatedSizeKey, .contentModificationDateKey, .isRegularFileKey]),
              v.isRegularFile == true else { return nil }
        self.url = url
        self.map = map
        used = UInt64(max(0, v.totalFileAllocatedSize ?? 0))
        changed = v.contentModificationDate ?? Date()
    }
}

/// Where copies are, and whether there is room for another one.
struct RescueCopies {
    let preferences: Preferences
    /// Unless the user chooses another place.
    var usualFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("macsmart/Copies", isDirectory: true)

    /// Newest first. One on a disk that isn't connected is left out, but not forgotten.
    func all() -> [RescueCopy] { preferences.copies.compactMap(RescueCopy.init).sorted { $0.changed > $1.changed } }

    func remember(_ url: URL) {
        guard !preferences.copies.contains(where: { $0.path == url.path }) else { return }
        preferences.copies.append(url)
    }

    /// It isn't a copy that a rescue goes on with any more, but the user's own file.
    func forget(_ url: URL) {
        preferences.copies.removeAll { $0.path == url.path }
        set(mayHaveChanged: false, url)
    }

    /// macOS mounted the device since it was last read into this copy, or tried to. Kept until the copy goes on.
    func mayHaveChanged(_ copy: URL) -> Bool { preferences.changedCopies.contains { $0.path == copy.path } }
    /// Also one that the command began, with the volumes unmounted: they have been back since.
    func mayHaveChanged(_ copy: RescueCopy) -> Bool { mayHaveChanged(copy.url) || copy.map.comesBack }
    func set(mayHaveChanged: Bool, _ copy: URL) {
        guard mayHaveChanged != self.mayHaveChanged(copy) else { return }
        if mayHaveChanged { preferences.changedCopies.append(copy) } else { preferences.changedCopies.removeAll { $0.path == copy.path } }
    }

    /// Both files. Only a copy with our notes beside it is ours to throw away.
    func discard(_ copy: URL, _ dispose: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        let notes = DeviceCopy.mapURL(for: copy)
        guard FileManager.default.fileExists(atPath: notes.path) else { throw CocoaError(.fileNoSuchFile) }
        try dispose(copy)
        try? dispose(notes)
        preferences.copies.removeAll { $0.path == copy.path }
        set(mayHaveChanged: false, copy)
    }

    /// "Flash Drive 64.2 GB, 2026-12-24.img", or with a number if that is taken.
    static func newURL(in folder: URL, name: String, size: String, date: Date = Date()) -> URL {
        let safe = String(name.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }.prefix(60)).trimmingCharacters(in: .whitespaces)
        let base = "\(safe.isEmpty || safe.hasPrefix(".") ? "Copy" : safe) \(size), \(Rescue.stamp(date).prefix(10))"
        for n in 1... {
            let url = folder.appendingPathComponent(n == 1 ? "\(base).img" : "\(base) \(n).img")
            if !FileManager.default.fileExists(atPath: url.path), !FileManager.default.fileExists(atPath: DeviceCopy.mapURL(for: url).path) { return url }
        }
        fatalError("unreachable")
    }

    /// What a file takes up. Empty parts take no room.
    static func used(_ file: URL) -> UInt64? {
        (try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize.map { UInt64(max(0, $0)) }
    }

    /// Of the disk that a folder is on, or will be on. nil if macOS doesn't say.
    static func free(at folder: URL) -> UInt64? {
        var dir = folder
        while !FileManager.default.fileExists(atPath: dir.path), dir.pathComponents.count > 1 { dir.deleteLastPathComponent() }
        let v = try? URL(fileURLWithPath: dir.path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first one counts what macOS can clear away, but it is 0 on many external disks.
        let most = max(v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeAvailableCapacity ?? 0))
        return v == nil ? nil : UInt64(max(0, most))
    }

    /// Room for all of the device, and for the Mac to go on working.
    static func fits(_ size: UInt64, free: UInt64?) -> Bool { free.map { $0 >= size + 5_000_000_000 } ?? false }
}
