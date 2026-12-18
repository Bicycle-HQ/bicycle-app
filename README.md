<!-- Canvas is a voice-first macOS workspace that turns spoken requests into interactive board reports. -->
# Canvas — macOS (skateboard stage)

[![Discord](https://img.shields.io/badge/Discord-join%20the%20community-5865F2?logo=discord&logoColor=white)](https://discord.gg/YtxuUpXxA)

Questions, bugs or ideas? Join us on [Discord](https://discord.gg/YtxuUpXxA).

A SwiftUI app that does exactly three things:

1. **Lists** the Claude Code sessions running on this machine.
2. **Sends** a typed brief *into* one of them — a real user turn in the live
   terminal, not a fork.
3. **Knows** when that session finished working.

The three-item description above records the initial skateboard stage; Canvas
has since added voice, models, and a board.
The attribution list (Help → Acknowledgements) and the microphone usage string in
`Info.plist` are the only forward-looking pieces, and they are there because
licence plumbing is cheapest to install before anything depends on it.

## Decision models

Canvas supports a fast System One decision model to decide when a question needs
a background agent. It can use Saral Cloud's model (`jev-latest`) or a model at
your own compatible endpoint; if that decision service fails, the voice model
makes the decision.

## Running Canvas

### What you need

| Need | Why | How to get it |
|---|---|---|
| A Mac with Apple Silicon, macOS 15 or later | The speech models run on the Neural Engine. 8 GB of RAM is enough (an M1 with 8 GB runs it), but close other heavy apps while building. | n/a |
| Xcode 16 or later (Swift 6) | Builds the app. Install the command line tools too: `xcode-select --install`. | Mac App Store |
| About 5 GB of free disk | A release build used 3.6 GB on 2026-10-24: 2.7 GB of build products in `.build` and a 443 MB `Canvas.app`. | n/a |
| Homebrew and `cmake` | `cmake` builds the echo-cancellation library the app links against. | Install Homebrew from https://brew.sh, then `brew install cmake` |
| Git, with submodules | The echo canceller is the `third_party/LocalVQE` submodule. | `git clone --recurse-submodules <repo>`, or `git submodule update --init --recursive` in a clone made without it |
| An internet connection on first launch | The speech models download on first launch, and Canvas talks to Saral's hosted gateway. | n/a |
| At least one agent CLI, logged in | Background work runs through a coding agent on your machine. Claude Code is the main one. | Install Claude Code, run `claude` once and sign in. Optional extras: Codex (`codex`), OpenCode, Pi. |

You do not need Node. The three web islands (Excalidraw, OpenUI, document) are
already built and checked in under `Sources/CanvasMac/Resources/`. Node and npm
and `make island-bundle`, `make openui-bundle` or `make document-bundle`
are only for changing the code in `islands/`.

### Build

```sh
git clone --recurse-submodules https://github.com/marmikcfc/geui.git
cd geui

# Downloads every bundled model, builds the echo canceller, compiles the app
# and wraps it in Canvas.app (use `debug` for a faster build).
./scripts/bundle.sh release
open Canvas.app
```

You download nothing by hand. `bundle.sh` does these steps before it compiles:

1. `scripts/fetch-assets.sh` downloads every file listed in
   `scripts/bundled-assets.txt`, each pinned to a commit or release and checked
   against its SHA-256: the Smart Turn end-of-turn model (8.3 MB), the Granite
   embedding model and the ColBERT reranker with their tokenizers, and the
   `px0` binary. Files already present with the right checksum are kept.
   `scripts/fetch-assets.sh --check` lists missing or wrong files without
   downloading.
2. If the LocalVQE library or its two models (about 8 MB) are missing,
   `bundle.sh` runs `scripts/build-localvqe.sh`, which builds the library with
   `cmake` and downloads the models from Hugging Face. This step fails first if
   the submodules were not fetched.
3. It downloads `entire-graph`, the code-graph tool, from its GitHub release.

`bundle.sh` stops before compiling if the Smart Turn model is missing, because
the app would build and Talk would then fail. A plain `swift build` followed by
`.build/debug/CanvasMac` also works, but it produces a bare executable, not an
`.app`, and it fetches none of the models.

`scripts/package-dmg.sh [debug|release]` runs `bundle.sh` and then wraps
`Canvas.app` in `dist/Canvas-<version>-<config>.dmg` (`--no-build` packages the
existing app, `--app PATH` another one). It first checks that the app carries
every bundled asset (the models, `px0`, the LocalVQE dylib) and refuses to
create the dmg if any is missing. The dmg is not notarized and the app is only
ad-hoc signed, so it is for testing on this Mac, not for giving to others.

The first build downloads the Swift packages (FluidAudio, ONNX Runtime, GRDB,
swift-transformers, swift-chatgpt-auth). A first release build on an 8 GB
Apple Silicon Mac took 23 minutes on 2026-10-24, 17 of them compiling, and
that Mac already had the Swift packages in its cache. A `debug` build is
faster. Later builds are incremental.

The build prints about 20 Swift warnings and a SwiftPM warning about an
unhandled `happy-path.jsonl` test fixture. Neither stops the build. After the
echo canceller is built, `git status` shows `third_party/LocalVQE` as modified
because its build output sits inside the submodule. That is expected.

### First launch

- **Wait about two minutes.** The first launch compiles the speech models for the
  Neural Engine (107 to 158 seconds measured). Talk cannot hear you until that
  finishes. Later launches reuse the compiled models.
- **Allow the microphone** when macOS asks. That is the only permission voice
  needs.
- **Optional permissions**, asked for when first used: Notifications (task and
  permission alerts), Accessibility (the global Option-key hotkey) and Screen
  Recording (Record demo). All are under Settings, then Permissions.
- **Sign in to your agent** in Settings, then Accounts, or run `claude` once in a
  terminal. Canvas lists the Claude Code sessions on the machine and can send a
  brief into one.

### API keys

You do not need any API key to run Canvas with its default setup.

| Key | Needed? | What it is for | Where it goes |
|---|---|---|---|
| none | Default | Voice, the decision model and fast mode go through Saral's hosted gateway (`https://geui.getsaral.ai`). The app sends no key to it. | n/a |
| Claude login | Yes, for agent work | Background agents run on your own Claude account, through the `claude` CLI. | `claude` sign-in, or Settings, then Accounts |
| `CLAUDE_CODE_OAUTH_TOKEN` | Optional | A Claude subscription token for Canvas's own Claude calls. Create one with `claude setup-token`. | `.env` |
| `ANTHROPIC_API_KEY` | Optional | The same calls, billed to an API key instead of a subscription. | `.env` |
| `OPENAI_API_KEY` | Optional | Lets the OpenAI-backed routes run. | `.env` |
| ChatGPT sign-in | Optional | The same OpenAI route through a ChatGPT account, no key. | Settings, then Accounts. Stored in the macOS Keychain. |
| Your own endpoint | Optional | Point the decision model, voice or authoring at an OpenAI-compatible endpoint. | Settings. The key is stored by the app. |

Canvas reads `.env` files in this order: `.env` in the folder you launch from,
then the process environment, then `~/.canvas-mac/.env`, which applies to every
board. Put keys you want everywhere in `~/.canvas-mac/.env`:

```sh
mkdir -p ~/.canvas-mac && cat >> ~/.canvas-mac/.env <<'EOF'
CLAUDE_CODE_OAUTH_TOKEN=...
OPENAI_API_KEY=...
EOF
```

The app reads no other provider key. If a developer's `.env` also holds keys for
RunPod, Cerebras, Inception, OpenRouter, Porkbun, Grafana, Moss or Orthogonal,
those are for the Saral backend and its deployment, not for the app.

### Pointing the app at your own Bicycle backend (developers)

Set `SARAL_BASE_URL` (in the environment or the `.env` of the folder you launch
from) to use a Bicycle backend running on your machine, for example a
local URL. Without it the app uses the hosted gateway.
`CANVAS_TRACE=1` turns on the trace log.

### Debug mode and tracing

A debug build (`./scripts/bundle.sh debug`) starts with debug mode on: the
voice pipeline debug information and Copy board ID. Release builds keep
whatever the user chose.

For the audio-path and voice-pipeline traces, launch with the trace flag. It is
read from the environment, so start the app from a terminal, or with
`open --env` after quitting every running instance (`open` cannot add
variables to an app that is already running):

```sh
pkill -9 -f 'Canvas.app/Contents/MacOS'
CANVAS_TRACE=1 Canvas.app/Contents/MacOS/CanvasMac
# or: open --env CANVAS_TRACE=1 Canvas.app
```

| Variable | Effect |
|---|---|
| `CANVAS_TRACE=1` | Prints the voice pipeline and audio-path traces to the terminal |
| `CANVAS_TRACE_FRAMES=1` | Also traces every frame (very verbose) |

### Notes on the build

`swift build` produces a bare Mach-O executable rather than an `.app` bundle, so
two things are handled explicitly:

- **Info.plist** is embedded into the binary's `__TEXT,__info_plist` section via
  linker flags in `Package.swift`. That is what carries
  `NSMicrophoneUsageDescription` and the bundle identifier without a wrapper.
  Verify with `otool -s __TEXT __info_plist .build/debug/CanvasMac`.
- **Activation policy** is set to `.regular` in `AppDelegate`, otherwise the
  window never takes focus when launched from a terminal.

---

## The two mechanisms worth writing down

Both of these were expensive to discover. Read this section before changing
anything in `Sources/CanvasMac/Services/`.

### 1. Session discovery

```sh
claude agents --json
```

Use the Homebrew binary at `/opt/homebrew/bin/claude`. **Do not** use the
`~/.superset/bin/claude` wrapper — it does not speak this subcommand.
`SessionDiscovery.candidateBinaries` reflects this deliberately.

The command returns a JSON array whose elements have **two different shapes**:

```jsonc
// interactive — has `pid` and `status`
{"pid": 8226, "cwd": "/Users/you/proj", "kind": "interactive",
 "startedAt": 1787029094075, "sessionId": "31336eb8-…", "name": "skills-ad",
 "status": "busy"}

// background — has `id` and `state` instead
{"id": "074f978a", "cwd": "…", "kind": "background",
 "startedAt": 1779604415872, "sessionId": "074f978a-…", "name": "…",
 "state": "blocked"}
```

`AgentSession` decodes both leniently: every field is optional, and an unknown
third shape must not take the whole list down. `startedAt` is **milliseconds**
since the epoch.

**Only entries with a `pid` are dispatchable.** Background sessions have no
message socket. The UI lists them, greyed out, so their absence isn't mistaken
for a bug.

The app re-runs this every 3 seconds.

### 2. Dispatch — the Unix domain socket

Every interactive session listens on:

```
/tmp/cc-socks/<pid>.sock
```

The protocol is **newline-delimited JSON**. One line is one event. To inject a
user turn:

```
{"type":"user","message":{"role":"user","content":"your brief here"}}\n
```

Then close the connection. That's the whole protocol for this purpose. The turn
appears in the *running* terminal — no fork, no restart, no reattach.

`Dispatcher.swift` does this with plain POSIX `socket(AF_UNIX, SOCK_STREAM)` /
`connect` / `write` / `shutdown(SHUT_WR)`. Roughly thirty lines, no framework in
the way. The fiddly part is `sockaddr_un.sun_path`, which Swift imports as a
104-element `CChar` tuple; it is filled via `withMemoryRebound`.

**Auth is not required on macOS.** Verified explicitly: a message sent with no
auth line arrived. If a future build does require it, the shape is a
`{"type":"auth","token":"…"}` line sent **first**, with the token from
`CLAUDE_CODE_MESSAGING_TOKEN`. Deliberately not implemented — dead code around
credentials rots badly.

**Do not use `claude --resume <id> -p`.** It was tried and disproven: it forks a
disk-only branch that the live terminal never sees.

### 3. Completion — the `Stop` hook

> **`prompt_id` is required.** Canvas matches a Stop event to the brief that
> caused it by comparing the payload's `prompt_id` against the `promptId`
> Claude Code stamps on the transcript's user record. Matching on session id
> alone marked a brief finished whenever a turn already in flight ended, and
> matching on the brief's text was no better — a session records an injected
> turn as soon as it receives it, so an older turn finishing afterwards claimed
> it. A build that does not send `prompt_id` cannot support completion
> detection; Canvas says so in the activity log rather than leaving spinners.


Claude Code fires a `Stop` hook when an agent finishes its turn. Canvas installs
one that writes each payload to a temp file and publishes it by atomic rename
into a spool directory:

```
~/.canvas-mac/events/<id>.event
```

One file per event, drained and deleted by `StopEventWatcher` on a half-second
poll. This replaced appending to a shared `.jsonl`, which had three defects that
no amount of careful appending fixes: a reader polling mid-append sees a
truncated line; two sessions finishing at once interleave their bytes into
unparsable JSON; and size-based rotation can move an event somewhere the reader
never looks. Separate files, published atomically, make all three impossible.

The payload Claude Code supplies on stdin includes:

```jsonc
{"session_id": "c9d4c7f0-…", "transcript_path": "…", "cwd": "…",
 "prompt_id": "8097713a-…", "hook_event_name": "Stop",
 "stop_hook_active": false, "last_assistant_message": "…"}
```

`session_id` here is the same value as `sessionId` from `claude agents --json`,
which is what makes the correlation work.

#### Editing `~/.claude/settings.json` — read this before touching it

That file is the user's real configuration: permissions, `enabledPlugins`,
model, marketplaces, and *other people's hooks*. Several tools already register
`Stop` hooks in it.

`StopHookInstaller` therefore:

- **reads, merges, writes back.** It never templates the file out.
- **appends** one group to `hooks.Stop`, matching the shape already used there:
  `{"hooks": [{"type": "command", "command": "\"…/stop-hook.sh\""}]}`.
- **backs up first**, to `~/.canvas-mac/settings.backup.<ISO8601>.json`, on every
  write.
- **refuses** rather than guesses if `hooks` isn't an object or `hooks.Stop`
  isn't an array.
- is **idempotent** — it recognises its own entry by the `.canvas-mac/stop-hook.sh`
  marker and does nothing (no backup, no write) if already present.
- **uninstalls** only its own entry.

The installed hook script always `exit 0`s and swallows its own errors, so a
Canvas problem can never wedge a user's Claude session.

To remove it by hand: delete the group containing `.canvas-mac/stop-hook.sh`
from `hooks.Stop`, or use the app's uninstall path.

---

## Layout

```
Sources/CanvasMac/
  CanvasMacApp.swift              @main, windows, menu commands, activation policy
  AppModel.swift                  @MainActor @Observable — the entire app state
  Models/AgentSession.swift       lenient decoder for both JSON shapes
  Services/SessionDiscovery.swift runs `claude agents --json`
  Services/Dispatcher.swift       POSIX Unix-domain-socket write
  Services/StopHookInstaller.swift non-destructive settings.json merge
  Services/StopEventWatcher.swift drains the ~/.canvas-mac/events spool
  Views/ContentView.swift         session list, brief editor, activity log
  Views/AcknowledgementsView.swift attribution
Resources/Info.plist              embedded into the binary at link time
scripts/bundle.sh                 optional .app wrapper
```

## Acknowledgements

Listed in-app under Help → Acknowledgements. None of these are linked or invoked
yet; the voice stage will use them.

| Component | Author | Licence |
|---|---|---|
| Parakeet TDT-CTC 110M | NVIDIA | CC-BY-4.0 |
| Parakeet TDT 0.6B v3 | NVIDIA | CC-BY-4.0 |
| Parakeet realtime-EOU 120M | NVIDIA | CC-BY-4.0 |
| PocketTTS | Kyutai | CC-BY-4.0 |
| FluidAudio | FluidInference | Apache-2.0 |
