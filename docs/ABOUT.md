# What ZBS Eye is — the full description

> In one sentence: **ZBS Eye is the "eternal memory" of your Mac.** It continuously and quietly records
> what happens on the computer (screen + sound), makes sense of it, and lets you find, review, and analyze
> any moment of your digital life. Capture, search, and storage are **100% local, with no account or subscription.**
> Optional AI providers receive only approved text excerpts after explicit consent.

The codename in the code is `ZBSEye` (types, target, the binary `ZBS Eye.app`). Externally it's "ZBS Eye" everywhere.

---

## 1. Why it exists at all

A person spends most of the day at the computer, yet almost none of it survives: you close a tab and the
thought is gone, a call conversation is forgotten, "where did I see this three weeks ago" can't be recalled.
A "personal computer memory" category appeared, but it was orphaned and spoiled: the leader was acquired by
a big corporation (features were cut), and the remaining alternatives are on a **$25–50/mo subscription** with
a **mandatory cloud** — where the most personal thing you have, the history of what you do, goes.

ZBS Eye takes this niche from the opposite stance: **your recorded history stays with you.** A light, native
alternative where capture, media, index, and search remain on the Mac. Optional AI is off by default; if you
enable an external provider, only the text excerpts needed for that action leave the machine after consent.

**Two product goals:**
1. **Memory after the fact** — record everything, search like a human, review, make sense of it. The core (here now).
2. **Evidence interoperability** — let local agents retrieve trustworthy bounded evidence without turning Eye into a CRM or live meeting workspace.

---

## Current-source UI repair status (2026-09-15)

A local repair separates empty/failed Timeline search states, removes duplicate Timeline recording controls,
and exposes **Settings → Recording & privacy** separately from macOS permissions. Calls preserve their saved
titles and offer collapsed video/details around the transcript. The player now bridges to `AVPlayerView`
instead of SwiftUI `VideoPlayer`; the reported macOS 26.2 metadata abort requires a signed installed-app
playback check before the repair can be called physically verified. Ask adds an accessible send label and
Reduce Motion handling. These edits do not change capture, retention, privacy boundaries, or the public release.
Implementation and validation: [repair plan](plans/2026-09-15-ux-ui-repair.md).

Local installation: Developer ID-signed **0.9.0 (41)** replaced the UI Candidate on 2026-09-15; the stable
application was left unchanged. Startup and authenticated MCP diagnostics passed on macOS 26.2. The hidden
main window was captured without activating Eye; macOS subsequently showed a screen-access prompt for bb.
This candidate is not notarized or publicly qualified. Interactive playback and the full visual review remain
unverified; automatic Call capture produced microphone samples and multi-frame video, while the sampled system
audio chunk was silent and had no controlled sound source.

## 2. What it does (features)

### Capture
- **Screen** → accessibility text (accurate and battery-friendly) + OCR where AX is unavailable (GPU
  renderers, canvas, some Electron); frames in HEIC with perceptual-hash dedup (identical screens aren't
  duplicated). Adaptive per-app: AX where the app exposes semantics, OCR where it doesn't; decided at runtime by
  content quality. One low-rate ScreenCaptureKit stream stays alive instead of opening a new native screenshot
  request for every moment. App switches always request a fresh moment; when macOS already permits listen-only
  input observation, clicks do too, scrolling waits for 350 ms of quiet, and typing waits for 700 ms. Eye does not
  request a new permission for these signals. The observer keeps only those opaque activity kinds—not keys, text,
  coordinates, scrolling contents, or clipboard data. Frequent clicks and keys share a 1.5-second heavy-work
  floor. The existing three-second fallback stays active, followed by one sparse minute capture after three
  minutes of inactivity. Heavy processing is latest-wins, with at most one moment processing and one pending.
- **Native screenshots keep priority.** Eye cancels pending heavy work and temporarily stops only its screen
  stream around Shift-Command-3/4/5 and their Control variants, and while the native Screenshot helpers are
  running. Microphone and Core Audio system capture continue; neither owns a hidden display stream. The next ordinary visual moment recreates one screen
  stream after the quiet window. Early hotkey observation is best-effort and listen-only: Eye uses it only when
  macOS already permits listening, never consumes the shortcut or asks for a new permission, and also watches the
  exact native Screenshot helper processes as the no-prompt fallback.
