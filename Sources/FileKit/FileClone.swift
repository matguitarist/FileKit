import Darwin
import Foundation

/// Copies that cost no space on APFS: a clone shares the original's blocks until one side changes.
/// Safe from any thread; call it off the main thread for anything bigger than a few files.
public enum FileClone {
    public enum Outcome: Equatable, Sendable {
        /// One clone of the whole item: instant, and no extra space.
        case cloned
        /// Copied file by file, each file cloned where the disk can.
        case copied
    }

    public enum Fallback: Equatable, Sendable {
        /// When the item can't be cloned (another disk, a disk that isn't APFS), copy it.
        case copy
        /// Throw `Failure.cannotClone` instead, so the app can ask before a full copy.
        case none
    }

    public enum Failure: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
        /// Something is already at the target; nothing was touched.
        case targetExists(String)
        /// The item can't be cloned there: another disk, or a disk that isn't APFS.
        case cannotClone(POSIXErrorCode)

        /// The system's words for the reason ("Cross-device link"), for a log line.
        public var reason: String {
            switch self {
            case .targetExists: String(cString: strerror(EEXIST))
            case .cannotClone(let code): String(cString: strerror(code.rawValue))
            }
        }

        /// For logs, in English: "Already exists: /path", "Can't clone: Cross-device link".
        public var description: String {
            switch self {
            case .targetExists(let path): "Already exists: \(path)"
            case .cannotClone: "Can't clone: \(reason)"
            }
        }

        public var errorDescription: String? { description }
    }

    /// Clones `source` (a file or a whole folder) to `target`, which must not exist yet; its folder is made.
    /// A symbolic link at `source` itself is followed. When the clone can't be made there, `fallback` decides.
    @discardableResult
    public static func clone(_ source: URL, to target: URL, fallback: Fallback = .copy) throws -> Outcome {
        if FileManager.default.fileExists(atPath: target.path) || isLink(target) { throw Failure.targetExists(target.path) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if clonefile(source.path, target.path, 0) == 0 { return .cloned }
        let reason = errno
        guard reason == EXDEV || reason == ENOTSUP || reason == ENOTTY else {
            throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
        }
        guard fallback == .copy else { throw Failure.cannotClone(POSIXErrorCode(rawValue: reason) ?? .ENOTSUP) }
        try copy(source.resolvingSymlinksInPath(), to: target)
        return .copied
    }

    /// Copies a file, link or folder to `target`, which must not exist yet. Each file is cloned where the disk can,
    /// links stay links, and permissions, extended attributes and tags come along. `copied` gets bytes as they land:
    /// a cloned or small file's size at once, a big file being copied in pieces of at least `progressStep` as they're
    /// written; the pieces add up to the file's size. Stops with `CancellationError` when `stop` says so (by default,
    /// when the current task is cancelled), between files and within a file being copied. On any failure, what was
    /// copied so far is removed; something that appeared at the target meanwhile, before this copy made it, is someone
    /// else's and stays.
    public static func copy(_ source: URL, to target: URL, stop: () -> Bool = { Task.isCancelled },
                            copied: (Int64) -> Void = { _ in }) throws {
        try copy(source, to: target, cloning: true, stop: stop, copied: copied)
    }

    /// The smallest piece of a big file `copy` reports to `copied` (the last piece of a file may be smaller).
    public static let progressStep: Int64 = 1 << 20

    /// `cloning` false copies the bytes even where a clone could be made, for tests.
    static func copy(_ source: URL, to target: URL, cloning: Bool, stop: () -> Bool, copied: (Int64) -> Void) throws {
        if FileManager.default.fileExists(atPath: target.path) || isLink(target) { throw Failure.targetExists(target.path) }
        var made = false
        do {
            try withoutActuallyEscaping(stop) { stop in
                try withoutActuallyEscaping(copied) { copied in
                    let watch = Watch(stop: stop, copied: copied)
                    try copyTree(source, to: target, cloning: cloning, watch: watch, made: &made)
                }
            }
        } catch {
            if made { try? FileManager.default.removeItem(at: target) }
            throw error
        }
    }

    /// True when both are on one volume, where a clone costs no space and a move is a rename. An item that doesn't
    /// exist yet is read from the nearest folder above it that does.
    public static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        guard let left = volume(of: a), let right = volume(of: b) else { return false }
        return left.isEqual(right)
    }

    static func volume(of url: URL) -> NSObject? {
        var probe = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        return (try? probe.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }

    static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    /// The stop flag and the progress of one `copy`, reached from copyfile's status callback.
    private final class Watch {
        let stop: () -> Bool
        let copied: (Int64) -> Void
        /// Bytes of the current file already reported.
        var reported: Int64 = 0
        var stopped = false

        init(stop: @escaping () -> Bool, copied: @escaping (Int64) -> Void) {
            self.stop = stop
            self.copied = copied
        }
    }

    /// `made` turns true once `target` was created here, so a failure removes only what this copy made.
    private static func copyTree(_ source: URL, to target: URL, cloning: Bool, watch: Watch, made: inout Bool) throws {
        if watch.stop() { throw CancellationError() }
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
        if values.isDirectory == true, values.isSymbolicLink != true {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            made = true
            let children = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted()
            for name in children {
                try copyTree(source.appending(path: name), to: target.appending(path: name), cloning: cloning, watch: watch,
                             made: &made)
            }
            // Permissions, extended attributes and tags, once the folder is full.
            _ = copyfile(source.path, target.path, nil, copyfile_flags_t(COPYFILE_METADATA))
        } else {
            let flags = copyfile_flags_t(COPYFILE_ALL | (cloning ? COPYFILE_CLONE : 0) | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
            watch.reported = 0
            watch.stopped = false
            // The status callback reports bytes as they're written and can stop partway; a clone lands whole.
            let state = copyfile_state_alloc()
            defer { copyfile_state_free(state) }
            let callback: copyfile_callback_t = { what, stage, state, _, _, context in
                guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let context else { return COPYFILE_CONTINUE }
                let watch = Unmanaged<Watch>.fromOpaque(context).takeUnretainedValue()
                if watch.stop() {
                    watch.stopped = true
                    return COPYFILE_QUIT
                }
                var written: off_t = 0
                if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &written) == 0,
                   Int64(written) - watch.reported >= FileClone.progressStep {
                    watch.copied(Int64(written) - watch.reported)
                    watch.reported = Int64(written)
                }
                return COPYFILE_CONTINUE
            }
            let result = withExtendedLifetime(watch) {
                _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
                _ = copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(watch).toOpaque())
                return copyfile(source.path, target.path, state, flags)
            }
            guard result == 0 else {
                let reason = errno
                // COPYFILE_EXCL: unless the target was already there, a half-written one is this copy's.
                if reason != EEXIST { made = true }
                if watch.stopped { throw CancellationError() }
                throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
            }
            made = true
            let size = Int64(values.fileSize ?? 0)
            // Every file is reported (an empty one as 0), with what the pieces didn't cover yet.
            if values.isSymbolicLink != true, size > watch.reported || watch.reported == 0 {
                watch.copied(max(size - watch.reported, 0))
            }
        }
    }
}
