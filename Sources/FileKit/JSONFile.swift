import Darwin
import Foundation

/// A Codable value kept in one JSON file: read whole, written whole and atomically, so a crash mid-write leaves the
/// last good file. Its folder is made on the first save. Safe from any thread; call it off the main thread for a
/// big value (a library of thousands of items takes tens of milliseconds to encode).
public struct JSONFile<Value: Codable>: Sendable {
    public enum Dates: Sendable, Equatable {
        /// "2026-11-24T21:30:00Z": readable, and what my apps write.
        case iso8601
        /// Foundation's default: seconds since 2001 as a number.
        case foundation
        case secondsSince1970
    }

    /// A file that couldn't be read as the value, or couldn't be read at all. With `setAsideDamaged`, it was renamed
    /// to `keptAt`, so the next save can't overwrite what the person had.
    public struct Damaged: Error, LocalizedError, Sendable {
        public enum Cause: Sendable, Equatable {
            /// The bytes were read but aren't the value: bad JSON, a missing key, a wrong type.
            case notTheValue
            /// The file couldn't be read at all: no permission, a folder in its place, a read error.
            case unreadable
        }

        public let url: URL
        public let keptAt: URL?
        public let reason: String
        public var cause: Cause = .notTheValue

        public var errorDescription: String? { reason }
    }

    public let url: URL
    public var dates: Dates
    /// Indented with sorted keys, so a diff of two versions is readable. False writes one compact line.
    public var pretty: Bool
    /// Optional POSIX permissions (for example `0o600`) applied when saving.
    public var permissions: Int?
    #if os(iOS)
    /// Optional iOS file-protection class applied when saving.
    public var fileProtection: FileProtectionType?
    #endif
    /// When true, saving copies the existing file to `<file>.bak` before replacing it.
    public var keepsBackup: Bool

    #if os(iOS)
    public init(_ url: URL, dates: Dates = .iso8601, pretty: Bool = true, permissions: Int? = nil,
                fileProtection: FileProtectionType? = nil, keepsBackup: Bool = false) {
        self.url = url
        self.dates = dates
        self.pretty = pretty
        self.permissions = permissions
        self.fileProtection = fileProtection
        self.keepsBackup = keepsBackup
    }
    #else
    public init(_ url: URL, dates: Dates = .iso8601, pretty: Bool = true, permissions: Int? = nil,
                keepsBackup: Bool = false) {
        self.url = url
        self.dates = dates
        self.pretty = pretty
        self.permissions = permissions
        self.keepsBackup = keepsBackup
    }
    #endif

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Location of the last known-good backup written when `keepsBackup` is true (`<file>.bak`).
    public var backupURL: URL { url.appendingPathExtension("bak") }

