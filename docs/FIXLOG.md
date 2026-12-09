# Fix log

## 2026-12-09 A data-folder move to another disk couldn't be stopped

Symptom: moving a data folder of many gigabytes to another disk ran to the end once started; an app's Stop button had
nothing to call, and quitting meant a staging folder left half full beside the destination.
Cause: `FolderMove.move` passed `stop: { false }` to `FileClone.copy` and took no stop flag of its own.
Fix: `FolderMove.move(_:into:keeping:stop:progress:)` and `moveReporting(...stop:...)` ask `stop` between renames
(undoing them), while copying (within big files) and before the copy is put in place, then throw `CancellationError`
with the old folder as it was and the staging folder removed. The calls without `stop` are unchanged.
Rule: Every long operation that takes a stop flag internally takes one from its caller too, and passes it down;
never hard-code `{ false }` below a public API.

## 2026-12-09 Stopping a copy waited for a big file to finish

Symptom: `FileClone.copy` of a folder with a file of several gigabytes to another disk showed no progress while that
file was copied, and a stop asked for then only took effect once the whole file was written.
Cause: `stop` was asked and `copied` called only between files; `copyfile` copied each file in one call with no way
in.
Fix: `FileClone.copy` passes a `copyfile_state_t` with `COPYFILE_STATE_STATUS_CB`: on `COPYFILE_PROGRESS` it reports
the bytes written in pieces of at least `progressStep` and returns `COPYFILE_QUIT` when `stop` says so, which throws
`CancellationError` and removes the half-written file.
Rule: A long system call that has a progress or status callback gets one: report progress and check the stop flag
inside it, not only between calls.

## 2026-12-09 A locked Keychain read as "no secret"

Symptom: `Keychain.data(for:)` and `string(for:)` returned nil while the Keychain was locked
(`errSecInteractionNotAllowed`, such as a background sync before the first unlock) or when the person cancelled a
Keychain prompt, the same nil as for a secret that was never saved, so an app could ask for the key again or write
over it.
Cause: every status other than `errSecSuccess` from `SecItemCopyMatching` was turned into nil.
Fix: `Keychain.readData(for:)` and `readString(for:)` return nil only for `errSecItemNotFound` and throw
`Keychain.Failure` otherwise, with `isLocked` for a locked Keychain; `data(for:)` and `string(for:)` stay as they were.
Rule: Never fold "can't read it now" into "it isn't there": return nil only for the not-found status, and throw every
other one so the caller can wait or retry instead of acting as if the data were missing.

## 2026-12-09 A move to an external disk with room could say there wasn't enough space

Symptom: `FolderMove.move` to another disk threw `.notEnoughSpace(needed:available: 0)` on a disk with plenty of
room.
Cause: it read only `volumeAvailableCapacityForImportantUsage`, which some disks (external, network, not APFS)
report as 0 or not at all.
Fix: `FolderMove.availableSpace` uses the important-usage figure when it is above 0, else
`volumeAvailableCapacity`, else doesn't refuse.
Rule: Read free space as important-usage capacity with a fallback to plain available capacity; never trust a 0 from
the important-usage key alone.

## 2026-12-09 Files on a disk mounted inside a folder could be counted as hard links of each other

Symptom: sizing a folder with another disk mounted inside it (`staysOnVolume` off) could leave out a hard-linked file:
two fresh APFS disk images each gave their first file the number 16 (`stat`: devices 16777255 and 16777259, both
inode 16), so the second counted as a link of the first.
Cause: `FolderSize` remembered hard-linked files by file number alone, and a file number is only unique on its disk.
Fix: `FolderSize.HardLinks` keys on the volume identifier and the file number.
Rule: Identify a file by (volume, file number), never by the file number alone.

## 2026-12-09 A move to another disk hid old items it couldn't delete

Symptom: after a move to another disk, part of the old data folder could stay behind (a locked folder, a file in use)
and the app said nothing, so the person kept paying for a stale copy without knowing.
Cause: the old items were deleted with `try?`, which dropped every failure.
Fix: `FolderMove.moveReporting` returns `Moved` with `leftBehind`, the old items that couldn't be deleted;
`move` still returns the new location.
Rule: Don't `try?` a step whose failure leaves something the person should know about: collect what failed and
return it, even when the operation as a whole succeeded.

## 2026-12-09 A failed copy could remove a folder it didn't make

Symptom: when something appeared at the target between `FileClone.copy`'s check and its first write (another
process, a second copy), the copy failed with "File exists" and then removed that folder with everything in it.
Cause: the cleanup after a failure removed `target` whatever made it.
Fix: `FileClone.copy` tracks whether it created the target (`made`) and removes it only then.
Rule: Cleanup after a failure removes only what this run created, tracked as it creates it, never "whatever is at the
path now".

## 2026-12-09 Moving a data folder that couldn't be read "succeeded" with nothing moved

Symptom: `FolderMove.move` on a data folder without read permission, or one already gone, returned the new location
with an empty folder there, and the app would have pointed at it; the old folder could then be removed whole by
`removeIfEmpty`, which also read "can't list it" as "empty".
Cause: `try? contentsOfDirectory ?? []` turned a read error into an empty list, at the start of the move and in the
check before removing the old folder.
Fix: `FolderMove.move` throws `.copyFailed` when the folder can't be listed; `removeIfEmpty` leaves a folder it
can't list and removes an empty one with `rmdir`, never recursively.
Rule: Never turn a failed directory listing into an empty one where emptiness decides whether data is moved or
deleted: an unreadable folder is an error, and "remove if empty" must use a call that fails when it isn't.

## 2026-12-09 A failed write at quit lost the newest value

Symptom: `finish()` threw the write's error (a full disk, a locked file) and `hasPending` was false, so a retry or a
`takePending()` to keep the value elsewhere had nothing left.
Cause: `finish` took the value out of `pending` before writing and didn't put it back when the write threw.
Fix: `DebouncedSaver.finish` restores `pending` when the write or the async save fails.
Rule: Never consume the only copy of unsaved data before the save succeeds; on failure, hand it back where it came from.

## 2026-12-09 finish() gave up on an async save and lost the value

Symptom: with an async `save`, `finish(timeout:)` threw `StillSaving` when the save ran past the timeout, and
`hasPending` was false: the newest value was gone, though the docs said it waits again.
Cause: `finish` took the pending value before starting the save, and only the "older save still running" path put it
back; the path that timed out on its own save threw without it.
Fix: `DebouncedSaver.finish` puts the value back as pending before throwing `StillSaving` from either wait.
Rule: A function that takes a value out of a queue owns it until it lands: every exit that doesn't save it (timeout,
error, cancel) puts it back.
