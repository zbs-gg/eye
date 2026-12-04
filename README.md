<p align="center">
  <img src="./assets/readme/hero.svg" width="100%" alt="ZBS Eye — tiny, local memory for your Mac">
</p>

<p align="center">
  <strong>macOS 15+</strong> · Swift 6 · local capture and index · optional AI · MIT
</p>

<p align="center">
  <a href="https://github.com/zbs-gg/eye/releases/latest"><strong>Download current stable release</strong></a>
  ·
  <a href="./BUILD.md">Build from source</a>
  ·
  <a href="./docs/ABOUT.md">Product details</a>
</p>

ZBS Eye is a tiny native recorder for people who want a searchable memory of their Mac without sending
their life to somebody else's cloud. It quietly captures screen moments, accessible text, OCR fallback,
microphone and optional system audio. Everything is indexed locally and can be explored in the Timeline,
opened as a call, searched in Ask, or read by your own agent over localhost.

> **Release status:** the public stable release is 0.8.0 (build 22), Developer ID signed and Apple-notarized.

<p align="center">
  <img src="./assets/readme/product-proof.svg" width="100%"
       alt="Synthetic ZBS Eye example showing Timeline, Calls, and local agent evidence">
</p>

The example above is synthetic. No personal history, real meeting, URL, transcript, or participant name is
stored in this repository.

## One job, done quietly

Eye records useful evidence and gives it back. It is not a CRM, a calendar manager, or a meeting bot.

- **Timeline** combines screen frames, extracted text, app context, audio density, call spans, and bookmarks
  in one scrubbable view. A seven-image filmstrip makes nearby visual moments immediately reachable.
- **Calls** has three explicit modes, independent from Timeline audio: **Don't record / Audio only / Audio and video**. Microphone and system audio remain separate;
  optional Call video fixes the starting display at up to 1080p/15 fps while Timeline images stay paused;
  a bookmark schedules a checkpoint transcript without interrupting the recording.
- **Search** combines FTS5 with local multilingual semantic retrieval, so a query in one language can find
  evidence written in another.
- **REST and MCP** let local agents retrieve bounded, typed evidence instead of scraping the UI. The server
  binds to `127.0.0.1`; everything except `/health` requires a Keychain-backed Bearer token.
- **Storage stays yours.** Fresh installs use a 5 GB media budget. You can choose another cap, keep media
  forever, move the data root to an external SSD, or create consistent compressed backups.
- **Browser Bridge** optionally adds rendered text from the active Chromium tab when Accessibility cannot
  see it. It is off by default, authenticates the local app before extracting text, and never sends page data
  beyond this Mac.

Screen capture is adaptive: Accessibility text is the cheap first path, while Vision OCR handles apps whose
UI trees are empty. Images use HEIC and perceptual-hash deduplication. Static screens do not become thousands
of duplicate files. One low-rate stream always notices app switches and, when macOS already permits listen-only
input observation, clicks, the end of scrolling, and a pause after typing; Eye never asks for a new permission
for these signals. A three-second tick remains the fallback, followed by one sparse minute tick after sustained inactivity.
The input observer retains only the kind of activity. It never stores keys, entered text, pointer coordinates,
scroll contents, or clipboard data. Heavy work remains latest-wins, with at most one current and one pending
moment, and frequent input cannot start it more than once per 1.5 seconds.

With listen-event access already available, Eye sees native screenshot shortcuts early, cancels pending heavy
work, and rejects any in-flight result that crosses the screenshot boundary; those shortcuts never create an Eye
moment. Otherwise the screenshot-helper fallback yields as soon as macOS exposes it. Already-running synchronous
AX or Vision work may finish in the background, but cannot be saved as an Eye frame. Eye never requests a new
permission for this. The screenshot signal closes visual admission immediately and starts a physical stop of
Eye's screen stream without waiting for AX, OCR, or HEIC; the next ordinary visual intent creates one fresh
stream only after the native helper and its quiet tail have ended. Call audio continues throughout.

Timeline resolves every selected time to the nearest real image at or before that time—never a future frame.
It keeps two earlier, the current, and four later images close at hand, loads at most two files concurrently,
and caps decoded-image memory at 128 MB. Missing or retained-away files fall back only to an earlier image.
Current source suspends Timeline preview/prefetch and live presentation updates while its window is hidden,
minimized, or fully occluded. Screen and Call recording continue; revealing the window restores its selected
moment. This reduces background presentation work and is not yet a qualified audio-crackle fix.
Activity cards lazily show a representative 160×90 frame when one still exists and keep their app-only layout
when it does not.

## Current-source interface repairs

