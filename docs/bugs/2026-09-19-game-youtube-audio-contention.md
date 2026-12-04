# Audio crackle with Eye, a game, and background YouTube

The user reports audible crackle in both wired and Bluetooth headphones when
Eye, a game, and background YouTube run together. This concerns live playback,
not the quality of an exported Call recording.

## Observed before changes

Installed Eye was local build 52 on macOS 26.2. Hades and Chrome were producing
output. CoreAudio recorded repeated Chrome `ClientTimeout` overloads on the
Bluetooth output from 14:25 through 14:40 on September 19. The user had also
reported wired playback; the retained overload reports alone do not establish
the wired case or attribute the timeouts to Eye.

The 14:41 HAL snapshot showed no active Eye input/output, no visible process
tap, and an idle Call helper. No Call was recording and no active helper session
descriptor existed. Current playback had moved to External Headphones at
48 kHz. These are point-in-time facts, not proof that Eye cannot affect playback
through screen capture or CPU/GPU contention.

Eye CPU samples before the pause were 48.8% and 83.0%. The 14:42 process sample
contained substantial SwiftUI layout work and background e5 model destruction
through `VectorBackfill.run` / `EmbeddingService.unload`. A bounded diagnostic
pause used the installed MCP control: recording was off at 14:43:16 and restored
at 14:44:20. Eye CPU during the pause had a 1.0% median and 0.2% minimum; the
initial sample still included pre-pause work. The GUI was subsequently no
longer running; no quit or force-kill command was issued by this investigation.
The user subsequently confirmed that the crackle disappeared after disabling
**both Krisp and Eye**. This is a successful immediate workaround, but does not
isolate their individual contributions. No listening result specific to the
one-minute Timeline pause was supplied. Eye is to remain closed after installing
the local fix so the user's working game/playback session is preserved.

## Confirmed unnecessary work

`CallTranscriptWorker.performOne` reserved speech compute **before** checking
whether any transcript job could be claimed. The idle worker polls every five
seconds. `acquireSpeech` suspends and drains background indexing, which unloads
e5; releasing the lease resumes indexing. Fresh screen text then reloads the
model. The live database contained only completed transcript jobs, while the
sample and application logs showed repeated e5 unloads. This is unnecessary
model and UI-status churn with an empty speech queue.

## Change

The worker first performs a read-only claimability check. Empty, unfrozen,
obsolete-generation, or privacy-rejected work does not reserve speech compute.
The actual claim remains an atomic transaction after acquiring the lease, so a
concurrent privacy/generation change is still rechecked. Final-job priority,
retry handling, model-unavailable behavior for pending work, and stored evidence
are preserved.

Regression tests cover repeated empty-queue polls without any backfill
suspend/resume, ineligible pending jobs remaining unclaimed, and valid work
still acquiring and releasing speech compute.

All 38 focused unhosted tests passed: Call transcript worker, compute
coordination, and Call database tests, including the three new regressions.
The Release GUI build passed. Local Developer ID build 53 was installed with
the existing signing requirement, entitlements, and provisioning profile; its
binary matched the saved source/build manifest and its signature verified.
Build 52 is retained for rollback. The GUI was not launched and remained closed
after installation. This is build/signature verification, not an installed
game/YouTube playback qualification. No public release or notarization occurred.

This removes a demonstrated source of unnecessary work. It is not yet proof
that the user's audible crackle is resolved. The same game/YouTube scenario
and the user's listening result are required for that claim.

Local evidence and build logs are under `build/AudioCrackle-20260919/` (ignored
by Git). No system audio settings, third-party processes, or audio hardware
rates were changed.

## Controlled follow-up, September 19, 15:13 onward

The user requested continued causal diagnosis. The follow-up temporarily
launched the installed build 53 and Krisp in the background, without changing
the hardware route, volume, sample rates, or Game Mode preference. The paragraph
above describes the earlier build/install work, not these new lifecycle tests.

