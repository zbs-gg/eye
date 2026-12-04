# Screen status during a native screenshot

The installed 0.9.0 (50) status row reported `Screen capture unverified` whenever
its last verified compositor event became older than eight seconds. The native
screenshot yield deliberately stops Timeline's physical screen stream, but that
intentional stop was never published to capture health. Keeping the native
screenshot helper open for more than eight seconds therefore produced a false
warning. This path is separate from microphone and system-audio capture.

Live investigation on September 18 found a screen stop at 14:11:48 and a restart
at 14:12:08. Later read-only REST samples confirmed current compositor progress
roughly every one to two seconds. Recent SQLite image entries matched nonempty
files on disk. There were no open capture-coverage intervals or intervals dated
September 18. This confirms current recovery, not uninterrupted historical capture.

The separate orange Timeline coverage banner was displaying the `All` range.
That range includes historical gaps (the latest persisted interval was September
17, 19:26:34–19:26:35); it does not mean the current stream has failed.

## Change

- Publish native screenshot priority as `screen=suspended/nativeScreenshot` in
  the shared health snapshot. The row says `Screen capture paused for screenshot`.
- Keep the underlying recovery state and historical coverage intact. Physical
  stop failures, permission blocks, and Call audio priority retain precedence.
- On release, clear old verification and await the replacement stream. Old
  callbacks and intentional content skips cannot turn the new stream green.
- Screen intent, microphone routing, system-audio routing, and screenshot yield
  timing are unchanged.

## Validation

All 81 focused unhosted tests passed. They cover a 20-second screenshot pause, late callbacks,
replacement-stream verification, live system-audio progress during that pause,
physical stop failures, and overlap with Call audio priority. The Release GUI
build passed. Local build 51 was signed with the existing Developer ID requirement
and entitlements and installed while no Call was active; build 50 is retained for
rollback. No public release or notarization was performed.

Twelve installed-build REST samples reported `healthy/verifiedProgress`, with
progress age between 62 and 1,987 ms. Three newly saved HEIC images at
14:26:35–14:26:39 decoded as 1728×1117 and matched their SQLite byte counts.
No coverage interval was open. The installed binary and relevant production
sources matched the build-51 manifest; all audio-repair sources matched build 50.
The interactive native screenshot status row itself was not visually qualified.

A noninteractive one-pixel native screenshot with a 12-second delay succeeded
against build 50, but did not open the observed screenshot-process gate. It does
not qualify the interactive screenshot pause or prove that this exact screenshot
was taken during that pause. The missing health transition is directly established
by the production code; the screenshot's exact past UI state was not recorded.

## Follow-up: cancelled frame misreported as a capture failure

The screenshots at 22:04 showed build 51's intentional screenshot pause and the
historical `All`-range coverage banner. Read-only inspection found fresh image
writes from 22:04:14 onward. Five initial HEIC files matched their database byte
counts; the three latest images at 22:06:30–22:06:41 were readable at 1728×1117.
Five REST samples showed current compositor progress and no open coverage gap.

There was one new coverage interval that day: 19:56:12.602–19:56:13.880
(`screenRequestFailed`, 1,278 ms). The matching log was
`screen_frame_ingest_failed domain=Swift.CancellationError code=1`.
`CaptureCoordinator.write` treated every ingest error as a pipeline failure,
including cancellation when the current capture cycle was revoked. This opened
a false failure interval and requested a stream restart. The exact event that
cancelled that historical cycle is not established by the retained logs.

The ingest-error path now distinguishes cancellation through the shared health
controller. Cancellation returns an unsaved result without logging an error,
retiring the live stream, opening a failure interval, or scheduling recovery.
It does not advance `Last saved` or commit deduplication state. Real write errors
retain the existing durable-gap and bounded-recovery path. The ingest layer's
transaction rollback and staged-file cleanup are unchanged. Existing historical
intervals are retained.

Regression coverage checks continued progress on the same stream after cancelled
ingest, cancellation during the native screenshot pause, and preservation of a
real failure's recovery state when cancellation follows it.

All 67 focused unhosted tests passed, including the three new regression tests;
the Release GUI build passed. Local build 52 was signed with the installed
Developer ID requirement and entitlements and installed with build 51 retained
for rollback. Only the coordinator and health controller differed among the
production sources recorded by build 51's manifest; no other production source
file had a newer modification time than that manifest before this fix.

The first installation attempt stopped before replacement when the old GUI did
not finish the Quit request within 15 seconds. Its log reported an unconfirmed
AI compute drain; the GUI was no longer running at the next inspection. No
process was forcibly killed. Installation resumed only with the GUI absent,
zero recording Calls, and no active helper-session descriptor. The idle launchd
helper intentionally outlives the GUI and was replaced by the new GUI's existing
SMAppService registration path.

Installed-build verification recorded 12/12 healthy REST samples (maximum
verified-progress age 1,909 ms), zero open coverage intervals, and three fresh
HEIC frames at 22:23:16–22:23:20 whose byte counts matched SQLite and which decoded
successfully to PNG. The installed binary matched the build-52 manifest.
This verifies the installed capture path; the exact historical cancellation
trigger was not replayed physically, and the interactive screenshot/Call
coexistence matrix was not repeated. No notarization or public release occurred.
