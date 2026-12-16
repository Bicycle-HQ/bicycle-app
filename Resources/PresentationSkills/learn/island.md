# Learn island

The island teaches one idea. When there is a teaching plan, it matches `contract.json`.
The test of this island: after it, the reader can do the idea by hand on a new example.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English. The frame captions are the one exception: they are spoken, so write them as "How to write a walk" says.
  - Use one idea in each sentence, and 20 words or fewer in a sentence.
  - Use the active voice and simple tenses.
  - Use one term for each thing.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title names the idea. The subtitle is the plan's `why_care`: the tension, what is hard about the scene or why the obvious way fails, in one short sentence.
- Never write the question or "you asked about" on the island. The header comes first.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- The example comes first, always. The reader sees a small drawing and a walk over it before any word about the mechanism, and before any term or symbol.
- The first pass of the island is `#example`, then `#questions`. Every Learn answer has it, short question or long. Write no other section in the first pass.
- The sections after `#questions` are deeper layers. Write one only when the plan has it, or when Bicycle asks for that section. The order of the layers follows the contract's `layers`: `#why`, then `#code` (the shared code layer), then `#formal` (the shared math layer), then `#mistakes`, then `#definition`. `#in-words` is part of `#why`. `#your-world` can come at any time.
- An exchange between parties is compiled. When the example is an exchange record, Bicycle writes its Sequence and its Loop from the record: each message's fields on its arrow, and a lost message drawn lost. Never author a Loop for an exchange. Write only `#questions` and the later layers.
- Define every term and symbol before its first use. Pass each term of `terms` as a `Term` in the `Prose` where it first appears.
- Omit a section that has no material. Do not pad it.
- When there is a plan, take the facts only from the plan. With no plan, write from what you know. Do not invent a step, a number or a source.
- Put an `Evidence([...])` line after a block only when `sources` has a source for it.

## How to write a walk

- `FlowNode(<id>, <label>, <detail>, <tone>)`, `FlowEdge(<from>, <to>, <carries>)` and `Flow([<nodes>], [<edges>], <title>)`, each as its own statement.
- `Frame(<caption>, [<lit nodes>], [<lit edges>], <readout>, <carries>)`. Copy the values from one item of a walk. A lit edge is `"from>to"`.
- The captions are spoken: the voice says each caption as its frame lights. Write them for the ear, as goals, not as a script:
  - Follow the one item through. Say what happens to it at this step, with the example's own names and numbers.
  - Say a check as a question, then its answer as the consequence.
  - Use short spoken sentences, one idea in each.
  - Never read out a label or an "X: value" pair. The readout shows the state on the island; the caption does not list it again.
  Illustrations from unrelated fields. They are illustrations only; never copy their words.
  - A greenhouse heater: "It reads 16 °C. Is that below 18? Yes, so the heater comes on."
  - A library book: "The due date passes and the book is still out. Has it come back? No, so it is now overdue."
- `Loop(<title>, [<flow>], [<frames>], <fails at>, <failure>)`. Draw the figure once, and name it only in the loop. Write `0` and `""` for a walk that does not fail.

State diagrams. Use one when what happens next depends on the current state: a job that runs, fails and retries; a request that waits for an approval; a traffic light; a vending machine.
- Draw each state as one `FlowNode`. Draw each event as one `FlowEdge(<old state>, <new state>, <event name>)`: the name of the event goes in `carries`.
- Walk ONE real path through the states, with one `Frame` for each event, in order. The frame lights the edge of its event and the state that the event reaches. Do not walk every edge.
- Draw only the states and the events that the material names. Do not add a state to fill the picture.
- When Bicycle puts the picture on the whiteboard on this turn, the whiteboard walks the states. Then the island does not draw them.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- An upload job. States: "waiting", "sending", "failed", "done". Events: "start", "timeout", "retry", "finish". The walk: start, timeout, retry, finish. The frame of "timeout" lights "sending>failed", and the frame of "retry" lights "failed>sending".
- A library book. States: "on shelf", "on loan", "overdue". Events: "borrow", "due date passes", "return". The walk: borrow, due date passes, return. The last frame lights "overdue>on shelf".

