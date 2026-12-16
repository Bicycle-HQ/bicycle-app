---
name: code-change
description: Review or explain a pull request, diff, commit or branch. The island is centred on the diff, with findings on the code they apply to.
version: 1
triggers: The person asks to review, explain or check a pull request, a diff, a commit or a branch.
subjects: [pull-request, diff]
components:
  - Part
  - Prose
  - Term
  - Flow
  - FlowNode
  - FlowEdge
  - FlowGroup
  - Loop
  - Frame
  - Variants
  - World
  - Diff
  - Timeline
  - TimelineSpan
  - TimelineEvent
  - Chart
  - ChartSeries
  - ChartMark
  - ListBlock
  - TaggedItem
  - Callout
  - Evidence
  - Accordion
  - AccordionItem
media:
  video: offer
  loop: true
research:
  - why
  - blast-radius
---

# Code change

This skill explains one code change so that the person can explain it back in their own words.
The person must be able to say what the system did before, what the change does, and what can break.

## The order: answer first

The reviewer already has a question: can I merge this, and what do I check? So the answer comes first, then its support (a pyramid). The owner fixed this order on 2026-11-06 and froze the pack on 2026-11-11; it stays:

1. What changes for the software's user, in one line: the gist (`spoken_gist`, `goal`), then the user scene (`user_experience`).
2. Why: the old problem (`background.fails_at`, `background.failure`, `why`), and why a simpler fix would not work, when a source says so.
3. How: the old flow and the new flow, walked (`background.walk`, `before_after.after_walk`).
4. What could break, naming the real callers and paths the change reaches (`findings`, `blast_radius`).
5. How to test: what was checked and what to run (`verified`, `not_verified`).

Name a line by its number on the island (`L40`). File paths and line ranges are shown on the island, never read aloud.

When the change alters an algorithm (the order of a sort, a matching rule, a retry rule), the old rule and the new rule run on the same small input, such as the numbers 5 2 4 6 1 3 or three short file names. Bicycle may draw that run on the whiteboard and walk it there, each step showing the move. Then the island keeps its own sections, and `#before-after` points back at the run on the whiteboard.
On a whiteboard turn, `#before-after` is one `Prose` that points at the run on the whiteboard. `example.md` tells the example writer how to run the two rules there.

## An agent's work against its brief

When the change's text starts with "This change is an agent's work against a brief", the change is an agent run's result. The text names the brief, its slices, and said versus built by part, from git. The run's card already draws the said-versus-built picture: do not draw it again.

1. `goal` is the brief's goal, not the agent's own account.
2. Write a finding for each planned part that did not change, and for each changed file that was not planned. Say whether the brief needed it.
3. The agent's report is its claim. Git and the diff are the evidence.

## Research method

Do these steps in this order. Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing. Define a term the first time you use it.

1. Find the change. Get the pull request, the commit range or the branch diff. Record the base commit and the head commit.
2. Collect the context before you read the diff.
   1. Read the pull request title and body.
   2. Find the linked ticket. Read its description and its comments.
   3. For each commit, find its Entire checkpoint. Read the prompt and the decisions in the checkpoint.
   4. Find related issues and earlier pull requests that touch the same code.
   5. Record each source in `sources`, with what it says. Record a search that found nothing as well.
   6. When the change is an agent's work, find the plan or the brief it was built from: the work run's brief, a plan file or the agent's message. When you find one, write `plan_vs_built`: the parts the plan names, the parts the diff shows, each part's `change`, and the largest gap.
