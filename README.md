<p align="center">
  <img src="assets/banner.png" alt="CallNotes — Calls become notes. Automatically." width="100%">
</p>

<p align="center">
  <b>🇬🇧 English</b>&nbsp;&nbsp;·&nbsp;&nbsp;<a href="README.de.md">🇩🇪 Deutsch</a>
</p>

<h1 align="center">CallNotes</h1>

<p align="center">
  You take a call on your Mac — CallNotes records <b>both sides as separate tracks</b>,
  transcribes locally with Whisper, separates speakers, and drops a finished,
  AI-summarized note wherever you want it. Fully automatic, from the menu bar.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.2%2B-black?logo=apple" alt="macOS 14.2+">
  <img src="https://img.shields.io/badge/transcription-on--device-6D5CFF" alt="on-device">
  <img src="https://img.shields.io/badge/license-PolyForm%20Noncommercial-BF5AF2" alt="License">
  <a href="https://github.com/michaelczesun/callnotes-windows"><img src="https://img.shields.io/badge/Windows%20version-experimental-2ea44f" alt="Windows version"></a>
</p>

<p align="center">
  <sub>🪟 On Windows? There's an experimental sibling: <a href="https://github.com/michaelczesun/callnotes-windows"><b>callnotes-windows</b></a></sub>
</p>

---

## Why this exists

Every call-recording tool either needs a virtual audio driver (BlackHole/Loopback),
a visible meeting bot, or a cloud subscription. CallNotes needs none of that:

- **Core Audio process taps** (macOS 14.2+) capture the system audio of *just the
  call app* — your caller lands on its own track, background music doesn't.
- Your microphone is recorded in parallel — **two separate tracks means perfect
  speaker attribution for 1:1 calls, no AI guessing needed.**
- For conference calls, local **speaker diarization** (sherpa-onnx) splits the remote
  mix into "Speaker 1..N" — you match names via short audio snippets and a dropdown.
- Transcription runs **on-device** — whisper.cpp (Metal) or **NVIDIA Parakeet TDT v3**
  (the fastest option, 25 EU languages, no repetition loops) — or via Groq API if you
  prefer cloud speed. Your choice, one toggle.
- **Bring your own AI** for summaries: Claude Code (default), any OpenAI-compatible
  API (OpenAI, Groq, OpenRouter), fully local via **Ollama** — or none at all.

## What you get after hanging up

A finished Markdown note, ~1 minute later:

- **Summary, discussed points, commitments & to-dos, open questions** (Claude, optional — pick the sections you want, including a follow-up email draft)
- **Dialog transcript with speakers** ("Me: … / Caller: …"), timestamps included
- **Stereo audio archive** (left = you, right = them)
- Delivered to your **notes folder** (Obsidian-friendly), plus optionally **Apple Notes,
  Nextcloud, Notion**, an **external drive mirror**, and an **ntfy push**

## How it works

<p align="center">
  <img src="assets/how-it-works.png" alt="How CallNotes works — from call detection to markdown note" width="640">
</p>

## The menu bar app

Everything lives in the menu bar (phone icon):

- **Asks before it keeps anything**: once both sides are talking, a popup asks whether to
  record. The beginning is already included; with *No*, or if it never sounds like a call
  (voice message, test, forgotten tab), nothing is kept
- **Live view during a call** — two animated level tracks (you + caller), call timer,
  and fields for participant names while you still remember them
- **Processing status** after hangup (transcribing → speaker detection → AI summary)
- **Speaker assignment** for conferences: play a voice snippet per detected speaker,
  pick the name from a dropdown (Claude pre-suggests names it heard in the call)
- **Recent calls**, storage locations (incl. external drive), API keys, integrations
- **First-run setup wizard**, a built-in **help section**, and an ⓘ explainer next to
  every setting — you never have to guess what a field does
- **Live mic monitor** — the panel shows in real time which app is currently
  using your microphone, even one that's *not* in your call list (e.g. a browser).
  One click on **"Always record this app"** adds it, so browser calls get captured
  from then on.
- **English & German UI** — follows your system language automatically

<p align="center">
  <img src="assets/screenshots.png" alt="CallNotes menu bar app — live level tracks, speaker matching, settings" width="100%">
</p>

## Install

**1. Dependencies** (Homebrew + Xcode Command Line Tools):

```bash
brew install whisper-cpp ffmpeg
```

**2. Clone & install:**

```bash
git clone https://github.com/michaelczesun/callnotes && cd callnotes
./install.sh
```

This builds **CallNotes.app into /Applications** (the settings & status app —
find it in your Applications folder or as the phone icon in the menu bar) and
the invisible recording helper **calltap.app into ~/Applications** (don't move
it — the recording permissions are tied to it). It also sets up the speaker
models (~35 MB), creates `~/.config/callnotes/config.json` and starts both
background services.

**3. Whisper model** (once, ~550 MB — on 8 GB machines `ggml-small.bin` is fine too):

