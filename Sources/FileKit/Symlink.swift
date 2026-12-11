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
/// directory (never the process working directory), guards against cycles, and distinguishes
/// broken links from loops. Useful before `FileManager.contentsOfDirectory(at:)`, which does
/// not follow a trailing symbolic link on macOS/iOS.
public enum Symlink {
    /// Resolves a symbolic link chain. Returns nil when `url` is not a symbolic link.
    public static func resolve(_ url: URL, maxHops: Int = 40) -> SymlinkResolution? {
        guard url.isFileURL,
              let firstRaw = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
            return nil
        }
        var current = canonical(url)
        var raw = firstRaw
        let physicalStart = canonical(
            current.deletingLastPathComponent().resolvingSymlinksInPath()
                .appending(path: current.lastPathComponent, directoryHint: .notDirectory)
        ).path
        var visited: Set<String> = [current.path, physicalStart]

        for _ in 0..<maxHops {
            let requiresDirectory = raw.hasSuffix("/")
            let next: URL
            if raw.hasPrefix("/") {
                next = canonical(URL(filePath: raw, directoryHint: .notDirectory))
            } else {
                let parent = current.deletingLastPathComponent().resolvingSymlinksInPath()
                next = canonical(parent.appending(path: raw, directoryHint: .notDirectory))
            }
            if !visited.insert(next.path).inserted {
                return .loop(rawTarget: firstRaw)
            }
            if let nextRaw = try? FileManager.default.destinationOfSymbolicLink(atPath: next.path) {
                current = next
                raw = nextRaw
                continue
            }
            var info = stat()
            if stat(next.path, &info) == 0 {
                if requiresDirectory, (info.st_mode & S_IFMT) != S_IFDIR {
                    return .broken(rawTarget: firstRaw)
                }
                return .target(next, rawTarget: firstRaw)
            }
            switch errno {
            case ELOOP:
                return .loop(rawTarget: firstRaw)
            case EACCES, EPERM:
                return .target(next, rawTarget: firstRaw)
            default:
                return .broken(rawTarget: firstRaw)
            }
        }
        return .loop(rawTarget: firstRaw)
    }

    /// Returns the resolved target URL when `url` is a valid symbolic link, or `url` itself
    /// when it is not a link (or cannot be resolved). Safe to pass to `contentsOfDirectory(at:)`.
    public static func directoryTarget(of url: URL, maxHops: Int = 40) -> URL {
        if case .target(let resolved, _) = resolve(url, maxHops: maxHops) {
            return resolved
        }
        return url
    }

    private static func canonical(_ url: URL) -> URL {
        URL(filePath: url.standardizedFileURL.path(percentEncoded: false), directoryHint: .notDirectory)
    }
}
