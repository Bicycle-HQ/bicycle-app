# Read island

The material is a reading of one source: a paper, an article or a long document. When there is a plan, it matches `contract.json`. With no plan yet, write from the source text in the material.
The island opens visual first: the source's figure, walked one step at a time while the voice speaks, then one line of gist, then the questions. No paragraphs on the first island. Later, when the reader asks, it holds text-heavy parts such as claims with their locations, lists and comparisons.
The test of this island: after its first section, the reader has watched one thing move through the source's figure, knows why the source exists, and can say in their own words what it does, without learning anything by heart. After the layers the reader asks for, the reader can also say what kind of source it is, the problem, how the source solves it, which claims the evidence supports, and what to ask next.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English.
  - Use one idea in each sentence, and 20 words or fewer in a sentence.
  - Use the active voice and simple tenses.
  - Use one term for each thing.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title is the source's title. The subtitle names the authors and the year only when the source text gives them: copy the names exactly as the source writes them. Never invent or guess an author. The year is the year the source was first published: the material's "First published" line when it has one, else the first version's date. Never the date of a later revision or of the page. With no authors in the source, the subtitle names the kind of source.
- Keep the first island small. It holds two sections: `#gist`, then `#questions`. `#gist` is a picture and its walk, one line of gist and one `Evidence` line; no paragraph. Never write more about a source than the source says.
- Never write the question or "you asked about" on the island. The header comes first.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- The first island is the same for every request, short or long: `#gist` first, `#questions` last. Both are always written.
- `#kind`, `#problem`, `#how-it-works`, `#claims`, `#builds-on` and `#weak-spots` are S. Keshav's pass 1 in plain words. They are layers: write one only when Bicycle asks for that section, or when the island already has it. When the deep read finishes, Bicycle itself adds every layer the deep read filled (owner, 2026-11-22); keep those sections as they are. When the island has several, keep the order of the list below, before `#questions`.
- A picture (a `Flow`, a `Loop`, a `Variants`, an image) goes on the island only when it is walked at once. The opening's picture in `#gist` is walked at once: Bicycle plays its `Loop` while the voice speaks. In a later layer, never draw a picture ahead of its walk. A `Chart` or a `Timeline` of the source's own numbers is read, not walked. It goes in the layer that cites those numbers, with their location.
- Do not repeat the abstract. Say each idea in your own plain words. Quote the source only for a short phrase, and explain it.
- `#pass-2`, `#pass-3`, `#math`, `#apply`, `#plan`, `#check` and `#code` are deeper layers. Write one only when Bicycle asks for that section, or when the island already has it. `#pass-2` and `#pass-3` are also added by Bicycle when the deep read finishes. Never write them on the first island.
- A section `#ask-<n>` answers one question the person asked about the source. Bicycle asks for it with the source's passages. Its title names the topic and its location, for example "Why decoding settings matter (§3.3)"; never the question itself. Keep every `#ask-<n>` section the island already has, in its place before `#questions`.
- An `#ask-<n>` section Bicycle wrote from a stored answer ends with a `Button("Go deeper", Action([@ToAssistant("Go deeper: <question>")]), "secondary")`. Keep that button as it is when you rewrite the island. Keep the `#questions` items exactly as written: Bicycle answers a click on a newcomer question from the plan's stored `answer`.
- Define every term of the source before its first use. Pass it as a `Term` in the `Prose` where it first appears.
- Every equation on the island is one `Equation(<latex>, [<symbols>], <plain>, <label>)`: the equation drawn as math, then each symbol named in a short list, then one plain sentence that says what it means. Copy the LaTeX from the source: in the material it stands between `$$` marks. Write each symbol as "<symbol in LaTeX>: <what it is, in a few plain words>". Never put a formula in a `Prose`, a `TextContent` or a `CodeBlock`, and never show the same formula twice.
- Omit a section that has no material. Do not pad it.
- Facts come only from the plan, or from the source text when there is no plan yet. Do not add a claim, a number or a location. The one exception is the scene, the small example and the likeness in `#gist`: they illustrate the idea, they state no result, and the island shows them as an illustration. The tension is not an exception: it comes from the source, with its location.
- A thing that has a real name keeps it on the island: a real word, a real request, "client" and "server". Use A, B, C, D, E only for abstract parts with no name, such as the nodes of a graph or the cells of an array.
- Copy each location exactly as the source or the plan gives it.

