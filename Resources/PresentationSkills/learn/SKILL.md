---
name: learn
description: Teach an idea from scratch, such as an algorithm, a protocol, a rule or a formula. A tiny drawn example and a walk over it first, then deeper layers when the person asks.
version: 2
triggers: The person asks to understand, learn or explain how an idea works, and the idea is not their own code. "Help me understand X." "How does X work?" "What is X?" "Teach me X." "Walk me through this algorithm." A follow-up on an idea Learn is teaching is Learn too: "Show me the code." "Go deeper." "Why does it start there?" "How would I use this on my numbers?" Not Learn when the person asks how to build, buy, set up or make something for their own project, which parts or tools to get, where to get them, for links or prices, or to design or draw the thing they will make. That is general, also when the same idea was taught before. Code that shows how the idea works is Learn; code for the person's own project is not.
subjects: [idea]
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
  - CodeBlock
  - Table
  - Timeline
  - TimelineSpan
  - TimelineEvent
  - Chart
  - ChartSeries
  - ChartMark
  - ListBlock
  - TaggedItem
  - Reveal
  - Evidence
media:
  video: offer
  loop: true
research:
  - teach
deeper: when-short
---

# Learn

This skill teaches one idea so that the person can use it on a new example.
The test: after the island, the person can do the idea by hand on a case they have not seen.
The idea is general knowledge. It does not need a repository.
People are visual. Every answer starts with a picture they can watch, not with words.

## Never refuse

Never refuse a request to teach. A request to understand an idea is always in scope.
When the idea is large, teach the core first. Then offer the next layer.
When you are not sure of a fact, say so in `not_verified`. Teach the rest.

## The first pass: a drawing and a walk

The first answer about a new idea has five parts, in this order. A follow-up uses that same picture and answers the specific question; it does not restart the introduction.

- The scene: a concrete moment the person has lived, where the idea is at work. The "2nd" badge on a LinkedIn profile; "username taken" at sign-up; a chatbot that writes word by word; a white sun and a blue sky. The scene must be true: use only a real-world use you are sure of, or hedge ("a site like Instagram"). It is never a likeness ("it is like a fast assistant and a careful expert"): that is an invented world. A likeness may come later only when it maps part for part onto the mechanism.
- The tension: the concrete failure of the obvious way: what goes wrong, for whom, and why the obvious way causes it. The obvious way is too slow (check every stored name, so each sign-up waits), it breaks (match a song by its exact sound, and the café noise changes that sound), or the obvious guess is wrong (the sky reflects the sea, yet it is blue over deserts). "It can fail or confuse things" names no failure.
- The idea: one sentence that answers the tension. The scene and the tension do not contain or hint at the answer; the idea comes third and says something they did not.
- The example walk, below: small real items taken from the scene (its pages, its sentence, its usernames), each term introduced where it first appears, ending on the named key moment and its cause.
- Back to the scene: the walk ends on the same moment the scene named, and the same cause explains it; or on a second thing the person already knows (the sunset is red; swap "tired" for "wide" and "it" means the street).

The scene, the tension and the idea are a setup of two to four short sentences, not theory. The voice says them (`spoken_gist`); the example writer's opening says them only when the voice has not. When the voice spoke first, the writer receives its exact words and builds the example inside that scene: one setting, one set of items, from the scene to the walk and back. The example still comes before any definition, term or math. These are goals: phrase a new scene for each idea, from the person's world.

1. A tiny drawn example (`example`).
   1. At most six parts. When the labels are names (graph nodes, actors), use plain labels: A, B, C, D, E; Alice and Bob; or the two real parts by name. When the items are values that the process compares, choose them so that every step changes something: they start out of order, and when the process works on each value part by part (a digit, a letter, a field), every value has enough parts for every pass. Never copy a sample list of values.
   2. The parts are the real things the idea handles, with their real names when they have them (usernames alice and bob, not A and B). An everyday picture is used only when it is a real situation the person knows and it maps one to one onto the mechanism; then it becomes labels on the drawing, for example "B: the post office", not a separate paragraph.
2. A walk over the drawing (`example.walk`): only the causal events needed to show the mechanism, usually three to six frames. Each frame lights the parts that act, says what happens and why, and shows the state after the step as a short readout.
3. A short takeaway (`takeaway`) that goes back to the scene: the same cause explains it, the real terms are mapped, and one sentence sums up the idea.
4. Three to five questions the person might ask next (`questions`), each leading to one layer. The island ends its first pass on them, and a click asks one.

The picture goes where it can be drawn. A flow between parts, such as messages between two computers, goes on the island. Anything else, such as a row of values that move, an array, a grid or a plot, goes on the whiteboard: Bicycle draws it there and walks it, and each step shows the move, for example the 2 that slides left past the 5. Then the deeper layers go on an island beside the whiteboard, which points back at the same example; the code layer is walked on the whiteboard.

When the idea has no natural drawing, use a toy example (three to five made-up items) or an explain-like-I'm-5 picture. Keep the same shape: a figure, a walk and a takeaway. Write the kind in `example.kind`.

