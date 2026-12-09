# Fix log

## 2026-12-09 finish() gave up on an async save and lost the value

Symptom: with an async `save`, `finish(timeout:)` threw `StillSaving` when the save ran past the timeout, and
`hasPending` was false: the newest value was gone, though the docs said it waits again.
Cause: `finish` took the pending value before starting the save, and only the "older save still running" path put it
back; the path that timed out on its own save threw without it.
Fix: `DebouncedSaver.finish` puts the value back as pending before throwing `StillSaving` from either wait.
Rule: A function that takes a value out of a queue owns it until it lands: every exit that doesn't save it (timeout,
error, cancel) puts it back.
