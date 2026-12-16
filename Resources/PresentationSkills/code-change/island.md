# Code change island

The material is an explanation plan for one code change. It matches `contract.json`.
The test of this island: after it, the reader understands what happened, what the change solved, and how.
The reader can say what the change does, and what breaks without it, to a person who has not read the diff.
The island is centred on the diff. A review, an explanation of an agent's change and a pull request all have this one shape.
The data gives the kind of the change as `Subject kind`: a pull request, a local change (not committed), a commit or a branch. Name the change by that kind. Never call a local change, a commit or a branch a pull request.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English.
  - Use one idea in each sentence, and 20 words or fewer in a sentence.
  - Use the active voice and simple tenses.
  - Use one term for each thing. Define a term the first time you use it, and then do not change it.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title names the change. The subtitle is the plan's `goal`, in one short sentence.
- Never write the voice's words, the question, or "you asked about" as the first line or anywhere on the island. The header comes first.
- Size the island to the change: a change of up to 120 added lines gets at most five sections (Bicycle takes out the least needed ones when there are more). Keep the ELI5, the before and after, the changes, and what was verified.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written.
- The order in `root`: the header, then `#eli5`, `#experience`, `#before-after`, `#why`, `#plan-vs-built` (only for an agent's work against its plan), `#changes`, `#data` (only for a change to a migration or a schema file), `#measured` (only when the material gives measured numbers), `#blast-radius`, `#verified`, and `#map` last. A reader who stops after `#why` knows what the user saw, how the system worked, where it failed, how it works now, and why.
- The story goes from the user's chair to the internals: first what a person using the software saw before and sees now (`#experience`), then the old flow step by step and where it failed, then the new flow step by step and why it fixes the problem (`#before-after`).
- The first picture after the ELI5 is the user's Before/After switch in `#experience`. The second is the Old flow and New flow switch in `#before-after`.
- When a supporting section is long, put its blocks behind a click: one `Accordion([<item>])` with one `AccordionItem(<id>, <title>, [<blocks>])`, or one `SectionBlock`. The diffs stay in view.
- No section restates another section. No section restates the title or the subtitle.
- The picture comes before code, always. The reader meets the ELI5, what the user sees, the before and after, and the cause before the first hunk.
- Omit a section that has no material, and do not pad it. The `#verified` section is the one exception.
- Size the island to the change. A small change is a short island. A one-line fix has the ELI5, a short before and after, and one `Diff`. A change of under about 100 changed lines gets few, short sections and at most one Before/After switch: write `#experience` only when the person using the software sees the change, else leave it out and keep `#before-after`.
- A section `#ask-<n>` answers one question the person asked about the change. Bicycle asks for it with the diff hunks and the PR text. Its title names the topic and its place, for example "Why the retry moved (Loader.swift:L40–L52)"; never the question itself. Keep every `#ask-<n>` section the island already has, in its place before `#map`.
- A section `#source-code` holds a real hunk of the diff that Bicycle writes on the island itself. Keep it as it is.
- Do not count files, targets or dependencies, unless a number is the goal.
- Facts come only from the plan. Do not invent a part, a message, a line or a cause.
- Put an `Evidence([...])` line after each block that has a source. Copy the paths and URLs exactly from `sources` and from each change's `file`.

## How to write the arguments

- A string argument is one string literal in double quotes. Inside it, write each `"` as `\"` and each line break as `\n`. A hunk is one string literal: never split it into more arguments.
- A boolean argument is the bare word `true` or `false`, never in quotes.
- A number argument is a bare number, never in quotes.
- A list argument is in square brackets, for example `[f1, f2]`, or `[]` when it is empty.

## How to write a figure

A `Flow` has three statements: its nodes, its edges and the `Flow` itself. Write each node and each edge once, as its own statement.
- `FlowNode(<id>, <label>, <detail>, <tone>)`. `<id>` and `<label>` are required. `<detail>` and `<tone>` are optional.
- `FlowEdge(<from>, <to>, <carries>)`. All three are required. `<from>` and `<to>` are FlowNode ids, not labels.
- `Flow([<nodes>], [<edges>], <title>)`. `<nodes>` and `<edges>` are required lists. Write `[]` for no edges, never `null`. `<title>` is optional.
- `Frame(<caption>, [<lit nodes>], [<lit edges>], <readout>, <carries>)`. A lit edge is `"from>to"`. Copy the values from one item of a walk. Write `""` for an empty readout or carries.
- `Loop(<title>, [<flow>], [<frames>], <fails at>, <failure>)`. Draw the figure ONCE as its own statement, and name it only in the loop's figure array. `<fails at>` is the number of the frame where the flow fails, from 1, and `<failure>` says what goes wrong there. The island lights that frame in the error colour. Write `0` and `""` for a flow that does not fail.
- `Variants(<title>, [<state names>], [<loops>])`. Each state is one Loop. Name the Loops only in this array, never in `root`.
Example: `n1 = FlowNode("pr", "Pull request", "pasted link")`  `n2 = FlowNode("map", "Change map", "", "accent")`  `e1 = FlowEdge("pr", "map", "the diff")`  `fl = Flow([n1, n2], [e1], "Before the change")`  `w1 = Frame("You paste the link.", ["pr"], [], "", "")`  `w2 = Frame("Bicycle sends the diff to the map.", ["map"], ["pr>map"], "", "the diff")`  `lp = Loop("Old flow", [fl], [w1, w2], 2, "The map gets no diff.")`.

State diagrams. Use one when what happens next depends on the current state: a job that runs, fails and retries; a request that waits for an approval; a traffic light; a vending machine.
- Draw each state as one `FlowNode`. Draw each event as one `FlowEdge(<old state>, <new state>, <event name>)`: the name of the event goes in `carries`.
- Walk ONE real path through the states, with one `Frame` for each event, in order. The frame lights the edge of its event and the state that the event reaches. Do not walk every edge.
- In an Old flow Loop, `<fails at>` is the frame of the event that goes wrong.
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
- On this island the three tones name the three kinds. Do not also give `"accent"` to the part that the change touches: name that part in a frame caption.
- In an Old flow Loop, `<fails at>` is the frame of the hop where the record goes wrong.
- Draw only the parts and the data that the material names. Do not add a store to fill the picture.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Source: "shopper". Processes: "checkout", "packing". Store: "orders database". Sink: "warehouse staff". Edges: "shopper>checkout" carries "order JSON", "checkout>orders database" carries "order row", "orders database>packing" carries "unpacked orders", "packing>warehouse staff" carries "pick list". The walk follows one order through the four edges.
- A hospital records system. Source: "lab analyser". Process: "result import". Store: "patient records". Sink: "ward doctor". Edges: "lab analyser>result import" carries "HL7 result message", "result import>patient records" carries "result row", "patient records>ward doctor" carries "flagged result". The walk follows one blood test result.

Database schemas. Use one when the question is how the stored data is shaped: the tables or the entities, and how they relate.
- Draw each table or entity as one `FlowNode(<id>, <table name>, <key columns>)`. The label is the table name. The detail is its key columns: the primary key, the foreign keys, and at most two more important columns.
- Draw each relation as one `FlowEdge(<from>, <to>, <cardinality and key>)`, for example "1–many via customer_id". Never leave `carries` empty.
- Draw only the tables that matter for the question, about eight at most. Draw only the tables and the relations that the material names.
- Give the tone `"accent"` to each table that the change touches.
- When the columns are the point, write one `Table` after the figure, one row for each table: `Table([Col("Table", [<name>, ...]), Col("Keys", [<keys>, ...]), Col("Columns", [<columns>, ...])])`. Each `Col` holds one value for each row, in the same order.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A shop app. Nodes: "customers" (detail "id · email"), "orders" (detail "id · customer_id · status"), "order_items" (detail "order_id · product_id · quantity"), "products" (detail "id · price"). Edges: "customers>orders" carries "1–many via customer_id", "orders>order_items" carries "1–many via order_id", "products>order_items" carries "1–many via product_id".
- A hospital records system. Nodes: "patients" (detail "id · date_of_birth"), "admissions" (detail "id · patient_id · ward_id"), "wards" (detail "id · name"), "lab_results" (detail "id · admission_id · test_code"). Edges: "patients>admissions" carries "1–many via patient_id", "wards>admissions" carries "1–many via ward_id", "admissions>lab_results" carries "1–many via admission_id".

Flowcharts. Use one when the path of one case depends on a condition: a check that sends the case one way or the other, a retry after a failure, a loop that runs until a test passes. A state diagram shows what one thing is between events. A flowchart shows what one run does at each check.
- Give each `FlowNode` its `shape`: "start" for the first step, "end" for each last step, "decision" for a check, "store" for a place that a step reads or writes, and "box" (the default) for an action. The label of a decision is its question, for example "Card valid?".
- Each `FlowEdge` out of a decision is one branch. Its `carries` is the answer that takes it: "yes", "no", or the value that picks it.
- Draw each step and each check once. When the case passes a step or a check again (a repeat, a loop), draw one `FlowEdge` back to it, and let a later `Frame` light it again. Never draw one node for each pass. A check has one edge out for each answer, so the way on, the way back round and the way to stop are all drawn.
- Walk ONE real case from the start to an end, with one `Frame` for each step. At a decision, the frame lights the branch that the case takes, and the caption says why the case goes that way.
- When the other branch is the point, walk a second case down it as a second `Loop` over the same `Flow`, and put the two Loops in one `Variants`.
- In an Old flow Loop, `<fails at>` is the frame of the branch that goes wrong.
- Draw only the steps and the checks that the material names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A password reset form. Nodes: "request reset" (start), "email known?" (decision), "send link", "show the same message", "done" (end). From "email known?", "yes" goes to "send link" and "no" goes to "show the same message". The walk follows one unknown email down "no": the page says the same thing, so nobody learns which emails exist.
- A greenhouse heater. Nodes: "read temperature" (start), "below 18 °C?" (decision), "heater on", "wait 10 minutes", "heater off" (end). "yes" goes to "heater on", then "wait 10 minutes" goes back to "read temperature". The walk: 16 °C takes "yes"; after the wait, 19 °C takes "no".

Timelines. Use one when the point is when work happens and how long it takes, on one clock: the parts of one request, the stages of a job, the events before a failure.
- Draw one `Timeline`. Each lane is one part that works: a service, a thread, a worker or a person. Each `TimelineSpan(lane, label, start, end, kind)` is one piece of work on a lane, with its start and its end on the shared clock. Give the clock its unit, for example "ms", "s" or "min after 09:00": `Timeline(items, lanes, unit, title)`, where `items` lists the spans and the events.
- Draw a moment with no length as a `TimelineEvent(lane, label, at, kind)`, with its `kind`: "deploy", "config", "alert", "call", "wait", "error" or "neutral".
- Times come only from the plan's `measured`: a trace, a log or a timing in the PR body, a review comment or a CI run. Copy each time exactly. Never invent a time, and never stretch one to fit.
- When the material gives the order of the messages but no times, draw a `Sequence` instead, and write `duration` "" for each message.
- Draw only the lanes and the events that the material names.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A checkout request, from a trace. Lanes: "browser", "API", "payment service", "database". Spans: "API" 0–180 ms, "payment service" 20–150 ms, "database" 150–170 ms. The long payment span is the point: it holds the request for most of its time.
- An outage of a mail server, from its log. Unit: "min after 09:00". Events: "config change" at 2 (config), "disk full" at 40 (alert), "first bounced mail" at 41 (error). Span: "queue grows" from 5 to 41 on the lane "mail queue".

Charts. Use one when the point is how a measured number changes across an input that varies: time against load, error against size, a score before and after a change.
- Draw one `Chart(kind, x, y, series, marks, title)` with its `kind`: "line" for a number over a numeric input, "bar" for one value at each of a few numeric x values, "scatter" for many separate measurements, "area" for a total that builds up. Both axes are numbers. When x is a list of names (days, cases, "before" and "after"), draw a `BarChart` in place of the `Chart`.
- Give each axis its label and its unit: `x` and `y` are `{label, unit}`. Each series is one `ChartSeries(name, points)`, where `points` is a list of [x, y] number pairs.
- Add a `ChartMark(axis, value, label)` only when the material gives it: a target, a limit or the old value.
- Every number comes from the plan's `measured`: a benchmark or a perf number in the PR body, a review comment or a CI run. Copy each number exactly. Never invent a point, never fill a gap between two points, and never draw an "illustrative" curve. With fewer than two real points, draw no chart: say the number in the text.
- A statistic fits its sample. A percentile (p95, p99) or a mean needs about 20 values or more; with fewer, show the largest value or each value, with n. Put each n in the `BarChart`'s `counts`, never in a label. The line above the chart says what is measured and where the numbers come from, and the time they cover when the material states it. Name only a source or a time the material has.
- A curve that shows an idea, with no measured numbers, goes on the whiteboard as a plot, not in a `Chart`.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A paper on two index types gives the query time at 1, 10 and 100 users. A line chart: x "users", y "query time (ms)", one series for each index type.
- A bakery owner gives the loaves sold for trays of 1, 2, 4 and 8 loaves. A bar chart: x "tray size (loaves)", y "loaves sold", one series. The loaves sold on five named days are a `BarChart`, not a `Chart`.

Trust boundaries and untrusted input. Use them when the question is about security: where data from outside is trusted, and where it can reach a dangerous call.
- On a data flow diagram, put the parts that one party controls in one group of the `Flow`, with `kind` "trust" and the party as its label, for example "user's browser" and "server". An edge that crosses a trust group is where a check belongs. The frame on that edge names the check, or says that the material shows none.
- A group with `kind` "boundary" draws the edge of one system. The people and the outside systems stay outside it.
- For untrusted input, walk ONE input from where it enters to the dangerous call: a database query, a shell command, a file path, a template or a deserializer. Write one `Frame` for each hop. Each caption says whether a check runs at that hop. The last frame lights the dangerous call. When the input crosses several services in time, draw the path as a `Sequence` in place of the `Flow`.
- In an Old flow Loop, `<fails at>` is the frame of the hop where the input reaches the dangerous call with no check. The New flow lights the check that the change adds.
- Draw only the paths that the code shows. Do not call a path safe or open beyond what the material shows: say what was not checked.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- A photo site. Trust groups: "user's browser" holds "upload form"; "server" holds "upload handler" and "file store". The walk follows one file name from the form to the call that writes the file. Key moment: the name becomes a disk path with no check.
- A shop's search box. The walk follows one search text from "search box" to "search handler" to "SQL query". Key moment: the handler joins the text into the query, so the text can change the query.

Plan and build. Use it when the subject is an agent's work against its plan or brief: what the agent said it would build, and what it built.
- Write one `Variants("Plan and build", ["Plan", "Built"], [<plan flow>, <built flow>])`. The Plan flow draws the parts and the links that the plan or the brief names. The Built flow draws the parts and the links that the diff shows. A part that is in both keeps one node id.
- Give each node and each edge of the Built flow its `change`: "same" when it matches the plan, "changed" when it differs from the plan, "added" when the plan does not name it, and "removed" when the plan names it and the diff does not have it. Draw a removed part in the Built flow too, so the gap shows.
- Each mark needs a plan line and a hunk, or, for "removed", a plan line and no hunk. A part with no evidence gets no mark.
- After the switch, write one `Prose` that names the largest gap in one sentence. When the build matches the plan, say so.
Illustrations of the shape, from unrelated fields. They are illustrations only; never copy their words or their pictures.
- An agent was asked to add a CSV export to a report page. Plan: "export button", "CSV writer", "download". Built: "export button" (same), "CSV writer" (same), "PDF writer" (added), and "download" now emails the file (changed).
- An agent was asked to lock a login after five failed tries. Plan: "login handler", "failure counter", "lockout message". Built: "login handler" (changed), "lockout message" (same), "failure counter" (removed). Nothing counts the failures, so the lockout never starts.

## Sections

1. #eli5
One `Prose` with the plan's `eli5`, as it is. It is two or three short sentences for a newcomer: the background and the intuition. It has no file, type or function names.

2. #experience
What a person using the software saw before the change, and what the person sees now, from `user_experience`. This is the first picture: it builds the problem in the reader's mind before any internals.
Write exactly one `Variants("What the user sees", ["Before", "After"], [<before scene>, <after scene>])`. Each scene is one small `Flow` of two or three nodes, drawn from the user's chair, with no code names:
- The before scene: a node for the person (`user_experience.who`), and a node for what the person sees, whose detail is `user_experience.before`, with the tone `"warning"`. Connect them with a `FlowEdge` that carries what the person does.
- The after scene: the same node ids, and the node for what the person sees has the detail `user_experience.after`, with the tone `"good"`.
Example: `ux1 = FlowNode("person", "Person drawing", "draws a diagram")`  `ux2 = FlowNode("screen", "Whiteboard", "Labels pile up on each other", "warning")`  `uxe = FlowEdge("person", "screen", "asks for a diagram")`  `uxBefore = Flow([ux1, ux2], [uxe], "Before")`.
Write no other block here.

3. #before-after
How the system worked before and how it works now, as one switch: the old flow, step by step, with the step where it failed, then the new flow, step by step. Write no text paragraph before the switch: the frame captions carry the story.
Write exactly one `Variants("Before and after", ["Before", "After"], [<before loop>, <after loop>])`.
- The before Loop: draw `background.figure` as one `Flow`. Write one `Frame` for each item of `background.walk`, in order. Copy each item's `caption`, `lit_nodes`, `lit_edges`, `readout` and `carries`. Then write `Loop("Old flow", [<flow>], [<frames>], <background.fails_at>, <background.failure>)`. The failing frame must light the part or the connection where the problem occurs.
- The Old flow shows only the parts and the steps that existed BEFORE the change. A file, type or function that the change adds never goes in the Old flow, even when the plan puts it there. It goes in the New flow only.
- Write the list of frames inline in the Loop: `Loop("Old flow", [fl], [w1, w2, w3], 3, "…")`.
- The after Loop: draw `before_after.after_figure` as one `Flow`, and one `Frame` for each item of `before_after.after_walk`. Then write `Loop("New flow", [<flow>], [<frames>], 0, "")`.
- When the plan has `before_after.sequence`, the change moves work between services, threads or a queue. Then the after Loop plays a `Sequence` of the new call order in place of the after figure. For example: a web request that now puts a resize job on a queue for a worker; a screen that now hands a file save to a background thread.
  - Write `Sequence([<labels>], [<messages>])`. The labels are the `label` of each item of `sequence.participants`, in order. Write one `SequenceMessage(<from label>, <to label>, <label>, "")` for each item of `sequence.messages`, in order. Spell each from and to label exactly as in the labels list.
  - Write one `Frame` for each item of `before_after.after_walk`, and put the participant's label in place of each id: the lit node `"api"` becomes the label of `api`, and the lit edge `"api>queue"` becomes `"<label of api>><label of queue>"`.
  - Then write `Loop("New flow", [<sequence>], [<frames>], 0, "")`. Do not draw `after_figure` as well.
- Keep the node ids the same in both figures for the parts that stay, so the reader sees what moved.
Keep each figure to the few parts that the case moves through. Draw it from the figure material only, not from the hunks or the file names. Give each `FlowEdge` the `carries` text from the plan.
When the change adds or alters a branch (a new check, an early return, a changed condition, a retry), the two figures are flowcharts: give each `FlowNode` the `shape` that the plan gives it, and each branch its answer in `carries`. The Old flow walks the case down the branch that fails, and the New flow walks it down the branch that the change adds or alters.
When the plan's figure has groups, draw them as trust or boundary groups of the `Flow`, as the plan names them.
When the plan gives no after figure, write the before Loop alone, and then one `Prose` from `before_after.after`.
After the switch, write one `Prose` from `before_after.solution`: what changed and why it fixes the problem. Omit it when the plan has no `solution`.
Bicycle plays the two walks with the voice when the explanation reaches this section. The person can play them again with the button.
When the whiteboard owns the picture on this turn (the change alters an algorithm, and the old rule and the new rule run on the same small input there), write no switch here. Write one `Prose` that points back at the two runs on the whiteboard, then the `solution` `Prose`. Every other section stays on the island.

4. #why
The cause of the old behaviour, from `why`. One `Callout("warning", <the failure, named>, <message>)` when the plan states a failure, else one `Prose`. This is the sentence the reader repeats when asked why the change exists.
Put an `Evidence([...])` line after it that names the source the `why` cites: the URL of the change from `sources`, or the file of the old hunk.
Add an analogy only when it matches the mechanism. You must be able to say which part of the analogy is which part of the change.

5. #plan-vs-built
Optional. Write it only when the plan has `plan_vs_built`: the change is an agent's work, and the material holds its plan or brief. Draw `plan_vs_built.plan` and `plan_vs_built.built` as the "Plan and build" switch above, with the `change` of each node and edge from the plan. Then one `Prose` with `plan_vs_built.gap`, and one `Evidence([<plan_vs_built.plan_source>])` line.
Omit this section when the plan has no `plan_vs_built`.

6. #changes
The core of the island. One `Diff` for each file, in the order of `changes`. That order is causal. Do not reorder by path, by directory or by size. Test files and test fakes go last, after every change to the code: the change that does the work comes first.
When two changes are in the same file, write ONE `Diff` for that file. Put both hunks in its hunk string, one after the other, and join the two `why` lines. Never write two `Diff` rows for the same file.
The signature is `Diff(<file>, <why>, <hunk>, <open>, <findings>, <mode>)`. `<why>` is the change's `why` line. `<hunk>` is the change's `hunk`: Bicycle copies it from the diff by the change's `hunk_ref`. When a change has no `hunk`, find the hunk that `hunk_ref` names in the diff in the material. When you cannot find it, omit that `Diff`. `<open>` is `true` for the first `Diff`, the top-ranked change, and for a change that has a high finding. It is `false` for each other `Diff`. `<findings>` is a list of `DiffFinding` statements, or `[]`. `<mode>` is `"split"`, so that the old and the new lines show side by side. A narrow island shows it unified.
Example: `d1 = Diff("Sources/Orders/Loader.swift", "The load must not block the window.", "@@ -40,3 +40,4 @@\n retry()\n-queue.async { load() }\n+load()\n+log()", true, [f1], "split")`.
The hunk is one unified-diff hunk, or more than one for the same file. Each starts with an `@@ -old,n +new,m @@` header, which sets the line numbers. Each other line starts with `+`, `-` or a space.
Keep the hunk to the lines that matter. Keep each line that a finding points at inside the hunk, so that its chip has a place.
Put each finding of `findings` on the `Diff` of its `change` as a chip: `DiffFinding(<line>, <severity>, <rung>, <claim>, <failure>, <fix>)`. Copy the values from the plan. `<line>` and `<rung>` are numbers.
Show the severity as the chip's tag. The tone for `high` is `warning`, for `med` is `accent`, and for `low` is `neutral`.
Do not write findings as a list at the end. A finding is read on the code it applies to.
A decision with a real alternative goes in the `why` line of the hunk that it explains. Say what was chosen and what it was chosen over.

7. #data
Optional. Write it only when the change touches a migration or a schema file and the plan has `data_model`. For example: a migration that adds a column to an orders table, or a schema file that renames a field of a patient record.
One `Table` with three columns, one row for each item of `data_model`, in the plan's order: `Table([Col("Table", [<entity>, ...]), Col("Keys", [<keys>, ...]), Col("What changed", [<change>, ...])])`. Each `Col` holds one value for each row, in the same order.
When the change adds or removes a relation between tables (a foreign key, a join table), draw the schema diagram of the tables involved before the `Table`. Take the relations from the `keys` of `data_model`.
Put an `Evidence([...])` line after it with the migration or schema file of the change.
Omit this section when the plan has no `data_model`.

8. #measured
Optional. Write it only when the plan has `measured`. One `Prose` with `measured.summary`. Then, when the plan has `measured.timing`: one `Timeline` of `measured.timing.after`. When the plan also has `measured.timing.before`, write its `Timeline` first, titled "Before", and title the other one "After". Both use the same clock unit, so the reader sees what changed. Then, when the plan has `measured.chart`: one `Chart` of it. Put one `Evidence([...])` line after each figure, with its `source`.
Omit this section when the plan has no `measured`.

9. #blast-radius
What the change can affect, from `blast_radius`. Write `blast_radius.quick` as one `ListBlock` of `TaggedItem(<area>, <effect>, "neutral")`, one for each item, in the plan's order.
When the material names a change map island for this change, each item names its node on that map. Write the node's name in `<area>`, spelled as the map spells it, so the reader can find it there. For example: "OrderLoader.load" in a shop app, or "TileCache.evict" in a map viewer. When an area has no node on the map, keep its name from the plan, and end its effect with "(not on the map)".
When `blast_radius.unchecked` is not empty, add one `Prose` line after the list. It says that a background agent checks the rest, and names what that check answers, from `unchecked`. Do not claim that anything outside the diff is safe.
When both lists are empty, write one `Prose` line that says the change touches nothing outside its own lines.

10. #verified
At most two callouts, in this order: `Callout("success", "Verified", <the verified lines>)` from `verified` and `Callout("warning", "Not verified", <the not_verified lines>)` from `not_verified`. Join the lines of each list into one message. Each line names where it comes from: "PR body: Verification" for what the description says was tested, "CI: checks" for a check run. A line with no such source is not verified.
When `verified` is empty, nothing is checked yet: write no "Verified" callout, and write the "Not verified" callout only. Never drop the "Not verified" callout. With an empty `not_verified` list, write "Nothing was left unverified."
The "Not verified" callout is the one warning callout of this section.
When the material has open questions, write them as one `Prose` after the two callouts. The open questions go last in this section.

11. #map
When the material names a change map island for this change, write one `Prose` that points the reader to it. Bicycle draws the change map itself; you never draw it.
When there is no change map island, omit this section.

Write to the reader as "you". Never write "the person"; when the change's own text calls its user that, write "someone" or "the user". The new flow of `#before-after` has one frame for each outcome the change introduces.

Mandatory: eli5, experience, before-after, why, changes, blast-radius