- **Calls outrank the Timeline.** As soon as a Call owns audio, Eye stops admitting Timeline screenshots and drains its
  screen/HEIC/OCR pipeline. Microphone and system audio keep recording into a much deeper ingress reserve. The
  Timeline resumes only after both Call audio legs have physically stopped. A visual gap during a Call is an
  intentional trade: losing a Call is not. The explicit Call mode is **Don't record / Audio only / Audio and video**.
  Video uses a separate 15 fps hardware-only stream fixed to the starting display, so it can stop, gap, or yield
  to a native screenshot without restarting or blocking either audio source. A same-signed background process
  owns the authoritative audio, so a GUI crash does not end the Call; reopening Eye adopts it. If that process
  itself restarts, Eye preserves finalized PCM, marks the exact interruption as a gap, and continues in a new span.
- **Capture health is explicit.** Current compositor progress, not changing pixels, proves that screen capture is
  alive. A real screen-stream or Core Audio tap failure creates a visible coverage gap and bounded Eye-owned recovery;
  repeated failure asks the person to repair Capture instead of showing a false green state. Repair touches only
  Eye's own streams, not macOS permissions, other apps, or global capture services.
- **Audio** → system audio (calls, meetings, video) and microphone → **on-device** transcription (SFSpeech),
  with VAD (we don't transcribe silence/music). With the default **Audio only** Calls mode, an eligible external app
  using the microphone starts a local **Call** even when the screen Timeline is paused. Eye keeps microphone and
  system audio as separate durable sources; missing tracks remain honest gaps. Bookmark never stops recording:
  it schedules a local checkpoint transcript, while the preferred whole-call transcript is produced after the
  call by the optional one-click Whisper Large V3 Turbo model. Manual Start remains available.
- **Automatic Call boundaries stay understandable.** Krisp may relay an eligible app's audio but cannot start,
  name, or keep a Call alive by itself; the `codex_chronicle` helper is ignored. `Don’t auto-record these apps`
  is an exact audio-only exclusion list: those apps may still appear in screen history. `Pause Timeline` does not
  disarm Calls; **Don't record** and privacy pause do. When microphone ownership ends, Eye waits 30 seconds: renewed
  microphone activity resumes the same Call, while the banner offers **End & save** or destructive
  **This wasn’t a call**. There is no post-end Undo; a saved Call can be deleted from Calls.
  The short recording-start notice can be closed without changing the Call and hides itself after eight seconds;
  end, save, and failure states remain visible. Rare per-app exclusion lives under the notice's More menu.
  The UI intentionally does not become a live meeting workspace.
- **Saved conversations have one reading and listening workspace.** The current source loads the entire
  transcript for search, groups neighboring turns, and places a fixed player with seek, speed, ±15 seconds
  and a participant timeline below it. Timestamps open the matching original-Call position. Participant
  samples, rename, merge, per-passage correction and Undo do not create cross-call voiceprints.
- **Conversation boundaries are reversible.** Start/end and source selection are stored with the Call's
  media generation (v18). Both sources, system audio and microphone retain their actual meanings; none
  automatically means a specific person. Duplicate-text hiding is optional and preserves short replies.
  A recurring-voice boundary is only a suggestion that must be previewed and applied. It cannot reliably
  separate simultaneous video and meeting speech. The separate destructive range deletion remains explicit.
- **A local handoff includes audio and text.** Copy or save the selected conversation/fragment as WAV + TXT;
  exported timestamps start at the audio cut, with the original range recorded in the heading. Passages
  crossing a cut can contain extra words because only passage-level timestamps exist. The bounded PCM reader
  preserves source delays, epoch offsets and gaps; playback and export share this clock. Export publishes
  only a completed directory after a generation check and cleans up cancelled staging files. Playback is
  unavailable during recording. These source changes still require exact installed-candidate qualification.
- **Repeat transcription is an explicit action.** It freezes the saved source and range for that pass,
  retains the old text until a successful replacement, and restores it on failure. Speaker processing uses
  only sources and boundaries represented in that transcript. Manual speaker corrections must be undone
  before a pass that would replace their timing. Audio saved, automatic text, and participant naming are
  separate states; a completed speech engine is not a verified conversation.

### Sense-making (not just raw data, but structure)
- **Scenes / "Day in activities"** — frames are grouped into **activity scenes**: "VS Code, 14:00–14:25,
  editing AXReader" instead of a thousand separate frames. You see how the day breaks into blocks. Instead of
  a raw OCR dump on the right — a **clean scene summary** (app, window/URL, key topics; LLM enhancement optional).
  The top-level card lazily shows a 160×90 image from the longest representative episode; when its image has
  expired or never existed, the familiar app-icon card remains.
- **Daily Insights** (formerly "Cartographer") — an optional daily AI insight: the model you chose in Ask or **Settings → AI**
  looks at the day's activity (top apps, context switches, topics) and gives **2–3 concrete
  observations/tips** (self-improvement). AI is off by default; subscription and API choices are explicit.
- **Usage stats** — an on-device breakdown of the last 7 days, front-and-center on the Daily Insights screen:
  where the time went (browsers split by **real site**, recovered from your own imported history, not lumped
  as one app), active minutes/day, context switches/day, busiest hour.
- **Self-repair** — because the source is public and you have your own agent, a broken thing isn't a dead end.
  Describe the problem → Eye collects on-device diagnostics and copies a ready-to-run repair prompt for your
  coding agent (read the source, reproduce, fix), or opens a pre-filled GitHub issue. For bigger jobs there's a
  second action — **"Set up a dev workspace"** — a bootstrap prompt that has your agent clone the repo, verify
  the toolchain and a green build, and use the harness that ships in it (`CLAUDE.md`/`AGENTS.md`, the
  `.claude` skills for build/diagnose/DB-validation/review/release, a hostile Swift 6 reviewer, an adversarial
  review workflow) — so the agent doesn't just fix this one bug, it can keep maintaining and extending Eye for
  you. Reachable from a main-window toolbar button, the menu bar, and Settings; an agent can also pull live
  state over MCP via the `get_diagnostics` tool.

### Search and navigation
- **Hybrid search** — full-text (FTS5) + semantic (multilingual-e5, 384-dim) via RRF.
  **Cross-lingual**: search in one language, find another (and vice versa).
- **Timeline** — scrub through time, activity density, a 1×/2×/4× player, day/hour/10-min zoom, and a clickable
  seven-image filmstrip (two previous, current, four next). A context-only moment resolves to the nearest real
  image at or before its time; a future image is never substituted. The shared loader holds at most 128 MB of
  decoded images and opens at most two files at once. Missing/corrupt files search backward or show a calm
  placeholder. New live moments do not pull someone away from an older time they are studying. Motion respects
  Reduce Motion.
- **"Ask"** — ask your memory a question → hybrid search always returns the closest local moments with citation
  links (click → jump on the timeline). When the selected processing model is ready it also writes a concise
  answer. When generation is off, reconnecting, or fails, the same question falls back to local ranked evidence;
  Ask never opens provider setup or silently discards the question. Its header always shows `Not connected` or
  the active provider/model, and switches among available Codex and Claude Code subscription models in place.
  Local generative models and localhost LLM servers are not offered or probed. Advanced API providers remain
  available in **Settings → AI**. Background
  summaries and activity labels each require their own explicit consent when the active provider is external.
- **Timeline Review** — the **Review** button replaces the right-hand moment inspector with a saved recap for
  one day or seven days. Manual reruns replace the same internal period; copy and Markdown/Obsidian export stay
  optional. Review accepts only authenticated Codex or Claude Code subscription models—never API-key providers—
  and shows reported token usage plus Codex credits when the dated offline rate card supports the exact model.
  The schedule supports every day, weekdays, or one weekday; after sleep it runs only the latest missed period.

### Rewards and progress
- **Gamification** — day streaks, milestones (1k/5k/10k/… frames), "memory age", progress to the next
  milestone; on reaching a milestone — a subtle visual reward (an aurora shimmer). The longer you use it, the richer the memory.

### Access for AI agents
- **Local REST** (127.0.0.1, a Bearer token on everything except `/health`) + **MCP** (stdio) — so Codex,
  Claude Code, and Claude Desktop can work with your memory as a local tool. Generated setup is read-only
  by default, uses no bearer token, and sends nothing outside the Mac.
- Call evidence uses one bounded read model on both surfaces: list/search Call Envelopes, read one envelope,
  paginate bookmarks, and paginate the preferred or bookmark transcript. IDs are typed (`call:…`,
  `bookmark:…`, `call-audio-chunk:…`, `call-video-segment:…`); responses expose the recording mode, audio source
  health, video spans/gaps, coverage, revision state, and retryability,
  but never absolute paths or invented speaker identity. REST requires the existing Bearer token. Stdio MCP is
  an owner-launched signed-binary capability, resolves only the configured `StorageLocation`, and opens the
  database in enforced read-only mode; callers cannot provide another database or storage root.

### Storage and data
- **Keep Media has no age cutoff and is 5 GB on a fresh install.** 10/20/50 GB and **Forever** are explicit choices. Low disk
  pauses capture instead of silently deleting history.
- **Move to an external SSD** in one click (relocatable; the live DB is moved via an online backup, with no frame loss).
- **iCloud auto-backup** — a compressed snapshot (you must not put a live SQLite into iCloud — corruption).
- **Import previous history** (e.g. from ~/.screenpipe) — bring what you've accumulated over.
- **Automations** — Timeline Review scheduling and optional file/Obsidian export; export a day/everything.
- **Privacy** — pause per app, exclusions, delete by time range; the app does not record itself.

---

## 3. Principles (never broken)

- **Zero egress for capture, index and storage.** The server listens only on `127.0.0.1`; everything except `/health` is behind a Bearer token (in the Keychain). Recordings never leave the Mac.
- **Zero accounts, zero subscription, zero telemetry.** That IS the product.
- **AI off first; the model state is visible.** Ask shows `Not connected` until the user chooses a model.
  Codex and Claude Code subscription models are the primary choices and can be switched inside Ask.
  API providers remain an advanced choice. A recommendation is shown inside its provider and never
  activates itself. Cloud, broker, and signed-in CLI providers are behind explicit recipient- and
  scope-specific consent: they receive only the prompt excerpts needed for the chosen feature, never
  recordings or the index. Credentials live in the data-protection Keychain.
- **The default is to record everything**, but the human is in charge: pause, app exclusions, delete a range.
- **Native and lightweight.** Swift/SwiftUI, Apple Silicon hardware acceleration, minimal dependencies —
  as opposed to heavy web wrappers (Electron/Tauri).

---

## 4. How it works (architecture and stack)

- **Platform:** Swift 6 (strict concurrency = `complete`), SwiftUI, target macOS 15+, Apple Silicon.
- **Concurrency:** `@MainActor @Observable` stores for the UI; actors for data/capture; one logical writer
  (`IngestService`); non-Sendable (`CVPixelBuffer`/`AXUIElement`/…) live and die inside a single actor.
- **Storage:** GRDB (`DatabasePool` + WAL) + **FTS5** (external-content) + **sqlite-vec** (statically linked —
  notarization without a loadable extension). A single path resolver `StorageLocation` (relocate-aware).
- **Capture:** one persistent low-rate ScreenCaptureKit stream (HEIC, perceptual-hash), latest-wins processing
  with one active + one pending intent, and a shared `SCKResourceCoordinator` that serializes complete
  screen/system-audio start-update-stop operations. Accessibility runs on a dedicated thread (cross-app,
  per-PID health); Vision OCR is multilingual and ANE-backed. AXReader does NOT inspect its own process
  (otherwise self-AX reentrancy crashes SwiftUI on a foreign thread — a real bug, fixed).
- **Audio:** CoreAudio process tap (system) + microphone, a VAD segmenter, SFSpeech on-device.
- **Search:** SearchService (FTS+vector RRF), EmbeddingService (multilingual-e5, **mean-pooling** — not CLS,
  otherwise 3× worse cross-lingually), temporal shards.
- **Server:** FlyingFox REST (`/v1`, 127.0.0.1, Bearer, path-traversal hardening) + MCP swift-sdk (stdio).
- **Package security:** **Hardened Runtime WITHOUT App Sandbox** (the sandbox is incompatible with cross-app
  AX + a local server). Minimal entitlements.

One binary — several modes: GUI, `--mcp-read-only`, legacy/full `--mcp` and `--mcp-full`,
`--import-history`, `--relocate`, `--backup-now`, `--backup-verify`.

---

## 5. Distribution — Developer ID + notarization (NOT the App Store)

The App Store requires App Sandbox, under which **cross-app Accessibility is impossible** (the core of text
extraction), and an "eternal memory, records everything" profile is almost guaranteed to be rejected on
privacy. So, like Rewind/screenpipe, ZBS Eye is distributed **outside the App Store** — as a notarized
Developer ID build (`scripts/build-notarized.sh`): it launches with a double-click without "Open Anyway",
the signature is stable (permissions survive updates). Setup — `docs/NOTARIZE.md`.

---

## 6. Place in the Garden ecosystem

ZBS Eye lives in this repository (`zbs-gg/eye`; current local checkout `~/dev/__PROJECTS/____ZBS/eye`) alongside
the other products of the family, each in its own repository. It currently runs autonomously and locally; later
"Cartographer" connects to **Pulse / Atlas** into a single sense-making loop (Mac memory → insights → actions),
staying faithful to the "everything on-device" principle.

---

## 7. Status

**Previously verified live product baseline:** screen/audio capture, hybrid cross-lingual search, smooth Timeline,
scenes/"Day in activities", Ask, Daily Insights, progress/milestones, REST + MCP, history import, 5 GB
fresh-profile retention with explicit Forever, relocatable storage, iCloud backup, daily summary, and export.
The Developer ID/notarization pipeline has produced earlier installed builds.

The exact Developer ID + notarized `0.8.0 (22)` artifact is the current public stable release. It adds the live
visual Timeline: meaningful app/input moments, immediate Timeline invalidation, past-only visual resolution, the
seven-image filmstrip, one bounded shared image loader, and representative Activity-card images. The exact artifact
was installed locally, reported healthy, wrote a Timeline frame, and coexisted with one successful native screenshot.

A separate local Developer ID-signed `0.8.0 (23)` candidate was installed on 2026-08-12 from the current dirty
source after Call-audio priority and native-screenshot yielding changed. It launched against the existing data
root and reported healthy capture. It is not notarized or public, and uninterrupted dual-track audio during a
real Call remains the acceptance proof; automated tests do not establish that result.
Installed diagnostics 26 through 28 replaced the hidden screen-capture leg with a Core Audio process tap but
produced all-zero system PCM. A signed physical probe on macOS 26.1 isolated the remaining cause: the aggregate
device needs the tap list both in its creation dictionary and reasserted as a confirmed property before IO starts;
either attachment path alone produced zeroes. Installed build 29 did both but remained silent: a second signed
probe proved that excluding Eye while the same process holds microphone input silently zeroes the global tap on
this OS. Installed build 30 therefore used no process exclusion and paused Eye playback during a Call, but still
produced all-zero system PCM. Installed build 31 measured the decoded Core Audio callback directly and proved it
was already silent before downstream processing. The exported app was missing the required system-audio and screen-
capture privacy reasons because Xcode silently omitted the newer keys from its generated plist. Installed build 32
used an explicit plist and captured real system audio without source gaps. Its Call-video probe still delayed three
native captures to 1.79–2.16 seconds versus a 0.36–0.40-second Eye-off baseline: Timeline was paused and had stopped
the shared screenshot observer. Installed build 33 kept that observer alive and recorded the expected video gap
without any audio gap. Its optional AAC mux still failed: AVAudioFile rejects the explicit 64 kbps encoder property
at the authoritative 16 kHz sample rate. Installed build 34 removed that property but still failed because the
temporary movie name did not end in `.mp4`; AVFoundation exported it and then refused to verify it as a movie.
Installed notarized `0.9.0 (36)` kept that verified MP4 path and proved that a same-signed launchd process preserves
both Call audio legs across a GUI crash, adopts the same Call after relaunch, and resumes after a helper crash with
an explicit gap. It still failed the screenshot gate during Call video: three command-line native screenshots took
1.59–3.12 seconds against a 0.33–0.44-second idle baseline, the next failed, and video then became unavailable.
Installed `0.9.0 (37)` started physical Call-video teardown directly on the early screenshot signal and used a
hardware-native NV12 screen path with a one-frame queue. Both audio legs remained continuous through a live
audio to video to audio to video switch, but each video span retained only its first frame despite visible window
movement. Direct native screenshots still took 1.60–1.84 seconds, and no physical hotkey sample arrived during the
live observation window. Installed `0.9.0 (38)` restored BGRA but still retained only the first video frame, which
isolated the remaining cause to the one-frame ScreenCaptureKit queue. Installed `0.9.0 (39)` restored the last
physically proven two-frame queue and recorded continuous video. Its first physical hotkey screenshot still failed:
macOS began the screenshot 58 ms after Eye started an asynchronous `stopCapture()`, then timed out while that
teardown was still running. The retry completed only after a long delay. Current `0.9.0 (40)` instead closes frame
admission immediately, records the screenshot gap, and keeps the physical Call-video stream stable so teardown
cannot race the system screenshot. Physical hotkey and the remaining coexistence checks still block qualification;
this version is not released.
The larger native-screenshot matrix, normal-use soak, and long physical Call checks remain unqualified and must not
be described as passed.

**Deferred:** Sparkle auto-updates and deep integration of Cartographer with Pulse/Atlas. Live transcription,
calendar automation, call maps, and CRM/call intelligence belong in another product, not Eye.

Strategy and priorities — in [`ROADMAP.md`](../ROADMAP.md). Architecture and the contributor guide — in [`AGENTS.md`](../AGENTS.md).


### Recording status and omitted system processes

The Timeline header names the current state: **Screen recording**, startup, pause, recovery, or repair.
The green dot pulses only while fresh complete/idle compositor events confirm the screen stream; it stops
for unverified or failed capture and respects Reduce Motion. **Last saved** is read from the database at
startup and advances only after a successful Timeline write. Static pixels can remain healthy without a
new saved moment. The button explicitly says **Pause Timeline**; the separate **Calls** block labels the
previous Call result and states when no Call is active.

Timeline captures the display with protected and user-ignored applications excluded. This avoids macOS
window-sharing controls replacing the title-bar buttons of each captured application. Every user-ignored
process requires an exact ScreenCaptureKit exclusion. A dormant LocalAuthentication UIAgent omitted by SCK
is accepted only when an independent complete WindowServer inventory proves it owns no windows, including
offscreen windows. Missing or malformed evidence pauses capture. Window identities are rechecked around
asynchronous capture and before saving; a change discards the frame and invalidates the stream. This closes
the previously unobserved long-lived-helper window transition without relying on process launch alone.
Native screenshot and Call audio priority remain enforced. Actual capture errors enter bounded recovery;
a privacy exclusion is an intentional pause that can resume automatically when the exclusion is verified.

Screen deduplication compares against successfully committed images. A frame cancelled after processing,
or rejected by storage, cannot suppress the next image as a duplicate. Small unsaved changes are compared
to the saved baseline rather than accumulating an invisible chain of duplicate frames.


**Local qualification update, 2026-09-15:** installed build 43 subsequently saved new image-backed
Timeline rows at 23:12:06 and 23:12:30 (local time). The user also reported a visible regression:
macOS purple screen-sharing controls appear in application window title bars during capture and
can disappear during app switching or native screenshots. The positive application filter is the
suspected trigger; screenshot-triggered Timeline stream suspension is intentional. A metadata-only
signed probe still finds LocalAuthentication UIAgent missing from the SCK inventory, so blindly
restoring the previous exclusion filter would restore the original failure. No change that weakens
privacy exclusion is qualified. Build 44 remains staged, not installed, because it uses the same
filter. PR #86 remains draft pending a supported capture-mode correction and physical verification
of both window controls and newly saved images. Passing CI does not close this visible regression.


**Local correction and qualification, 2026-09-16:** a signed isolated probe reproduced the per-window
purple controls and confirmed that disabling content repicking or including the menu bar does not remove
them. Display capture with the independent protected-window checks above restored ordinary window
buttons on installed build 45 while new image-backed Timeline rows were saved.

Local Developer ID-signed **0.9.0 (47)** is installed with the same signing requirement and entitlements.
Its source fingerprint includes the final Calls workspace, bookmark-range fallback, and participant-edit
protection during retranscription. Those concurrent Calls changes are outside capture PR #86. The installed
app reports healthy capture; new Timeline image rows were matched to nonempty HEIC files on disk. A
title-bar-only probe while build 47 was capturing showed normal red/yellow/green buttons, without the
purple per-window sharing control. The Call
ended for the upgrade reached `ready`. Handy was added to this user's existing automatic-Call exclusions;
this is a local preference, not a hardcoded product default.

Validation: Release GUI build passed; 101 focused capture/Calls/settings tests passed with one skipped.
The excluded-Handy-plus-Krisp case and the final participant-edit regression each passed separately.
The isolated capture PR's full unhosted suite had 1,358 passed, 19 skipped, and one unchanged local
Codex executable trust-policy failure. Native app-window capture verified the installed header. Actual
exclusion-sheet components were rendered offscreen in English/Russian and light/dark with empty and Handy
lists; this checks layout, not interaction acceptance. No desktop focus or mouse manipulation was used.
This is local installed qualification, not notarization or a public release. The full long-running
Call/video, lock/unlock, and screenshot contention matrix is not claimed.

Application exclusions are accessible directly from **Calls → App exclusions…** and from
**Settings → Recording & privacy**. Both entry points edit the same persisted settings. The first
list prevents selected apps (for example, dictation tools such as Handy) from starting an automatic
Call through microphone use. The second hides an app's screen/text history. These are independent;
neither list is a mute control for audio inside an already active Call. Users can add apps with the
native application picker and remove an exclusion to allow the app again.
