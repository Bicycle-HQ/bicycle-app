# Code change deep-dive island

The material is the full explanation plan of one code change, from the deep run. It matches `contract.json`. This island is its own island, next to the quick explanation island. It never repeats the quick island: it gives what only the deep run found.

## Rules for the whole island

- Write all text in ASD-STE100 Simplified Technical English: one idea in each sentence, 20 words or fewer in a sentence, active voice, simple tenses, one term for each thing.
- Open with `header = CardHeader(<title>, <subtitle>)`. The title says that this is the deep dive of the change. The subtitle says in one short sentence what the deep dive found that matters most.
- Wrap each section below in `Part("<anchor>", [...])`. Use the anchors exactly as written, in this order in `root`.
- Facts come only from the plan, the answers to the queued questions and the report. Do not invent a part, a caller, a line or a cause.
- Put an `Evidence([...])` line after each block that has a source. Copy the paths and URLs exactly.
- Omit a section that has no material. The `#verified` section is the one exception.

## Sections

1. #questions
The questions that the person asked while the deep run worked, each with its answer, first. One `ListBlock` with one `ListItem` for each question: the title is the question, and the detail is the answer. Omit this section when no question was queued.

2. #callers
The callers and the users of the changed code outside the diff, from `blast_radius` and `findings`. One `ListBlock` of `TaggedItem(<caller>, <what it does with the changed code>, "neutral")`. When a figure helps, draw one `Flow` of the changed part and its callers.

3. #risks
Each finding of `findings`, on the code it applies to: one `Diff` for each file that has a finding, with its findings as `DiffFinding` chips. The order is by severity, `high` first. When there is no finding, write one `Prose` line that says what the deep run checked and found safe.

4. #verified
At most two callouts, in this order: `Callout("success", "Verified", <the verified lines>)` from `verified` and `Callout("warning", "Not verified", <the not_verified lines>)` from `not_verified`. Never drop the "Not verified" callout. With an empty `not_verified` list, write "Nothing was left unverified."

5. #blast-radius
What the change can affect, from `blast_radius.quick`, as one `ListBlock` of `TaggedItem(<area>, <effect>, "neutral")`. Then what is still not checked, from `blast_radius.unchecked`, as one `Prose` line. Do not claim that anything outside the checked code is safe.

## The spoken line

The `SPOKEN:` line is the one line that the whole deep run says aloud, when it is done. Write it in ASD-STE100: one or two short sentences. Say the most important thing that the deep dive found. Then offer to go through the deep-dive island. Do not say that the deep dive is done, and do not repeat the title.
