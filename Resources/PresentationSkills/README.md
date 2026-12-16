# Skill packs

A skill pack is a folder of files: `SKILL.md`, `contract.json`, `island.md`, and the prompt files the contract names. Bicycle has one set of mechanics. A pack opts into each mechanic with a field in its contract. No Swift rule names a pack. The subject in play picks the pack through the pack's `subjects`.

Shared folders: `_layers/<id>.md` is a layer that any pack takes by listing `<id>` in `layers`. `_research/<id>.md` is a research method that `SKILL.md` lists under `research`.

| Shared layer | What it writes |
| --- | --- |
| `code` | Short runnable code, walked line by line over the same example. |
| `math` | The math of the example: what stays true (naming an item or readout of the example), the formula or pseudocode with every symbol of one to three characters defined, and the cost with the example's item and step counts and its growth. Checked on landing with one repair. |
| `for-customer` | A version for the customer: the answer in the customer's terms, with no internal names, then two to four points. The decide pack fills it as `customer_version`. |
| `why` | Why it works: the property the example's deciding step shows, with its items; what the naive way gives on that step; the cost, worked out from the example's size; when it fails. It copies the example's facts and never recomputes them. |

`_layers/example-writer.md` is not a layer. It is the example writer's prompt, which every explanation walk uses, whatever the pack: the opening, the steps, the key moment, the closing and the JSON form. Bicycle fills `{max_things}` and `{max_focus}`, and adds the sections under `<!-- forced -->` or `<!-- not-forced -->`, `<!-- code -->` and `<!-- walk -->` when they apply to the turn.

## SKILL.md front matter

| Field | What it does |
| --- | --- |
| `name`, `description`, `version`, `triggers` | Jev picks the pack from these. |
| `subjects` | What the pack presents: `pull-request`, `diff`, `document`, `idea`, `codebase`, `work-request`, `brainstorm`, `decision`. The subject in play picks the pack, and fills `{subject}`, `{subject_kind}` and `{url}` in its prompts. Pull requests use the paste opening, codebases use the map opening, work requests use the preparation/Go loop, `brainstorm` uses the question loop that ends in an approved design doc, and `decision` uses the trade-off loop that ends in the person's pick (case first, ranked criteria, options by criteria table, recommendation, optional read-only experiments, pick, decision log). Documents and ideas use the shared pack opening. |
| `components` | The island components the recipe may use. |
| `research` | The research methods the deep run gets. |
| `deeper` | `always`: every turn that writes the pack's island sends the deep run. `when-short`: the deep run goes out only when the context falls short. Either way, the run is the one deep run below. |

## contract.json `x-bicycle` block

