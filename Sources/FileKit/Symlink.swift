import Darwin
import Foundation

/// What a symbolic link points to, resolved relative to each link's parent folder.
public enum SymlinkResolution: Equatable, Sendable {
    /// Resolved to an existing item at `URL`. `rawTarget` is the immediate link's stored text.
    case target(URL, rawTarget: String)
    /// The link (or a link in its chain) points to a path that doesn't exist.
    case broken(rawTarget: String)
    /// Following the link repeats a path or exceeds the hop limit.
    case loop(rawTarget: String)

    /// The stored destination text of the original symbolic link.
    public var rawTarget: String {
        switch self {
        case .target(_, let raw), .broken(let raw), .loop(let raw): raw
        }
    }
}

/// Safe symbolic link resolution: resolves relative targets against each link's own parent
/// directory (never the process working directory), resolves intermediate symlinks before
/// collapsing `..`, guards against cycles, and distinguishes broken links from loops. Useful
/// before `FileManager.contentsOfDirectory(at:)`, which does not follow a trailing symbolic
/// link on macOS/iOS.
public enum Symlink {
    private struct HopState: Hashable {
        let path: String
        let remaining: [String]
    }

    /// True when `url` is a symbolic link itself (even if its target is missing).
    static func isLink(_ url: URL) -> Bool {
        var info = stat()
        let path = stripTrailingSlash(url.path(percentEncoded: false))
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Resolves a symbolic link chain. Returns nil when `url` is not a symbolic link.
    public static func resolve(_ url: URL, maxHops: Int = 40) -> SymlinkResolution? {
        guard url.isFileURL else { return nil }
        let startPath = stripTrailingSlash(url.path(percentEncoded: false))
        guard let firstRaw = try? FileManager.default.destinationOfSymbolicLink(atPath: startPath) else {
            return nil
        }
        guard !firstRaw.isEmpty else { return .broken(rawTarget: firstRaw) }

        let parentURL = URL(filePath: startPath, directoryHint: .notDirectory)
            .standardizedFileURL
            .deletingLastPathComponent()
            .resolvingSymlinksInPath()
        let physicalParent = stripTrailingSlash(parentURL.path(percentEncoded: false))
        let startName = URL(filePath: startPath, directoryHint: .notDirectory).lastPathComponent
        let physicalStart = joinPath(physicalParent, startName)

        var requiresDirectory = firstRaw.hasSuffix("/")
        var baseDir = firstRaw.hasPrefix("/") ? "/" : physicalParent
        var remaining = splitComponents(firstRaw)
        var visitedStates: Set<HopState> = [HopState(path: physicalStart, remaining: [])]
        var hops = 1

        while !remaining.isEmpty {
            let part = remaining.removeFirst()
            if part == "." {
                var info = stat()
                guard stat(baseDir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                    return .broken(rawTarget: firstRaw)
                }
                continue
            }
            if part == ".." {
                var info = stat()
                guard stat(baseDir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                    return .broken(rawTarget: firstRaw)
                }
                baseDir = parentPath(of: baseDir)
                continue
            }

            let candidate = joinPath(baseDir, part)
            if let nextRaw = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                guard !nextRaw.isEmpty else { return .broken(rawTarget: firstRaw) }
                let state = HopState(path: candidate, remaining: remaining)
                guard visitedStates.insert(state).inserted else {
                    return .loop(rawTarget: firstRaw)
                }
                hops += 1
                guard hops <= maxHops else {
                    return .loop(rawTarget: firstRaw)
                }
                if remaining.isEmpty {
                    requiresDirectory = requiresDirectory || nextRaw.hasSuffix("/")
                }
                if nextRaw.hasPrefix("/") {
                    baseDir = "/"
                }
                let nextParts = splitComponents(nextRaw)
                if !nextParts.isEmpty {
                    remaining.insert(contentsOf: nextParts, at: 0)
                }
                continue
            }

            var info = stat()
            if lstat(candidate, &info) == 0 {
                let isDir = (info.st_mode & S_IFMT) == S_IFDIR
                if !remaining.isEmpty {
                    guard isDir else { return .broken(rawTarget: firstRaw) }
                    baseDir = candidate
                    continue
                }
                if requiresDirectory, !isDir {
                    return .broken(rawTarget: firstRaw)
                }
                return .target(targetURL(for: candidate), rawTarget: firstRaw)
            }

            switch errno {
            case ELOOP:
                return .loop(rawTarget: firstRaw)
            case EACCES, EPERM:
                if remaining.isEmpty {
                    return .target(targetURL(for: candidate), rawTarget: firstRaw)
                }
                return .broken(rawTarget: firstRaw)
            default:
                return .broken(rawTarget: firstRaw)
            }
        }

        // Remaining components were empty (e.g. target was "/", ".", or ended in "..").
        var info = stat()
        if stat(baseDir, &info) == 0 {
            if requiresDirectory, (info.st_mode & S_IFMT) != S_IFDIR {
                return .broken(rawTarget: firstRaw)
            }
            return .target(targetURL(for: baseDir), rawTarget: firstRaw)
        }
        switch errno {
        case ELOOP:
            return .loop(rawTarget: firstRaw)
        case EACCES, EPERM:
            return .target(targetURL(for: baseDir), rawTarget: firstRaw)
        default:
            return .broken(rawTarget: firstRaw)
        }
    }

    /// Returns the resolved target URL when `url` is a valid symbolic link, or `url` itself
    /// when it is not a link (or cannot be resolved). Safe to pass to `contentsOfDirectory(at:)`.
    public static func directoryTarget(of url: URL, maxHops: Int = 40) -> URL {
        if case .target(let resolved, _) = resolve(url, maxHops: maxHops) {
            return resolved
        }
        return url
    }

    private static func targetURL(for path: String) -> URL {
        let resolved = URL(filePath: path, directoryHint: .notDirectory).resolvingSymlinksInPath()
        return URL(filePath: stripTrailingSlash(resolved.standardizedFileURL.path(percentEncoded: false)),
                   directoryHint: .notDirectory)
    }

    private static func splitComponents(_ raw: String) -> [String] {
        raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func joinPath(_ base: String, _ component: String) -> String {
        base == "/" ? "/" + component : base + "/" + component
    }

    private static func parentPath(of path: String) -> String {
        guard path != "/" else { return "/" }
        guard let slash = path.lastIndex(of: "/") else { return "/" }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}