## How to write a walk

- `FlowNode(<id>, <label>, <detail>, <tone>)`, `FlowEdge(<from>, <to>, <carries>)` and `Flow([<nodes>], [<edges>], <title>)`, each as its own statement.
- `Frame(<caption>, [<lit nodes>], [<lit edges>], <readout>, <carries>)`. Copy the values from one item of a walk. A lit edge is `"from>to"`.
- `Loop(<title>, [<flow>], [<frames>], 0, "")`. Draw the figure once, and name it only in the loop.
- The figure in `#how-it-works` is the system drawn as ONE `Flow`, with the parts the explanation needs: what comes in, each stage, what goes out, and any step that loops back. It does not have to show every part, and it does not have to match the source's own figure. Use the source's own names for the parts.
- The walk follows the path one thing actually takes through that figure, in order: what comes in, each stage it passes, what comes out, and the step that loops back when there is one. Three to six frames. Nothing new is drawn per frame: every frame lights parts of the same figure.
- One step per frame. A frame lights the node or the edge where its step happens, and lights at least one. A step that passes something from one part to the next lights that edge, not only the node, so the reader sees the thing move. Every lit id is an id of the figure.
- The caption is one plain sentence about that step only: what happens there and why it matters. A caption such as "Step 1" or "Next step" says nothing; do not write it.
- The readout names what is in flight at that step, for example "step 2 of 4 · a parsed query". When the step passes something along a lit edge, put that thing in `carries` too.
- The caption of the last frame names the key moment: the step where the method does what the usual way could not.
- A caption never describes a different sequence from the one the figure shows. When the source has a second sequence, such as how the system was built or trained, or a timeline of its versions, that sequence gets its own `Loop` over its own `Flow`; never lay its captions over the system's figure.
- Where the walk comes from in the source goes in the section's `Evidence` line, not in the frames.
- Proofs, derivations and step-by-step walks the person asks for are drawn on the whiteboard, not on this island.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A database paper on query planning. Figure: "client", "parser", "planner", "executor", "storage", with an edge from "executor" back to "planner" for a re-plan. Walk: frame 1 lights "client>parser", carries "SQL text", caption "The query arrives as text, so nothing can run until it is parsed."; frame 2 lights "parser>planner", carries "a parse tree"; frame 3 lights "planner", caption "The planner picks the cheapest order of joins, which decides how much data is read."; frame 4 lights "executor>planner", carries "row counts", caption "When the real counts differ from the guess, the executor sends them back and the planner picks again."
- A field study of a river's flood warning network. Figure: "rain gauge", "relay station", "forecast model", "siren". Walk: one frame for each hop a reading takes, each lighting the edge it travels on with the reading in `carries`; the last frame lights "forecast model>siren" and names the key moment, the warning that sounds before the water arrives. How the network was installed over three years is a different sequence: it gets its own `Loop` over its own `Flow` of the three years, not captions over the network.