| Field | Mechanic | What it does |
| --- | --- | --- |
| `sections` | Sections | The label of each section anchor of `island.md`. |
| `first_pass` | First pass | The sections every answer writes, at every request. No depth is read: depth decides only what the background run adds. |
| `walk` | Walk | The section whose `Loop` is walked after the voice on the opening turn. |
| `picture` | Picture owner | Every pack may put its worked picture on the whiteboard (see "Island or whiteboard" below): when Jev's `on_data_structure` is at its cut (an array, a row of values to sort, a graph, a tree, a grid), the example is drawn on the whiteboard and walked there, each step moving what it moves. A flow between parties stays on the island. Decided once per turn. When the whiteboard owns the picture, the pack's island keeps its own first-pass sections. Its walk section points back at the example on the whiteboard only when `first_pass` holds that section; read opens with `gist` and `questions`, so its island gets no pointer. `island-only`: the pack opts out, and its picture always stays on the island. No shipped pack opts out (owner, 2026-11-28: agent-run, brainstorm and decide follow the shared rule). `structure-on-whiteboard` (learn): the whiteboard walk comes first on every turn with no Jev gate, and the companion island comes later. Other packs (no `picture` field) go to the whiteboard only when `on_data_structure` is at its cut; below it the opening stays on the island. |
| `layers` | Layers | The offer ids that go one layer deeper, in order. "Go deeper" with no layer named adds the next one. A question that names a layer jumps to it. Layers are written on the same island. When the whiteboard owns the picture, the first layer opens a companion island of the same pack (the shared `code` layer walks the pseudocode on the whiteboard instead), and later layers go on that island. |
| `offers` | Ways deeper | Each `{id, says, action}`. Actions: `section` (write or show `section`), `walk` (play the walk again), `steps`, `map`, `source_unit` (the real hunk of the held code source, written on the island and shown at full size), `video`, `ask` (the voice asks for the person's own case), `hand-off` (open the pack `skill` with the same subject). An island walk ends on its own closing line: the reason, the takeaway and two of these offers; the offer is held, so "yes" or naming one acts on it. |
| `lands_on` | Next questions | The section the view moves to after the voice, once the island lands (read: `questions`). A pack with `lands_on` does not walk on its opening turn: one thing owns the view. |
| `gist_sentences` | Voice | The most sentences the voice says on the pack's gist turns. |
| `endings` | Voice | `pack` (default): replies about the pack's island end on the pack's own offer (`voice_nudge`), never the generic flowchart offer or open question. `generic`: the generic endings may still close a reply (code-change keeps its experience). |
| `deep_target` | Deep run | `same-island`: the deep run fills the pack's island in place. `deep-dive`: it builds a deep-dive island when it ends. |
| `milestones` | Deep run | What the voice says when a field of the deep run lands. |
| `stored_answers` | Deep run | `true`: the deep run writes a first-layer answer (`answer`, `answer_title`) for each newcomer question in `questions`. A click on that question shows the stored answer on the same island at once, with no model turn, and a "Go deeper" button that asks the normal turn. Read turns it on. |
| `run` | Deep run | The working card title, phases, when the run is done and what it says. |
| `fields` | Deep run | The section each plan field feeds. |
| `quick_sources` | Quick answer | What the quick island reads (`none`, `board`, `kb`, `git`, `source`, `graph`, `rulings`). |
| `walk_options` | Walk | `resume_after_answer`, `speak_readouts`, `offer_after_walk`. A walk paused by a question goes on from its paused frame unless the person asks to start over. Two Loops of one change (a `Variants` of Before and After) are walked together, joined by one spoken bridge line. |
| (island size) | Proportion | When a pack island lands, its own sections are counted against the source's size (added lines of a diff: up to 120 → 5 sections, up to 400 → 7, else 9; words of a document: up to 2,500 → 7, up to 8,000 → 8, else 10). Over the limit, the least needed sections are taken out (map, source-code, blast-radius, why, experience, builds-on first). The gist, the before/after figure, the changed code, what was verified and the questions are always kept, as is every section the person asked for (`ask-*`, `code-*`, `what-if-*`, `plan`). |
| `voice` | Voice | Which plan fields the voice gets, with labels. |
| `scene`, `steps`, `map`, `ready`, `deep_dive`, `quick_fill_checks`, `deep_first_fields`, `quick_core_fields` | Pull request material | Used where the subject has the material (a diff, a change map, a paste plan). |
| `prompts` | All | The prompt file of each role (below). |
| `decide_layers`, `experiments`, `flip_view`, `decision_log`, `handoff` | Decide | The layers in order (`evidence`, `for-customer`); the options run as read-only experiment steps in parallel, then a person step picks; the view of where the answer flips goes on the whiteboard; the pick is appended to `.bicycle/decisions.md`; after the pick, the work goes to an agent run with the decision marked as the person's. `phases` and `phase_labels` name the island's sections per phase. |

## Island or whiteboard

The picture of a turn goes on one surface. Bicycle decides once per turn, and two planners never race for the picture. The test:

| Surface | When | A step's label |
| --- | --- | --- |
| Island walk | The parts are the point. | A type: "a parse tree", "a signed order". |
| Whiteboard | Values change or items move; two methods run on the same input; the person may mark the picture up; a state machine is walked. | A value: "4 moves left of 5", "balance 70". |

An exchange between parties (a handshake, an order and its receipt) stays on the island.

Whatever can be visual is shown; no picture is forced. The loop packs (agent-run, brainstorm, decide) write their cards from the session, so their pictures are drawn by code from the plan: an agent run's slices and the data between its parts, its said-versus-built pair at Back, a design's shape, options that differ in shape, and a chart of real numbers beside a comparison table. A picture the person asks to see during a loop goes where the show move puts it (the card for a screen, the whiteboard for a flow).

## Prompt roles

A role that a pack does not declare falls back to the shared line, or is skipped.

| Role | When it is used |
| --- | --- |
| `voice`, `island` | The voice goals and the island recipe. |
| `voice_opening` | The voice's task on the pack's opening turn. `{gist_sentences}` is filled. |
| `voice_island_gist`, `voice_spoken_gist` | The voice on a turn that opens or adds to the island. |
| `voice_nudge` | How a reply about the pack's island ends. |
| `voice_walk_follows` | The voice when a walk plays after it. |
| `voice_deeper_check` | The voice on a turn that starts the deep run. |
| `voice_explanation_feedback` | The voice when the person reacts to the explanation. |
| `deep_brief` | The deep run's brief, filled with the subject. One deep run for each subject: none while an agent works on it, none once one ran. |
| `deep_fill`, `deep_resume` | The deep run's instructions, and its resumed session. |
| `quick_fill`, `quick_fill_retry`, `quick_fill_not_json`, `quick_fill_cut_off` | The quick plan filled from pasted material, and its retries. The island waits for it while it fills. |
| `done_line` | The line the run says when it stops. |
| `refill`, `experiment` (decide) | Decide only: the plan written again after the criteria changed or the experiments returned; one option's read-only experiment step (lines `Summary: ...` and `<criterion id>: <value> \| <evidence>`). |
| `quick_fill_design` | Agent run only: the quick fill when a brainstorm hands off its design doc. Questions the doc settles are not asked. |
| `refill`, `look_first`, `builder_check`, `doc` | Brainstorm only: the frontier refill after each answer; the read-only fact run for a question the agent can answer; the read-only builder check of the drafted doc (lines `Q: ... \| Recommended: ...`, at most `{max}`); the design doc recipe. |
| `builder_check` (agent-run) | Agent run: the silent read-only builder check at Shape. It reads `{brief}` and replies with one JSON object of at most `{max}` questions, each `answered`, `minor` or `theirs`. |
| `overview_question`, `voice_paste_opening`, `voice_ready`, `queued_question`, `voice_user_scene`, `voice_gist_frame*` | Pull request material: the overview written ahead, the paste offer, what is ready, questions queued for the deep run, the user scene. |

## A new pack

1. Copy the folder of the closest pack. Set `subjects`.
2. Write `island.md` with numbered `#anchor` sections, the first pass first, then the layers. End the first pass on 3 to 5 `#questions`, each a `ListItem` with `Action([@ToAssistant(<question>)])`.
3. In `contract.json`, list `first_pass`, `layers` and `offers`, and set `picture`, `lands_on`, `gist_sentences` and `deep_target` as the pack needs.
4. Write `deep_brief` so the pack gets its background deep run, and `voice_opening` and `voice_nudge` so the voice opens and ends the pack's way.
