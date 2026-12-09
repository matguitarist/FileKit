# FileKit

Where my apps keep their data. It gathers what each app wrote on its own: Kamiro's folder sizes that count hard
links once, the launchers' data-folder move that never loses a file across disks, RenChan's APFS clones, the JSON
library files saved a moment after the last change, and a dozen copies of the same Keychain code.

- **FolderSize**: how much room a folder takes, allocated (as the Finder shows it) and logical (as a copy needs).
- **FolderMove**: move a data folder to another disk: copy, check, then delete.
- **FileClone**: APFS clones, with a copy when the disk can't clone.
- **JSONFile** and **DebouncedSaver**: a Codable value in one JSON file, saved atomically, off the main thread, once
  changes settle.
- **Keychain**: secrets as text or bytes, with an in-memory store for tests.

macOS 14 or iOS 17 or later. No SwiftUI.

## Add it to an app

SwiftPM (`Package.swift`):

```swift
.package(url: "https://github.com/matguitarist/FileKit", from: "0.3.0"),
// in the app or Kit target:
.product(name: "FileKit", package: "FileKit"),
```

XcodeGen (`project.yml`):

```yaml
packages:
  FileKit:
    url: https://github.com/matguitarist/FileKit
    from: 0.3.0
targets:
  App:
    dependencies:
      - package: FileKit
```

## Folder sizes

```swift
import FileKit

let onDisk = await FolderSize.allocated(of: runtimesFolder)    // what the Finder shows; 0 when unreadable
let toCopy = await FolderSize.logical(of: dataFolder, options: .init(excluding: database))

// Both sizes and counts, telling "can't read it" from zero; stops when the task is cancelled.
let summary = try await FolderSize.measure(home, options: .init(skipping: FolderSize.otherAppsData))
summary.allocated; summary.logical; summary.files; summary.items
```

A file with several hard links counts once; symbolic links are not followed; hidden files count. `skipping` leaves
folders out wherever they are (`otherAppsData`: ~/Library/Containers and Group Containers, which make macOS ask for
permission). `staysOnVolume` leaves out disks mounted inside. `countsEveryLink` counts a hard-linked file once per
link, as a copy or a zip that doesn't keep links needs. Code already off the main thread can call
`FolderSize.summary(of:options:)` directly.

## Move a data folder

```swift
let keeping = FolderMove.databaseFiles(store: Store.url, in: DataFolder.url)   // the open database stays
let moved = try await Task.detached {
    try FolderMove.move(DataFolder.url, into: chosenParent, keeping: keeping) { done, total in
        Task { @MainActor in progress = (done, total) }
    }
}.value
```

To let the person stop a long move, pass a stop flag (`move(_:into:keeping:stop:progress:)`, `moveReporting(...stop:...)`):

```swift
do {
    let moved = try FolderMove.moveReporting(DataFolder.url, into: chosenParent, keeping: keeping,
                                             stop: { stopFlag.isSet }) { done, total in /* progress */ }
} catch is CancellationError {
    // stopped: the old folder is as it was, nothing is left at the new place
} catch let failure as FolderMove.Failure {
    // word it in the app's languages
}
```

It is asked between renames, while copying (within big files too) and once more before the checked copy is put in place;
after that the move finishes. These two throw `CancellationError` or `FolderMove.Failure`; the calls without `stop`
never stop and still throw only `FolderMove.Failure`.

`FolderMove.moveReporting` does the same and returns `Moved`: `destination`, and `leftBehind`, the old items it couldn't
delete once the copy was in place and checked (the data is safe; a stale copy still takes space there).

On one disk each item is renamed, and the renames are undone if one fails. On another disk, everything is copied into
a hidden staging folder beside the destination (files cloned where the disk can, links kept as links, permissions and
tags kept), each file is checked (size, and where each link points), then put in place, and only then deleted from the
old folder. Any failure before that leaves the old folder as it was. A destination that already has one of the items
is refused (`.destinationExists`), so nothing is overwritten. A data folder that can't be read, or is gone, is refused
(`.copyFailed`) rather than "moved" empty, and an old folder is removed only once it is really empty. Errors are cases (`destinationExists`, `insideItself`,
`notEnoughSpace`, `copyFailed`, `verifyFailed`) for the app to word in its own languages.

## Clone

```swift
switch try FileClone.clone(game.baseURL, to: workingCopy, fallback: .none) {
case .cloned: break                       // instant, no extra space
case .copied: break                       // only with fallback: .copy
}
// Another disk with fallback: .none throws FileClone.Failure.cannotClone: ask before a full copy.

// File by file, with progress and a stop flag (each file still cloned where it can be):
try FileClone.copy(source, to: target, stop: { flag.isCancelled }, copied: { bytes in done += bytes })
```