Sequences. Use one when the source's method is an exchange between parties: a protocol, a handshake, a client and a server that trade messages, two agents that bargain.
- Draw the figure as one `Sequence` in place of the `Flow`: one lane for each party, in the order of the first message, and one `SequenceMessage` for each message, in order. Use the source's own names for the parties and the messages. Give each message its `duration` only when the source states it, else "".
- When the source has its own figure of the exchange (an `Images` line for it), show it first as an `ImageBlock`, then draw the `Sequence` with the same parties in the same order.
- Walk the exchange with `Loop(<title>, [<sequence>], [<frames>], 0, "")`. Each frame lights one message as `"<from label>><to label>"`, with the party labels spelled as in the `Sequence`. When a message is lost or late in the source's own example, the frame of that message names it.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A networking paper on a three-way handshake. Lanes: "client", "server". Messages: "SYN", "SYN-ACK", "ACK". The walk lights one message per frame; the key moment is the "ACK", after which both sides know the other can hear them.
- A paper on a sealed-bid auction between Alice, Bob and an auctioneer. Messages: "bid 5" from Alice, "bid 3" from Bob, "winner: Alice, pays 3" from the auctioneer. Key moment: the winner pays the second bid, so bidding the true value is safe.

Flowcharts. Use one when the path of one case depends on a condition: a check that sends the case one way or the other, a retry after a failure, a loop that runs until a test passes. A state diagram shows what one thing is between events. A flowchart shows what one run does at each check.
- Give each `FlowNode` its `shape`: "start" for the first step, "end" for each last step, "decision" for a check, "store" for a place that a step reads or writes, and "box" (the default) for an action. The label of a decision is its question, for example "Card valid?".
- Each `FlowEdge` out of a decision is one branch. Its `carries` is the answer that takes it: "yes", "no", or the value that picks it.
- Draw each step and each check once. When the case passes a step or a check again (a repeat, a loop), draw one `FlowEdge` back to it, and let a later `Frame` light it again. Never draw one node for each pass. A check has one edge out for each answer, so the way on, the way back round and the way to stop are all drawn.
- Walk ONE real case from the start to an end, with one `Frame` for each step. At a decision, the frame lights the branch that the case takes, and the caption says why the case goes that way.
- When the other branch is the point, walk a second case down it as a second `Loop` over the same `Flow`, and put the two Loops in one `Variants`.
- Use the source's own names for the steps and the checks. Draw only the steps and the checks that the source names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A password reset form. Nodes: "request reset" (start), "email known?" (decision), "send link", "show the same message", "done" (end). From "email known?", "yes" goes to "send link" and "no" goes to "show the same message". The walk follows one unknown email down "no": the page says the same thing, so nobody learns which emails exist.
- A greenhouse heater. Nodes: "read temperature" (start), "below 18 °C?" (decision), "heater on", "wait 10 minutes", "heater off" (end). "yes" goes to "heater on", then "wait 10 minutes" goes back to "read temperature". The walk: 16 °C takes "yes"; after the wait, 19 °C takes "no".

Timelines. Use one when the point is when work happens and how long it takes, on one clock: the parts of one request, the stages of a job, the events before a failure.
- Draw one `Timeline`. Each lane is one part that works: a service, a thread, a worker or a person. Each `TimelineSpan(lane, label, start, end, kind)` is one piece of work on a lane, with its start and its end on the shared clock. Give the clock its unit, for example "ms", "s" or "min after 09:00": `Timeline(items, lanes, unit, title)`, where `items` lists the spans and the events.
- Draw a moment with no length as a `TimelineEvent(lane, label, at, kind)`, with its `kind`: "deploy", "config", "alert", "call", "wait", "error" or "neutral".
- Times come only from the source: its trace, its timing table or its figure, with its location. Show the source's own figure first when the material has an `Images` line for it, then draw the `Timeline` in the same terms. Copy each time exactly. Never invent a time, and never stretch one to fit.
- When the material gives the order of the messages but no times, draw a `Sequence` instead, and write `duration` "" for each message.
- Draw only the lanes and the events that the material names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A checkout request, from a trace. Lanes: "browser", "API", "payment service", "database". Spans: "API" 0–180 ms, "payment service" 20–150 ms, "database" 150–170 ms. The long payment span is the point: it holds the request for most of its time.
- An outage of a mail server, from its log. Unit: "min after 09:00". Events: "config change" at 2 (config), "disk full" at 40 (alert), "first bounced mail" at 41 (error). Span: "queue grows" from 5 to 41 on the lane "mail queue".

