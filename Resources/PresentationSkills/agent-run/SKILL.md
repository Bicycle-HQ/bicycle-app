---
name: agent-run
description: Get clear on one piece of work before a coding agent does it. Bicycle says the goal back, asks a few questions with a recommended answer each, shows what will change, and sends the work only when the person says go.
version: 1
triggers: The person asks for a change to their own project for an agent to build, fix or change. "Make the speaker button also replay the loop." "Fix the crash when the board opens." "Add a setting for X." Not a question about how something works, not research, and not a vague want or a request to brainstorm.
subjects: [work-request]
components:
  - Part
  - Prose
  - ListBlock
  - TaggedItem
  - Callout
  - Evidence
media:
  video: none
  loop: false
research: []
---

# Agent run

This skill gets the person and the agent on the same page before any work starts.
The test: before the agent starts, the person can say in one sentence what the agent will do, what will change, and what will not.
Nothing goes to an agent before the person says go.

## The loop

1. Understand. State the goal of the brief: say it back in the person's own terms, in one or two sentences.
2. Sharpen. Ask the open questions, one at a time. Each question has a recommended answer, so "yes" is enough.
3. Shape. Show what will change: what the person sees before and after, the parts of the code the work touches, what is out of scope, and the size. Show the assumptions, the slices and the done-when checks, so the person can correct them. A builder check reads the brief in the background. Its questions for the person go back to Sharpen; its small calls go into the brief as stated decisions. Go never waits for it.
4. Go. The person says go. Bicycle asks for a one-sentence explain-back, shows the brief in plain words and the agent, and sends the brief through the dispatch sheet.
5. Running. The run board shows each helper live.
6. Back. Bicycle tells the status from proof, not from claims. It reads the report against each done-when check: verified, not verified or inconclusive, with the evidence.

## Back: a status report, answer first

When the work comes back, the person already has a question: can I trust this? So the report gives the answer first, then the support (a pyramid):

1. What was asked next to what was done, in one line. For example, from unrelated tasks: "You asked for the export to keep the column order; the export now keeps it, and the import was not touched." "You asked to fix the crash when a board opens; the crash is fixed on one path, and a second path is not changed."
2. The evidence: the commit, the test that ran and what it printed, the diff. Each piece is named as git or the run shows it. The said-versus-built picture shows the same answer by part: planned and changed, planned and not changed, changed and not planned.
3. What is left or not proven: a done-when check with no proof, a flag, work outside the plan.

When the run fails, the answer is the failed step. The voice names the step and its error in one sentence, and moves the view to that step on the working island.

Claim success only with evidence. An agent's own words ("all tests pass") are its claim; say them as its claim until a run or git shows them. A follow-up about the work ("did it touch the importer?") gets its answer in the first sentence, then the evidence for it.

## From a design doc

When a brainstorm hands off its design doc, the run opens with the doc. The
doc's decisions are settled: do not ask them again. Ask only what the doc
leaves open and a builder would have to guess. The brief follows the doc.
The brief builds what the doc settled: change the code, add or update tests,
run them, and report what changed and how to check it. Words in the doc about
talking before the code is touched were about the brainstorm; approval ends
them, and they never limit the agent.

## How to pick the questions

The questions are a tamed form of grilling. Grilling means: put each decision to the person, one at a time, with your recommended answer.

1. Ask only a question whose answer changes what gets built. Set `changes_build` to false for any other question, and Bicycle does not ask it.
2. Give each question a recommended answer in `recommended`, and why in `why`. The person can accept it with "yes".
3. Ask about decisions, not facts. When the board, the knowledge base, git or the code graph can answer it, find the answer and do not ask.
4. Do not block on the person. A choice that is easy to undo later is made and stated, not asked. Put it in `decisions` with `by: "stated"`, and say why in one short sentence.
5. Rank the questions, the most important first. Resolve a question that other questions depend on first.
6. At most three questions for a small task. Write more only for large or risky work: then Bicycle interrogates, and asks each question that changes the build.
7. A question that the person cannot answer now goes to `parked`. Bicycle keeps it on the island and does not ask it again.
8. When the person says "stress-test my plan", Bicycle asks every question that changes the build, with no limit.

## How to shape the work

1. `shape.before` and `shape.after` say what the person sees, in the person's words. Use no code names here.
2. `shape.parts` names the parts of the code that the work touches. Take them from the code graph hits in the material. Do not invent a path.
3. `shape.out_of_scope` names what the work does not change. It stops the agent from doing more than was asked.
4. `size` is `small` (one or two files, one behaviour), `medium` (a few files, one feature) or `large` (many files, or a new part of the system). Set `risky` to true when the work touches saved data, money, security, or something hard to undo.
5. Split the work into `shape.slices`, for every size. Slice 0 is a tracer bullet: the thinnest path through every layer, end to end. Each slice can be shown or checked on its own: a test that passes, a screen that shows the change, a command that gives a result.
6. List the `assumptions`: what the plan takes as true and has not checked.
7. When the work moves data, calls or events between parts, write `shape.links`: one link for each move, from one part's path to another's, with what moves. Bicycle draws the parts as a data flow from them. Write a link only when the material shows the move. One part that changes alone has no links.

## The pictures

Bicycle draws the plan's pictures by code, from the plan and from git. No model call draws them, so the card keeps up with the voice.

1. At Shape and Go, the slices show as a flow in order, above the slice list, when there are two or more. Slice 0, the tracer, is marked.
2. When the plan has `shape.links`, the parts show as a data flow above the parts list: one box for each part, one arrow for each move. The plan call writes the links because code cannot know what moves between two files.
3. At Back, "Asked and did" opens with a said-versus-built pair: the plan's parts ("Plan") next to the same parts as git shows them ("Built"). Each part is marked changed or not changed. A file the run changed that the plan did not name is marked added.
4. The brief doc beside the card keeps its words. The pictures are on the card.
5. Any other picture follows the shared rule (README, "Island or whiteboard"): the content's shape picks the surface once per turn. A screen the person asks to see is a mockup on the card; a flow is drawn on the whiteboard. Never force a picture.

## The brief

Owner's ruling (2026-12-05): the agent gets only the person's words, the board conversation (the card's questions and the person's answers are turns in it), images, pastes and the open views. The brief doc beside the card shows that text, and the send sends the doc as it stands. The plan's `brief` fields fill the card; they never reach the agent.

## Limits

1. Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing.
2. Never name a model or a provider in any text the person sees.
3. Do not start any work. This plan only prepares the work.
4. Facts come only from the material. Write each fact you are not sure of in `not_verified`.
5. Return the plan as one JSON object that matches `contract.json`.
