import CryptoKit
import Darwin
import Foundation
import os

/// Moves an app's data folder somewhere else, such as an external drive, without ever losing data.
///
/// Same disk: each item is renamed, and the renames are undone if one fails. Another disk: everything is copied into
/// a hidden staging folder beside the destination, checked file by file (sizes, where each link points, and optionally
/// SHA-256 digests), and only then put in place and deleted from the old folder. If anything fails before the old
/// items are deleted, the old folder stays as it was and nothing is left at the destination.
///
/// Synchronous and slow on another disk: call `moveAsync` (or run off the main thread). Safe from any thread.
public enum FolderMove {
    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        /// The chosen folder already has an item of that name where the data would go (a path relative to it).
        case destinationExists(String)
        /// The chosen folder is the data folder or inside it.
        case insideItself
        case notEnoughSpace(needed: Int64, available: Int64)
        /// A copy or a rename failed, or the data folder couldn't be read (or is gone); the old folder is unchanged.
        case copyFailed(String)
        /// A copied file doesn't match the original (its path relative to the folder); the old folder is unchanged.
        case verifyFailed(String)

        public var errorDescription: String? {
            switch self {
            case .destinationExists(let path): "Destination already exists: \(path)"
            case .insideItself: "Cannot move a folder into itself"
            case .notEnoughSpace(let needed, let available): "Not enough disk space (need \(needed) bytes, \(available) available)"
            case .copyFailed(let reason): "Copy failed: \(reason)"
            case .verifyFailed(let path): "Verification failed: \(path)"
            }
        }
    }

    /// Where the data went, and what couldn't be deleted from the old folder.
    public struct Moved: Equatable, Sendable {
        /// The folder the data is in now.
        public var destination: URL
        /// Top-level items (names in the old folder) that were copied, checked and put in place, but couldn't be
        /// deleted from the old folder, wholly or in part. The data is safe at `destination`; what is left is a stale
        /// copy the person may want to delete. Empty on one disk, where items are renamed.
        public var leftBehind: [String]

        public init(destination: URL, leftBehind: [String] = []) {
            self.destination = destination
            self.leftBehind = leftBehind
        }
    }

    /// One regular file or symbolic link, with its path relative to the folder.
    public struct File: Equatable, Sendable {
        public var path: String
        /// Bytes in the file; 0 for a link.
        public var size: Int64
        /// Where a symbolic link points, as written in the link; nil for a file.
        public var link: String?

        public init(path: String, size: Int64, link: String? = nil) {
            self.path = path
            self.size = size
            self.link = link
        }
    }

    private static let ioQueue = DispatchQueue(label: "FileKit.FolderMove.io", qos: .utility, attributes: .concurrent)

    private final class StopFlag: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var isStopped: Bool { state.withLock { $0 } }
        func stop() { state.withLock { $0 = true } }
    }

    // MARK: Async, off Swift's cooperative thread pool

    /// Moves `source` into `parent` on a dedicated I/O queue off Swift's cooperative thread pool. Cancelling the
    /// enclosing task stops the move and throws `CancellationError`, leaving `source` intact with nothing left at the
    /// destination. Set `verifyChecksums` to verify SHA-256 digests of every copied file across volumes.
    @discardableResult
    public static func moveAsync(
        _ source: URL,
        into parent: URL,
        keeping: Set<String> = [],
        verifyChecksums: Bool = false,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> Moved {
        try await moveAsync(source, into: parent, keeping: keeping, alwaysCopy: false,
                            verifyChecksums: verifyChecksums, progress: progress)
    }

    static func moveAsync(
        _ source: URL,
        into parent: URL,
        keeping: Set<String> = [],
        alwaysCopy: Bool,
        verifyChecksums: Bool = false,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> Moved {
        if Task.isCancelled { throw CancellationError() }
        let stopFlag = StopFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    do {
                        let moved = try move(source, into: parent, keeping: keeping, alwaysCopy: alwaysCopy,
                                             verifyChecksums: verifyChecksums,
                                             stop: { stopFlag.isStopped }, progress: progress)
                        continuation.resume(returning: moved)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            stopFlag.stop()
        }
    }

    // MARK: Synchronous

    /// Moves `source` into `parent`, keeping its name, and returns the new location. Top-level items named in
    /// `keeping` stay where they are (a database the app has open, see `databaseFiles`). The new folder may already
    /// exist (moving back into the default folder that kept the database) as long as none of the moved items is in
    /// it. `progress` gets (bytes done, bytes in all) from this thread.
    @discardableResult
    public static func move(_ source: URL, into parent: URL, keeping: Set<String> = [],
                            verifyChecksums: Bool = false,
                            progress: (@Sendable (Int64, Int64) -> Void)? = nil) throws(Failure) -> URL {
        try move(source, into: parent, keeping: keeping, alwaysCopy: false,
                 verifyChecksums: verifyChecksums, progress: progress).destination
    }

    /// `move(_:into:keeping:progress:)`, also saying which old items couldn't be deleted once the copy was in place
    /// (`Moved.leftBehind`), so the app can tell the person a stale copy is still taking space.
    public static func moveReporting(_ source: URL, into parent: URL, keeping: Set<String> = [],
                                     verifyChecksums: Bool = false,
                                     progress: (@Sendable (Int64, Int64) -> Void)? = nil) throws(Failure) -> Moved {
        try move(source, into: parent, keeping: keeping, alwaysCopy: false,
                 verifyChecksums: verifyChecksums, progress: progress)
    }

    /// `move(_:into:keeping:progress:)` with a stop flag, asked on this thread between renames, while copying (within
    /// big files too) and before the copy is put in place, such as `{ Task.isCancelled }` or a Stop button's flag.
    /// Stopped, it throws `CancellationError` and the old folder is as it was, with nothing left at the destination;
    /// once the checked copy is put in place the move finishes. Other failures throw `Failure`.
    @discardableResult
    public static func move(_ source: URL, into parent: URL, keeping: Set<String> = [],
                            verifyChecksums: Bool = false, stop: () -> Bool,
                            progress: (@Sendable (Int64, Int64) -> Void)? = nil) throws -> URL {
        try move(source, into: parent, keeping: keeping, alwaysCopy: false,
                 verifyChecksums: verifyChecksums, stop: stop, progress: progress).destination
    }

    /// `moveReporting(_:into:keeping:progress:)` with a stop flag, as `move(_:into:keeping:stop:progress:)`.
    public static func moveReporting(_ source: URL, into parent: URL, keeping: Set<String> = [],
                                     verifyChecksums: Bool = false, stop: () -> Bool,
                                     progress: (@Sendable (Int64, Int64) -> Void)? = nil) throws -> Moved {
        try move(source, into: parent, keeping: keeping, alwaysCopy: false,
                 verifyChecksums: verifyChecksums, stop: stop, progress: progress)
    }

    /// `alwaysCopy` takes the other-disk path on one disk, for tests.
    static func move(_ source: URL, into parent: URL, keeping: Set<String>, alwaysCopy: Bool,
                     verifyChecksums: Bool = false,
                     progress: (@Sendable (Int64, Int64) -> Void)?) throws(Failure) -> Moved {
        do {
            return try move(source, into: parent, keeping: keeping, alwaysCopy: alwaysCopy,
                            verifyChecksums: verifyChecksums, stop: { false }, progress: progress)
        } catch let failure as Failure {
            throw failure
        } catch {
            // Never stopped, so only a Failure comes out; this keeps the typed throw honest.
            throw .copyFailed(error.localizedDescription)
        }
    }

    /// Throws `Failure`, or `CancellationError` when `stop` says so before the copy is put in place.
    static func move(_ source: URL, into parent: URL, keeping: Set<String>, alwaysCopy: Bool,
                     verifyChecksums: Bool = false, stop: () -> Bool,
                     progress: (@Sendable (Int64, Int64) -> Void)?) throws -> Moved {
        let fm = FileManager.default
        let source = source.standardizedFileURL.resolvingSymlinksInPath()
        let parent = parent.standardizedFileURL.resolvingSymlinksInPath()
        let destination = parent.appending(path: source.lastPathComponent, directoryHint: .isDirectory)

        let caseInsensitive = isCaseInsensitiveComparison(source: source, parent: parent)
        let normSource = realPathForCompare(source, caseInsensitive: caseInsensitive)
        let normParent = realPathForCompare(parent, caseInsensitive: caseInsensitive)
        let normDestination = realPathForCompare(destination, caseInsensitive: caseInsensitive)

        if normSource == "/" || normParent == normSource || normParent.hasPrefix(normSource + "/") {
            throw Failure.insideItself
        }
        if normDestination == normSource { return Moved(destination: source) }

        // A folder that can't be listed is not an empty one: moving "nothing" would report success and leave the data.
        let listed: [String]
        do { listed = try fm.contentsOfDirectory(atPath: source.path) } catch { throw Failure.copyFailed(error.localizedDescription) }
        let items = listed.filter { !keeping.contains($0) }.sorted()
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isFolder) || Symlink.isLink(destination) {
            guard isFolder.boolValue, !Symlink.isLink(destination) else { throw Failure.destinationExists(source.lastPathComponent) }
            if let clash = items.first(where: { fm.fileExists(atPath: destination.appending(path: $0).path)
                                                || Symlink.isLink(destination.appending(path: $0)) }) {
                throw Failure.destinationExists(source.lastPathComponent + "/" + clash)
            }
        }

        let files = try listFilesStrict(in: source, excluding: keeping)
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        if stop() { throw CancellationError() }
        progress?(0, total)

        // Same disk: a rename is instant. Undo the renames done so far if one fails.
        if !alwaysCopy, FileClone.sameVolume(source, parent) {
            let made = !fm.fileExists(atPath: destination.path)
            do {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try rename(items, from: source, to: destination, stop: stop)
            } catch {
                if made { removeIfEmpty(destination) }
                if error is CancellationError { throw error }
                throw Failure.copyFailed(error.localizedDescription)
            }
            removeIfEmpty(source)
            progress?(total, total)
            return Moved(destination: destination)
        }

        let available = availableSpace(for: parent)
        if available < total { throw Failure.notEnoughSpace(needed: total, available: available) }

        // A name of our own, so nothing the person keeps there is ever replaced.
        let staging = parent.appending(path: ".\(source.lastPathComponent)-moving-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            var done: Int64 = 0
            for item in items {
                try FileClone.copy(source.appending(path: item), to: staging.appending(path: item), stop: stop) { size in
                    done += size
                    progress?(done, total)
                }
            }
            if stop() { throw CancellationError() }
        } catch {
            try? fm.removeItem(at: staging)
            if error is CancellationError { throw error }
            throw Failure.copyFailed(error.localizedDescription)
        }
        let copiedList: [File]
        do {
            copiedList = try listFilesStrict(in: staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        let copied = Dictionary(copiedList.map { ($0.path, $0) }) { first, _ in first }
        for file in files {
            guard copied[file.path] == file else {
                try? fm.removeItem(at: staging)
                throw Failure.verifyFailed(file.path)
            }
            if verifyChecksums, file.link == nil {
                do {
                    let origHash = try sha256(of: source.appending(path: file.path), stop: stop)
                    let copyHash = try sha256(of: staging.appending(path: file.path), stop: stop)
                    guard origHash == copyHash else {
                        try? fm.removeItem(at: staging)
                        throw Failure.verifyFailed(file.path)
                    }
                } catch is CancellationError {
                    try? fm.removeItem(at: staging)
                    throw CancellationError()
                } catch let failure as Failure {
                    throw failure
                } catch {
                    try? fm.removeItem(at: staging)
                    throw Failure.verifyFailed(file.path)
                }
            }
        }
        // The last moment to stop: from here the checked copy is put in place and the move finishes.
        if stop() {
            try? fm.removeItem(at: staging)
            throw CancellationError()
        }
        do {
            if fm.fileExists(atPath: destination.path) {
                // Into the existing folder: the staging folder is on the same disk, so these are renames.
                try rename(items, from: staging, to: destination, stop: { false })
                try? fm.removeItem(at: staging)
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw Failure.copyFailed(error.localizedDescription)
        }
        // The data is in place and checked; an old item that won't go is reported, not hidden.
        var leftBehind: [String] = []
        for item in items {
            let old = source.appending(path: item)
            do { try fm.removeItem(at: old) } catch {
                if fm.fileExists(atPath: old.path) || Symlink.isLink(old) { leftBehind.append(item) }
            }
        }
        removeIfEmpty(source)
        progress?(total, total)
        return Moved(destination: destination, leftBehind: leftBehind)
    }

    /// The files of an SQLite database (`store`, `-shm`, `-wal`) when it sits right in `folder`, for `keeping`:
    /// the app has it open, so it stays where it is. Empty when the database is elsewhere.
    public static func databaseFiles(store: URL, in folder: URL) -> Set<String> {
        guard store.deletingLastPathComponent().fileKitPath == folder.fileKitPath else { return [] }
        let name = store.lastPathComponent
        return [name, name + "-shm", name + "-wal"]
    }

    /// Every regular file and symbolic link under `folder`, with paths relative to it, sorted, leaving out the
    /// top-level items named in `excluding`. Links are listed, not followed.
    public static func listFiles(in folder: URL, excluding: Set<String> = []) -> [File] {
        (try? listFilesStrict(in: folder, excluding: excluding, ignoreErrors: true)) ?? []
    }

    /// Strict file listing that surfaces unreadable directories or entries as `Failure.copyFailed`.
    static func listFilesStrict(in folder: URL, excluding: Set<String> = [], ignoreErrors: Bool = false) throws(Failure) -> [File] {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey]
        let fm = FileManager.default
        var enumError: (any Error)?
        guard let walker = fm.enumerator(
            at: base,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { _, error in
                if ignoreErrors { return true }
                enumError = error
                return false
            }
        ) else {
            if ignoreErrors { return [] }
            throw .copyFailed("Cannot enumerate \(base.path)")
        }
        var files: [File] = []
        for case let url as URL in walker {
            let relative = relativePath(of: url, in: base)
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                if ignoreErrors { continue }
                throw .copyFailed(error.localizedDescription)
            }
            if walker.level == 1, excluding.contains(relative) {
                // skipDescendants after a file would skip the last folder seen instead.
                if values.isDirectory == true, values.isSymbolicLink != true { walker.skipDescendants() }
                continue
            }
            if values.isSymbolicLink == true {
                let target: String
                do {
                    target = try fm.destinationOfSymbolicLink(atPath: url.path)
                } catch {
                    if ignoreErrors { target = "" } else { throw .copyFailed(error.localizedDescription) }
                }
                files.append(File(path: relative, size: 0, link: target))
            } else if values.isRegularFile == true {
                files.append(File(path: relative, size: Int64(values.fileSize ?? 0)))
            }
        }
        if let enumError {
            throw .copyFailed(enumError.localizedDescription)
        }
        return files.sorted { $0.path < $1.path }
    }

    /// Bytes in the files under `folder` (what a move copies), leaving out the top-level items in `excluding`.
    public static func size(of folder: URL, excluding: Set<String> = []) -> Int64 {
        listFiles(in: folder, excluding: excluding).reduce(0) { $0 + $1.size }
    }

    /// Available bytes on the volume hosting `url`, walking up to the nearest existing ancestor if `url` doesn't exist yet.
    static func availableSpace(for url: URL) -> Int64 {
        let ancestor = FileClone.existingAncestor(of: url)
        let space = try? ancestor.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                           .volumeAvailableCapacityKey])
        return availableSpace(important: space?.volumeAvailableCapacityForImportantUsage,
                              plain: space?.volumeAvailableCapacity)
    }

    /// Free bytes for the copy. "Important usage" counts space macOS can free too, but some disks (external, network,
    /// not APFS) read 0 or nothing there: then the plain free space. Neither known: don't refuse (a copy that runs out
    /// of space fails and leaves the old folder as it was).
    static func availableSpace(important: Int64?, plain: Int?) -> Int64 {
        if let important, important > 0 { return important }
        if let plain { return Int64(plain) }
        return .max
    }

    /// Resolves symlinks and on-disk canonical case via `realpath` on the nearest existing ancestor, then appends any
    /// nonexistent tail components, for accurate containment and same-folder comparisons (including case-insensitive APFS).
    private static func realPathForCompare(_ url: URL, caseInsensitive: Bool) -> String {
        let fm = FileManager.default
        var probe = url.standardizedFileURL
        var tail: [String] = []
        while !fm.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            tail.append(probe.lastPathComponent)
            probe.deleteLastPathComponent()
        }
        var base: String
        if let resolved = realpath(probe.path, nil) {
            base = String(cString: resolved)
            free(resolved)
        } else {
            base = probe.resolvingSymlinksInPath().path(percentEncoded: false)
        }
        while base.count > 1, base.hasSuffix("/") { base.removeLast() }
        for component in tail.reversed() {
            base = base == "/" ? "/" + component : base + "/" + component
        }
        let normalized = base.precomposedStringWithCanonicalMapping
        return caseInsensitive ? normalized.lowercased() : normalized
    }

    private static func isCaseInsensitiveComparison(source: URL, parent: URL) -> Bool {
        let ancestor = FileClone.existingAncestor(of: source)
        let supportsCaseSensitive = (try? ancestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? true
        return !supportsCaseSensitive && FileClone.sameVolume(source, parent)
    }

    private static func sha256(of url: URL, stop: () -> Bool) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if stop() { throw CancellationError() }
            guard let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize()
    }

    /// Renames each item from `from` into `to`. When one fails or `stop` says so, those already renamed go back, last
    /// first, and the error is thrown: `from` is as it was (on one disk the old folder, on another the staging folder,
    /// removed after).
    private static func rename(_ items: [String], from: URL, to: URL, stop: () -> Bool) throws {
        let fm = FileManager.default
        var moved: [String] = []
        do {
            for item in items {
                if stop() { throw CancellationError() }
                try fm.moveItem(at: from.appending(path: item), to: to.appending(path: item))
                moved.append(item)
            }
        } catch {
            for item in moved.reversed() { try? fm.moveItem(at: to.appending(path: item), to: from.appending(path: item)) }
            throw error
        }
    }

    static func relativePath(of url: URL, in base: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        var root = base.path(percentEncoded: false)
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        if root == "/" {
            return path.hasPrefix("/") ? String(path.dropFirst()) : path
        }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : url.lastPathComponent
    }

    /// Removes `folder` only when it holds nothing but a .DS_Store. One that can't be listed may still hold data, so
    /// it stays; and the last step is `rmdir`, which can't remove anything that appeared in the meantime.
    private static func removeIfEmpty(_ folder: URL) {
        let fm = FileManager.default
        guard let left = try? fm.contentsOfDirectory(atPath: folder.path), left.allSatisfy({ $0 == ".DS_Store" }) else { return }
        if !left.isEmpty { try? fm.removeItem(at: folder.appending(path: ".DS_Store")) }
        _ = rmdir(folder.path)
    }
}
