---
name: explainer-video
description: Make a narrated explainer video with a real story. The script goes through writer and reviewer rounds before anything is rendered. Narration uses the voice the user set up in Bicycle — its local PocketTTS voice or Bicycle Cloud, whichever they picked. Use whenever someone asks for an explainer video, a narrated walkthrough, a "video explaining X", a concept or architecture video, a video version of a doc, PR, incident or course chapter, or says "make a video about…" — even when they don't say "explainer". Prefer this over plain video skills when the video has to teach something.
---

# Explainer video

An explainer video teaches one idea in a few minutes. Most bad ones fail at the
script, not the visuals: they list facts instead of telling a story. So this
skill spends its effort on the script. A writer drafts it, a mechanical linter
checks it, and a fresh reviewer critiques it, over several rounds. Only then is
it narrated in the user's Bicycle voice and animated.

It builds on these skills:

- `explaining-technical-concepts`: picks discovery order or contract first, and
  the depth tier.
- `hyperframes` and `faceless-explainer`: the visuals and the render.

If those skills are not installed in this agent, use their ideas from
`references/narrative.md` and render with any HTML-to-video route available.
The script loop and the voice step don't depend on them.

`<skill-dir>` below is the folder this SKILL.md is in. Read the references
when the step says to. Don't load them all up front.

## Work directory

Videos live in a `videos/` folder at the root of the folder you are working
in. The root is `git rev-parse --show-toplevel` when that folder is a git
repo, and the current folder otherwise. Make one folder per video,
`<root>/videos/<slug>/`. Everything for that video goes in it: brief, facts,
script versions, reviews, audio, render, and the final
`<root>/videos/<slug>/<slug>.mp4`. Then any step can be rerun alone.

## The narrator

Bicycle ships a small command, `CanvasVoiceNarrator`, that picks the voice,
narrates the scenes and lints the script. Use the first of these that exists:

1. `$CANVAS_VIDEO_NARRATOR`, when it is set;
2. `/Applications/Bicycle.app/Contents/MacOS/CanvasVoiceNarrator`;
3. `~/Applications/Bicycle.app/Contents/MacOS/CanvasVoiceNarrator`.

`<narrator>` below means that path. When none exists, Bicycle is not
installed. Then use macOS `say` for the voice (Step 4) and do the lint checks
by reading the script (`references/script-loop.md`, "Lint checks"). The
voice and lint steps need nothing else installed.

## Customer first, one layer at a time

Owner's ruling (2026-12-06). Explain as you would to Jeff Bezos: start with
the customer, then dive deep one step at a time. Every video follows this
order:

1. **One issue.** One video covers one problem. A second problem is a second
   video, or one closing line at most.
2. **What the person did and saw**, as a short story in their own words. No
   internal terms.
3. **The system, shown before it is named.** Each term the story needs (for
   example a board, a lookup, a cancel, a turn) appears as a picture of what
   it does, and only then gets its name. No term is used before this.
4. **What was wrong**, from the person's side.
5. **Why**, one layer deeper per scene, each step caused by the one before,
   down to the code.
6. **The fix**: first the idea in plain words, then where it lives in the
   code.
7. **What to do next**, in one line.

The narration follows ASD-STE100 simplified technical English: active voice,
simple tenses, one idea per sentence, 20 words or fewer, one term per
concept, each term defined once, no em-dashes, no code names (code names go
on screen only).

## Run in parallel

Only the script loop is a chain (writer, then reviewer). Run everything else
side by side, in one message with several subagent calls:

| While this runs | Run this beside it |
|---|---|
| Brief (Step 1) | Facts (Step 2): one subagent per source (code, logs, docs, web) |
| Script loop (Step 3) | A design subagent builds the shared visual kit: palette from the colour key, characters, the product screen, the diagram boxes, the scene skeleton and its build script |
| Writer drafts | Optional: two or three hook options from separate writers (`references/script-loop.md`, "Generating options") |
| Voice (Step 4) | The narrator renders the scenes at the same time (see Step 4) |
| Visuals (Step 5) | One subagent per scene, or per two or three short scenes, each writing only its own scene file on the shared kit, after `timings.json` exists |
| Check (Step 6) | One subagent per group of scenes takes and reads its frames; you read every frame file it names |

