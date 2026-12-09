# Fix log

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
