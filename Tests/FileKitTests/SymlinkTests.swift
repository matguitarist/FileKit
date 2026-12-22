import FileKit
import Foundation
import Testing

@Test func resolvesRelativeAndParentRelativeDirectorySymlinks() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    let target = try scratch.folder("wow-data")
    try scratch.file("wow-data/config.wtf", bytes: 12)
    try scratch.link("WoW", to: "wow-data")
    try scratch.folder("nested/sub")
    try scratch.link("nested/sub/up", to: "../../wow-data")
    try scratch.link("trailing", to: "wow-data/")
    try scratch.link("chained", to: "WoW")

    let expected = URL(filePath: target.standardizedFileURL.path(percentEncoded: false), directoryHint: .notDirectory)
    for (name, raw) in [("WoW", "wow-data"), ("nested/sub/up", "../../wow-data"), ("trailing", "wow-data/"), ("chained", "WoW")] {
        let link = scratch.url(name)
        #expect(Symlink.resolve(link) == .target(expected, rawTarget: raw))
        let listed = try FileManager.default.contentsOfDirectory(at: Symlink.directoryTarget(of: link), includingPropertiesForKeys: nil)
        #expect(listed.map(\.lastPathComponent) == ["config.wtf"])
    }
}

@Test func resolvesAbsoluteAndFileSymlinks() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    let file = try scratch.file("notes.txt", bytes: 5)
    try scratch.link("rel.txt", to: "notes.txt")
    try scratch.link("abs.txt", to: file.path)

    let expected = URL(filePath: file.standardizedFileURL.path(percentEncoded: false), directoryHint: .notDirectory)
    #expect(Symlink.resolve(scratch.url("rel.txt")) == .target(expected, rawTarget: "notes.txt"))
    #expect(Symlink.resolve(scratch.url("abs.txt")) == .target(expected, rawTarget: file.path))
    #expect(Symlink.resolve(file) == nil)
}

@Test func detectsBrokenSymlinks() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.file("plain.txt", bytes: 1)
    try scratch.link("dangling", to: "missing")
    try scratch.link("dangling-up", to: "../nope")
    try scratch.link("chain-broken", to: "dangling")
    try scratch.link("file-with-slash", to: "plain.txt/")

    #expect(Symlink.resolve(scratch.url("dangling")) == .broken(rawTarget: "missing"))
    #expect(Symlink.resolve(scratch.url("dangling-up")) == .broken(rawTarget: "../nope"))
    #expect(Symlink.resolve(scratch.url("chain-broken")) == .broken(rawTarget: "dangling"))
    #expect(Symlink.resolve(scratch.url("file-with-slash")) == .broken(rawTarget: "plain.txt/"))
}

@Test func detectsSymlinkLoopsWithoutHanging() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.link("self", to: "self")
    try scratch.link("a", to: "b")
    try scratch.link("b", to: "a")

    #expect(Symlink.resolve(scratch.url("self")) == .loop(rawTarget: "self"))
    #expect(Symlink.resolve(scratch.url("a")) == .loop(rawTarget: "b"))
    #expect(Symlink.resolve(scratch.url("b")) == .loop(rawTarget: "a"))
}

@Test func preservesTrailingSlashRequirementAcrossChainedHops() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.file("plain.txt", bytes: 4)
    let dir = try scratch.folder("real-dir")
    try scratch.link("to-file", to: "plain.txt")
    try scratch.link("slash-to-file", to: "to-file/")
    try scratch.link("to-dir", to: "real-dir")
    try scratch.link("slash-to-dir", to: "to-dir/")

    #expect(Symlink.resolve(scratch.url("slash-to-file")) == .broken(rawTarget: "to-file/"))
    let expectedDir = URL(filePath: dir.standardizedFileURL.path(percentEncoded: false), directoryHint: .notDirectory)
    #expect(Symlink.resolve(scratch.url("slash-to-dir")) == .target(expectedDir, rawTarget: "to-dir/"))
}

@Test func resolvesIntermediateSymlinksBeforeCollapsingParentDirectory() throws {
    let scratch = try Scratch()
    defer { scratch.clean() }
    try scratch.folder("real/sub")
    let sibling = try scratch.file("real/sibling.txt", bytes: 7)
    try scratch.link("linkDir", to: "real/sub")
    try scratch.link("hop", to: "linkDir/../sibling.txt")

    let expected = URL(filePath: sibling.standardizedFileURL.path(percentEncoded: false), directoryHint: .notDirectory)
    #expect(Symlink.resolve(scratch.url("hop")) == .target(expected, rawTarget: "linkDir/../sibling.txt"))
}
