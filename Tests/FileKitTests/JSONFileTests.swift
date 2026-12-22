import Foundation
import Testing
@testable import FileKit

struct Library: Codable, Equatable, Sendable {
    var games: [String]
    var added: Date
}

@Suite struct JSONFileTests {
    let sample = Library(games: ["Katawa Shoujo", "Doki Doki"], added: Date(timeIntervalSince1970: 1_700_000_000))

    @Test func savesAndLoadsMakingTheFolder() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("deep/folder/library.json"))
        #expect(try file.load() == nil)
        #expect(try file.load(or: Library(games: [], added: .distantPast)).games.isEmpty)
        try file.save(sample)
        #expect(file.exists)
        #expect(try file.load() == sample)
    }

    @Test func writesReadableISODatesWithSortedKeys() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))
        try file.save(sample)
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.contains("\"2023-11-14T22:13:20Z\""))
        #expect(text.firstRange(of: "added")!.lowerBound < text.firstRange(of: "games")!.lowerBound)
        #expect(text.contains("\n"))
    }

    @Test func otherDateStylesAndCompactFiles() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"), dates: .secondsSince1970, pretty: false)
        try file.save(sample)
        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.contains("1700000000"))
        #expect(!text.contains("\n"))
        #expect(try file.load() == sample)
        let foundation = JSONFile<Library>(s.url("f.json"), dates: .foundation)
        try foundation.save(sample)
        #expect(try foundation.load() == sample)
        // What JSONEncoder() writes with no settings reads back the same.
        try JSONEncoder().encode(sample).write(to: s.url("plain.json"))
        #expect(try JSONFile<Library>(s.url("plain.json"), dates: .foundation).load() == sample)
    }

    @Test func aDamagedFileThrowsAndStaysWhereItIs() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))
        try Data("{\"games\": [1, 2]".utf8).write(to: file.url)
        #expect(throws: JSONFile<Library>.Damaged.self) { try file.load() }
        #expect(file.exists)
    }

    @Test func aDamagedFileCanBeSetAsideSoASaveCantEraseIt() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))
        try Data("{\"games\": \"not a list\", \"added\": \"2023-11-14T22:13:20Z\"}".utf8).write(to: file.url)
        do {
            _ = try file.load(setAsideDamaged: true)
            Issue.record("a damaged file loaded")
        } catch let damaged as JSONFile<Library>.Damaged {
            #expect(damaged.reason.contains("games"))
            let kept = try #require(damaged.keptAt)
            #expect(kept.lastPathComponent.hasPrefix("library (damaged "))
            #expect(kept.pathExtension == "json")
            #expect(try String(contentsOf: kept, encoding: .utf8).contains("not a list"))
        }
        #expect(!file.exists)
        #expect(try file.load() == nil)
    }

    @Test func aSaveReplacesTheWholeFile() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<[String]>(s.url("list.json"))
        try file.save(Array(repeating: "a long line of text", count: 500))
        try file.save(["short"])
        #expect(try file.load() == ["short"])
        // Atomic: no temporary file is left beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.root.path) == ["list.json"])
        try file.remove()
        try file.remove()
        #expect(!file.exists)
    }

    @Test func aFileThatCantBeReadAtAllIsReportedAndSetAside() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))
        try file.save(sample)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.url.path)
        do {
            _ = try file.load()
            Issue.record("an unreadable file loaded")
        } catch let damaged as JSONFile<Library>.Damaged {
            #expect(damaged.cause == .unreadable)
            #expect(damaged.keptAt == nil)
            #expect(file.exists)
        }
        do {
            _ = try file.load(setAsideDamaged: true)
            Issue.record("an unreadable file loaded")
        } catch let damaged as JSONFile<Library>.Damaged {
            #expect(damaged.cause == .unreadable)
            let kept = try #require(damaged.keptAt)
            #expect(!file.exists)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: kept.path)
            #expect(try JSONFile<Library>(kept).load() == sample)
        }
    }

    @Test func aFolderInPlaceOfTheFileIsUnreadable() throws {
        let s = try Scratch()
        defer { s.clean() }
        try s.folder("library.json/inside")
        let file = JSONFile<Library>(s.url("library.json"))
        #expect { try file.load() } throws: { ($0 as? JSONFile<Library>.Damaged)?.cause == .unreadable }
    }

    @Test func badJSONIsNotTheValue() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))
        try Data("{ not json".utf8).write(to: file.url)
        #expect { try file.load() } throws: { ($0 as? JSONFile<Library>.Damaged)?.cause == .notTheValue }
    }

    /// Every date style and layout writes what a JSONEncoder set up the same way writes, and reads back.
    @Test(arguments: [JSONFile<Library>.Dates.iso8601, .foundation, .secondsSince1970], [true, false])
    func eachStyleWritesWhatItsEncoderWrites(dates: JSONFile<Library>.Dates, pretty: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"), dates: dates, pretty: pretty)
        try file.save(sample)
        let expected = JSONEncoder()
        if pretty { expected.outputFormatting = [.prettyPrinted, .sortedKeys] }
        switch dates {
        case .iso8601: expected.dateEncodingStrategy = .iso8601
        case .foundation: expected.dateEncodingStrategy = .deferredToDate
        case .secondsSince1970: expected.dateEncodingStrategy = .secondsSince1970
        }
        let written = try Data(contentsOf: file.url), wanted = try expected.encode(sample)
        if pretty {
            #expect(written == wanted)
        } else {
            // Without sorted keys the order may differ from one encode to the next: compare the values.
            #expect(!written.contains(UInt8(ascii: "\n")))
            let a = try JSONSerialization.jsonObject(with: written) as? NSDictionary
            let b = try JSONSerialization.jsonObject(with: wanted) as? NSDictionary
            #expect(a != nil && a == b)
        }
        #expect(try file.load() == sample)
        // Changing the style of a file value changes what it writes.
        var other = file
        other.pretty.toggle()
        try other.save(sample)
        #expect(try Data(contentsOf: file.url).contains(UInt8(ascii: "\n")) == !pretty)
        #expect(try other.load() == sample)
    }

    /// The encoder and decoder a file hands out are the app's own to change: changing one doesn't change the file's.
    @Test func theCodersItHandsOutAreTheAppsOwn() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"), dates: .secondsSince1970, pretty: false)
        let encoder = file.encoder
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        #expect(file.encoder !== encoder)
        try file.save(sample)
        #expect(try String(contentsOf: file.url, encoding: .utf8).contains("1700000000"))
        let decoder = file.decoder
        decoder.dateDecodingStrategy = .iso8601
        #expect(try file.load() == sample)
    }

    @Test func eachOperationUsesAFreshCoder() {
        #expect(JSONCoders.encoder(JSONFile<Library>.Dates.iso8601, pretty: true)
                !== JSONCoders.encoder(JSONFile<[String]>.Dates.iso8601, pretty: true))
        #expect(JSONCoders.decoder(JSONFile<Library>.Dates.secondsSince1970)
                !== JSONCoders.decoder(JSONFile<Library>.Dates.secondsSince1970))
    }

    /// Many files saved and read at once from many threads each come back whole.
    @Test func savesAndLoadsFromManyThreadsAtOnce() async throws {
        let s = try Scratch()
        defer { s.clean() }
        let root = s.root
        let sample = sample
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    let file = JSONFile<Library>(root.appending(path: "f\(index % 8)/library-\(index).json"),
                                                 dates: index % 2 == 0 ? .iso8601 : .secondsSince1970, pretty: index % 3 == 0)
                    for _ in 0..<10 {
                        try file.save(sample)
                        #expect(try file.load() == sample)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func sameSecondDamagedLoadsGetDistinctSetAsideNames() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<Library>(s.url("library.json"))

        try Data("{ bad 1".utf8).write(to: file.url)
        var firstKept: URL?
        do { _ = try file.load(setAsideDamaged: true) } catch let d as JSONFile<Library>.Damaged { firstKept = d.keptAt }
        let kept1 = try #require(firstKept)

        try Data("{ bad 2".utf8).write(to: file.url)
        var secondKept: URL?
        do { _ = try file.load(setAsideDamaged: true) } catch let d as JSONFile<Library>.Damaged { secondKept = d.keptAt }
        let kept2 = try #require(secondKept)

        #expect(kept1 != kept2)
        #expect(try String(contentsOf: kept1, encoding: .utf8) == "{ bad 1")
        #expect(try String(contentsOf: kept2, encoding: .utf8) == "{ bad 2")
    }

    @Test func removeDeletesBrokenSymlinks() throws {
        let s = try Scratch()
        defer { s.clean() }
        try s.link("library.json", to: "does-not-exist.json")
        let file = JSONFile<Library>(s.url("library.json"))
        #expect(!file.exists)
        #expect(Symlink.isLink(file.url))
        try file.remove()
        #expect(!Symlink.isLink(file.url))
    }

    @Test func savesWithPermissionsAndKeepsBackup() throws {
        let s = try Scratch()
        defer { s.clean() }
        let file = JSONFile<[String]>(s.url("secrets.json"), permissions: 0o600, keepsBackup: true)
        try file.save(["v1"])
        let mode = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(!FileManager.default.fileExists(atPath: file.backupURL.path))

        try file.save(["v2"])
        #expect(try file.load() == ["v2"])
        #expect(try JSONFile<[String]>(file.backupURL).load() == ["v1"])

        try file.save(["v3"])
        #expect(try file.load() == ["v3"])
        #expect(try JSONFile<[String]>(file.backupURL).load() == ["v2"])
    }
}
