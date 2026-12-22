import Foundation
import os
import Testing
@testable import FileKit

/// Both ways a move goes: renames on one disk, and copy, check, delete (forced here with `alwaysCopy`, since a
/// test has one disk). Set MOVE_VOLUME=/Volumes/<disk> to also run a real move to another disk.
@Suite struct FolderMoveTests {
    let fm = FileManager.default
    static let database: Set<String> = ["App.store", "App.store-shm", "App.store-wal"]

    /// A data folder like the launchers': profiles with a link, downloads, an empty folder, and the database.
    func makeData(_ s: Scratch) throws -> URL {
        try s.file("App/Profiles/A/game/supermetroid", bytes: 5_000)
        try s.file("App/Profiles/A/game/saves/sram.srm", bytes: 4)
        try s.file("App/Downloads/0.4.6/game.zip", bytes: 3)
        try s.folder("App/Logs")
        try s.link("App/Profiles/A/game/current", to: "saves")
        try s.file("App/App.store", bytes: 2)
        return s.url("App")
    }

    func move(_ source: URL, into parent: URL, keeping: Set<String> = [], copying: Bool,
              progress: (@Sendable (Int64, Int64) -> Void)? = nil) throws(FolderMove.Failure) -> URL {
        try FolderMove.move(source, into: parent, keeping: keeping, alwaysCopy: copying, progress: progress).destination
    }

    @Test(arguments: [false, true])
    func movesEverythingAndRemovesTheOldFolder(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        try fm.removeItem(at: data.appending(path: "App.store"))
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        let moved = try move(data, into: target, copying: copying)
        #expect(moved.lastPathComponent == "App")
        #expect(FolderMove.listFiles(in: moved) == before)
        #expect(!fm.fileExists(atPath: data.path))
        #expect(FolderMove.size(of: moved) == 5_000 + 4 + 3)
        #expect(try fm.destinationOfSymbolicLink(atPath: moved.appending(path: "Profiles/A/game/current").path) == "saves")
        // Nothing of ours is left beside it.
        #expect(try fm.contentsOfDirectory(atPath: target.path) == ["App"])
    }

    @Test(arguments: [false, true])
    func leavesTheDatabaseAndMovesBackIntoItsFolder(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        let moved = try move(data, into: target, keeping: Self.database, copying: copying)
        #expect(!fm.fileExists(atPath: moved.appending(path: "App.store").path))
        #expect(try fm.contentsOfDirectory(atPath: data.path) == ["App.store"])
        #expect(FolderMove.size(of: data, excluding: Self.database) == 0)
        let back = try move(moved, into: s.root, keeping: Self.database, copying: copying)
        #expect(back.path == data.path)
        #expect(FolderMove.listFiles(in: back) == before)
        #expect(!fm.fileExists(atPath: moved.path))
    }