`copied` gets bytes as they land: a cloned or small file's size at once, and a big file copied to another disk in pieces
of at least `FileClone.progressStep` (1 MiB) as they're written; add them up. `stop` is asked between files and while a
big file is being written, so a stop button doesn't wait for a large file to finish.

The target must not exist yet (`.targetExists`); its folder is made. A copy that fails or stops removes what it made.
`FileClone.Failure` reads well in a log: `"\(error)"` gives "Can't clone: Cross-device link", and `reason` the system's
words alone ("Cross-device link"); word it for people in the app's own languages from the case.

## JSON files, saved once changes settle

```swift
let file = JSONFile<[Game]>(folder.appending(path: "library.json"))   // ISO dates, pretty, sorted keys
do {
    games = try file.load(setAsideDamaged: true) ?? []
} catch let damaged as JSONFile<[Game]>.Damaged {
    // damaged.cause: .notTheValue (bad JSON, a missing key) or .unreadable (no permission, a folder in its place)
    log("The library couldn't be read (\(damaged.reason)); kept as \(damaged.keptAt?.lastPathComponent ?? "-")")
}

@MainActor let saver = DebouncedSaver(file, delay: .milliseconds(400)) { error in notice = error.localizedDescription }
saver.schedule(games)                       // after every change: one write once they settle, off the main thread
await saver.flush()                         // before reading the file again
try saver.finish()                          // at quit, synchronously: waits for a save running, then writes the newest
```

`setAsideDamaged` renames a file that can't be read (as the value, or at all) to "library (damaged <date>).json", so the next save can't erase
what the person had. Other date styles: `.foundation` (what a plain `JSONEncoder()` writes), `.secondsSince1970`.
Saves and loads share one encoder and decoder per style across every `JSONFile`, from any thread; `file.encoder` and
`file.decoder` hand out new ones set up the same way, for the app to use or change.

`DebouncedSaver` saves anything, not only files: `DebouncedSaver(delay: .milliseconds(700)) { try await api.post($0) }`.
Saves run one at a time, in order. With `maxWait`, changes that never settle (typing) are still saved that often.

At quit, or before reading the file again from synchronous code, call `finish()`: it waits for a save already running,
drops older saves that haven't started, and saves the newest value not yet saved, so an older save can never land after
the final one. With a `JSONFile` or a synchronous `write:` closure (`DebouncedSaver(write: { try defaults.set(...) })`)
it writes on the calling thread; with an async `save` it waits for it. Past `timeout` (10 s by default) with a save
still running, it throws `StillSaving` and the value waits again (with an async `save`, the one `finish` started may
still land later). A save that fails in `finish` throws its error and the value waits again too. `takePending()` still hands the
value back, but a save already running could then land after the one the app makes with it.

## Keychain

```swift
let keychain = Keychain(service: "com.example.app")
try keychain.set(token, for: "steam")            // nil or "" removes it
let token = keychain.string(for: "steam")        // nil when there is none (or it can't be read now)

// Telling a locked Keychain from a missing secret (a sync running while the Mac is locked):
do {
    token = try keychain.readString(for: "steam")  // nil only when there is none
} catch let failure where failure.isLocked {
    // locked: try again once unlocked, and don't ask for the secret again
}
try keychain.set(keyData, for: "sync-key")       // Data too
try keychain.remove(nil)                         // every item of the service

// Test runs never touch the person's Keychain:
let keychain = Store.isOverridden ? Keychain.inMemory(service: service) : Keychain(service: service)

// An app's old name: move its secret once.
try keychain.adopt("user", from: Keychain(service: "com.romsbox.app"))
```

`Keychain.inMemory(service:)` keeps one store per service for the whole process: every in-memory `Keychain` of that
service sees the same secrets, across tests and across objects. Tests that stand for separate devices or must not see
each other's secrets each use their own service, such as `"sync.test.\(UUID().uuidString)"`, and remove it with
`remove(nil)` when done.

Options: `label` (the name Keychain Access shows), `accessible` (`.afterFirstUnlock` for a sync that runs while
locked, `.afterFirstUnlockThisDeviceOnly`, ...), `synchronizable` (iCloud Keychain) and `accessGroup` (apps of one
team); the last two use the data protection keychain, which needs a signed app with a team. Writing updates the item
in place, so the access list the person allowed stays.
