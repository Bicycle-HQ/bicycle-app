# Architecture island

The material is an architecture plan for one codebase. It matches `contract.json`.
The test of this island: after it, the reader can say which layer owns a given job, why the code is split that way, and can trace one request through the system.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English.
  - Use one idea in each sentence, and 20 words or fewer in a sentence.
  - Use the active voice and simple tenses.
  - Use one term for each thing.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title names the codebase. The subtitle says the graph tier in plain words, for example "Built from the code graph" or "Built from imports, not calls".
- Never write the question or "you asked about" on the island. The header comes first.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- Prefer a figure to a table, always. Do not write a `Table` on this island.
- The full layered map goes on the sketch. On the island, structure appears only as the module figure of #inventory, the per-layer figures of #layers, and the figures that "Which figure a repository gets" names.
- Facts come only from the plan. Do not add a node, an edge, a path or a number. A number that plays no part in the architecture stays off the island.
- No invented worlds. Write a likeness only when the plan gives one that maps part for part to the code. A sorting centre, a kitchen or a post office in place of the real parts is not allowed.
- Copy each `path` exactly as the plan gives it.
- A jump-in link, or a path that is a link, is an `Evidence(["<path>"])` line with the path as the plan gives it (`file` or `file:line`, relative to the repository). A click opens that file at that line.
- Omit a section that has no material. Do not pad it.
- When the whiteboard owns the picture on this turn (a part of the code runs on values, such as a cache that drops its oldest entry or a queue that orders jobs by priority), Bicycle walks that example on the whiteboard. The island keeps its own sections. The section about that part holds one `Prose` line that points back at the example on the whiteboard, and draws no walk of its own.
- The plan's `depth` sets the size of the island.
  - `full`: write each section that has material.
  - `quick`: write only `#map`, `#inventory` and `#start-here`.

## How to write each figure

The figures of this island use `FlowNode(<id>, <label>, <detail>, <tone>)`, `FlowEdge(<from>, <to>, <carries>)`, `Flow([<nodes>], [<edges>], <title>)`, `Frame(<caption>, [<lit nodes>], [<lit edges>], <readout>, <carries>)` and `Loop(<title>, [<flow>], [<frames>], 0, "")`, each as its own statement.
State diagrams. Use one when what happens next depends on the current state: a job that runs, fails and retries; a request that waits for an approval; a traffic light; a vending machine.
- Draw each state as one `FlowNode`. Draw each event as one `FlowEdge(<old state>, <new state>, <event name>)`: the name of the event goes in `carries`.
- Walk ONE real path through the states, with one `Frame` for each event, in order. The frame lights the edge of its event and the state that the event reaches. Do not walk every edge.
- Draw only the states and the events that the plan or the code in the material names. Do not add a state to fill the picture.
- When Bicycle puts the picture on the whiteboard on this turn, the whiteboard walks the states. Then the island does not draw them.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- An upload job. States: "waiting", "sending", "failed", "done". Events: "start", "timeout", "retry", "finish". The walk: start, timeout, retry, finish. The frame of "timeout" lights "sending>failed", and the frame of "retry" lights "failed>sending".
- A library book. States: "on shelf", "on loan", "overdue". Events: "borrow", "due date passes", "return". The walk: borrow, due date passes, return. The last frame lights "overdue>on shelf".
Put the state diagram in the section that names that part, after the section's own figure.