Data flow diagrams. Use one when the question is where data goes: where it comes from, what changes it, where it is stored, and where it ends.
A figure of the parts shows which parts exist and how they connect. Choose a data flow diagram when the subject is the data, not the parts.
- Draw each source and each sink as one `FlowNode(<id>, <label>, <detail>, "neutral")`. A source or a sink is a person or an outside system.
- Draw each process as one `FlowNode(<id>, <label>, <detail>, "accent")`. A process changes the data.
- Draw each store as one `FlowNode(<id>, <label>, <detail>, "good")`. A store is a database, a cache, a file or a queue.
- Draw each movement as one `FlowEdge(<from>, <to>, <data>)`. The data that moves goes in `carries`, for example "order JSON" or "session token". Never leave `carries` empty.
- Walk ONE real record from its source to the store or the sink where it ends, with one `Frame` for each hop, in order. Each frame lights the edge that the record moves on, and names the record in `carries`.
- Draw only the parts and the data that the material names. Do not add a store to fill the picture.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Source: "shopper". Processes: "checkout", "packing". Store: "orders database". Sink: "warehouse staff". Edges: "shopper>checkout" carries "order JSON", "checkout>orders database" carries "order row", "orders database>packing" carries "unpacked orders", "packing>warehouse staff" carries "pick list". The walk follows one order through the four edges.
- A hospital records system. Source: "lab analyser". Process: "result import". Store: "patient records". Sink: "ward doctor". Edges: "lab analyser>result import" carries "HL7 result message", "result import>patient records" carries "result row", "patient records>ward doctor" carries "flagged result". The walk follows one blood test result.

Database schemas. Use one when the question is how the stored data is shaped: the tables or the entities, and how they relate.
- Draw each table or entity as one `FlowNode(<id>, <table name>, <key columns>)`. The label is the table name. The detail is its key columns: the primary key, the foreign keys, and at most two more important columns.
- Draw each relation as one `FlowEdge(<from>, <to>, <cardinality and key>)`, for example "1–many via customer_id". Never leave `carries` empty.
- Draw only the tables that matter for the question, about eight at most. Draw only the tables and the relations that the material names.
- When the columns are the point, write one `Table` after the figure, one row for each table: `Table([Col("Table", [<name>, ...]), Col("Keys", [<keys>, ...]), Col("Columns", [<columns>, ...])])`. Each `Col` holds one value for each row, in the same order.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Nodes: "customers" (detail "id · email"), "orders" (detail "id · customer_id · status"), "order_items" (detail "order_id · product_id · quantity"), "products" (detail "id · price"). Edges: "customers>orders" carries "1–many via customer_id", "orders>order_items" carries "1–many via order_id", "products>order_items" carries "1–many via product_id".
- A hospital records system. Nodes: "patients" (detail "id · date_of_birth"), "admissions" (detail "id · patient_id · ward_id"), "wards" (detail "id · name"), "lab_results" (detail "id · admission_id · test_code"). Edges: "patients>admissions" carries "1–many via patient_id", "wards>admissions" carries "1–many via ward_id", "admissions>lab_results" carries "1–many via admission_id".

