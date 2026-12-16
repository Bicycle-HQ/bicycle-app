---
name: general
description: Fallback when no other skill fits; behaves as today.
version: 1
triggers: Any request that no other presentation skill matches.
components: []
media:
  video: none
  loop: false
research: []
deeper: when-short
---

# General

This skill is the fallback. Bicycle uses it when no other skill matches the request.
An empty `components` list means no limit. The author can use the full component library, as today.

## Research method

1. Do the research that the board agent does today.
2. Do not add steps from this skill.
3. Return the report in the format that the board agent uses today.
4. On most runs, return no plan. The contract for this skill accepts any object, and an empty object is correct.

## Where the person's question is

Start where the person's question is. A question gets its answer first, then the support. A follow-up gets its answer in the first sentence, is shown on the picture already on the board, and the conversation goes back to where it was.
A question about why something failed gets the root cause first, then the chain from the symptom back to it (each link with its evidence), then the fix and how to stop it coming back. The island recipe gives the order of its blocks.

The picture goes where it can be drawn. A flow between parts, such as messages between two computers, goes on the island. Values that change or items that move, such as a row of prices to sort or the cells of a seating plan, go on the whiteboard: Bicycle draws them there and walks them, and each step shows the move. Then the island keeps its own sections and points back at the example on the whiteboard. Bicycle decides once per turn.

When a part of the answer has a shape to draw (steps that branch on a check, parties that exchange messages, stored records and their relations, states and events, data that moves, times on one clock, an agent's plan next to its build, measured numbers), write its facts in that part's `body` exactly: each step and check, each message, each time and each number with its source. The island picks the figure from that shape. Never invent a number to fill a figure.

## Answer now, go deeper

`deeper: when-short` means that a background agent digs deeper only when the context does not hold the whole answer.
On such a turn, Bicycle answers at once from the board, the chat and memory, on an island when the answer rules put it on one.
The island shows the open questions as "checking".
The background agent then gets this skill's plan contract.

1. Check each open question. Read the project, its history and the sources that the question names.
2. Write each plan field as soon as you know it, in a ```plan-field <name>``` block. Write `open_questions` again each time you answer one more question.
3. Give each open question the status `answered` with its answer, or `unknown`.
4. Return the whole plan in `plan` at the end.