Give every parallel subagent the same files and its own output paths, so no
two write the same file. Join their results in order when all have
finished.

## Step 1. Brief

Write `brief.md` with:

- **Topic and thesis**: the one sentence the viewer should leave with.
- **Audience**: who they are and what they already know. "Engineers new to
  this codebase" is enough. "Everyone" is not.
- **Why they watch**: to understand, or to decide or act. This picks discovery
  order or contract first (`explaining-technical-concepts`, step 1).
- **Order**: the customer-first order above, with the issue and the terms
  the viewer must learn before the "why".
- **Length**: 60 to 90 seconds by default. At 150 words per minute, that is
  about 150 to 225 words. Go longer only when asked or when the system must
  be explained first (about 2.5 minutes, 350 to 400 words).
- **Structure**: one of A to D from `references/narrative.md`. Choose by the
  topic's shape:
  - Something to discover → question chain.
  - Using a system → slow-motion moment.
  - A history or an incident → story spine.
  - A decision → contract first.

Ask the user only what you can't infer: usually the audience and the length,
in one message. If they said "just make it", choose and state your choices.

## Step 2. Facts

Collect `facts.md`: every fact, number and example the script may use, each with
its source. Use the user's material, the codebase, logs or web research. Prefer
a real example over a made-up one: a real trace, a real log line, a real number
from a hand run.

The script may use only these facts. That rule is what keeps a polished script
from also being a wrong one.

## Step 3. Script loop

Read `references/script-loop.md` and `references/narrative.md`, then run the
loop:

1. **Writer subagent** drafts `script.v1.json` and runs
   `<narrator> lint --script <file>` until no blocking check fails.
2. **Reviewer subagent**, a new one each round, scores the script on the
   10-point rubric. It writes `review.vN.json` with must-fix and should-fix
   notes.
3. **Writer** revises against the notes. Repeat.

Run at least 2 rounds and at most 4. Stop on approval: every criterion scores
4 or more and there are no must-fix notes. Log each round in `loop-log.md`.

The reviewer reads as a viewer who has never seen the system. It flags every
term used before it is shown, and every "why" step that skips a layer. In
the last round it gives each remaining fix as an exact edit (old line → new
line), so the edits can be applied without another writer round.

Use separate subagents for the writer and the reviewer. The reviewer gets only
the files, not the writer's reasoning, so it reads what the viewer will hear.
If subagents are not available, play both roles in sequence. Before you
review, reread the script cold from the file.

Then show the user the approved script before you narrate. Give the narration
lines, one scene per line, with the score table. Narration and render are the
slow, costly part, and a script change after that means redoing both. If the
user said not to check in, go ahead.

## Step 4. Voice

```bash
<narrator> detect
```

It prints which voice route will be used, as JSON:

| route | When | What speaks |
|---|---|---|
| `bicycle-local` | The user chose PocketTTS in Bicycle and its model is downloaded | PocketTTS, on this Mac, through Bicycle's own narrator |
| `bicycle-cloud` | Every other case with Bicycle installed: cloud chosen, Apple voice chosen, nothing chosen, or Pocket chosen but not downloaded. Needs a valid Bicycle sign-in. | Bicycle Cloud, with the user's cloud voice (`maya` when they never picked one) |
| `blocked` | Cloud is the route but there is no valid sign-in | Nothing. Tell the user why. Ask them to open Bicycle (it refreshes the sign-in) or sign in to Bicycle Cloud, then rerun |
| `say` | Bicycle not installed (no narrator found) | macOS `say`, see below |

The rule is: local only when the user chose Pocket, Bicycle Cloud otherwise.
When cloud is blocked, don't switch to another voice on your own. The voice
is a product choice, so ask first.

Reading the cloud token from the Keychain may show a macOS prompt the first
time. That is expected. The narrator never refreshes the token, because a
refresh outside the app would sign Bicycle out.