Flowcharts. Use one when the path of one case depends on a condition: a check that sends the case one way or the other, a retry after a failure, a loop that runs until a test passes. A state diagram shows what one thing is between events. A flowchart shows what one run does at each check.
- Give each `FlowNode` its `shape`: "start" for the first step, "end" for each last step, "decision" for a check, "store" for a place that a step reads or writes, and "box" (the default) for an action. The label of a decision is its question, for example "Card valid?".
- Each `FlowEdge` out of a decision is one branch. Its `carries` is the answer that takes it: "yes", "no", or the value that picks it.
- Draw each step and each check once. When the case passes a step or a check again (a repeat, a loop), draw one `FlowEdge` back to it, and let a later `Frame` light it again. Never draw one node for each pass. A check has one edge out for each answer, so the way on, the way back round and the way to stop are all drawn.
- Walk ONE real case from the start to an end, with one `Frame` for each step. At a decision, the frame lights the branch that the case takes, and the caption asks the check as a question and gives its answer as the consequence.
- When the other branch is the point, walk a second case down it as a second `Loop` over the same `Flow`, and put the two Loops in one `Variants`.
- Draw only the steps and the checks that the idea has. When the values change at each check (a search that halves a range, a loop that counts down), Bicycle walks the flowchart on the whiteboard. Then the island does not draw it.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A password reset form. Nodes: "request reset" (start), "email known?" (decision), "send link", "show the same message", "done" (end). From "email known?", "yes" goes to "send link" and "no" goes to "show the same message". The walk follows one unknown email down "no": the page says the same thing, so nobody learns which emails exist.
- A greenhouse heater. Nodes: "read temperature" (start), "below 18 °C?" (decision), "heater on", "wait 10 minutes", "heater off" (end). "yes" goes to "heater on", then "wait 10 minutes" goes back to "read temperature". The walk: 16 °C takes "yes"; after the wait, 19 °C takes "no".

Timelines. When the idea is about when work happens (a scheduler, a timeout, a pipeline of stages), the example is lanes over a shared clock. Bicycle draws it on the whiteboard and walks it: each step moves one piece of work into its lane, and the clock moves on. The island draws no `Timeline` for the example.
- Draw a `Timeline` on the island only in `#your-world`, from the person's own times in the plan's `your_numbers`. Copy each time exactly. Give the clock its unit, each lane one part that works, each `TimelineSpan` its start and its end, and each moment with no length a `TimelineEvent` with its `kind`.

Charts. Use one only when the person gives numbers, and the point is how a measured number changes across an input that varies: time against load, error against size, a score before and after a change.
- Draw one `Chart(kind, x, y, series, marks, title)` with its `kind`: "line" for a number over a numeric input, "bar" for one value at each of a few numeric x values, "scatter" for many separate measurements, "area" for a total that builds up. Both axes are numbers. When x is a list of names (days, cases, "before" and "after"), draw a `BarChart` in place of the `Chart`.
- Give each axis its label and its unit: `x` and `y` are `{label, unit}`. Each series is one `ChartSeries(name, points)`, where `points` is a list of [x, y] number pairs.
- Add a `ChartMark(axis, value, label)` only when the material gives it: a target, a limit or the old value.
- Every number comes from the person's own words in the plan's `your_numbers`: their measurements, a table they pasted, or a run result on the board. A made-up example has no numbers for a chart. Copy each number exactly. Never invent a point, never fill a gap between two points, and never draw an "illustrative" curve. With fewer than two real points, draw no chart: say the number in the text.
- A statistic fits its sample. A percentile (p95, p99) or a mean needs about 20 values or more; with fewer, show the largest value or each value, with n. Put each n in the `BarChart`'s `counts`, never in a label. The line above the chart says what is measured and where the numbers come from, and the time they cover when the material states it. Name only a source or a time the material has.
- A curve that shows an idea, with no measured numbers, goes on the whiteboard as a plot, not in a `Chart`.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A person pastes the load time of their web page at 1, 10 and 100 visitors, with and without a cache. A line chart: x "visitors", y "load time (s)", one series for each setting.
- A bakery owner gives the loaves sold for trays of 1, 2, 4 and 8 loaves. A bar chart: x "tray size (loaves)", y "loaves sold", one series. The loaves sold on five named days are a `BarChart`, not a `Chart`.

## Sections

