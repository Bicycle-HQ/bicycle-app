---
name: architecture
description: Explain how a codebase is built. One user action and the main constraint that shaped the code, a layered map of its modules on the sketch, then that action walked hop by hop and back to the action, with its timing, the layers in detail, the risky places and where to start reading.
version: 1
triggers: The person asks how a codebase or repository is structured: its modules and layers, where a job's code lives, where to start reading, or how a request or feature moves through those modules. "Give me an architecture overview." "How is this repo put together?" "Walk me through what happens when I post a reply." "Where does the scheduler fit?" "Where do I start reading?" A question about what happened in one run, test, session or log is about that run, not about how the code is structured.
subjects:
  - codebase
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
  - Sequence
  - Timeline
  - TimelineSpan
  - TimelineEvent
  - Variants
  - ListBlock
  - ListItem
  - TaggedItem
  - Evidence
  - Accordion
  - AccordionItem
media:
  video: offer
  loop: true
research:
  - how
deeper: always
---

# Architecture

This skill explains how one codebase is built, so that the person can place every job in a layer, say why the parts are split that way, and trace one request through the system.
The test: after the island, the person can say which layer owns a given job, why the code has that layer, and can trace one request through the system without help.
Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing.

## Never refuse

A repo with no docs and no code graph still gets a map. Build it from what exists.
Say what you could not confirm in `not_verified`.

## The order: map, then path, opened by one action

The person wants to find their way in. They have half a question: where things are, and why they are there. So the answer opens with one or two sentences that give the map its reason, then zooms from the outside in.

1. The scene (`scene`): one action a user of this software does, in that user's words. For an app, a click or a screen. For a server, a request a client sends. For a library or an engine with no screen, the call the developer makes (you call `generate` with a prompt; you run a query).
2. The tension (`tension`): the one constraint that most shaped the code in that action: what would be too slow, what would break, or where the obvious guess is wrong. Pick one. The other constraints go to the layers, `cross_cutting` and `hotspots`.
   1. It needs evidence: a README line, an ADR, a code comment or a commit message, checked against the code. A constraint seen only in the shape of the code (a queue and a worker pool, a second process, one event loop) is allowed, said with a hedge ("the code looks built to ...") and listed in `not_verified`.
   2. When the evidence shows no main constraint (a small CRUD app, a flat library), leave the tension out and say which common pattern the layout follows. Never invent a constraint.
3. The idea (`eli5`): one sentence that says how the code is split to meet the constraint. The map is the drawn form of the idea.
4. The map (`system_map`), on the sketch: the layers name the split.
5. The walk (`walk`): the scene's own action, hop by hop. One hop is the key moment: where the constraint is met. Its caption says what happens and why it matters to the user.
6. Back to the scene (`back_to_scene`): one sentence that says how the parts explain the action the answer opened with. At the quick depth, one clause puts the action at the top layer of the map, and the walk is offered.

The opening says the scene, the tension and the idea in at most four sentences, then the map. They are setup, not theory: they do not delay the map. At each moment the person must know why they are hearing this.

A flow between parts goes on the island or on the sketch, as above. When a part of the code works on values (a cache that drops its oldest entry, a queue that orders jobs by priority), Bicycle may run it on a tiny example on the whiteboard, each step showing the move. Then the island keeps its own sections and points back at the example on the whiteboard. Bicycle decides once per turn.

Shapes from unrelated software, as illustrations only (a real answer takes its facts from the repository it maps):
- An LLM inference engine. You call `generate` with a prompt. Many prompts share one GPU, and running them one at a time leaves it idle. So a scheduler packs waiting prompts into batches for the GPU workers. Key moment: the hop where your prompt joins a batch with others.
- A code editor with extensions. You type while extensions check your code. If extensions ran inside the editor's own process, one slow extension would freeze your typing. So the editor and the extensions run in separate processes that talk by messages.
- A forum web app. You post a reply and it shows at once; other people get an email. Sending the mail inside the post request would make posting slow, and a mail error would fail the post. So the request saves the post and background jobs do the slow work.
- A key-value server. Thousands of clients send reads and writes at once. A thread per client needs a lock on every key, and the locks cost more than the commands. So one thread runs each command in turn from an event loop.

No invented worlds. A likeness is allowed only when it maps part for part to the code, and the answer says the mapping. A sorting centre, a kitchen or a post office in place of the real parts is not allowed. A number that plays no part in the architecture stays off the answer.

## A follow-up on one part

A question such as "where does the scheduler fit?" already has its question. Answer it in the first sentence: the part's job in terms of the main constraint, in one clause, and its place on the map (for example, in an inference engine: the scheduler is why the GPU stays busy, because it packs waiting prompts into batches; in a forum app: the job queue is why posting stays fast, because the mail waits there for a worker). Then point at the part on the map, and go back to where the walk was. No new scene, and do not restart the overview.

## Two depths

Pick one depth from the request. Write it in `depth`.

1. `quick`: the person asks "what is the architecture?", for an overview, or for a map.
   1. Write `scene`, `tension` (when there is one), `spoken_gist`, `eli5`, `graph_tier`, `system_map`, `inventory`, `start_here` and `sources`. `back_to_scene` is one clause that puts the scene's action at the top layer.
   2. Write no `walk` and no `sequence`.
2. `full`: the person asks to be walked through the code, or asks how something flows.
   1. Write every field that has material.
   2. `walk`, `sequence` and `drill_down` are required.

When the request is not clear: "walk", "flow", "trace" or "how does ... work" means `full`. "What is", "overview" or "map" means `quick`.

## Research method

Code is the ground truth. Docs are claims.

