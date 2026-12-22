import Darwin
import Foundation
import os

/// How much room a file or folder takes: allocated (what the disk counts, as the Finder shows it) and logical (the
/// bytes in the files). Hidden files count, a file with several hard links counts once, symbolic links are not
/// followed. Safe from any thread; the async functions walk the folder off Swift's cooperative thread pool.
public enum FolderSize {
    /// What a walk found.
    public struct Summary: Sendable, Equatable {
        /// Bytes the disk gives the files: sparse, compressed and cloned files count as they are stored.
        public var allocated: Int64 = 0
        /// Bytes in the files, as a copy to another disk would need.
        public var logical: Int64 = 0
        /// Regular files, each hard-linked file once.
        public var files = 0
        /// Every item counted, at every depth: files, folders, links (1 for a single regular file).
        public var items = 0

        public init(allocated: Int64 = 0, logical: Int64 = 0, files: Int = 0, items: Int = 0) {
            self.allocated = allocated
            self.logical = logical
            self.files = files
            self.items = items
        }
    }

    public struct Options: Sendable, Equatable {
        /// Names of items directly inside the folder that are left out (a database that stays behind).
        public var excluding: Set<String>
        /// Folders left out wherever they are, with everything in them ("FolderSize.otherAppsData").
        public var skipping: [URL]
        /// Leaves out other disks mounted inside the folder.
        public var staysOnVolume: Bool
        /// Counts a file with several hard links once per link, as a copy or a zip that doesn't keep links needs.
        /// False (the default) counts it once, as the disk does.
        public var countsEveryLink: Bool

        public init(excluding: Set<String> = [], skipping: [URL] = [], staysOnVolume: Bool = false,
                    countsEveryLink: Bool = false) {
            self.excluding = excluding
            self.skipping = skipping
            self.staysOnVolume = staysOnVolume
            self.countsEveryLink = countsEveryLink
        }
    }

    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        /// The folder itself can't be read: its size isn't known, which is not the same as zero.
        case unreadable