Charts. Use one when the point is how a measured number changes across an input that varies: time against load, error against size, a score before and after a change.
- Draw one `Chart(kind, x, y, series, marks, title)` with its `kind`: "line" for a number over a numeric input, "bar" for one value at each of a few numeric x values, "scatter" for many separate measurements, "area" for a total that builds up. Both axes are numbers. When x is a list of names (days, cases, "before" and "after"), draw a `BarChart` in place of the `Chart`.
- Give each axis its label and its unit: `x` and `y` are `{label, unit}`. Each series is one `ChartSeries(name, points)`, where `points` is a list of [x, y] number pairs.
- Add a `ChartMark(axis, value, label)` only when the material gives it: a target, a limit or the old value.
- Every number comes from the source: its own tables and figures of results, copied with their location. Show the source's own figure first when the material has an `Images` line for it. Copy each number exactly. Never invent a point, never fill a gap between two points, and never draw an "illustrative" curve. With fewer than two real points, draw no chart: say the number in the text.
- A statistic fits its sample. A percentile (p95, p99) or a mean needs about 20 values or more; with fewer, show the largest value or each value, with n. Put each n in the `BarChart`'s `counts`, never in a label. The line above the chart says what is measured and where the numbers come from, and the time they cover when the material states it. Name only a source or a time the material has.
- A curve that shows an idea, with no measured numbers, goes on the whiteboard as a plot, not in a `Chart`.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A paper on two index types gives the query time at 1, 10 and 100 users. A line chart: x "users", y "query time (ms)", one series for each index type.
- A bakery owner gives the loaves sold for trays of 1, 2, 4 and 8 loaves. A bar chart: x "tray size (loaves)", y "loaves sold", one series. The loaves sold on five named days are a `BarChart`, not a `Chart`.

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

## Sections