The current source keeps one Timeline recording button in the workspace header. Search preserves a visible
empty result and distinguishes a failed request, with edit/retry actions. **Settings → Recording & privacy**
groups Call mode, Timeline audio, and the separate screen/automatic-Call exclusion lists; macOS permissions
remain under **Permissions**. Call details retain the saved title, keep transcript reading near the top, and
collapse video, bookmarks, and range deletion. Video uses a native AppKit player to avoid the SwiftUI player
metadata path seen in a macOS 26.2 crash. Ask labels its send action and honors Reduce Motion for autoscroll.
These repairs are installed locally as Developer ID-signed **0.9.0 (41)** in the existing UI Candidate app
on macOS 26.2. Startup, authenticated MCP diagnostics, and the main-window render passed. This candidate is
not notarized or publicly qualified; real Call-video playback and complete interactive UI checks remain open.
See [the repair plan](docs/plans/2026-09-15-ux-ui-repair.md).

## Calls without a visible bot

Any eligible external application using the microphone starts one local Call immediately. This includes
native apps, browsers, ChatGPT, and unknown microphone owners; several owners and device or helper changes
stay inside the same Call. Krisp is treated as an audio relay: it may join an existing Call, but cannot start,
name, or keep one alive by itself. Eye also excludes its own processes, a narrow system list, and ChatGPT's
`codex_chronicle` capture helper. Known Zoom, Meet, and Teams signals may improve the saved source context, but
they never decide whether recording is allowed to start. Detection, recording, and saving do not require
internet access.

Microphone capture uses an input-only queue pinned to a device UID, at that device's native sample rate.
An explicit input/output route can follow a virtual relay such as Krisp; Eye does not change hardware rates
or silently replace an unavailable selected microphone. The 16 kHz Call archive uses filtered resampling.
Hardware callbacks use preallocated buffers, and a failed teardown retains ownership until release is confirmed.
Local route configuration and installed-build evidence are recorded in the [audio capture review](docs/bugs/2026-09-18-audio-capture-code-review.md).

Eye requests separate microphone and system-audio tracks. Settings choose whether automatic Calls are disabled,
audio-only, or audio plus the starting display. The active Call can switch between audio and video without
restarting audio; switching to Don't record ends and saves it. If one track is unavailable, the Call remains
recording and reports the missing track instead of silently hiding the gap. `Don't record`, privacy pause,
critically low disk, and storage relocation remain hard stops.

The main **Record Timeline / Pause Timeline** control and Timeline audio settings govern ordinary history; they
do not disarm microphone-triggered Calls. Choose **Don't record** or start a privacy pause when no automatic
Call should begin. **Don't record** disables automatic Calls; a manual Start then asks for one-time audio or
audio-and-video without changing the default. Privacy pause remains available from the menu bar even while Timeline capture is paused.

Eye itself and a narrow list of macOS system daemons are always excluded. **Settings → Recording & privacy → Don’t
auto-record these apps** adds user-selected bundle identifiers to a separate audio exclusion list; this does
not change the existing **Private apps** list for screen capture. While a Call is recording, **Never
auto-record [App]** adds that app to the audio list and saves the current Call.

When microphone activity disappears, Eye keeps the same Call open for a 30-second grace. **End & save**
finishes it immediately; **This wasn’t a call** stops and permanently deletes the whole automatic Call. If
the microphone returns during the grace, the timer is cancelled and the same Call continues. With no action,
Eye saves once after 30 seconds. The initial recording notice can be closed and also leaves after eight seconds;
closing it does not stop recording. The end-grace and save-result notices still appear because they carry a
privacy decision or a real result. There is no post-save Undo; saved Calls can be opened or deleted in Calls.

Detection is local. Call context may retain a normalized service host and an opaque fingerprint hash, but
not the full URL or path, meeting code, window title, or participant names; detector diagnostics log neither
private form. The ordinary Timeline capture still records visible screen content and may locally retain
browser URL, title, and text.

Optional Whisper Large V3 Turbo can produce a transcript after the call. The current source adds a
conversation workspace: search across the complete transcript, clickable timestamps, a fixed audio player
with seek/±15 seconds/speed, and a colored participant timeline. A voice sample helps name each participant;
per-passage assignment, rename, merge and Undo stay local to that Call. Automatic text and anonymous voices
remain explicitly unverified. Eye keeps no reusable voiceprint and does not show a live transcript.

**Choose conversation or fragment** saves reversible start/end boundaries and a source choice (both,
system audio, or microphone). It never deletes the original recording. Long repeated passages from both
sources can be hidden; short answers remain. A possible conversation start based on recurring voices is
only a preview suggestion, not reliable separation of arbitrary videos or overlapping speech. Audio sources
are not assumed to identify people. Selecting the source with the cleanest audio also controls export and
explicit local retranscription. Manual speaker edits must be undone before retranscription; the previous
transcript remains preferred until replacement succeeds, and a failed pass restores it.

**Save audio + text** writes the selected range as 16 kHz WAV and UTF-8 TXT into a chosen local directory.
Export timestamps start with the exported audio and retain the original offset in the heading. Boundary
passages may include words outside the exact audio cut because word-level alignment is not available.
Incomplete transcript loading, failed audio reads, cancellation, or a changed recording do not publish a
partial export. Playback stops while another Call is recording. These workspace changes are local source
work; installed/public release qualification is tracked in the
[conversation workspace specification](docs/plans/2026-09-16-call-conversation-workspace.md).