        public var errorDescription: String? {
            switch self {
            case .unreadable: "Folder could not be read"
            }
        }
    }

    /// Other apps' data in ~/Library: reading it makes macOS ask the person for permission.
    public static var otherAppsData: [URL] {
        let library = URL.homeDirectory.appending(path: "Library", directoryHint: .isDirectory)
        return [library.appending(path: "Containers"), library.appending(path: "Group Containers")]
    }

    private static let ioQueue = DispatchQueue(label: "FileKit.FolderSize.io", qos: .utility, attributes: .concurrent)

    private final class CancelFlag: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        var isCancelled: Bool { state.withLock { $0 } }
        func cancel() { state.withLock { $0 = true } }
    }

    private struct DeviceInode: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    // MARK: Async, off Swift's cooperative thread pool

    /// Allocated bytes, as the Finder shows them. 0 when it can't be read or the task is cancelled.
    public static func allocated(of url: URL, options: Options = Options()) async -> Int64 {
        (try? await measure(url, options: options).allocated) ?? 0
    }

    /// Bytes in the files, as a copy needs. 0 when it can't be read or the task is cancelled.
    public static func logical(of url: URL, options: Options = Options()) async -> Int64 {
        (try? await measure(url, options: options).logical) ?? 0
    }

    /// Both sizes and the counts. Runs on a dedicated I/O queue off Swift's cooperative thread pool. Throws
    /// `Failure.unreadable` when the folder can't be read, and `CancellationError` when the task is cancelled.
    public static func measure(_ url: URL, options: Options = Options()) async throws -> Summary {
        if Task.isCancelled { throw CancellationError() }
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                ioQueue.async {
                    do {
                        let result = try summary(of: url, options: options, isCancelled: { flag.isCancelled })
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    // MARK: Sync, for code already off the main thread

    /// Both sizes and the counts, on this thread. Stops with `CancellationError` when the current task is cancelled.
    public static func summary(of url: URL, options: Options = Options()) throws -> Summary {
        try summary(of: url, options: options, isCancelled: { Task.isCancelled })
    }

    private static func summary(of url: URL, options: Options, isCancelled: () -> Bool) throws -> Summary {
        if isCancelled() { throw CancellationError() }

        let walkRoot = normalizedRootPath(url)
        var topStat = stat()
        guard lstat(walkRoot, &topStat) == 0 else { throw Failure.unreadable }
        let topType = topStat.st_mode & S_IFMT

        var result = Summary()
        if topType == S_IFLNK { return result }
        if topType != S_IFDIR {
            result.items = 1
            if topType == S_IFREG {
                result.files = 1
                result.allocated = Int64(topStat.st_blocks) * 512
                result.logical = Int64(topStat.st_size)
            }
            return result
        }

        let skipped = Set(options.skipping.map(\.fileKitPath))
        let resolvedRoot = skipped.isEmpty ? "" : url.fileKitPath
        if !skipped.isEmpty,
           skipped.contains(resolvedRoot) || skipped.contains(where: { resolvedRoot.hasPrefix($0 + "/") }) {
            return result
        }

        // Verify the root directory itself can be opened; otherwise report unreadable rather than zero.
        guard let handle = opendir(walkRoot) else { throw Failure.unreadable }
        closedir(handle)

        guard let cRoot = strdup(walkRoot) else { throw Failure.unreadable }
        defer { free(cRoot) }
        var paths: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
        let ftsFlags = FTS_PHYSICAL | FTS_NOCHDIR | (options.staysOnVolume ? FTS_XDEV : 0)
        guard let fts = paths.withUnsafeMutableBufferPointer({ buf in
            fts_open(buf.baseAddress, ftsFlags, nil)
        }) else {
            throw Failure.unreadable
        }
        defer { _ = fts_close(fts) }

        let walkPrefix = walkRoot == "/" ? "/" : walkRoot + "/"
        let resolvedPrefix = resolvedRoot == "/" ? "/" : resolvedRoot + "/"
        let rootDev = topStat.st_dev
        let hasExcluding = !options.excluding.isEmpty
        let hasSkipping = !skipped.isEmpty
        var seenHardLinks: Set<DeviceInode> = []
        var visited = 0

        while let entry = fts_read(fts) {
            visited += 1
            if visited & 0xFF == 0, isCancelled() { throw CancellationError() }

            let info = Int32(entry.pointee.fts_info)
            let level = entry.pointee.fts_level

            if level == 0 {
                if info == FTS_DNR || info == FTS_ERR || info == FTS_NS {
                    throw Failure.unreadable
                }
                continue
            }

            if info == FTS_DP || info == FTS_DOT { continue }
            if info == FTS_ERR || info == FTS_NS { continue }

            let isDir = (info == FTS_D || info == FTS_DNR)

            if level == 1, hasExcluding, let pathPtr = entry.pointee.fts_path {
                let pathLen = Int(entry.pointee.fts_pathlen)
                let nameLen = Int(entry.pointee.fts_namelen)
                let name: String
                if pathLen >= nameLen {
                    name = String(decoding: UnsafeRawBufferPointer(start: pathPtr.advanced(by: pathLen - nameLen), count: nameLen), as: UTF8.self)
                } else {
                    name = URL(filePath: String(cString: pathPtr)).lastPathComponent
                }
                if options.excluding.contains(name) {
                    if info == FTS_D { _ = fts_set(fts, entry, FTS_SKIP) }
                    continue
                }
            }

            if isDir {
                if hasSkipping, let pathPtr = entry.pointee.fts_path {
                    let entryPath = String(cString: pathPtr)
                    let resolvedEntry = entryPath.hasPrefix(walkPrefix)
                        ? resolvedPrefix + entryPath.dropFirst(walkPrefix.count)
                        : URL(filePath: entryPath).fileKitPath
                    if skipped.contains(resolvedEntry) {
                        if info == FTS_D { _ = fts_set(fts, entry, FTS_SKIP) }
                        continue
                    }
                }
                if options.staysOnVolume, let st = entry.pointee.fts_statp, st.pointee.st_dev != rootDev {
                    if info == FTS_D { _ = fts_set(fts, entry, FTS_SKIP) }
                    continue
                }
                result.items += 1
                continue
            }

            result.items += 1
            if info == FTS_F, let st = entry.pointee.fts_statp {
                if !options.countsEveryLink, st.pointee.st_nlink > 1 {
                    if !seenHardLinks.insert(DeviceInode(dev: st.pointee.st_dev, ino: st.pointee.st_ino)).inserted {
                        continue
                    }
                }
                result.files += 1
                result.allocated += Int64(st.pointee.st_blocks) * 512
                result.logical += Int64(st.pointee.st_size)
            }
        }

        if isCancelled() { throw CancellationError() }
        return result
    }

    private static func normalizedRootPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// What the path of everything found walking `url` starts with.
    static func walkedPrefix(_ url: URL) -> String {
        url.standardizedFileURL.path(percentEncoded: false).replacing(/\/$/, with: "") + "/"
    }

    /// The path of `item`, found by walking the folder spelled `walked`, as `fileKitPath` reads it.
    static func resolvedPath(of item: URL, walked: String, resolved: String) -> String {
        let path = item.standardizedFileURL.path(percentEncoded: false).replacing(/\/$/, with: "")
        guard path.hasPrefix(walked) else { return item.fileKitPath }
        return resolved + path.dropFirst(walked.count)
    }
}

extension FolderSize {
    /// Files with several names, seen once. A file number is only unique on its own disk, so the key is both.
    struct HardLinks {
        private struct Key: Hashable {
            let volume: NSObject?
            let id: UInt64
        }
        private var seen: Set<Key> = []

        /// True the first time this file is seen on this disk.
        mutating func firstTime(volume: NSObject?, id: UInt64) -> Bool {
            seen.insert(Key(volume: volume, id: id)).inserted
        }
    }
}

extension URL {
    /// The path with symbolic links resolved (/tmp and /private/tmp read the same), so two spellings of one folder
    /// compare equal. A system call per component: resolve a root once, not every folder under it.
    var fileKitPath: String {
        standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
            .replacing(/\/$/, with: "")
    }
}
