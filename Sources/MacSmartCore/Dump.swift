// Write a --dump folder (the layout is in RawPages.File; RawPages.load reads it back).

import Foundation

extension RawPages {
    public enum SaveError: Error, Equatable, CustomStringConvertible {
        case nothingRead
        public var description: String { "nothing was read from the drive" }
    }

    /// Save the pages to `directory`, replacing an earlier read there. Returns every folder and
    /// file this call created, and nothing that was there before: the caller runs as root and
    /// gives them to the user.
    ///
    /// All or nothing, as far as possible: a failed read or a full disk leaves the earlier read
    /// alone, and two reads never end up mixed.
    @discardableResult
    public func save(to directory: URL) throws -> [URL] {
        // The same test `show` applies: without one of these there is no report to make.
        guard identify?.count == 512 || smartData?.count == 512 else { throw SaveError.nothingRead }

        let fm = FileManager.default
        var newFolders: [URL] = []
        var parent = directory.standardizedFileURL
        while !fm.fileExists(atPath: parent.path) && parent.path != "/" {
            newFolders.insert(parent, at: 0)
            parent = parent.deletingLastPathComponent()
        }
        let files: [(name: String, bytes: [UInt8]?)] = [
            (File.inquiry, inquiry), (File.identify, identify), (File.returnStatusSense, returnStatusSense),
            (File.smartData, smartData), (File.smartThresholds, smartThresholds),
            (File.selfTestLog, selfTestLog), (File.selfTestLogExtended, selfTestLogExtended),
        ] + (1...7).map { (File.deviceStatistics(page: $0), deviceStatistics[$0]) }

        func move(_ from: URL, _ to: URL) throws {
            // rename(2) moves a symlink itself, never its target.
            guard rename(from.path, to.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let id = UUID().uuidString
        var staged: [(temporary: URL, final: URL)] = []
        var setAside: [(backup: URL, original: URL)] = []
        var installed: [URL] = []
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // Write everything under temporary names, set the earlier read aside, then swap.
            for (name, bytes) in files {
                guard let bytes else { continue }
                let temporary = directory.appendingPathComponent(".\(name).\(id).new")
                staged.append((temporary, directory.appendingPathComponent(name)))
                try Data(bytes).write(to: temporary, options: .withoutOverwriting)
            }
            for (name, _) in files {
                let original = directory.appendingPathComponent(name)
                guard let type = try? fm.attributesOfItem(atPath: original.path)[.type] as? FileAttributeType else { continue }
                guard type != .typeDirectory else { throw POSIXError(.EISDIR) }
                let backup = directory.appendingPathComponent(".\(name).\(id).old")
                try move(original, backup)
                setAside.append((backup, original))
            }
            for s in staged {
                try move(s.temporary, s.final)
                installed.append(s.final)
            }
        } catch {
            for url in installed { try? fm.removeItem(at: url) }
            for s in setAside { try? move(s.backup, s.original) }
            for s in staged { try? fm.removeItem(at: s.temporary) }
            for url in newFolders.reversed() { rmdir(url.path) }      // only if empty
            throw error
        }
        for s in setAside { try? fm.removeItem(at: s.backup) }
        return newFolders + installed
    }
}
