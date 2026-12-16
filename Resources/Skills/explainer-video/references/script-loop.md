# The script loop: writer, linter, reviewer

The script is where an explainer is won or lost. The visuals can only illustrate
a story that is already there. So the script goes through rounds:

1. The writer drafts.
2. The linter counts.
3. A reviewer with fresh context scores it.
4. The writer revises against the notes.

The reviewer must not see the writer's reasoning. A reviewer that knows what the
writer meant reads the intent instead of the page.

## Files

All inside the video's work directory:

```
brief.md          topic, audience, why they watch, length, structure, facts
facts.md          every fact the script may use, each with its source
script.v1.json    writer's first draft
review.v1.json    reviewer's scores and notes on v1
script.v2.json    revision ...
script.json       the approved version (copy of the last vN)
loop-log.md       one line per round: scores, what changed
```

## script.json schema

```json
{
  "title": "Why your request takes 340 ms",
  "structure": "question-chain",
  "audience": "backend engineers who have not tuned connection pools",
  "thesis": "Most of a slow request is setting up the connection, not running the query.",
  "target_seconds": 90,
  "wpm": 145,
  "scenes": [
    {
      "id": "hook",
      "beat": "but",
      "key_message": "The query is fast; the request is slow.",
      "narration": "Your query takes three milliseconds. Your request takes three hundred and forty.",
      "visual": "Two timers side by side; the second keeps running long after the first stops.",
      "on_screen_text": ["3 ms", "340 ms"],
      "pause_after": 0.8
    }
  ]
}
```

- `beat` is `and`, `but` or `therefore`. It is the join from the previous scene.
- `pause_after` is in seconds. Use 2 to 3 seconds after a question the viewer
  should think about.
- `visual` describes what the viewer sees. It is not narration.

## Writer brief (give this to the writer subagent)

```
You are writing the narration script for an explainer video.
Read: <workdir>/brief.md, <workdir>/facts.md,
      <skill-dir>/references/narrative.md,
      the explaining-technical-concepts skill, if installed
[round 2+] Also read the previous script <workdir>/script.v<N-1>.json and its
      review <workdir>/review.v<N-1>.json. Address every "must fix" note. For
      each "should fix" note, either address it or say in one line why not.
      Do not rewrite scenes the reviewer scored well; change what was flagged.

Write <workdir>/script.v<N>.json in the schema from script-loop.md.
Use only facts in facts.md. If the story needs a fact that is not there, write
it in "missing_facts" at the top level instead of inventing it.
Then run: <narrator> lint --script <workdir>/script.v<N>.json
(<narrator> is the path SKILL.md's "The narrator" section found; if there is
none, do the checks under "Lint checks" in script-loop.md by reading the
script) and fix every blocking failure before you finish.
Reply with: the thesis in one sentence, the scene list (id + key_message),
and the lint numbers.
```

## Reviewer brief (give this to a NEW reviewer subagent each round)

```
You are reviewing a narration script for an explainer video. You did not write it.
Read <workdir>/brief.md, <workdir>/facts.md and <workdir>/script.v<N>.json.
Lint output: <paste lint JSON>.

First, read the narration aloud in your head as one continuous track, without
the visual column. Write down in one sentence what a first-time viewer would
take away. If that sentence does not match the thesis, that is the most
important finding.

Read it as a viewer who has never seen the system. List every term used
before a scene shows what it does, and every "why" step that skips a layer
(SKILL.md, "Customer first, one layer at a time"). Each one is a must-fix.

Then score each criterion 1-5 with one line of evidence quoting the script.
Write <workdir>/review.v<N>.json:
{
  "takeaway": "...",
  "scores": {"hook": 4, ...},
  "must_fix": [{"scene": "id", "problem": "...", "suggestion": "..."}],
  "should_fix": [...],
  "keep": ["scene ids or lines that work and must survive revision"],
  "verdict": "approve" | "revise"
}
Approve only when every criterion scores 4 or more and must_fix is empty.
Be specific: quote the line, and say what the viewer would think at that moment.
Do not rewrite the script yourself. In the last round, give each remaining
fix as an exact edit, "old line" → "new line", so it can be applied directly.
```

## Lint checks

`<narrator> lint` runs these and prints JSON. Without Bicycle, do the same
checks by reading the script, and report them in the same shape.

Blocking:

- Runtime within 10% of `target_seconds`: words ÷ wpm × 60, plus every
  `pause_after` (0.4 when missing). wpm is the script's `wpm`, else 150.
- No sentence over 25 words.
- No agenda opener in the first scene: "in this video", "today we're going
  to", "we'll cover", "welcome back", "let's dive".
- None of: however, moreover, furthermore, additionally, in conclusion.
- No "it's not just X, it's Y" (or "not only … but").
- No digits or symbols (% $ & @ / = < > + #) in the narration; write them as
  spoken.
- Every scene has a `visual` and a `key_message`.

Signals, not blocking:

- Sentence length varies: standard deviation ÷ mean of 0.5 or more.
- No adjectival authority words: robust, seamless, powerful, scalable,
  cutting-edge, revolutionary, game-changing, leverage, unlock, delve.
- Narration does not describe the screen ("as you can see", "on screen",
  "here we see", "this diagram shows").
- Narrative Index: "but" count ÷ "and" count × 100; 20 or more is strong.

## Rubric

| # | Criterion | What a 5 looks like |
|---|---|---|
| 1 | **Hook** | A concrete question, stakes or surprising fact lands in the first 15 seconds, in the viewer's words, with no jargon and no agenda. |
| 2 | **Spine (ABT)** | The script and each act fit in one "and, but, therefore" sentence. Scene joins are "but" or "therefore", not "and then". |
| 3 | **Causal chain** | Each scene follows from the last; deleting any scene breaks the story. |
| 4 | **Misconception** | The intuitive wrong idea is stated fairly, then visibly broken before the right one is given. Score 3 if the topic honestly has none. |
| 5 | **Concrete first** | Every new term comes after a specific example with real numbers or objects. Every number is in facts.md. |
| 6 | **Clarity for this audience** | A viewer at the stated level follows every step. Jargon is defined when first used, or cut. |
| 7 | **One job per scene** | Each scene has one key message that serves the thesis. Nothing is decorative. |
| 8 | **Ear** | It sounds natural read aloud. Sentence lengths vary. Numbers and symbols are written as spoken. Runtime is within 10% of the target. |
| 9 | **Voice and picture** | Narration never describes the screen. Each line has a visual that shows something the words do not say. |
| 10 | **Landing** | The ending calls back to the hook and leaves one sentence the viewer could repeat a week later. Every loop that was opened is closed. |

## Stopping rule

- Run at least 2 rounds, even if v1 is approved. A first draft approved on sight
  usually means the reviewer was too easy. In round 2, ask a new reviewer to
  name the weakest scene, and fix it.
- Stop when the verdict is "approve", or after 4 rounds.
- If round 4 still fails, stop and show the user the last script with the
  open notes. Do not let the loop run on.
- If scores stop rising between two rounds, change the approach rather than
  polishing:
  - try a different hook type, or
  - try a different structure from narrative.md.
- Log every round in loop-log.md: `v2: hook 3→4, spine 3→5, ... changed: hook now opens on the 340 ms trace`.

## Generating options (optional, for the hook)

The hook carries the most weight. In round 1, the writer can draft three hooks of
different types and the reviewer picks one. Types:

- a surprising number,
- a question the viewer has asked themselves,
- a felt moment ("you press enter, and nothing happens"),
- the misconception stated as fact, then a "but".