1. #gist
The opening, visual first. The reader watches one thing move through the source's figure while the voice speaks, then reads one line of gist. Write the parts below, in this order, and nothing else. No paragraph: the voice gives the scene and the tension, and the frames carry the idea.
- The source's own figure, when the material has an `Images` line for it: one `ImageBlock(<the url, copied exactly>, <the figure's label and a few words of its caption>)`. Show it as the source drew it; never describe in a caption what the figure shows beyond its caption, unless you saw the image. With no `Images` line, show no image.
- The figure Bicycle walks: one `Flow` of three to six parts, in the source's own terms. When the source's method is an exchange between parties, the figure is a `Sequence`, as "Sequences" above says; when it branches on a check, the `Flow` is a flowchart. When the source's figure is shown above it, use the parts and the names that figure uses, in the same order, so the reader can match each part to the figure. With no source figure, draw the method from the source's text: what comes in, each stage, what goes out. When there is a plan, take it from `how_it_works.figure`, else from `newcomer_gist.picture`.
- The walk: one `Loop(<title>, [<flow>], [<frames>], 0, "")` of three to five `Frame`s that follow ONE concrete thing through the figure, in order, following "How to write a walk" above. Use the source's own motivating example as the thing when it has one (a real sentence, a real request, a real reading), else a small one from the scene, said to be an example. The first frame's caption names the thing and where it starts. The last frame's caption names the key moment: the step where the method does what the usual way could not. Each caption is one plain sentence of 20 words or fewer: the voice says it as the frame lights.
- The gist line (`newcomer_gist.plain`): one `Prose` of ONE sentence that a newcomer could repeat to a friend: what the source does about its problem. Leave no term of the source unexplained: avoid the term, or explain it with a `Term`. No numbers, no names of methods or models, no locations.
Then one `Evidence([...])` line that names the source's figure the walk follows (for example "Fig. 1"), where the tension comes from (usually the introduction) and the body sections the gist rests on, not the abstract alone.
Write no scene paragraph, no likeness and no list here. The scene, the tension and the likeness stay in the plan for the voice and for later layers.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A machine-learning paper on dropout, whose Figure 1 shows a network before and after units are dropped. Image: that figure. Flow: "input photo", "hidden units", "dropped units", "prediction". Walk: frame 1 lights "input photo>hidden units", carries "a cat photo", caption "A training photo of a cat enters the network."; frame 2 lights "dropped units", caption "At this step a random half of the units switch off."; frame 3 lights "hidden units>prediction", caption "The units left must find the cat without their usual partners."; frame 4 lights "prediction", caption "So no unit can lean on one partner, and new photos are judged better." Gist line: "During training, switch off random units so the network cannot rely on any one of them."
- A field study of a river's flood warning network, with no figure extracted. Flow, drawn from the text: "rain gauge", "relay station", "forecast model", "siren". Walk: one reading of heavy rain, one frame for each hop, each lighting the edge it travels on with the reading in `carries`; the last frame lights "forecast model>siren" and names the key moment, the warning that sounds before the water arrives. Gist line: "Gauges upstream send readings to a model that sounds sirens before the flood arrives."

2. #kind
Layer, on request only. One `Callout("info", <category.kind>, <category.why>)`: what kind of source this is, for example a new method, a measurement study or a software framework. Then one `Evidence([<category.location>])` line when there is a location.

3. #problem
Layer, on request only. One `Prose` with `problem`: the tension said precisely. The problem in the source's own terms, the usual way by its name, and why it falls short, each with where the source says it. Do not repeat the gist's scene sentence; add what the gist left out. Then one `Evidence([...])` line with the locations.

4. #how-it-works
Layer, on request only. Bicycle walks it as soon as it is added. One `Prose` with `big_idea`: how the source solves the problem, as intuition.
When the method rests on an equation (`how_it_works.equation` in the plan; with no plan, a numbered equation in the method section that the method is built on): one `Equation` for it right after the `Prose`, with its LaTeX, its symbols, its plain sentence and its label, then one `Evidence([<label>])` line. Show only that one equation here; the others stay in the source until the person asks.
When `how_it_works` is in the plan, or the method has clear steps: one `Prose` with `how_it_works.example`, then draw `how_it_works.figure` as one `Flow`, with one `Frame` for each step of `how_it_works.walk`, following "How to write a walk" above. Write `Loop("How it works", [<flow>], [<frames>], 0, "")`. Then one `Evidence([<how_it_works.location>])` line. When the source also describes a second sequence, such as its training stages, and the plan or the source gives it, write it after this one as its own `Loop` over its own `Flow`, with its own title.
When the plan has `how_it_works.sequence`, the method is an exchange: draw the `Sequence` of it in place of the figure, and walk it as "Sequences" above says. When the figure's nodes have a `shape`, draw them as a flowchart.
When the plan has `trace`, then one `Timeline` of it after the walk, and one `Evidence([<trace.source>])` line.
Bicycle plays this walk with the voice. The person can stop it at any frame and ask.

5. #claims
Layer, on request only. One `ListBlock` with one `ListItem(<claim>, <evidence>)` for each item of `claims`, strongest first. After each item, one `TaggedItem(<strength>, <location>, <tone>)`. The tone for `strong` is `"good"`, for `partial` is `"accent"`, and for `stated` is `"warning"`.
Every claim shows its location. A claim with no location does not go on the island. The claim that answers the tension comes first.
After the list, one `Prose` with `back_to_scene`: what the headline claim means in the gist's opening scene. It adds no new fact.
When the plan has `results`, then one `Chart` of the source's own results, after the `Prose`, and one `Evidence([<results.source>])` line. It shows only the numbers that the claims cite.
Locate each claim where the body of the source shows it: a section, a figure, a table or an equation. Use "Abstract" as the location only when the body does not show the claim.

6. #builds-on
Layer, on request only. One `ListBlock` with one `ListItem(<work>, <what>)` for each item of `builds_on`. Add the location to the detail when there is one.

7. #weak-spots
Layer, on request only. One `ListBlock` of `TaggedItem(<kind>, <text>, "warning")`, one for each item of `weak_spots`. Add the location to the text when there is one. Write the limits as the source states them: look in its limitations, its future work, its conclusion and its table and figure captions. When the source shows a case where the usual way still wins, include it. Only when none of these states a limit, write one `Prose` that says so, and that this is itself a weak spot.

8. #questions
Always the last section. Four to seven items, written from this source, in two lists.
First, two or three newcomer questions (`kind` `question`). Each has one idea, in plain words, in 12 words or fewer. Never join two questions with "and". At most one names a section number. Good: "Why is a rotation enough?", "What breaks if the two views differ?", "Is this like CLIP?". Bad: "What does the proof assume about the rendering of a world state, and how does the spectral gap condition guarantee uniqueness?". When the source answers it, one is the obvious-way question about the usual way the tension names, for example "Why not just buy a bigger database server?" for the cache paper above.
One `ListBlock` with one `ListItem(<question>, <the layer's name>, null, "Ask", Action([@ToAssistant(<question>)]))` for each newcomer question. The layer's name is "Pass 2: the argument and the evidence", "Pass 3: the argument rebuilt", "How to use it here", "A plan to use it", "What to check first" or "The code, walked line by line".
Then two to four jobs (`kind` `job`): work with a clear output that needs search, outside papers or background research. Each names this source's real competitor, baseline or result when the source names one. Shapes, to make specific for this source: "Build a five-paper reading path around this work", "Turn this paper into a reproduction checklist", "Chart the main results against the strongest baselines", "Compare this with the strongest competing approach".
One `ListBlock` with one `ListItem(<job>, <what the job gives, in a few words>, null, "Send to agent", Action([@ToAssistant(<job>)]))` for each job. The button label is exactly "Send to agent".
The text is the same in the title and in `@ToAssistant`. A click on a question asks it, as if the reader said it. A click on a job sends it to a background agent, and its result lands on this island.

9. #pass-2
Deeper layer, on request only. One `ListBlock` of `ListItem(<step>, <location>)`, one for each item of `pass_2.argument`. Then one `Table` with two columns, the figure and what it shows, one row for each item of `pass_2.figures`. Then one `Callout("info", "The main idea", <pass_2.main_idea>)`. Then one `Table` of `terms` with three columns: the term, its meaning, and its location.

10. #pass-3
Deeper layer, on request only. One `Prose` with `pass_3.rebuilt`. Then one `ListBlock` of `TaggedItem(<assumption>, <if_false>, "warning")`, one for each item of `pass_3.assumptions`. Then one `ListBlock` of `ListItem(<gap>, <test>)`, one for each item of `pass_3.not_tested`. Then one `ListBlock` of `ListItem(<idea>)` for `pass_3.future` when it has items.

11. #apply
Deeper layer, on request only. How the person can use the source's idea in their own work. One `Prose`: what the idea needs (data, compute, a component it replaces) and what it gives, each with its location in the source. When the board holds a repository, name the places in it where the idea would go, from the knowledge base and the code in the material; never invent a file. Then one `ListBlock` of `TaggedItem(<limit>, <what it means here>, "warning")` for the source's limits that matter here.

12. #plan
Deeper layer, on request only. One `ListBlock` of `ListItem(<step>, <the source's recipe it follows, with location>)`, three to seven steps in order, each small enough to check. The last item says how to tell that it worked, from the source's own measure.

13. #check
Deeper layer, on request only. What to verify before trusting or using the source. One `ListBlock` of `ListItem(<check>, <why, with location>)`: what the source did not test, numbers to reproduce, assumptions to confirm. Then one `ListBlock` of `ListItem(<question>)` with two or three questions a skeptic would ask the authors.

Mandatory: gist, questions