3. Find the background. Use the `why` method. Learn what the system did before the change, and why it did that.
   1. Write `eli5`: two or three short sentences for a newcomer. Say what the system does and what went wrong, as an intuition. Use no file, type or function names.
   2. Write `user_experience`: who uses the software and meets the change, what that person saw and felt before the change, and what the person sees now. Use the person's words, not code names. Write it first: it builds the problem before any internals.
   3. Always write `background.figure`: the system before the change, as nodes and edges. Build it from the files, types and functions that the diff changes or calls, and the calls or data between them. Draw only parts that a source or the code states, and only parts that existed before the change. A file, type or function that the change adds goes only in the new flow.
   4. Always write `background.walk`: the hops of the old flow, in order, three frames or more. Use only steps that existed before the change. Each frame lights the part or the edge of one hop, and its `caption` says that hop in one or two sentences. Write each caption in the second person, spoken to the person who uses the software as "you": first what you do, hear or meet. Never write "the person" or "the user" in a caption. Then name the part that acts in plain words, such as "the voice", "the speaker", "the board" or "the agent". Do not put a class, type, file or function name in a caption: those names stay only as node labels on the diagram. Good: "You switch to board B. The voice does not learn that the board changed." Bad: "VoiceModel sends the line to the speaker." Bad: "Report Delivery sends the answer to Voice Model." The captions of `before_after.after_walk` follow the same rule. Use only node ids of `background.figure`, and write an edge as `"from>to"`.
   5. Mark the step where the old flow fails. Write `background.fails_at`: the number of that frame, from 1. Write `background.failure`: what goes wrong there, in 12 words or fewer. The walk must show the failure, not only data that moves.
4. Find the cause. Write `why`: why the old flow failed at that step, in one or two sentences. Name the evidence: the description, a comment or an old hunk. When a source says why a simpler fix would not work (the description, a review comment, a commit message, a reverted attempt), add it in one sentence. Never invent one.
5. Name the one goal. Write one sentence in `goal`. Say what the change does for a person or for the system, not what the code is called.
6. Find one concrete case. Pick one real input that the change affects, for example one request, one file or one user action. Write what happened to it before and what happens to it now in `before_after`. Always write `after_figure` and `after_walk`: the new flow, hop by hop, with the step that now works. The first caption of `after_walk` turns the listener to the new flow: in your own words, it says that this is how it works now, with the change, and then gives the first hop. Write `before_after.solution`: what changed and why that fixes the problem.
   When the change moves work between services, threads or a queue, also write `before_after.sequence`: the new call order, with the same ids as `after_figure`. The island draws it as a `Sequence` in place of the after figure.
   When the change adds or alters a branch (a new check, an early return, a changed condition, a retry), give the nodes of `background.figure` and `after_figure` their `shape`, and give each edge out of a decision its answer in `carries`. The island draws both figures as flowcharts.
   When the change is about security (a check on input from outside, a permission, a secret), add `groups` to both figures: the parts that each party controls. Walk one untrusted input to the dangerous call, and say at each hop whether a check runs.
7. Order the changes by cause.
   1. Split the diff into changes. One change is one hunk. Give its `hunk_ref` as `<file>#<n>`, where n is the place of the hunk in that file, from 1. Do not copy the hunk text into the plan: Bicycle adds it from the diff.
   2. Put first the change that other changes need. A change comes after each change in its `causes` list.
   3. Do not order by file path, by directory or by size.
   4. Write one `why` line for each change. Say why this hunk must exist: the problem it removes, or the need of another change it meets. Do not restate the edit. Good: "Without this check, a finished task on a board the person left speaks over the board on screen." Bad: "This adds a check for the board ID."
8. Find the risks. Use the `blast-radius` method on the full change.
   1. Write each risk as a finding on the change that it applies to.
   2. Give each finding a file, a line inside that change's hunk, a severity, an evidence rung, a concrete failure and a fix.
   3. When the method finds nothing, return an empty `findings` list and say in `verified` what you checked.
   4. Write `blast_radius.quick`: the areas that the change affects, from its own files, the changed symbols and the change map. Write `blast_radius.unchecked`: what only a check across the whole repository can answer. When you ran that check, answer each question in `quick` or in `findings`, and leave in `unchecked` only what you could not check.
9. Write `spoken_gist`: the view from 10,000 feet, in one or two sentences: what the change is for. Do not tell what the person saw before and sees now: `user_experience` tells that, and the voice says it right after the gist. Then one clause that says the deeper check is done or still running.
10. Record the proof. Write each fact that you proved in `verified`. Write each fact that you did not prove in `not_verified`.
    When a source gives measured numbers for the change (a timing, a benchmark, a perf number), write `measured`: a timeline when the numbers are times of parts on one clock, a chart when they are one number across an input that varies. Copy each number exactly, and name its source. Never estimate a number.
11. Return the plan as one JSON object that matches `contract.json`.

## Limits

1. Do not count files, targets or dependencies, unless a number is the goal.
2. For a small change, keep the plan small. A one-line fix has one change, a short walk, and few or no findings.
3. Do not invent a fact. When a source is not available, write that in `not_verified`.