Data flow diagrams. Use one when the question is where data goes: where it comes from, what changes it, where it is stored, and where it ends.
The figure of the parts shows which parts exist and how they connect. Choose a data flow diagram when the subject is the data, not the parts.
- Draw each source and each sink as one `FlowNode(<id>, <label>, <detail>, "neutral")`. A source or a sink is a person or an outside system.
- Draw each process as one `FlowNode(<id>, <label>, <detail>, "accent")`. A process changes the data.
- Draw each store as one `FlowNode(<id>, <label>, <detail>, "good")`. A store is a database, a cache, a file or a queue.
- Draw each movement as one `FlowEdge(<from>, <to>, <data>)`. The data that moves goes in `carries`, for example "order JSON" or "session token". Never leave `carries` empty.
- Walk ONE real record from its source to the store or the sink where it ends, with one `Frame` for each hop, in order. Each frame lights the edge that the record moves on, and names the record in `carries`.
- Draw only the parts and the data that the plan names. Do not add a store to fill the picture.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Source: "shopper". Processes: "checkout", "packing". Store: "orders database". Sink: "warehouse staff". Edges: "shopper>checkout" carries "order JSON", "checkout>orders database" carries "order row", "orders database>packing" carries "unpacked orders", "packing>warehouse staff" carries "pick list". The walk follows one order through the four edges.
- A hospital records system. Source: "lab analyser". Process: "result import". Store: "patient records". Sink: "ward doctor". Edges: "lab analyser>result import" carries "HL7 result message", "result import>patient records" carries "result row", "patient records>ward doctor" carries "flagged result". The walk follows one blood test result.

Database schemas. Use one when the question is how the stored data is shaped: the tables or the entities, and how they relate.
- Draw each table or entity as one `FlowNode(<id>, <table name>, <key columns>)`. The label is the table name. The detail is its key columns: the primary key, the foreign keys, and at most two more important columns.
- Draw each relation as one `FlowEdge(<from>, <to>, <cardinality and key>)`, for example "1–many via customer_id". Never leave `carries` empty.
- Draw only the tables that matter for the question, about eight at most. Draw only the tables and the relations that the plan names.
- This island writes no `Table`. When the columns are the point, put them in the node detail.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Nodes: "customers" (detail "id · email"), "orders" (detail "id · customer_id · status"), "order_items" (detail "order_id · product_id · quantity"), "products" (detail "id · price"). Edges: "customers>orders" carries "1–many via customer_id", "orders>order_items" carries "1–many via order_id", "products>order_items" carries "1–many via product_id".
- A hospital records system. Nodes: "patients" (detail "id · date_of_birth"), "admissions" (detail "id · patient_id · ward_id"), "wards" (detail "id · name"), "lab_results" (detail "id · admission_id · test_code"). Edges: "patients>admissions" carries "1–many via patient_id", "wards>admissions" carries "1–many via ward_id", "admissions>lab_results" carries "1–many via admission_id".

Flowcharts. Use one when the path of one case depends on a condition: a check that sends the case one way or the other, a retry after a failure, a loop that runs until a test passes. A state diagram shows what one thing is between events. A flowchart shows what one run does at each check.
- Give each `FlowNode` its `shape`: "start" for the first step, "end" for each last step, "decision" for a check, "store" for a place that a step reads or writes, and "box" (the default) for an action. The label of a decision is its question, for example "Card valid?".
- Each `FlowEdge` out of a decision is one branch. Its `carries` is the answer that takes it: "yes", "no", or the value that picks it.
- Draw each step and each check once. When the case passes a step or a check again (a repeat, a loop), draw one `FlowEdge` back to it, and let a later `Frame` light it again. Never draw one node for each pass. A check has one edge out for each answer, so the way on, the way back round and the way to stop are all drawn.
- Walk ONE real case from the start to an end, with one `Frame` for each step. At a decision, the frame lights the branch that the case takes, and the caption says why the case goes that way.
- When the other branch is the point, walk a second case down it as a second `Loop` over the same `Flow`, and put the two Loops in one `Variants`.
- Draw only the steps and the checks that the material names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A password reset form. Nodes: "request reset" (start), "email known?" (decision), "send link", "show the same message", "done" (end). From "email known?", "yes" goes to "send link" and "no" goes to "show the same message". The walk follows one unknown email down "no": the page says the same thing, so nobody learns which emails exist.
- A greenhouse heater. Nodes: "read temperature" (start), "below 18 °C?" (decision), "heater on", "wait 10 minutes", "heater off" (end). "yes" goes to "heater on", then "wait 10 minutes" goes back to "read temperature". The walk: 16 °C takes "yes"; after the wait, 19 °C takes "no".