    /// The value, or nil when there is no file yet. Throws `Damaged` when the file can't be read as the value
    /// (`cause` `.notTheValue`) or can't be read at all (`.unreadable`: no permission, a folder in its place); with
    /// `setAsideDamaged` the file is first renamed to "<name> (damaged <date>).json" beside it, so the next save
    /// can't write over it.
    public func load(setAsideDamaged: Bool = false) throws -> Value? {
        guard exists || Symlink.isLink(url) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw damaged(.unreadable, error, setAside: setAsideDamaged)
        }
        do {
            return try JSONCoders.decoder(dates).decode(Value.self, from: data)
        } catch {
            throw damaged(.notTheValue, error, setAside: setAsideDamaged)
        }
    }

    private func damaged(_ cause: Damaged.Cause, _ error: any Error, setAside: Bool) -> Damaged {
        var kept: URL?
        if setAside {
            let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
                .timeSeparator(.omitted).dateTimeSeparator(.space))
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            let dir = url.deletingLastPathComponent()
            let fm = FileManager.default
            for attempt in 1...100 {
                let suffix = attempt == 1 ? "" : " \(attempt)"
                let name = "\(stem) (damaged \(stamp)\(suffix))"
                let target = ext.isEmpty
                    ? dir.appending(path: name)
                    : dir.appending(path: name).appendingPathExtension(ext)
                if fm.fileExists(atPath: target.path) || Symlink.isLink(target) { continue }
                if (try? fm.moveItem(at: url, to: target)) != nil {
                    kept = target
                    break
                }
            }
            if kept == nil {
                let name = "\(stem) (damaged \(stamp) \(UUID().uuidString.prefix(8)))"
                let target = ext.isEmpty
                    ? dir.appending(path: name)
                    : dir.appending(path: name).appendingPathExtension(ext)
                if (try? fm.moveItem(at: url, to: target)) != nil { kept = target }
            }
        }
        return Damaged(url: url, keptAt: kept, reason: Self.describe(error), cause: cause)
    }

    /// The value, or `fallback` when there is no file yet.
    public func load(or fallback: @autoclosure () -> Value, setAsideDamaged: Bool = false) throws -> Value {
        try load(setAsideDamaged: setAsideDamaged) ?? fallback()
    }

    /// Writes the value atomically, making the folder when needed.
    public func save(_ value: Value) throws {
        let data = try JSONCoders.encoder(dates, pretty: pretty).encode(value)
        let dir = url.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if keepsBackup, exists {
            let backup = backupURL
            let tempBackup = dir.appending(path: ".\(backup.lastPathComponent)-\(UUID().uuidString).tmp")
            do {
                try fm.copyItem(at: url, to: tempBackup)
                guard rename(tempBackup.path, backup.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                try? fm.removeItem(at: tempBackup)
                throw error
            }
        }

        if let permissions {
            let temp = dir.appending(path: ".\(url.lastPathComponent)-\(UUID().uuidString).tmp")
            var attrs: [FileAttributeKey: Any] = [.posixPermissions: permissions]
            #if os(iOS)
            if let fileProtection { attrs[.protectionKey] = fileProtection }
            #endif
            guard fm.createFile(atPath: temp.path, contents: data, attributes: attrs) else {
                throw POSIXError(.EIO)
            }
            do {
                try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: temp.path)
                guard rename(temp.path, url.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                try? fm.removeItem(at: temp)
                throw error
            }
        } else {
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            if let fileProtection {
                switch fileProtection {
                case .none: options.insert(.noFileProtection)
                case .complete: options.insert(.completeFileProtection)
                case .completeUnlessOpen: options.insert(.completeFileProtectionUnlessOpen)
                case .completeUntilFirstUserAuthentication: options.insert(.completeFileProtectionUntilFirstUserAuthentication)
                default: break
                }
            }
            #endif
            try data.write(to: url, options: options)
            #if os(iOS)
            if let fileProtection {
                try fm.setAttributes([.protectionKey: fileProtection], ofItemAtPath: url.path)
            }
            #endif
        }
    }

    /// Deletes the file (or a broken symbolic link at `url`); nothing happens when there is none.
    public func remove() throws {
        guard exists || Symlink.isLink(url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// A new encoder set up like the file's, for the app to use or change.
    public var encoder: JSONEncoder { JSONCoders.makeEncoder(dates, pretty: pretty) }

    /// A new decoder set up like the file's, for the app to use or change.
    public var decoder: JSONDecoder { JSONCoders.makeDecoder(dates) }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .dataCorrupted(let context), .keyNotFound(_, let context), .typeMismatch(_, let context), .valueNotFound(_, let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }
}

/// Builds fresh `JSONEncoder` and `JSONDecoder` instances per operation so non-`Sendable` coders are never shared
/// across threads.
enum JSONCoders {
    static func encoder<V>(_ dates: JSONFile<V>.Dates, pretty: Bool) -> JSONEncoder {
        makeEncoder(dates, pretty: pretty)
    }

    static func decoder<V>(_ dates: JSONFile<V>.Dates) -> JSONDecoder {
        makeDecoder(dates)
    }

    static func makeEncoder<V>(_ dates: JSONFile<V>.Dates, pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        if pretty { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
        switch dates {
        case .iso8601: encoder.dateEncodingStrategy = .iso8601
        case .foundation: encoder.dateEncodingStrategy = .deferredToDate
        case .secondsSince1970: encoder.dateEncodingStrategy = .secondsSince1970
        }
        return encoder
    }

    static func makeDecoder<V>(_ dates: JSONFile<V>.Dates) -> JSONDecoder {
        let decoder = JSONDecoder()
        switch dates {
        case .iso8601: decoder.dateDecodingStrategy = .iso8601
        case .foundation: decoder.dateDecodingStrategy = .deferredToDate
        case .secondsSince1970: decoder.dateDecodingStrategy = .secondsSince1970
        }
        return decoder
    }
}
