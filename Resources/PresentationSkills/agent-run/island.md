# Agent run island

The material is an agent run plan for one piece of work. It matches `contract.json`.
The test of this island: the person sees what the agent will do, what is still open, and what will change, before anything is sent.

Bicycle writes this island from the plan itself, by this recipe, and writes it again at each answer. No model call is needed to move a question to a decision, so the island keeps up with the voice.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English: one idea in each sentence, 20 words or fewer, active voice, simple tenses. Keep the person's own technical terms as they said them ("Git URL", not "address").
- Open with `header = CardHeader(<title>, <subtitle>)`. The title is the plan's `goal`. The subtitle names the phase and the size, for example "Sharpen · small task".
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- Show only the sections of the current phase (`x-bicycle.phases`). A section with no material is left out.
- Never name a model or a provider.

## Sections

1. #goal
One `Prose` with the plan's `goal`. Large or risky work adds one `Callout("warning", "Large or risky work", <risk>)`.

2. #questions
One `ListBlock` with one `TaggedItem` for each open question that changes the build, in order. The question asked now has the tag "Now" and tone "accent"; the others have the tag "Next" and tone "neutral". The text is the question, then "Recommended:" and the recommended answer.

3. #decisions
One `ListBlock` with one `TaggedItem` for each decision. The tag is "Yes" for an accepted recommendation, "You" for the person's own answer, and "Stated" for a choice the plan made because it is easy to undo. Tone "good".

4. #parked
One `ListBlock` with one `TaggedItem("Later", <question>, "neutral")` for each parked question.

5. #before-after
One `ListBlock` with `TaggedItem("Before", <shape.before>, "neutral")` and `TaggedItem("After", <shape.after>, "good")`.

6. #parts
When `shape.links` names two or more shown parts: first one `Flow` of the linked parts, one `FlowNode` for each part and one `FlowEdge` for each link, with what moves. Then one `ListBlock` with one `TaggedItem(<path>, <why>, "neutral")` for each item of `shape.parts`. The path is cut to its last two parts.

7. #out-of-scope
One `ListBlock` with one `TaggedItem("Not", <item>, "warning")` for each item of `shape.out_of_scope`.

8. #steps
With two or more slices: first one `Flow` of the slices in order, one `FlowNode` for each slice (slice 0 in tone "accent") and one `FlowEdge` "then" from each slice to the next. Then one `ListBlock` with one `TaggedItem(<slice number>, <do> "Check:" <check>, "neutral")` for each slice. Slice 0 has the tag "Slice 0 · tracer". An older plan with `shape.steps` shows "Step 1", "Step 2" and so on.

8a. #assumptions
At Shape and Go. One `Prose` that asks the person to correct a wrong assumption, then one `ListBlock` with one `TaggedItem("Assumed", <item>, "neutral")` for each assumption.

8b. #done-when
At Shape. One `ListBlock` with one `TaggedItem("Check <n>", <check>, "good")` for each done-when check, then one `TaggedItem("Could fail", <failure> "Check:" <check>, "warning")` for each failure mode.

8c. #builder-check
At Shape and Go, once the builder check started. One `Prose` that says it is reading the brief, what it found, or that it did not finish. Go never waits for it.

9. #brief
One `Prose` with the brief's task in plain words. Then one `ListBlock` with one `TaggedItem("Done when", <check>, "good")` for each item of `brief.done_when`. Then one `Prose` that names the agent that gets the brief.

## Back (geui#206)

When the work comes back, Bicycle reads git and the folder. A model never writes these sections. Whether the work runs or is back is read from the run itself, never kept on the card.

9a. #found
Straight after the goal, and the view moves to it once. What the agent found, from its own answer: its summary, then its report in order. A structure is one `Flow`, an exchange one `Sequence`, a table one `Table`, steps one `ListBlock` of `TaggedItem("Step <n>", <step>)`, a caveat one warning `Callout`, anything else one `Prose`. A failed run shows one error `Callout` with the reason.

10. #status
One `StatusChip` for each of Done, Built, Merged, Pushed and Hand-run. Each chip names its branch, worktree or build. Done means the person ran the work and saw it work, not that it compiled.

10a. #verdicts
After #status. One `ListBlock` with one `TaggedItem` for each done-when check: "Verified" (tone "good"), "Not verified" (tone "warning") or "Inconclusive" (tone "neutral"), with the check and the evidence the report names. A check the report does not name is "Not verified". "Verified" with no evidence is "Inconclusive".

11. #flags
One `ListBlock` with one `TaggedItem(<kind>, <line>, "warning")` for each flag: a reversed ruling, unasked tests, an oversized estimate, extra work outside the plan, or a helper that ended stuck.

12. #asked-did
First the said-versus-built pair: one `Variants` with two states, "Plan" and "Built". Each state is a `Flow` of the plan's parts with the plan's links. In "Built", each planned part has the change mark `changed` (tone "good") or `same` (tone "warning", "not changed"), and each file git shows changed that the plan did not name is added with the mark `added` (tone "warning"). Git and the plan decide every mark; the agent's report decides none. Then one `ListBlock` that puts the brief next to what git shows: the files changed, the commits, the planned parts changed or not, the decision-log proof (shown as the agent's own record), and tests written and run.

13. #next
For each item that needs a yes: one `TaggedItem("Needs yes", <item>, "accent")` and one `CardControls` with Approve. The person approves the items one by one.

14. #check (geui#207)
Shown after the person approves the adversarial check. It is offered as a Next item only for a change that is not small and is medium, large or in a risky area (`adversary_when`, `risky_paths`). One or two checks run one after the other and try to break the change with real runs. A failure is kept only when a command the check really ran shows it. Kept failures are flags too.

Mandatory: goal
