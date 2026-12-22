# Changelog

All notable changes to CallNotes (macOS). Newest first.
Format follows [Keep a Changelog](https://keepachangelog.com); full notes per
version are on the [Releases page](https://github.com/michaelczesun/callnotes/releases).

## 1.8.2 — 2026-12-22
### Added
- **Updates no longer reset the macOS permissions** once you have run `./stable-signing.sh`.
  It creates a self-made certificate in its own keychain (`~/.config/callnotes/signing`, stays
  on your Mac, login keychain untouched, nothing is marked as trusted). Without it every build
  is a different program to macOS.
- When the signature is new, the recorder asks for microphone, system audio and folder access
  together at start instead of spread over the first call.
### Fixed
- `build.sh` no longer swaps the recorder while a call is being recorded or processed, and
  restarts the services right after. Swapping it underneath made macOS ask for every
  permission again, and processing waited until somebody clicked (38 min in one case).
- Apple Notes gets 5 min instead of 60 s to take in a long note, and the log names the
  actual error instead of guessing at a missing permission.

## 1.8.1 — 2026-12-22
### Fixed
- **Summaries no longer stop when the Claude login expires** (about once a month). If a
  long-lived token from `claude setup-token` is stored as `CLAUDE_CODE_OAUTH_TOKEN=...` in
  `~/.config/callnotes/secrets.env`, it is used first, then the normal login, then the
  fallback API. The token is only handed to the Claude process and never logged.

## 1.8.0 — 2026-12-22
Fewer popups, no torn or shifted recordings. Every rule was measured on 68 real recordings
(40 calls, 28 other microphone uses) before it was built.
### Changed
- **Asks only when it sounds like a call.** An open microphone used to be enough for the
  popup. Now the recorder listens along silently and asks once both sides have been heard:
  all 40 calls recognised, 5 instead of 28 unnecessary popups (voice messages, dictation,
  forgotten tabs). The beginning is always included. If it never sounds like a call,
  nothing is kept.
- **Test browsers are ignored**: headless or scripted browsers (Puppeteer, Playwright,
  fake microphone) and browsers started by an AI coding session never trigger anything.
- The popup no longer grabs the keyboard (Enter or Esc meant for another app used to
  answer it) and goes away by itself after 30 s, when you hang up, or once you said yes.
### Fixed
- **Transcripts in the right order.** Some apps (Discord) stop their audio output during
  pauses; those gaps were squeezed together, 100 s in one 34-min call, so answers showed up
  before the questions. Both tracks now follow the clock.
- **One call stays one recording.** Muting or reconnecting for up to 40 s no longer splits
  it (7-32 s in real calls), and a pause may last 5 min instead of 60 s. What runs on after
  hanging up is cut off again.
- With two apps holding the microphone, the one with the actual call is recorded. A
  declined or forgotten tab no longer blocks a real call.
- After a reboot in the middle of a call or of processing, it continues by itself.
- **The API fallback for summaries works again.** It had always failed: `/chat/completions`
  was appended twice. Long calls are summarised in parts when the API has a size limit, and
  the log names the actual reason of a failure.
- The raw recording is only deleted once the note is written and the audio archive is
  complete. The archive no longer ends with the shorter track.
- Two processing runs can no longer block each other or run twice.
- A remark by the AI above the heading no longer becomes the note's title.
- The date in the note's title comes from the call, not from the AI (one title read "??.??").
- "Discard" moves failed recordings to the Trash instead of deleting them.
- `install.sh` keeps the service logs in `~/Library/Logs/CallNotes`; with `~/CallNotes` on
  an external disk launchd refused to start the services.
### Tests
- `bash tests/run-call-detection.sh`: call detection, the recorder loop with simulated apps,
  processing and the API fallback (no recording, no push, no network).

## 1.7.0 — 2026-12-18
### Added
- **Asks before recording.** When a call starts, the popup asks "Call detected — record
  it?" with **Yes** and **No**. *No* throws the recording away right away; *Yes* (or
  just closing the popup) keeps it, and processing runs by itself after you hang up.
  Names of participants are asked only after *Yes*, and stay optional.
### Fixed
- **No more empty notes.** A recording in which not a single word was recognised on
  either track (e.g. a browser tab holding the microphone) no longer creates a note,
  an Apple Notes entry or a push. The audio still goes to the archive.
- **Menu bar app no longer lags.** It re-published its processing state every 2 s
  even when nothing changed, which rebuilt the whole panel including every pending
  speaker assignment, and it started `launchctl` every 10 s. Idle CPU went from
  10-15 % spikes every few seconds to ~0 %, memory from ~47 MB to ~20 MB.
### Changed
- Processing after a call runs at background priority (`taskpolicy -b` + `nice 10`
  instead of QoS utility), so CPU and disk stay free for whatever you are doing.
- If macOS reports critical memory pressure, processing waits until there is room
  again (up to 20 min) instead of loading the ~1 GB speech model on top.

## 1.6.0 — 2026-12-18
### Fixed
- **No more endless recordings of an open but silent microphone.** A browser tab that
  kept the microphone open all night was recorded as a "call" in 4-hour pieces until
  the disk was full (about 2 GB per hour). The recorder now listens to both tracks:
  if nothing is audible for `silenceStopSeconds` (default 60 s, below
  `silenceThresholdDb`, default -50 dBFS), it stops. A recording that never had any
  sound is thrown away instead of landing in `failed/`; one that had sound is
  processed as usual.
- While the same app keeps the microphone open after such a stop, the recorder waits
  in standby (a short rolling buffer, no popup, no file kept). As soon as there is
  sound again it turns into a normal recording, including the seconds before.
- Stopping the recorder (`launchctl bootout`, restart from the menu bar) no longer
  starts processing of a recording without any sound.

## 1.5.1 — 2026-10-11
### Fixed
- Installs created from the old example config carried `"diarizeThreshold": 0.6`, the
  default of the previous speaker detection, which means something different now and
  made the new detection less reliable. `0.6` is now treated like "not set" (→ `0.4`);
  other values you chose are kept. `config.example.json` ships `0.4`.

## 1.5.0 — 2026-10-11
Big reliability and resource overhaul, measured on real call recordings (11-138 min).
### Fixed
- **Parakeet no longer crashes on long calls.** The whole recording was fed into the
  model at once; memory grew with call length until macOS killed it (`Killed: 9`)
  after 10-25 minutes of full load, then Whisper took over anyway. Every call longer
  than ~10 min was affected. Parakeet now decodes speech in chunks of up to 20 s
  found by a voice-activity detector (silero VAD) and skips silence: a 33-min call
  takes ~2-3 min per track at ~1 GB peak memory, on 2 CPU cores.
- **Speaker detection no longer invents speakers.** New engine: one voice
  fingerprint per speech segment, grouped by similarity. 1:1 calls that reported
  3-6 (once 173) speakers now report 1; a real 5-person team call reports 5. Runs in
  8 s to 2.5 min instead of 5-27 min, at ~0.25 GB. Calibrated so the caller's own
  mic track always comes out as one speaker. `diarizeThreshold` is now a similarity
  threshold (default `0.4`, higher = more speakers).
- Notes say "via Discord" / "via Chrome" instead of "via renderer" / "via helper".
- **Menu bar app comes back by itself** if macOS refuses its first launch right after
  an update ("Code Signature Invalid", a timing race right after signing; the 1.4.0
  change only made it rarer). It is now restarted when it gets killed; quitting it
  yourself still quits it. Run `./install.sh` once to pick up the new launch agent.
- An honest log message when Parakeet fails (killed for memory / model missing /
  other) instead of always "model missing?".
### Changed
- Processing runs at background priority (`taskpolicy -c utility`), so the Mac
  stays responsive while a call is transcribed.
- `install.sh` downloads the 0.6 MB silero VAD model; the pyannote segmentation
  model is no longer needed.
### Measured, not added
- Noise filters (FFT, NLM, loudness normalisation) made recognition **worse** on
  real call noise (8-12 % word errors vs 2-7 % without), so there is none. What
  read like "noise" in notes was Whisper inventing sentences in silence; Parakeet
  does not (0 vs 753 repetition loops on the same 33-min track).

## 1.4.0 — 2026-10-11
First outside contributions — thank you **[@joaomotap](https://github.com/joaomotap)** (João Mota)!
### Added
- **Recording-app switches** in Settings → Recording apps
  ([#1](https://github.com/michaelczesun/callnotes/pull/1), @joaomotap): turn any app on or
  off without editing JSON. Switches save instantly; the recorder picks up the new list
  within seconds while idle and never changes it mid-recording. Disabled entries stay
  visible (`disabledApps`), and the config is now written atomically with private
  permissions.
### Fixed
- **Interface language is fully independent of the transcription language**
  ([#2](https://github.com/michaelczesun/callnotes/pull/2), @joaomotap): progress,
  default speaker labels, error explanations and push notifications follow the selected
  interface language, even when calls are transcribed in German. Notes, transcripts and
  participant names stay untouched.
- Completion pushes show the note's own title again (what the call was about) as the
  first line.
- **Menu bar app no longer disappears after an update.** `build.sh` overwrote the app
  binaries in place; macOS then killed the first launch with "Code Signature Invalid"
  (the recorder recovered on its own, the menu bar app stayed gone until the next
  login). Binaries are now replaced as new files.
### Tests
- First regression suites: `bash tests/run-recording-apps.sh` and
  `bash tests/run-localization.sh` (97 checks, temporary configs, no recording, no pushes).

## 1.3.4 — 2026-09-20
### Fixed
- **Speaker diarization no longer invents dozens of speakers.** On a 1:1 call the
  diarizer could report many voices (echo/noise/artifacts on the tapped track split
  into tiny bogus clusters — 97 in one real case). Speakers are now weighted by total
  talk time; only real participants count. Verified: a real call's caller track that
  reported 97 now correctly reports 2 (and a true 1:1 collapses to 1).
### Changed
- Michael's transcriber default switched to **Parakeet** (no Whisper repetition loops).

## 1.3.3 — 2026-08-06
### Fixed
- **The summary no longer silently disappears.** If the primary Claude Code CLI
  summarizer fails (most often its login/OAuth expired), CallNotes now names the
  reason, **falls back to a configured API** (e.g. Groq) so a summary is still
  produced, and sends an ntfy alert — instead of quietly writing a summary-less note.

## 1.3.2 — 2026-07-07
### Fixed (from an adversarial code audit)
- **Data loss:** `./uninstall.sh --purge` deleted your notes and audio — the default
  notes folder `~/CallNotes/notes` is a subfolder of the `~/CallNotes` it wiped,
  while the script promised your notes were safe. Now removes only transient data
  (rec/log/failed/state); notes and audio are kept.
- UI/worker could deadlock when a subprocess printed >64 KB (pipe not drained before
  waiting) — e.g. an rsync error flood on a bad mirror volume.
- Speaker labels could corrupt with 10+ speakers when only some were named
  ("Sprecher 1" matched inside "Sprecher 10") — word-boundary matching now.
- `install.sh` could treat a half-downloaded model as complete — it now checks the
  download's exit code and removes partials.
- Recordings were silently never processed if `~/CallNotes/log` was missing.
- Data race on the "always record this app" config write.

## 1.3.1 — 2026-07-07
### Fixed
- `install.sh` now **downloads the Whisper model automatically** — the tool recorded
  fine but processing failed silently without it.
- Failed recordings now show **why** in the panel (e.g. "Whisper model missing").

## 1.3.0 — 2026-07-06
### Added
- **Live mic monitor** — the panel shows which app is currently using your microphone.
- **Browser-call capture** (Google Meet, Teams web) via a one-click "Always record
  this app"; the recorder follows the app's base bundle so the caller track isn't
  silent for browser/Electron apps.

## 1.2.5 — 2026-07-04
### Changed
- Wizard/troubleshooting clarity: the green check is the source of truth (the System
  Settings permission list varies by macOS version); MDM/managed-Mac and `tccutil`
  troubleshooting; step-by-step install section.

## 1.2.4 — 2026-07-04
### Fixed
- Permission request now fires through the launchd daemon so macOS attributes it to
  `calltap` (it now shows up in the permission list); `install.sh` removes a stale
  pre-1.2.x `~/Applications/CallNotes.app`.

## 1.2.3 — 2026-07-04
### Added
- Setup wizard **"Request & check permissions now"** button; Intel vs Apple Silicon FAQ.

## 1.2.2 — 2026-07-04
### Added
- `./uninstall.sh` for a clean removal.
### Fixed
- The double-click window could collapse to just its header.

## 1.2.1 — 2026-07-04
### Fixed (first community-tester feedback)
- Double-clicking the app opens the panel as a window (it's a menu bar app).
- The panel explains itself when idle (recording/popup start on an *active* call).
- Setup wizard is forced to the front; classic Teams added to the example apps.

## 1.2.0 — 2026-07-03
### Added
- **Parakeet TDT v3** as a third transcription engine (local, fastest, 25 EU languages).
- Collapsible FAQ; link to the Windows sibling.

## 1.1.1 — 2026-07-03
### Added
- In-app language picker (System / Deutsch / English).

## 1.1.0 — 2026-07-03
### Added
- Full **German + English** UI, notes and assets; hand-drawn banner and how-it-works
  diagram.

## 1.0.0 — 2026-07-03
### Added
- Initial release: driverless two-track call recording (Core Audio process taps),
  on-device Whisper transcription, local speaker diarization, your-choice-of-AI
  summary, and a menu bar app.
