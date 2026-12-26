# Fix log

## 2026-12-26 The Mac app stopped as soon as Google's page closed

Symptom: signing in to Google Drive on the Mac ended the app (`EXC_BREAKPOINT`, `_dispatch_assert_queue_fail`), after the account was chosen.
Cause: the closure given to `ASWebAuthenticationSession` was written inside a `@MainActor` function, so it was the main thread's; the system calls it on a queue of its own.
Fix: `GoogleAccount.finish` makes that closure outside the main actor, and it's `@Sendable`.
Rule: A closure given to a system framework from `@MainActor` code is `@Sendable` unless the framework says it calls back on the main thread. Unit tests with fakes don't see this: a sign-in is tried for real before a release.