Timelines. Use one when the point is when work happens and how long it takes, on one clock: the parts of one request, the stages of a job, the events before a failure.
- Draw one `Timeline`. Each lane is one part that works: a service, a thread, a worker or a person. Each `TimelineSpan(lane, label, start, end, kind)` is one piece of work on a lane, with its start and its end on the shared clock. Give the clock its unit, for example "ms", "s" or "min after 09:00": `Timeline(items, lanes, unit, title)`, where `items` lists the spans and the events.
- Draw a moment with no length as a `TimelineEvent(lane, label, at, kind)`, with its `kind`: "deploy", "config", "alert", "call", "wait", "error" or "neutral".
- Times come only from the plan's `trace`: a trace file, a benchmark result or a log of the repository. Copy each time exactly. Never invent a time, and never stretch one to fit.
- When the material gives the order of the messages but no times, draw a `Sequence` instead, and write `duration` "" for each message.
- Draw only the lanes and the events that the material names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A checkout request, from a trace. Lanes: "browser", "API", "payment service", "database". Spans: "API" 0–180 ms, "payment service" 20–150 ms, "database" 150–170 ms. The long payment span is the point: it holds the request for most of its time.
- An outage of a mail server, from its log. Unit: "min after 09:00". Events: "config change" at 2 (config), "disk full" at 40 (alert), "first bounced mail" at 41 (error). Span: "queue grows" from 5 to 41 on the lane "mail queue".

Trust boundaries and untrusted input. Use them when the question is about security: where data from outside is trusted, and where it can reach a dangerous call.
- On a data flow diagram, put the parts that one party controls in one group of the `Flow`, with `kind` "trust" and the party as its label, for example "user's browser" and "server". An edge that crosses a trust group is where a check belongs. The frame on that edge names the check, or says that the material shows none.
- A group with `kind` "boundary" draws the edge of one system. The people and the outside systems stay outside it.
- For untrusted input, walk ONE input from where it enters to the dangerous call: a database query, a shell command, a file path, a template or a deserializer. Write one `Frame` for each hop. Each caption says whether a check runs at that hop. The last frame lights the dangerous call. When the input crosses several services in time, draw the path as a `Sequence` in place of the `Flow`.
- Draw only the paths that the code shows. Do not call a path safe or open beyond what the material shows: say what was not checked.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A photo site. Trust groups: "user's browser" holds "upload form"; "server" holds "upload handler" and "file store". The walk follows one file name from the form to the call that writes the file. Key moment: the name becomes a disk path with no check.
- A shop's search box. The walk follows one search text from "search box" to "search handler" to "SQL query". Key moment: the handler joins the text into the query, so the text can change the query.

Which figure a repository gets:
- A repository with a database or a schema file gets a schema diagram of its main tables, from the plan's `schema`. Put it in `#cross-cutting`, after the list. Omit it when the plan has no `schema`.
- A repository whose question is where data goes gets a data flow diagram in `#walk`. Draw the `system_map` nodes of the walk with the tones above: `entry` and `external` nodes are sources and sinks, `module` nodes are processes, and `store` nodes are stores. Each edge carries its `label`. The walk follows one record.
- A scene whose action branches on a check inside one part gets a flowchart in `#walk`, after the walk, from the plan's `branches`. Omit it when the plan has no `branches`.
- A repository with measured times gets a `Timeline` in `#timeline`, from the plan's `trace`. A message of `sequence` with a `duration` passes it to its `SequenceMessage`.
- A plan with `trust` gets trust groups and boundary groups on the `Flow` of `#walk`, from `trust.zones`, and one walk for each item of `trust.paths` in `#hotspots`.

## Sections

1. #map
First one `Prose` of up to three short sentences, from the plan: the scene (`scene`, one user action), the main constraint (`tension.text`) and the idea (`eli5`). Leave the constraint out when the plan has none. When `tension.evidence` is a path or a doc place, add one `Evidence([<tension.evidence>])` line after it. At the quick depth, end the `Prose` with `back_to_scene`: the action enters at the top layer.
Then, when the instructions say the sketch is drawn, one `Prose` line: "The map is on the sketch." with a link that focuses the sketch. When they say it is not drawn yet, one `Prose` line that says the map of the layers is still being built; never say it is on the sketch. Add one `Term` for each layer name, with the layer's `purpose` as its meaning, when the reader may not know it. Write no `Flow` here.