```bash
<narrator> scenes --script <workdir>/script.json --out <workdir>/audio
```

Bicycle Cloud narrates up to four scenes at the same time; the local voices
narrate one at a time. The output is in scene order either way.

It exits 2 and prints the `blocked` route when cloud has no sign-in.
`--engine pocket` or `--engine saral` forces an engine, only when the user
asks for it. It writes:

- `audio/scene-NN.wav`, one file per scene;
- `audio/narration.wav`, all scenes joined with each scene's `pause_after`;
- `audio/timings.json`, with each scene's start, duration and word timings.

Without Bicycle, narrate each scene with `say`, convert it, and measure it:

```bash
say -o audio/work/scene-01.aiff -f audio/work/scene-01.txt   # add -v <voice> to pick one
afconvert -f WAVE -d LEI16@48000 -c 1 audio/work/scene-01.aiff audio/scene-01.wav
afinfo audio/scene-01.wav | grep duration
```

Write `audio/timings.json` yourself in the same shape: each scene's `start`
is the sum of the earlier scenes' durations and pauses, and `words` is
empty. Skip `narration.wav` and give the render the scene files at their
start times.

Listen to one scene before you continue: `afplay <workdir>/audio/scene-01.wav`.
Check for mispronounced terms. If a term is wrong, respell it in the narration
the way it is said ("Postgres" → "post-gress"), then narrate again.

## Step 5. Visuals and render

Hand off to the `hyperframes` skill. For the visual design (typography,
diagrams, data views when there is no footage), use `faceless-explainer`.
Build the scenes in parallel ("Run in parallel"): the design subagent's
shared kit first, then one subagent per scene. Give each one:

- `script.json`: each scene's `visual`, `on_screen_text` and `key_message`;
- `audio/timings.json`: the scene start times and durations. They are the
  clock. Each scene lasts exactly as long as its audio plus `pause_after`.
- `audio/narration.wav` as the soundtrack.

Visual rules that come from the script:

- Start with people and the product: the person at the Mac, their words in
  speech bubbles, the screen they saw. No architecture boxes before the "why".
- Show each term as a picture of what it does before the narration names it.
- The architecture diagram appears in the "why" scenes, one box at a time,
  each box when the narration first reaches it.
- Show the bad data moving: the words, request or file travel on screen from
  where they came from to where they did harm.
- A visual starts when its line starts. Use the word timings to land a reveal
  on the word that names it.
- Show one new thing at a time.
- Give a concept the same colour every time it appears.
- Don't put the narration on screen as paragraphs. Short labels and numbers
  are enough.

Open the composition in the HyperFrames live preview
(`npx hyperframes preview --background --open` in the project folder) and
give the user its URL. Don't render an mp4 until the user asks for one: a
change after a render means rendering again. When they ask, render to
`<workdir>/<slug>.mp4`.

The render step may itself call ffmpeg (hyperframes does). If ffmpeg is not
installed, tell the user what is missing and how to get it
(`brew install ffmpeg`). Don't fail silently or skip the render.

## Step 6. Check what a viewer sees

Before you call it done, do all of these:

- Look at three frames per scene: grab them with the preview or render
  tool's own snapshot command and look at them. Read the frame files
  yourself; don't trust a subagent's report that it did.
- Check that the audio and the visuals line up at the scene boundaries.
- Check that the runtime matches `timings.json`.

Then report:

- the preview URL, or the file path after a render;
- the runtime;
- the voice route used;
- the final rubric scores;
- anything you could not verify.

## Narrator commands

- `<narrator> detect`: picks the user's Bicycle voice.
- `<narrator> scenes --script <script.json> --out <dir>`: narrates each scene
  and writes the scene files, `narration.wav` and `timings.json`.
- `<narrator> lint --script <script.json> [--wpm N]`: runtime estimate,
  sentence length and variation, Narrative Index, banned connectives and
  filler words, numbers written as spoken, a visual and a key message on
  every scene. Exits 1 when a blocking check fails.
