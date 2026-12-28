// Pictures of what is on a card, for the gallery. The contents of a scrambled card can't be trusted, so
// macsmart doesn't decode them itself: QuickLook does, in processes of its own that can't do much else.

import AppKit
import Foundation
import MacSmartRescue
import QuickLookThumbnailing

/// Set from one thread and read from another.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

/// Files that are only needed for a moment. Each run of the app has a folder of its own.
enum Scratch {
    private static let prefix = "macsmart-rescue-"
    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    /// What earlier runs left behind, because they crashed.
    static func cleanUp() {
        let tmp = FileManager.default.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] {
            guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count)), pid > 0, pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
    }
    /// All of this run's.
    static func removeAll() { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())")) }
}

@MainActor final class RescuePreviews {
    private let rescue: Rescue
    private let folder: URL
    /// One at a time: a failing device shouldn't have to jump back and forth.
    private let queue = DispatchQueue(label: "macsmart.previews", qos: .userInitiated)
    private let pictures = NSCache<NSNumber, NSImage>()
    private var none = Set<Int>()
    private let closed = Flag()
    static let side: CGFloat = 160

    init(_ rescue: Rescue, folder: URL) {
        self.rescue = rescue
        self.folder = folder
        pictures.countLimit = 3000
    }

    /// nothing: there is no picture of this one.
    func picture(of item: RescueItem) async -> NSImage? {
        let key = NSNumber(value: item.id)
        if let known = pictures.object(forKey: key) { return known }
        guard !none.contains(item.id), RescuePreviews.hasPicture(item) else { return nil }
        let given = Flag(), closed = closed
        let file: Result<URL, Error> = await withTaskCancellationHandler {
            await make(item, in: folder.appendingPathComponent(UUID().uuidString), sketch: true) { given.isSet || closed.isSet }
        } onCancel: { given.set() }
        guard case .success(let url) = file else {
            if case .failure(let p as SaveProblem) = file, p != .stopped, p != .gone { none.insert(item.id) }
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: Self.side, height: Self.side), scale: 2, representationTypes: .thumbnail)
        guard let made = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            if !Task.isCancelled { none.insert(item.id) }
            return nil
        }
        let image = made.nsImage
        pictures.setObject(image, forKey: key)
        return image
    }

    /// All of it, for a closer look. The file stays until the rescue is closed.
    func file(of item: RescueItem) async throws -> URL {
        let place = folder.appendingPathComponent("item-\(item.id)")
        if let name = try? FileManager.default.contentsOfDirectory(atPath: place.path).first { return place.appendingPathComponent(name) }
        let closed = closed
        return try await make(item, in: place, sketch: false) { closed.isSet }.get()
    }

    /// Finding out where a Linux file is can take a failing device long, too.
    func item(_ e: LinuxVolume.Entry, on volume: LinuxVolume) async -> RescueItem? {
        await withCheckedContinuation { c in queue.async { [rescue, closed] in c.resume(returning: closed.isSet ? nil : rescue.item(e, on: volume, in: [])) } }
    }

    private func make(_ item: RescueItem, in place: URL, sketch: Bool, cancelled: @escaping () -> Bool) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            queue.async { [rescue] in
                continuation.resume(returning: Result {
                    if cancelled() { throw SaveProblem.stopped }
                    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    do { return try rescue.preview(item, in: place, sketch: sketch, cancelled: cancelled) } catch {
                        try? FileManager.default.removeItem(at: place)
                        throw error
                    }
                })
            }
        }
    }

    /// Straight from a device, there's no point in reading a song for its icon.
    static func hasPicture(_ item: RescueItem) -> Bool { item.size > 0 && (item.kind != .other || item.name.lowercased().hasSuffix(".pdf")) }

    /// Returns when nothing reads for a picture any more.
    func close() async {
        closed.set()
        await withCheckedContinuation { c in queue.async { c.resume() } }
        pictures.removeAllObjects()
    }
}