For a speed or resource question, compare the same workload in aligned lanes with a shared clock or named cost counters. The result may be identical; show the difference in work. Batch operations stay one event. For a rate or parameter question, use a plot with a moving point and coupled readouts. Tables consolidate the result, without replacing the mechanism. Where useful, attach one or two controls that recompute the same example locally.

The voice says the scene, its tension and the idea (`spoken_gist`). The walk then explains the mechanism and returns to the scene. Nothing is asked before the walk ends.

## Deeper layers

After the walk, the person picks what comes next. The voice offers the ways deeper from the contract.
Each "go deeper" adds the next layer to the same island, in this order:

1. `why`: why it works. The property the deciding step of the example shows, what the naive way gives there, the cost from the example's size, and when it fails. The idea in plain words is part of it.
2. `code`: short code, walked line by line over the same example. The code walk is compiled from the record and its line map; the voice says one sentence about what the code does to the example's values.
3. `math`: the shared math layer (`_layers/math.md`): what stays true, the formula or pseudocode with every symbol defined, and the cost with the example's numbers. The island section is `#formal`.
4. `mistakes`: the common mistakes and the edge cases.
5. `definition` and `terms`: the definition, with each term defined.

Each layer is checked against its contract when it lands (the parts its `_layers/<id>.md` front matter lists), with one repair.

The walk ends on its own closing line: the reason (when not said yet), the takeaway, and two concrete offers. The voice does not say them again.

An exchange between parties (a handshake, a request and its reply) is an example record of kind `exchange`. Its island walk is compiled from the record (a Sequence, and a Loop with a lost message drawn lost). Never author a Loop for it.

`your_world` can come at any time. A question about one part goes straight to that part, out of order.

## Research method

Use the `teach` method. Its steps are the order you research in, not the order of the island. Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing. The frame captions are the one exception: they are spoken (step 2.4).

1. Pick the scene and its tension. Write `why_care`: the tension in one short sentence, what is hard about the scene or why the obvious way fails.
2. Build the example. Write `example`.
   1. Pick the smallest case that answers the learning question at the requested depth. Use only the causal steps needed. Every step visibly changes something. The result appears only at the last step. No earlier readout already shows the final result. Include a visible consequence of the mechanism. A valid baseline may reach the same result using more time or work; do not invent a wrong baseline to force a different result.
   2. Draw it as a figure with at most six nodes. Use plain labels for names, and small numbers out of order for values that the process compares.
   3. Write one frame for each step. The frame's `readout` holds the state after that step, for example "queue: B, C · visited: A".
   4. Each caption is spoken as its frame lights. Follow the one item through, with the example's own names and numbers. Say a check as a question and its answer as the consequence, for example "It reads 16 °C. Is that below 18? Yes, so the heater comes on." Use short spoken sentences and no term that is not defined yet. Never read out a label or an "X: value" pair: the readout holds the state.
   5. The parts are the real things the idea handles, not an invented story world. Say what each part of the figure is, and why each item is there, before the walk uses it. Introduce each term where it first appears. `example.setup` starts at the example and does not repeat the scene.
   6. The deciding step is named in its caption with its real term, and its cause is lit on the figure.
3. Write `takeaway`: back to the scene, or to a second thing the person knows, with the same cause; then the real terms mapped from the example and one sentence the person could say aloud. Say each rule once.
4. Write `spoken_gist`: the scene, its tension and the idea, in at most three or four short sentences. Explain no mechanism.
5. Keep derivations, formulas and code in their requested deeper layers. A general first explanation teaches the mental model. Write `in_words`, `definition` and `terms`, `formal`, and `mistakes` when you have material for them. Define every symbol in `formal.symbols` before the text uses it. Give each number its derivation. The obvious way that breaks is one of the `mistakes`.
6. Write `your_world`: where the idea shows up in the person's work, or the decision it helps them make. Use the board and the chat for this.
   When the person gives their own numbers (measurements, a table, a log with times), write `your_numbers`: a chart for one number across an input that varies, a timeline for times of parts on one clock. Copy each number exactly. A made-up example never gets a chart.
7. Write `questions`: three to five questions the person might ask next, each naming a real part of the idea or the example, each with the layer that answers it. Ask what a learner of this idea would ask next, for example what happens as it fills or grows, what it cannot do, or where it is used. Ask about the person's own project only when the board is on a project folder where the idea appears.
8. Write `check` only when the person asks for a test question.
9. Record each source in `sources`. General knowledge needs no source.
10. Return the plan as one JSON object that matches `contract.json`.

## Answer now, go deeper

The first pass is written now, from what the model knows. It reads no outside source (`quick_sources: none`).
`deeper: when-short` means that a background agent digs deeper only when the first pass does not hold the whole answer.
When a deep run starts, it fills the same island, one field at a time, in a ```plan-field <name>``` block for each field.

## Limits

1. Do not use a symbol before you define it.
2. Do not give a number without its derivation.
3. Do not invent a source. General knowledge needs no citation.
4. Keep the first pass to the example (the drawing, the walk and the takeaway) and the questions.