```bash
mkdir -p ~/models && curl -L -o ~/models/ggml-large-v3-turbo-q5_0.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin
```

**4. Permissions — do this once.** Click the phone icon in the menu bar; the
setup wizard opens on first run (later: Settings → *Restart initial setup*). In
the **Permissions** step, click **"Request & check permissions now"** — the two
macOS dialogs appear (Microphone + System Audio Recording for "calltap"), allow
both, and the button confirms with a green check. Note: calltap only shows up in
System Settings' permission lists *after* this first request — that's macOS
behavior, not a missing entry.

**5. Test call** (>20 s) — about a minute after hanging up, the note appears in
your notes folder. Curious? `tail -f ~/CallNotes/log/process.log`.

**Updating later:** `cd callnotes && git pull && ./install.sh` — settings and
notes stay untouched.

## Uninstall

```bash
./uninstall.sh          # removes daemons + apps; keeps notes, config & models
./uninstall.sh --purge  # also removes working data, config, venv and models
```

Your notes folder is never touched.

## Supported call apps

FaceTime, iPhone calls via Continuity, WhatsApp, Zoom, Teams, Signal, Telegram,
Discord — anything that uses the microphone. The allowlist lives in the config;
find any app's bundle ID with `calltap procs --watch` during a call (unknown apps
are also logged automatically).

## Configuration

Everything is in `~/.config/callnotes/config.json` — or just use the menu bar
settings. Highlights:

Open **Settings → Recording apps** in the menu-bar app to turn entries on or off.
Switches save automatically; the recorder applies changes within a few seconds
while idle, or after the current recording finishes. Disabled entries stay visible
across app restarts. The common-app catalogue does not enable new apps automatically.
Use **Always record this app** in the microphone monitor to add a new app.
A trailing `*` matches related processes; another enabled pattern can still match
an app whose individual entry is off. Other settings still use **Save & restart**.

Run the recording-list regression tests with `bash tests/run-recording-apps.sh`
(Xcode Command Line Tools required; tests use temporary configurations, no recording).

The selected interface language also controls progress messages, default speaker
labels, error explanations, and notification text. It is independent of the
transcription/note language (`language`). Existing German processing state and
speaker labels are translated for display; stored speaker identifiers, notes,
participant names, and paths remain intact.

Run localization checks with `bash tests/run-localization.sh`; notification tests
capture output locally and do not send notifications.

| Key | What it does |
|---|---|
| `apps` | bundle IDs that trigger recording |
| `disabledApps` | disabled patterns retained by the settings UI; not a denylist |
| `tapScope` | `app` = record only the call app family (default), `global` = all system audio |
| `transcriber` / `groqApiKey` | `local` (whisper.cpp), `parakeet` (fastest, `./install.sh --with-parakeet`) or `groq` (cloud) |
| `summarizer` (+ `summarizerUrl/Model/ApiKey`) | `claude` (Claude Code CLI), `openai` (any OpenAI-compatible API incl. Ollama/Groq/OpenRouter) or `off`. The Claude login expires about once a month; to avoid that, run `claude setup-token` and put `CLAUDE_CODE_OAUTH_TOKEN=<token>` into `~/.config/callnotes/secrets.env` (`chmod 600`) |
| `noteSections` | which sections Claude writes: summary, discussed, todos, follow-up email |
| `destinations` | extra delivery: Apple Notes, Nextcloud (WebDAV), Notion |
| `notesDir` / `audioDir` / `mirrorDir` | where notes, audio and the external-drive mirror go |
| `diarize` / `diarizeThreshold` | multi-speaker detection on/off; similarity threshold, default `0.4` (higher = splits into more speakers) |
| `speakerSelf` / `context` | your name in transcripts + one line of context for better summaries |

## CLI

```bash
calltap procs [--watch]     # which app is using the mic right now?
calltap record --out DIR    # manual two-track recording (Ctrl-C stops)
bash process-call.sh DIR    # (re)process a recording
bash callnotes-sync.sh      # mirror notes + audio to the external drive
```

## Troubleshooting

- **The permission button shows green but calltap is missing from the
  "Screen & System Audio Recording" list:** that's fine — on newer macOS
  versions tap-based apps may appear under **"System Audio Recording Only"**
  instead, or not be listed at all despite being granted. The source of truth is
  the daemon log: `grep "Self-Test" ~/Library/Logs/CallNotes/callwatch.log` — "Systemaudio-Tap ok"
  means recording works.
- **The system-audio dialog never appears (mic dialog works) — and other
  tap-based tools fail on your Mac too:** that's a machine-level issue, not this
  app. Most common on **company-managed Macs**: an MDM/PPPC profile can block
  screen/system-audio capture prompts system-wide (check System Settings →
  General → Device Management, or `profiles list` in Terminal). On unmanaged
  Macs, a stuck permission database can be reset with
  `tccutil reset ScreenCapture at.dasgeht.calltap`, then request again via the
  wizard button. The daemon log names the exact error code:
  `grep "Tap verweigert" ~/Library/Logs/CallNotes/callwatch.log`.