1. #example
The first pass. It is the whole first answer.
One `Prose` with `example.setup`: the small problem, with each part named by its label. It starts at the example; the voice already said the scene.
Then draw `example.figure` as one `Flow` with at most six nodes.
  - When the labels are names (the nodes of a graph, the actors of a protocol), use plain labels: A, B, C, D, E; Alice and Bob; or the two real parts by name, such as "client" and "server".
  - When the items are values that the process compares, choose them so that every step of the walk changes something: they start out of order, and when the process works on each value part by part (a digit, a letter, a field), every value has enough parts for every pass. Never copy a sample list of values. Never draw items that are already in order: then nothing happens in the walk.
  - Put the everyday picture in a node's detail, not in a paragraph. For example: label "B", detail "the post office".
Then write one `Frame` for each item of `example.walk`, in order, three to seven frames. Each caption says what happens to the item at the step and why, in one or two short spoken sentences ("How to write a walk"). Copy each `readout`: it is the state after the step, in short words, for example "queue: B, C · visited: A".
Write `Loop(<a short title>, [<flow>], [<frames>], 0, "")`.
After the loop, one `Prose` with `takeaway`: back to the scene with the same cause, the real terms mapped from the example, then one sentence the reader could say aloud.
When the idea has no natural drawing (`example.kind` is `toy` or `eli5`), keep the same shape: a toy case with three to five made-up items, or an explain-like-I'm-5 picture, drawn as a `Flow`, walked as a `Loop`, with a takeaway.
Bicycle plays this walk with the voice. The person can stop it at any frame and ask. The walk then goes on from the same frame.
The island draws only parts and the connections between them. When the picture is not a flow between parts (a row of values that move, an array, a grid, a plot), Bicycle draws the example on the whiteboard and walks it there, each step showing the move. Then this island does not draw it.

2. #questions
Always the last section of the first pass. Three to five questions the person might ask next, written from this idea and its example: each names a real part of it. Each question leads to one deeper layer: `why`, `code`, `mistakes`, `definition` or `math`.
One `ListBlock` with one `ListItem(<question>, <the layer's name>, null, "Ask", Action([@ToAssistant(<question>)]))` for each item of `questions`. The question string is the same in the title and in `@ToAssistant`. The layer's name is "Why it works", "The code, walked line by line", "Common mistakes", "The definition and its terms" or "The math".
A click on an item asks that question, as if the person said it.
When the example is on the whiteboard, this island holds no `#example`: it holds `#questions` and the layers Bicycle asks for, each pointing back at the example on the whiteboard.

3. #in-words
Layer 1. One `Prose` with `in_words`: the idea in plain words. Point back at the labels of the example. Use no symbol.

4. #definition
Layer 2. One `Prose` with the plan's `definition`. Pass each item of `terms` that the definition uses as a `Term`.

5. #formal
Layer 3. When `formal.kind` is `math`: one `Equation(<formal.text>, [<symbols>], <formal.plain>)`, with each item of `formal.symbols` written as "<term>: <meaning>". It draws the formula as math, names each symbol, then gives the plain sentence. Then one `Prose` with `formal.derivation`: the example's own numbers put into the formula, step by step. When `formal.kind` is `pseudocode`: one `Prose` that defines each item of `formal.symbols` as a `Term`, then one `CodeBlock` with `formal.text` in the language of the pseudocode, then one `Prose` with `formal.derivation` when the plan has it. Use the example's labels and numbers where they fit. Never show a formula in a `CodeBlock` or a `Prose`.

6. #mistakes
Layer 4. One `ListBlock` of `TaggedItem("Mistake", <mistake>, "warning")`, each followed by `TaggedItem("Instead", <instead>, "good")`.

7. #your-world
Any time. One `Prose` with the plan's `your_world`. When the plan has `your_numbers`, then one `Prose` with `your_numbers.summary`, one `Chart` of `your_numbers.chart` or one `Timeline` of `your_numbers.timeline`, and one `Evidence([<source>])` line that names where the person gave the numbers.

8. #check
Only when the plan has `check`. One `Reveal(<question>, [<choices>], <answer>, <why>, [<gated>])`. The gated block is a short `Prose` with the answer.

Mandatory on the opening island only: example. A companion island beside the whiteboard holds no `#example`.
