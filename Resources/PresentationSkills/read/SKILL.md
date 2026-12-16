---
name: read
description: Read one source with the person, such as a paper, an article or a long document. The opening is visual first: the island shows the source's figure (or one drawn in its terms) and walks one thing through it while the voice speaks, then one line of gist and the questions. Keshav's pass 1 is written in plain words, with each claim tied to where the source makes it, and each part shows when the person asks. Walks and proofs play on the whiteboard. Jobs that need search go to a background agent.
version: 2
triggers: The person pastes a PDF, a link or a document, or asks to understand, explain or summarise one source. "Help me understand this paper." "Explain this article." "What does this doc say?" "Summarise this." A follow-up on the source being read is Read too: "Go deeper." "Show me the code." "What does figure 2 show?" "How would I use this?"
subjects: [document]
components:
  - Part
  - Prose
  - Term
  - Callout
  - Flow
  - FlowNode
  - FlowEdge
  - FlowGroup
  - Loop
  - Frame
  - Variants
  - Sequence
  - SequenceMessage
  - Timeline
  - TimelineSpan
  - TimelineEvent
  - Chart
  - ChartSeries
  - ChartMark
  - ImageBlock
  - ListBlock
  - ListItem
  - TaggedItem
  - Table
  - Evidence
  - Accordion
  - AccordionItem
  - CodeBlock
  - Equation
media:
  video: none
  loop: true
research:
  - three-pass
  - teach
deeper: always
---

# Read

This skill reads one source with the person, the way S. Keshav's "How to Read a Paper" reads it.
The first test: after the gist, the person knows why the source exists and can say in their own words what it does. They do not have to learn it by heart: they held a situation in their head, felt what is hard in it, and saw a small example.
The second test: after the layers they ask for, the person can say what kind of source it is, the problem, how the source solves it, which claims the evidence supports, and what to ask next.
Facts come only from the source. Each claim names where the source makes it.

## Visual first, a small island