    @Test func progressReachesTheTotal() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let seen = OSAllocatedUnfairLock(initialState: [Int64]())
        let moved = try move(data, into: try s.folder("External"), keeping: Self.database, copying: true) { done, total in
            #expect(total == 5_007)
            seen.withLock { $0.append(done) }
        }
        let steps = seen.withLock { $0 }
        #expect(steps.first == 0)
        #expect(steps.last == 5_007)
        #expect(steps == steps.sorted())
        #expect(fm.fileExists(atPath: moved.path))
    }

    @Test func refusesAFolderThatAlreadyHasTheData() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        try s.folder("Busy/App/Profiles")
        let before = FolderMove.listFiles(in: data)
        #expect(throws: FolderMove.Failure.destinationExists("App/Profiles")) {
            try FolderMove.move(data, into: s.url("Busy"), keeping: Self.database)
        }
        #expect(FolderMove.listFiles(in: data) == before)
    }

    @Test func refusesAFileWithTheFolderName() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        try s.file("Busy/App")
        #expect(throws: FolderMove.Failure.destinationExists("App")) { try FolderMove.move(data, into: s.url("Busy")) }
    }

    @Test func refusesAFolderInsideItself() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        #expect(throws: FolderMove.Failure.insideItself) { try FolderMove.move(data, into: data.appending(path: "Profiles")) }
        #expect(throws: FolderMove.Failure.insideItself) { try FolderMove.move(data, into: data) }
    }

    @Test func movingIntoItsOwnParentDoesNothing() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        #expect(try FolderMove.move(data, into: s.root).path == data.path)
        #expect(FolderMove.listFiles(in: data) == before)
    }

    /// A rename that can't happen on one disk is undone, and the old folder stays as it was.
    @Test func aFailedRenameLeavesTheOldFolderIntact() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("Locked")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: data.path)
        #expect(throws: FolderMove.Failure.self) { try move(data, into: target, keeping: Self.database, copying: false) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.path)
        #expect(FolderMove.listFiles(in: data) == before)
        #expect(!fm.fileExists(atPath: target.appending(path: "App").path))
    }

    /// The second rename fails (a folder without write permission can't change parent): the first is undone, on one
    /// disk (from the old folder) and on another (from the staging folder into a folder that already exists).
    @Test(arguments: [false, true])
    func aRenameThatFailsHalfwayIsUndone(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        try s.file("App/A.txt", bytes: 3)
        let locked = try s.folder("App/B")
        try s.file("App/App.store", bytes: 2)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let before = FolderMove.listFiles(in: s.url("App"))
        let target = try s.folder("External")
        try s.file("External/App/App.store", bytes: 1)
        #expect(throws: FolderMove.Failure.self) {
            try move(s.url("App"), into: target, keeping: Self.database, copying: copying)
        }
        #expect(FolderMove.listFiles(in: s.url("App")) == before)
        #expect(fm.fileExists(atPath: s.url("App/B").path))
        #expect(try fm.contentsOfDirectory(atPath: s.url("External/App").path) == ["App.store"])
        #expect(try fm.contentsOfDirectory(atPath: target.path) == ["App"])
    }

    /// A move stopped partway (a Stop button) throws CancellationError and leaves the old folder as it was, with
    /// nothing at the destination: while copying to another disk, and between renames on one disk.
    @Test(arguments: [false, true])
    func aStoppedMoveLeavesTheOldFolderAsItWas(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        var asked = 0
        #expect(throws: CancellationError.self) {
            try FolderMove.move(data, into: target, keeping: Self.database, alwaysCopy: copying,
                                stop: { asked += 1; return asked > 2 }, progress: nil)
        }
        #expect(asked > 2)
        #expect(FolderMove.listFiles(in: data) == before)
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    /// Stopped before anything happens: nothing is touched. Never stopped: the move with a stop flag is the usual one.
    @Test func aMoveWithAStopFlagMovesWhenNotStopped() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        #expect(throws: CancellationError.self) {
            try FolderMove.move(data, into: try s.folder("External"), keeping: Self.database, stop: { true })
        }
        #expect(FolderMove.listFiles(in: data) == before)
        let seen = OSAllocatedUnfairLock(initialState: Int64(0))
        let moved = try FolderMove.moveReporting(data, into: s.url("External"), keeping: Self.database, stop: { false }) { done, _ in
            seen.withLock { $0 = done }
        }
        #expect(FolderMove.listFiles(in: moved.destination) == before.filter { !Self.database.contains($0.path) })
        #expect(seen.withLock { $0 } == 5_007)
        // The calls without a stop flag still read the same, trailing progress closure included.
        let back = try FolderMove.move(moved.destination, into: s.root, keeping: Self.database) { _, _ in }
        #expect(back.path == data.path)
    }

    /// A file that can't be read stops the copy; nothing is left at the destination.
    @Test func aFailedCopyLeavesTheOldFolderIntact() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let unreadable = data.appending(path: "Downloads/0.4.6/game.zip")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        #expect(throws: FolderMove.Failure.self) { try move(data, into: target, copying: true) }
        #expect(FolderMove.listFiles(in: data) == before)
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    /// A data folder that can't be listed isn't "moved" with nothing in it, and is never removed.
    @Test(arguments: [false, true])
    func aSourceThatCantBeReadIsRefusedAndKeptWhole(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: data.path)
        #expect(throws: FolderMove.Failure.self) { try move(data, into: target, copying: copying) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: data.path)
        #expect(FolderMove.listFiles(in: data) == before)
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func aSourceThatIsGoneIsRefused(copying: Bool) throws {
        let s = try Scratch()
        defer { s.clean() }
        let target = try s.folder("External")
        #expect(throws: FolderMove.Failure.self) { try move(s.url("App"), into: target, copying: copying) }
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    /// The copy is in place and checked, but one old item can't be deleted: the app hears which, to tell the person.
    @Test func itemsThatCantBeDeletedFromTheOldFolderAreReported() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: data.appending(path: "Profiles/A/game/saves").path)
        let moved = try FolderMove.move(data, into: target, keeping: [], alwaysCopy: true, progress: nil)
        #expect(moved.leftBehind == ["Profiles"])
        #expect(FolderMove.listFiles(in: moved.destination) == before)
        #expect(fm.fileExists(atPath: data.appending(path: "Profiles/A/game/saves/sram.srm").path))
        #expect(!fm.fileExists(atPath: data.appending(path: "Downloads").path))

        let s2 = try Scratch()
        defer { s2.clean() }
        let clean = try makeData(s2)
        let report = try FolderMove.moveReporting(clean, into: try s2.folder("External"))
        #expect(report.leftBehind.isEmpty)
        #expect(!fm.fileExists(atPath: clean.path))
    }

    /// Some disks (external, network, not APFS) read 0 or nothing for "important usage": the plain free space counts then.
    @Test func freeSpaceFallsBackWhenImportantUsageReadsNothing() {
        #expect(FolderMove.availableSpace(important: 7_000, plain: 5_000) == 7_000)
        #expect(FolderMove.availableSpace(important: 0, plain: 5_000) == 5_000)
        #expect(FolderMove.availableSpace(important: nil, plain: 5_000) == 5_000)
        #expect(FolderMove.availableSpace(important: 0, plain: 0) == 0)
        #expect(FolderMove.availableSpace(important: nil, plain: nil) == .max)
        #expect(FolderMove.availableSpace(important: 0, plain: nil) == .max)
    }

    @Test func aStagingFolderOfThePersonsIsNeverTouched() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let mine = try s.file("External/App.partial/notes.txt", bytes: 11)
        _ = try move(data, into: s.url("External"), copying: true)
        #expect(try Data(contentsOf: mine).count == 11)
    }

    @Test func databaseFilesOnlyWhenTheStoreIsInTheFolder() throws {
        let s = try Scratch()
        defer { s.clean() }
        let folder = try s.folder("Data")
        #expect(FolderMove.databaseFiles(store: folder.appending(path: "App.store"), in: folder) == Self.database)
        // Through /tmp and /private/tmp, the same folder.
        let spelled = URL(filePath: folder.path + "/./App.store")
        #expect(FolderMove.databaseFiles(store: spelled, in: folder) == Self.database)
        #expect(FolderMove.databaseFiles(store: s.url("Elsewhere/App.store"), in: folder).isEmpty)
    }

    @Test func listFilesLeavesOutExcludedFoldersOnly() throws {
        let s = try Scratch()
        defer { s.clean() }
        try s.file("a/Cache/x", bytes: 1)
        try s.file("a/Cache.txt", bytes: 2)
        try s.file("a/b/Cache/y", bytes: 3)
        let files = FolderMove.listFiles(in: s.url("a"), excluding: ["Cache"]).map(\.path)
        #expect(files == ["Cache.txt", "b/Cache/y"])
    }

    @Test func movesToAnotherDisk() throws {
        guard let volume = ProcessInfo.processInfo.environment["MOVE_VOLUME"] else { return }
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let target = URL(filePath: volume).appending(path: "FileKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: target) }
        let before = FolderMove.listFiles(in: data)
        let moved = try FolderMove.move(data, into: target)
        #expect(FolderMove.listFiles(in: moved) == before)
        #expect(!fm.fileExists(atPath: data.path))
    }

    @Test func availableSpaceWalksUpForNonexistentParent() throws {
        let s = try Scratch()
        defer { s.clean() }
        let missing = s.url("does/not/exist/yet")
        let space = FolderMove.availableSpace(for: missing)
        #expect(space > 0 && space < Int64.max)
    }

    @Test func refusesCaseInsensitiveInsideItselfAndRoot() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        #expect(throws: FolderMove.Failure.insideItself) {
            try FolderMove.move(URL(filePath: "/"), into: s.root)
        }
        let caseSensitive = (try? s.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? true
        if !caseSensitive {
            let upperParent = s.root.appending(path: "APP/NestedNew", directoryHint: .isDirectory)
            #expect(throws: FolderMove.Failure.insideItself) {
                try FolderMove.move(data, into: upperParent)
            }
            // Same folder under different casing is a no-op.
            let upperRoot = URL(filePath: s.root.path.uppercased(), directoryHint: .isDirectory)
            #expect(try FolderMove.move(data, into: upperRoot).path == data.path)
        }
    }

    @Test func relativePathHandlesRootBase() {
        #expect(FolderMove.relativePath(of: URL(filePath: "/a/b/c.txt"), in: URL(filePath: "/")) == "a/b/c.txt")
    }

    @Test func unreadableSubdirectorySurfacesFailureInStrictListing() throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let locked = try s.folder("App/Secret")
        try s.file("App/Secret/hidden.txt", bytes: 10)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(throws: FolderMove.Failure.self) {
            try move(data, into: try s.folder("External"), copying: true)
        }
    }

    @Test(arguments: [false, true])
    func moveAsyncMovesWithOptionalSHA256Verification(copying: Bool) async throws {
        let s = try Scratch()
        defer { s.clean() }
        let data = try makeData(s)
        let before = FolderMove.listFiles(in: data)
        let target = try s.folder("External")
        let moved = try await FolderMove.moveAsync(data, into: target, keeping: Self.database,
                                                   alwaysCopy: copying, verifyChecksums: true)
        #expect(moved.destination.lastPathComponent == "App")
        #expect(moved.leftBehind.isEmpty)
        #expect(FolderMove.listFiles(in: moved.destination) == before.filter { !Self.database.contains($0.path) })
    }

    @Test func moveAsyncStopsWhenTaskIsCancelled() async throws {
        let s = try Scratch()
        defer { s.clean() }
        for index in 0..<20 { try s.file("App/f\(index).bin", bytes: 128 << 10) }
        let target = try s.folder("External")
        let task = Task {
            try await FolderMove.moveAsync(s.url("App"), into: target, alwaysCopy: true)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(fm.fileExists(atPath: s.url("App/f0.bin").path))
    }

    @Test func failureProvidesLocalizedDescriptions() {
        let cases: [FolderMove.Failure] = [
            .destinationExists("App"),
            .insideItself,
            .notEnoughSpace(needed: 100, available: 50),
            .copyFailed("disk error"),
            .verifyFailed("a.txt"),
        ]
        for failure in cases {
            #expect(failure.errorDescription?.isEmpty == false)
        }
    }
}