At the beginning both GUIs and the game were stopped. Only the Sound Settings
extension held the Bluetooth microphone open. Both directions of that headset
reported 24 kHz. Chrome and **Dave the Diver** subsequently began output; the
original incident had involved **Hades**. The following short comparisons are
therefore initially a different-game control, not an exact reproduction.

| Observed window | GUI applications | Median coreaudiod CPU | Audio result from logs |
| --- | --- | ---: | --- |
| 15:17:19–15:18:18 | Neither | 94.5% | No overload reports |
| 15:18:18–15:19:48 | Eye | 121.1% | No overload reports |
| 15:20:27–15:21:57 | Krisp | 94.4% | No overload reports |
| 15:22:04–before Hades at 15:23:09 | Both | 123.3% | No overload reports before the game change |

CPU values are `ps` samples, where 100% is one CPU core, not the whole computer.
They are descriptive and do not prove an audible defect. The last baseline
sample overlapped Eye startup and is excluded from its median. The both-on
window is censored before the game change. Eye had no active physical audio
input/output and no visible tap in these samples; Krisp also had no active
audio legs. This tests their actual idle-audio/screen-capture behavior, not a
real Call or noise-cancellation session. The user's listening result has not
been supplied for these individual phases.

Hades replaced Dave the Diver during the final phase. `gamepolicyd` reported
Game Mode on at **15:23:12.158**, and CoreAudio reported `ClientTimeout` at
**15:23:34.238**. Eye was then terminated through its ordinary acknowledged
shutdown. Krisp intercepted both the ordinary application termination request
and SIGTERM with its soft-quit behavior; the launched diagnostic instance
remained alive. Its phase named `hades-both-off` is consequently **invalid as a
both-off control**. After checking that the exact diagnostic Krisp PID had no
active input/output, it was force-terminated at **15:26:11.716**. The preexisting
MCP clients and idle Call helper were not terminated.

With **both GUIs now verified absent**, Hades and Chrome still producing output,
and no visible tap, **eight further client-timeout log records** occurred from
**15:26:30.437 through 15:27:13.258**. These are individual log records, not eight
independently confirmed audible glitches. One read-only HAL snapshot exceeded
its five-second deadline, leaving that sampling run incomplete; the independent
CoreAudio log survives, and the next sampler records such failures explicitly.

This establishes that the observed CoreAudio timeouts do not require either
Eye or Krisp to remain running. It does not establish that every logged timeout
is the user's audible squeak, nor exclude Eye's added load as an aggravator.

A further both-off observation from **15:28:10–15:30:11** completed all 21
read-only samples without a HAL timeout. Hades and Chrome continued producing
output, and the log recorded **12 additional direct client-timeout messages**
(15:28:38.574–15:30:03.943). No Game Mode transition appeared in the queried
15:27–15:30:23 policy log. Thus this is another Game-Mode-on observation, not a
completed on/off test. No listening answer or manual Game Mode-off result had
arrived when that observation ended. Both diagnostic GUIs remain stopped; the
idle Call helper and preexisting read-only MCP clients remain running.

### Game Mode hypothesis and user requirement

The original incident also correlates with Game Mode. It switched on at
14:18:46, before the retained Bluetooth Chrome timeout reports. The queried
13:30–14:20 window contains no `ClientTimeout` analytics reports. After the
switch to wired headphones, timeout records persisted through 14:49; Game Mode
was on again from 14:45:12 and turned off at 14:50:34. Wired analytics messages
truncate before the main client identifier, so do not assign that client to
Chrome solely from the `other_active_clients` list.