## Optional Browser Bridge

Chrome, Dia, Arc, Edge, Brave, Vivaldi, Chromium, and compatible Chromium browsers can add visible rendered
page text to Timeline. Install [ZBS Eye Browser Bridge from the Chrome Web Store](https://chromewebstore.google.com/detail/zbs-eye-browser-bridge/dancgjefofjomhclpgmilholpnfadolf),
or use the bundled unpacked fallback from **Settings → Browser Capture**. Copy the separate write-only token,
then explicitly enable the extension. Safari is not supported.

The extension checks an HMAC proof from the real local Eye process and confirms recording is active before it
extracts DOM text. It ignores background tabs, password and form values, hidden elements, scripts, and styles.
Requests go only to loopback. See the [Browser Bridge privacy details](./docs/BROWSER_BRIDGE_PRIVACY.md).

## Local capture; AI only when you choose it

Recording, indexing, Timeline, Calls, search, REST, and MCP do not require an AI provider. AI starts off.
Generated answers use a signed-in Codex or Claude Code subscription by default; API providers remain an
advanced explicit choice. Local generative models and localhost LLM servers are no longer offered or probed.

**Ask always searches local history and returns exact Timeline sources.** A provider adds a generated synthesis,
but is never a gate in front of the question: if it is off, reconnecting, or fails, Ask falls back to ranked local
results instead of opening model setup or dropping the draft. Ask always shows whether a model is connected,
and its header menu switches among available subscription models without leaving Ask.

Provider choice otherwise changes generation features such as Ask synthesis and Daily Insights. Timeline **Review** is narrower:
it uses an existing Codex or Claude Code subscription login, never an API key, and shows provider-reported
input/cache/output/reasoning tokens plus Codex credits when the bundled dated rate card knows the model.
Before any non-local provider
receives a prompt excerpt, Eye names the recipient and asks for scoped consent. Raw recordings, the database,
and storage never become provider uploads. API credentials live in the macOS data-protection Keychain.

## Install

1. Open the [current stable release](https://github.com/zbs-gg/eye/releases/latest), download the notarized ZIP,
   move **ZBS Eye.app** to `/Applications`, and launch it.
2. Grant Screen Recording and Accessibility. Microphone and System Audio Recording are separate permissions;
   Eye asks for each only when the corresponding recording is enabled.
3. Press **Record Timeline**. Open Timeline and change windows once to see the first moments appear.
4. Press **Review** beside Ask to build a saved day or seven-day recap. Scheduling is optional and has a
   separate background-consent switch.

ZBS Eye is distributed outside the Mac App Store because cross-app Accessibility and continuous capture are
incompatible with the App Sandbox. Release artifacts use Developer ID, Hardened Runtime, Apple notarization,
and a stapled ticket. Exact artifact verification is documented in [docs/NOTARIZE.md](./docs/NOTARIZE.md).
Maintainers must use the exact ZIP and matching `.manifest.json` path printed by the script, never select a
release asset by wildcard, and run `scripts/verify-release-artifact.sh` before installation or publication.

The app pauses on lock, display sleep, and system sleep. It resumes only after macOS reports a real unlocked
console session; `loginwindow` and screen-saver shells are rejected again at the final write boundary.

## Give your agent read-only memory

The installed binary can serve MCP over stdio:

```bash
"/Applications/ZBS Eye.app/Contents/MacOS/ZBS Eye" --mcp-read-only
```

Use that command in Codex, Claude Code, Claude Desktop, or another MCP client. Read-only mode exposes Timeline,
search, calls, bookmarks, source health, and paginated transcript evidence. Frame-image access and the global
capture toggle require the separate `--mcp-full` mode. For localhost integrations, inspect `GET /health`,
then use the authenticated REST surface described by the app's **MCP & AI Tools** settings.

## Build and review

```bash
xcodegen generate
xcodebuild -project ZBSEye.xcodeproj -scheme ZBSEye -configuration Debug build
```

The codebase is Swift 6 with strict concurrency, SwiftUI, ScreenCaptureKit, Vision, GRDB/SQLite, sqlite-vec,
whisper.cpp, FluidAudio, FlyingFox, and the Swift MCP SDK. Start with [AGENTS.md](./AGENTS.md) for architecture,
data-safety invariants, and review risks; use [BUILD.md](./BUILD.md) for the complete build path.

Privacy and data-loss review matter more here than feature count. Capture has one writer, every live
data-root path is resolved through `StorageLocation`, live SQLite is never copied directly, and the HTTP
surface is localhost-only with authentication. iCloud snapshots and user exports are intentional
out-of-root exceptions.

## License

[MIT](./LICENSE) © 2026 zbs-gg.