The opening is visual first (owner's ruling 9, 2026-11-22). The first island shows the source's own figure when Bicycle extracted one, else a figure drawn from the source in its own terms, and walks one thing through it in three to five frames while the voice speaks. Then one line of gist, then the questions. No paragraphs on the first island. Every other part of pass 1 is written in the plan, and goes on the island only when the person asks for it, or when a walk reaches it. A picture appears only while it is walked, never before.

Choose the place for each turn by how much the person must read and do:
- A passive summary goes on the island. Text goes on the island only when it is text-heavy: claims with their locations, lists, comparisons.
- A proof, a derivation, a step-by-step mechanism, and anything the person may mark up go on the whiteboard, as a walk.

The person who pastes a source often has no question yet. So the gist first gives them one, the way most papers open their introduction: a situation, what goes wrong in it, then the idea that answers it (Swales: the territory, the gap, how the source fills it). At each moment the person must know why they are hearing this.

0. The gist (`newcomer_gist`), before anything else:
   1. The scene (`newcomer_gist.scene`): one sentence that puts the person in a situation they have seen, where the source's problem shows up. Prefer the source's own motivating example (its introduction, its first figure). When it has none, use an everyday situation from the person's world. Never say that a named product uses the idea unless the source says so.
   2. The tension (`newcomer_gist.tension`): one sentence that says why the usual way falls short in that scene: it is too slow, it breaks, or the obvious guess is wrong. Take it from the source's introduction, and name its place in `newcomer_gist.location`. Never invent one.
   3. The idea (`newcomer_gist.plain`): one or two plain sentences that answer the tension, which a newcomer could repeat to a friend, with no term of the source left unexplained.
   4. A tiny concrete example of the central idea (`newcomer_gist.picture`): a before/after pair, a small table worked with small values, or a simple flow of parts. When the source has no figure of its method, the first island draws it and walks it (ruling 2: the example comes before any definition or math).
   5. Optional: a likeness, "it is like X, except Y", and where it breaks (`newcomer_gist.like`, `newcomer_gist.breaks`). Write it only when X maps part for part to the idea. It never takes the place of the scene: an invented world (a café, a library queue) that maps to nothing confuses more than it helps.
   Choose the shape of the example from the shape of the idea (a change, a rule or a comparison, parts that pass something along), never from its subject.
1. What kind of source it is (`category`).
2. The problem it solves, and why it matters (`problem`): the tension said precisely, with the usual way by name and the place the source says it.
3. How it solves it (`big_idea`), with a figure and a walk when the method has steps (`how_it_works`). The last frame names the key moment.
4. What it found (`claims`), each with its evidence and its location, the claim that answers the tension first. Then one sentence back to the scene (`back_to_scene`): what that finding means in the opening situation.
5. What it builds on (`builds_on`).
6. Its limits (`weak_spots`), including where the usual way still wins when the source says so.
7. Four to seven things the person might do next (`questions`): two or three short newcomer questions and two to four jobs for a background agent.

Parts 1 to 6 are layers of the same island, in this order. The deeper layers are pass 2 (`pass_2`), pass 3 (`pass_3`) and the shared code layer. Each goes onto the same island when the person asks.

## Walks on the whiteboard

A "how" question ("how does it work", "how do they align X", "walk me through it") is a walk on the whiteboard. Each step moves an item from its old place to its new place (ruling 5). A cursor over the island's text is not a walk.

A proof walk, on the whiteboard:
1. A tiny worked example with small numbers, before any theory (ruling 2).
2. The assumptions, one step each.
3. Each step of the proof: the equation of the step, the term that changes, and the example's numbers updated to match.
4. The conclusion, tied back to the example.

The voice says one step at a time. A question during the walk is answered on the same picture, then the walk goes on (ruling 6). The writer's rules are in `whiteboard-walk.md`.

## Jobs go to a background agent

A job needs search, outside papers or background research: a reading path, a reproduction checklist, results against the strongest baselines, a comparison with the strongest competing approach. When the person clicks a job or says it, Bicycle sends it to a background agent. The voice says one line, for example "I'm pulling the strongest baselines; they'll land here.", and the conversation goes on. The result lands on the same island.

## The picture goes where it can be drawn

Bicycle decides the place of the picture once per turn.
- A flow between parts, such as a request that passes from a client to a server, goes on the island. It goes in `#how-it-works`, when the person asks for that layer.
- A method that works on values goes on the whiteboard. Bicycle runs the method there on a tiny example, such as a 3×3 grid of pixels or the three tokens of a short sentence. Each step shows the move.

On the opening turn, the picture is on the first island, in `#gist`, and its walk plays there while the voice speaks; then the view moves to the questions. The first island stays `#gist` and `#questions`. It gets no `#how-it-works` section and no line that points at the whiteboard. A walk that the person asks for later goes on the whiteboard. `whiteboard-walk.md` gives the example writer its rules for both.

## Research method

Use the `three-pass` method to read the source. Use the `teach` method when you explain an idea the source builds on. Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing.

1. Do pass 1. Read the title, the abstract, the introduction, the headings, the conclusion and the references.
   1. Write `newcomer_gist` first: the scene, the tension, the idea and the small example, and a likeness only when one maps part for part. Read the introduction for the scene and the tension: most sources state both there. Say the idea in your own words; do not repeat the abstract. Name in `newcomer_gist.location` where the tension comes from, then the body sections the gist rests on.
   2. Write `source`, `category`, `problem` and `big_idea`.
   3. Write `spoken_gist`: three or four plain sentences: the scene and the tension, the idea, then the headline finding in the scene's terms. State as fact only what the source says.
   4. Write `builds_on`: the earlier work and the ideas the source needs, with where it cites them.
   5. Write the first `claims`, each with its location, the claim that answers the tension first. Prefer the body location (a section, a figure, a table) over the abstract. Write `back_to_scene`: that claim said in the opening scene's terms, with no new fact.
2. Do pass 2. Read the body with care, and each key figure and table.
   1. Write `how_it_works` when the method has steps: a figure and a walk. Use the source's own example or figure when it has one. Name its place in `how_it_works.location`.
      When the source's figures are given, as image files or as attached images, look at them to understand the method. Still draw your own figure for the walk: it does not have to match the source's figure. Name the source's figure in `how_it_works.location`, for example "§3, Fig. 2".
      When the material gives only the captions, you did not see the figures. Never say that a figure shows something beyond its caption, and never say that you looked at it.
      The source's figures help you read. Bicycle shows the method figure on the opening island and walks its parts, so use that figure's names for the parts of `how_it_works.figure`.
      When the method is an exchange between parties, also write `how_it_works.sequence`. When it branches on a check, give the nodes of `how_it_works.figure` their `shape`.
      When the source gives times of its parts on one clock (a latency breakdown, a timing table), write `trace`, with its location.
   2. Write each claim in `claims`, with its evidence and its location: a section, a figure, a table, a page or a short quote. Give each number its meaning: what was measured, against what, and on which data.
      When a claim cites a table or a figure of results, write `results`: the source's own numbers, copied exactly, with their location. Never fill a gap or round a number.
   3. Write `weak_spots`: the limits, the assumptions, and what the source did not test.
   4. Write `terms` and `pass_2`: the argument step by step, the key figures, and the main idea.
3. Write `questions`: four to seven items, from this source.
   1. Two or three newcomer questions (`kind` `question`): one idea each, plain words, 12 words or fewer. Never join two questions with "and". At most one names a section number. Good: "Why is a rotation enough?", "What breaks if the two views differ?", "Is this like CLIP?". Tie each to the layer that answers it: `pass-2`, `pass-3` or `code`.
   2. Two to four jobs (`kind` `job`, layer `agent`): actionable work with a clear output, which needs search or outside papers. Name this source's real competitor, baseline or result. Shapes: "Build a five-paper reading path around this work", "Turn this paper into a reproduction checklist", "Chart the main results against the strongest baselines", "Compare this with the strongest competing approach".
4. Do pass 3 last. Write `pass_3`: the argument rebuilt, each assumption challenged, what was not tested, and future work.
5. Record what you could not read or check in `not_verified`.
6. Return the plan as one JSON object that matches `contract.json`.

## Answer now, go deeper

A question about the source is answered now, from the source's own passages: the voice gets the passages that answer it, under their labels, and the island in view gets a section `ask-<n>` titled by the topic and its location (never the question). Nothing waits for the deep run.
`deeper: always` means that Bicycle always reads the whole source in the background, from the first turn, through the board's agent harness (`deep_runner: agent`).
The quick island reads the source's record (`quick_sources: source`): pass 1, the method sections, and every figure and table caption and equation. It writes the gist and the questions in seconds.
The deep read then does pass 2 and pass 3. It fills the same island, one field at a time, in a ```plan-field <name>``` block for each field. Write the first-pass fields first.
Write `claims` again each time you add a claim with its location.
The island shows each layer, `pass_2` and `pass_3` included, only when the person asks for it.

## Limits

1. Never state a claim without its location in the source.
2. Never use a term of the source before you define it.
3. Do not add facts from outside the source to `claims`. Outside knowledge goes only in `builds_on`, and only to explain an idea.
4. The scene, the example and the likeness in `newcomer_gist` are illustrations, not facts. They state no result of the source, and the example says when its values are made up. The tension is a fact of the source and has a location.
5. Names: a thing that has a real name keeps it (a real word, a real request, "client" and "server"). Use A, B, C, D, E only for abstract parts with no name, such as the nodes of a graph or the cells of an array.
6. A question about whether or how to use the idea is answered from the source: what it needs, what it gives, its limits, each with its location. The next layers are `apply` (how to use it here, reading the knowledge base and git on a repository board), `plan` (steps, each tied to the source's recipe), `check` (what to verify, and a skeptic's questions) and `build` (the plan handed to an agent, only on a yes).