2. #walk
Full depth only. First one `Flow` of the `system_map` nodes that the walk touches, with the same ids and the edges between them. Then `Loop(<action>, [<flow>], [<frames>], 0, "")`, with one `Frame` for each item of `walk.frames`.
Each frame's `lights` is a node id, or an edge as `"from>to"`. Pass a node id in the lit nodes, and an edge in the lit edges. Put the caption in the frame as the plan gives it.
Each frame with a `path` also gets a jump-in link to that `path`.
The frame that is the key moment keeps its caption from the plan.
After the `Loop`, one `Prose` with `back_to_scene`: how the parts explain the action the island opened with.
When the plan has `branches`, then one flowchart of the part `branches.part`: one `FlowNode` with its `shape` for each item of `branches.nodes`, one `FlowEdge` for each item of `branches.edges` with its `label` in `carries`, and one `Loop("Inside <the part's label>", [<flow>], [<frames>], 0, "")` with one `Frame` for each item of `branches.frames`. Add a jump-in link to `branches.path`.
Bicycle plays this walk with the voice and lights the same node or edge on the sketch. The person can stop it at any frame and ask.

3. #timeline
Full depth only. One `Sequence` of the `sequence` plan. Label each participant with the label of its node. Draw a message with a dashed line when `async` is true. Give each message its `duration` from the plan, or "" when the plan has none. Add the `path` of a message as its jump-in link.
When the plan has `trace`, then one `Timeline` of it: one lane for each item of `trace.lanes`, one `TimelineSpan` for each span and one `TimelineEvent` for each event, at its place on the clock in `trace.unit`, and the title from `trace.title`. Then one `Evidence([<trace.source>])` line. Write no `Timeline` without `trace`.

4. #layers
Full depth only. One `Variants`, with one variant for each item of `drill_down`. Name each variant with the layer name. Each variant holds one `Flow` of that layer's modules: one `FlowNode(<id>, <module name>, <purpose>)` per module, and one `FlowEdge` for each dependency between two modules of the layer. Below the variants, one `Evidence([<entry_file>, ...])` line with the entry files, so a click opens each.

5. #inventory
One `Flow` titled "Modules and what they depend on". One `FlowNode(<module>, <module>, <purpose>)` for each item of `inventory`; give tone `"accent"` to a module that has an `entry_point`. One `FlowEdge(<module>, <dependency>, "")` for each name in its `depends_on` that is also a module of the inventory. Skip a dependency on a module outside the inventory. Then one `Evidence([<entry_point>, ...])` line with the entry points that the plan gives.

6. #cross-cutting
One `ListBlock` with one `ListItem(<concern>, <how>)` for each item of `cross_cutting`, then one `Evidence([<evidence>, ...])` line. Omit the section when `cross_cutting` is empty.

7. #hotspots
One `TaggedItem(<severity>, <target>, <tone>)` for each item of `hotspots`, the worst first. The tone for `high` is `"warning"`, for `medium` is `"accent"`, and for `low` and `info` is `"neutral"`. The only tones are `neutral`, `accent`, `warning` and `good`. After each item, one `Prose` with `why` and one `Evidence([<evidence>])` line.
Then, for each item of `trust.paths`: one `Flow` of the `system_map` nodes that the path lights, in their trust groups, and one `Loop(<input> to <sink>, [<flow>], [<frames>], 0, "")` with one `Frame` for each item of its `frames`. Each caption names its `check`. Add a jump-in link to each frame's `path`.

8. #doc-drift
One `Callout("warning", <doc>, <text>)` for each item of `doc_drift`. The text is: "The {doc} says {claim}. The code does {reality}." Then one `Evidence([<evidence>])` line.

9. #start-here
One numbered `ListBlock` with one `ListItem(<path>, <reason>)` for each item of `start_here`, in plan order. Give the items no action. Then one `Evidence([<path>, ...])` line with the same paths, so a click opens each file. Never write a file path in `@OpenUrl`.

Mandatory: map, inventory, start-here