- **macOS asks for every permission again after each update:** run
  `./stable-signing.sh` once, then `bash build.sh`. It creates a self-made
  certificate in its own keychain (`~/.config/callnotes/signing`), so macOS keeps
  recognising the app. You are asked one last time, then updates stay quiet.
- **System track is silent (-91 dB):** the tap API returns *silence, not an error*,
  when the System Audio Recording permission is missing. Check System Settings →
  Privacy & Security → Screen & System Audio Recording → calltap.
- **No permission dialog ever appeared:** calltap must run as an app bundle via
  launchd (a bare CLI binary has no prompt identity). `./install.sh` handles this.
- **Recording never starts:** `tail -f ~/Library/Logs/CallNotes/callwatch.log` — if it logs
  *"Mikro aktiv bei nicht gelisteter App"*, add that bundle ID to `apps`.
- **Caller audio missing in Electron apps** (WhatsApp/Discord/Teams): audio often
  plays in a helper process; `tapScope: "app"` covers the whole app family. If it
  still misses, set `"global"`.
- **Switched audio output mid-call** (connected AirPods): the running capture can
  go silent — switch before the call, or accept the gap.
- Failed jobs land in `~/CallNotes/failed/` with raw audio; reprocess with
  `bash process-call.sh <dir>`.

## Feedback & questions

- 🐛 **Something broke?** Open an [issue](https://github.com/michaelczesun/callnotes/issues) — please include your macOS version and what the panel or `~/CallNotes/log/` showed.
- 💬 **Questions, ideas, or "it just worked"?** Head to [Discussions](https://github.com/michaelczesun/callnotes/discussions) — that's the place to comment and swap tips.
- 📋 **What changed each version?** See the [changelog](CHANGELOG.md) or the [Releases page](https://github.com/michaelczesun/callnotes/releases).

## FAQ

<details>
<summary><b>Does it work with browser calls (Google Meet, Teams web)?</b></summary>
<br>

Yes. Meet/Teams-web/Whereby run inside your browser, so out of the box they're
not in the call list. When a browser call is active, the panel's <b>live mic
monitor</b> shows it (“Chrome is using your microphone”) with an
<b>Always record this app</b> button — one click and browser calls are captured
from then on. Caveat: it then taps the whole browser's audio, so if you have
music playing in another tab it can bleed into the recording — mute other tabs
during calls.
</details>

<details>
<summary><b>Does it run on Windows or Linux?</b></summary>
<br>

This repo is macOS-only (14.2+) by design — the driverless two-track capture is built
on Core Audio <i>process taps</i>. But there is an <b>experimental Windows sibling</b>
built on WASAPI process-loopback capture with the same pipeline and config format:
<b><a href="https://github.com/michaelczesun/callnotes-windows">callnotes-windows</a></b> —
CI-compiled, looking for testers. Linux (PipeWire per-app streams) would work the same
way — open an issue if you'd use one, PRs welcome.
</details>

<details>
<summary><b>Why no App Store / signed binary?</b></summary>
<br>

It's a <code>git clone && ./install.sh</code> tool for now. Everything builds locally
in seconds; nothing is downloaded except the Whisper and diarization models.
</details>

<details>
<summary><b>I opened Teams/WhatsApp and nothing happened?</b></summary>
<br>

That's expected: the popup comes once <b>both sides have been heard</b>, usually within
the first minute, not when you merely open the app. The beginning is in the recording
anyway. Waiting alone in a meeting? It asks when someone joins. Also: CallNotes is a
<b>menu bar app</b> (phone icon, top right) — since 1.2.1, double-clicking it in
Finder opens the panel as a window, and the panel tells you whether the recorder
service is running (green dot).
</details>

<details>
<summary><b>Intel or Apple Silicon?</b></summary>
<br>

Both. The requirement is <b>macOS 14.2+</b>, not the chip — Core Audio process
taps exist on Intel Macs too. On Intel, Whisper transcribes without Metal
acceleration (slower); consider the <code>ggml-small</code> model or the Groq
transcriber there.
</details>

<details>
<summary><b>Which call apps are supported?</b></summary>
<br>

Anything that uses the microphone: FaceTime, iPhone calls via Continuity, WhatsApp,
Zoom, Teams, Signal, Telegram, Discord — see <i>Supported call apps</i> above for
adding your own.
</details>

## Privacy & legal

Everything runs locally by default (Whisper on-device); only the summary — if
enabled — goes to the Claude API, and transcription goes to Groq only if you opt in.
**Tell people you're recording.** Laws differ by country (e.g., secretly *sharing*
recordings is criminal in Austria, secretly *making* them is criminal in Germany).
You are responsible for lawful use.

## License

[PolyForm Noncommercial 1.0.0](LICENSE) — free for personal and noncommercial use.
**Selling this software or using it commercially is not permitted.**

---

<p align="center"><sub><a href="README.de.md">🇩🇪 Diese Seite auf Deutsch</a></sub></p>
