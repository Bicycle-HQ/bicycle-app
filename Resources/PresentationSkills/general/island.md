# General island

Most general islands follow the house rules as today, with no fixed sections and no `Part` wrappers.
This recipe applies only to an answer-now, go-deeper island: an answer that the context holds in part, while a background agent checks the rest and fills the same island.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English: one idea in each sentence, 20 words or fewer in a sentence, active voice, simple tenses.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title names the subject of the question. Never write the question or "you asked about" on the island.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- Facts come only from the context and from the plan. Do not invent a fact to fill a gap: an open question shows the gap.

## Which figure

What can be drawn is drawn. The test for each figure: does it help the person understand? Draw a figure only from facts in the context or the plan. When the facts have no shape to draw, write text. Pick the figure by the shape of the facts, never by their subject:
- Steps that branch on a check: a flowchart. One `Flow` whose nodes have a `shape`: "start", "end", "decision" (its label is the question), "store" or "box". Each edge out of a decision carries its answer, "yes" or "no". Draw each step and check once: a repeat is an edge back to it, never a new node for each pass. Walk one case down the branch that it takes.
- Parts and what each part calls or holds: a figure of the parts, one `Flow`. A group with `kind` "boundary" draws the edge of one system.
- Parties that exchange messages in order: a `Sequence`, with one `SequenceMessage` for each message. Give a message its `duration` only when the context states it.
- Stored records and how they relate: a schema diagram. One `FlowNode` for each table, with its key columns as the detail. One `FlowEdge` for each relation, with its cardinality and its key in `carries`.
- One thing that moves between states on events: a state diagram. One `FlowNode` for each state, one `FlowEdge` for each event, with the event in `carries`. Walk one real path.
- Data that comes from a source, changes, and ends in a store or a sink: a data flow diagram. Each edge carries the data that moves. When the parts belong to different parties, put the parts of each party in one group with `kind` "trust".
- Times of parts on one clock: a `Timeline`, with lanes, `TimelineSpan`s with a start and an end, and `TimelineEvent`s at one moment, each with its `kind`. Use only the times that the context gives.
- What an agent said it would build, next to what it built: two `Flow`s in one `Variants` named "Plan" and "Built". Each node and edge of the Built flow has its `change`: "same", "changed", "added" or "removed".
- A measured number across an input that varies: a `Chart`, with its kind, its numeric axes and their units, and its named `ChartSeries` of [x, y] points. When x is a list of names, a `BarChart`. Use only numbers that exist in the context, a run result or the person's words. Never draw an invented or "illustrative" number. Say what is measured and where the numbers come from, and the time they cover when the context states it; name only a source or a time the context has. A percentile or a mean needs about 20 values or more; with fewer, show the largest value or each value, with n in the `BarChart`'s `counts`, never in a label.
- Values that change or items that move, step by step: the whiteboard. Bicycle draws them there and walks them.
Keep a figure to the parts that the answer needs, about eight nodes at most, and one figure for each block. In an answer about why something failed, the timeline block is a `Timeline` when the context gives times, else a list in time order.

## Sections

1. #answer
What is known now. One `Prose` with the plan's `gist`. Then, for each item of `sections`, a short block with its `title` and `body`. Choose the form of each block as the house rules and "Which figure" above say: a figure, a table or a list when the facts have that shape.
When the whiteboard owns the picture on this turn, Bicycle draws the worked example there. Then `#answer` draws no figure of that example: one `Prose` line points back at the example on the whiteboard. `#checking` and `#sources` stay on the island.

When the question is why something failed, the blocks of `sections` go in this order, each only when the context or the plan holds it: what the person saw (the symptom, in their words); the timeline (what happened, in order, with times when known); the cause chain (from the symptom back to the root cause, one link per item, each with its evidence); the fix; how to stop it coming back. The `gist` says the root cause in its first sentence. A link with no evidence is an open question, not a fact.

2. #checking
The plan's `open_questions`, one `ListBlock` with one `ListItem` for each question. The item's title is the `question`. The item's detail is its status in plain words: "Checking", "Answered: <answer>", "Not found" for `unknown`, or "Not checked" for `not checked`. Write this section on every island of this recipe, also when every question is answered.

3. #sources
The plan's `sources`, as one `Evidence([...])` line or a short list. Copy the paths and URLs exactly. Omit the section when there are no sources.

Mandatory: answer, checking