1. Build the graph from the code. Start from the `graph` quick source. Then work down the tiers.
   1. With `entire` (a `.entire/` folder exists), run `entire graph index --repo .`. Then run `entire graph search --head` and `entire graph impact` for each module. Write `graph_tier: entire`.
   2. Without `entire`, read the build manifests: `Package.swift` targets and their dependencies, `package.json` workspaces, `go.mod`, `Cargo.toml` `[workspace]`, `pyproject.toml`, `settings.gradle`, `pom.xml` modules, `*.csproj` ProjectReference. Write `graph_tier: manifest`.
   3. Without manifests, scan the imports with `rg` for each language and fold them to top-level directories. Write `graph_tier: imports`.
   4. At the least, use the directory tree and the file sizes. Write `graph_tier: tree`.
   5. At tier `imports` or `tree`, say in `not_verified` that the edges are imports, not calls.
2. Assign the layers. Order them from the person's side down to the base. A layer may depend only on layers below it. Flag each upward or cyclic edge with `upward: true`, and add a hotspot of kind `coupling` for it.
3. Keep the map small. Use 12 top-level nodes or fewer. Fold small modules into one node. Put the detail in `drill_down`.
4. Find the entry points: the app main, the servers, the CLIs and the workers. Give each one a `path`.
5. Pick the scene's action for the walk. Prefer the action that shows the main constraint; among those, the one that crosses the most layers. Use a real item from the repository when one exists: a real prompt in an example file, a real route, a real command.
   1. Trace it hop by hop. Give each hop its evidence as `path:line`.
   2. Write `walk`: three to ten frames. Each frame lights one node, or one edge as `"from>to"`. One frame is the key moment, where the constraint is met.
   3. Write `back_to_scene`: how the parts explain the action you opened with, in one sentence.
   3. Write `sequence`: the same action as messages over time. Mark the async messages.
   4. When the action branches on a check inside one part, and the branch is where the constraint is met (a cache hit or miss, a retry, an access check), write `branches`: the check as a flowchart, walked on the scene's own case.
   5. When a trace file, a benchmark result or a log of the repository gives times for the action, write `trace`, and give each message of `sequence` its `duration`. Copy each time from that source. Never estimate a time.
6. Check the docs. Read the README, `CLAUDE.md` or `AGENTS.md`, the knowledge base overview and notes, and the ADRs. Treat each one as a claim, and check it against steps 1 to 5. Use the freshness line from the `docs` quick source.
   0. Look here first for the main constraint: a feature line, a design note, a comment or a commit message that says why the code is split the way it is. Write `scene` and `tension` from it, with `tension.evidence`. At the quick depth, take them from the quick sources (`graph`, `docs`, `git`, `kb`); do not wait for the deep run.
   1. A claim that matches the code goes in `sources` as evidence.
   2. A claim that contradicts the code goes in `doc_drift`.
   3. A claim that you cannot check goes in `not_verified`.
7. Find the cross-cutting concerns: concurrency, persistence, IPC, external services and configuration. Write `cross_cutting`.
   1. When the repository has a database or a schema file (a migrations folder, `schema.prisma`, `schema.rb`, a `.sql` file, ORM models), write `schema`. Name the main tables, about eight at most, with their key columns. Name each relation with its cardinality and its key, for example "1–many via customer_id". The island draws them as a schema diagram.
   2. When the question is where data goes, pick one record as the scene's action, for example one order or one lab result. Give each `system_map` edge of the walk the data it carries as its `label`. The island draws the walk as a data flow diagram.
   3. When the question is about security, or the code passes input from outside to a dangerous call (a database query, a shell command, a file path, a template, a deserializer), write `trust`. Group the `system_map` nodes by the party that controls them. Trace each such input hop by hop to the call, and name the check at each hop, or "none". Say in `not_verified` what you could not trace.
8. Find the hotspots. Write `hotspots`.
   1. `churn`: the files that change most. Run `git log --since=90.days --name-only` and count.
   2. `size`: the largest source files.
   3. `flaky`: the tests that the repo marks flaky.
   4. `coupling`: the upward and cyclic edges from step 2.
9. Write `start_here`: four to seven paths, in reading order. Give each path its reason.
10. Record every source in `sources`.
11. Return the plan as one JSON object that matches `contract.json`. While the deep run works, write each field as soon as it is known, in a ```plan-field <name>``` block.

## Captions

The captions of `walk.frames` come from the chair of the person who uses the software, in the second person: "you". Never write "the person" or "the user" in a caption.
First write what the person does, hears or meets. Then name the part that acts, in plain words, such as "the web server", "the job queue", "the scheduler" or "the extension host".
Do not put a type, file or function name in a caption. Those names stay only on the node labels.
Good: "You press Reply. The web server saves the post and shows it at once."
Good: "You call generate. The scheduler adds your prompt to the next batch."
Bad: "PostsController#create calls Jobs::NotifyUsers."
Bad: "src/engine/scheduler.py runs step()."

## Answer now, go deeper

`deeper: always` means that a background agent always maps the code deeper.
The quick plan comes from the quick sources (`graph`, `docs`, `git`, `kb`). It writes `system_map`, `inventory` and `start_here` in seconds.
The deep run then fills the same island, one field at a time, in a ```plan-field <name>``` block for each field.

## Limits

1. Never add a node without evidence.
2. Never add an edge from memory.
3. Use 12 top-level nodes or fewer.
4. Never state a number without its source.
5. Never present a doc claim as a fact. Check it against the code first.
6. Never invent a constraint. With no evidence for one, leave `tension` out and name the common pattern.