Apple documents that [Game Mode gives the game CPU/GPU priority and lowers
background work](https://support.apple.com/en-us/105118). That mechanism and
the local event timing make it a concrete candidate for starving background
playback. It remains a hypothesis, not an established cause of the user's
audible symptom. The proposed Game Mode-off comparison was explicitly rejected
by the user: **Game Mode must stay enabled**. Do not make disabling it a
requirement or repeat that proposed workaround. Further diagnosis and any
qualification must use the user's ordinary game/YouTube setup with Game Mode
enabled. An older Firefox Game Mode bug is not evidence that this Chrome build
has the same defect.

The open Sound Settings microphone is a second, separately verified factor:
Apple [documents reduced Bluetooth quality and possible popping when the
headset microphone is used, including with Sound Settings
open](https://support.apple.com/en-us/102217). This follow-up's 24 kHz headset
state must not be substituted for the earlier 48 kHz Bluetooth or wired
incident. Closing Sound Settings and verifying microphone release is a separate
comparison, not a proven explanation of both original outputs.

Evidence: timestamped `15*-*/samples.jsonl`, phase summaries and CoreAudio logs,
`krisp-cleanup.json`, `hades-verified-off-timeouts.log`,
`game-policy-incident.log`, `game-policy-current.log`, `app-shutdown.log`,
`coreaudio-analytics.jsonl`, and the filtered Krisp device/stream logs in the
same local evidence directory. The observation script starts no audio tap,
recording, or loopback stream. No production code was changed during the
15:13–15:30 diagnostic stage.

## Hidden Timeline work, subsequent source correction

The build 53 profile retained `TimelineStore.noteFrameAvailable` work and a
substantial SwiftUI layout stack while Eye was launched hidden. Source review
found that Timeline presentation was gated only by SwiftUI `onAppear` and
`onDisappear`. Those reflect whether the Timeline view is mounted, not whether
its window is actually visible. Thus a hidden, minimized, or fully occluded
window could continue reacting to every captured frame and preparing previews.

`WindowVisibilityObserver` now reads the owning AppKit window's visibility and
occlusion state and observes minimize/unminimize and application hide/unhide
events. It does not manipulate focus, windows, Game Mode, or audio routes.
Only visible Timeline presentation admits the existing image/prefetch and live
refresh work. Late bounds/frame completions also recheck presentation before
publishing. Reappearance uses the existing cursor-preserving restoration path.
The recording pipeline and automatic Call detection are unaffected.

This addresses demonstrated unnecessary presentation work. It is not a proven
fix for the audible crackle. The Release build 54 passed, and all 16 selected
unhosted tests passed (Timeline search session, visual image loader, and visual
Timeline presentation). These tests do not exercise real AppKit window
occlusion or audible playback. At this source-validation stage, build 54 had not
yet been installed or launched.

### Build 54 installed, 2026-09-19 23:13–23:15 ICT

After the user explicitly requested installation, the exact tested build 54 was
Developer ID-signed and installed at 23:13:41. The signature requirement and
entitlements match build 53; the previous installed bundle is retained for
rollback. No source file was newer than the built executable. The installed
executable's SHA-256 matches the signed candidate manifest.

The installed GUI launched at 23:14:09. Its health endpoint reported healthy
capture, and all 15 authenticated capture-status samples reported `healthy`.
Three fresh saved images (capture IDs 59257–59259) had file sizes matching their
database rows, with no open coverage interval. A separate 35-second passive
observation completed seven samples and retained no CoreAudio overload log
lines. It was a launch/capture check, not a reproduction with a game.

Launch used `open -g -j`; subsequent AppKit inspection reported the GUI inactive
but **not application-hidden**. Therefore the observation directory's
`build54-installed-hidden` label is not proof of hidden-window behavior. Actual
window occlusion/minimization transitions and the original game/YouTube audible
symptom with Game Mode enabled still require runtime qualification. The app is
left running for normal use.

Evidence in the local diagnostic directory: `manifest54.json`,
`installed-verification54.json`, `build54-launch-health.json`,
`build54-capture-status.jsonl`, `build54-storage-verification.json`, and the
timestamped build-54 observation directory.
