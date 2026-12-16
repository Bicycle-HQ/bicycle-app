# Brainstorm island

Bicycle writes this island from the session. No model writes it. It is the control island; the design doc is a separate editable document.

## Intent

One `Prose` with what the person wants, said back. A `Callout` when the session is paused.

## Why

One `Prose` with the open question about the purpose. No options.

## Questions

The question loop's form, the same as the agent run's (`LoopCard`): one field per question, in order. Each field has the question, the recommended answer or the answer given, one button per option (the recommended one first), and a box for the person's own answer. A press sends `Answer <id>: <option>`. While the questions are asked, "Go with these" follows the fields. With a voice session open, the field the voice asks is lit.

## Decisions

One `ListBlock` with one `TaggedItem(<by>, <decision>)` for each decision. The tag is "You", "Yes" or "My call".

## Approaches

One `ListBlock` of `ListItem(<title>, <summary and what it gives up>, null, "Pick", Action([@ToAssistant("Pick approach <id>: <title>")]))`, the recommended one first and marked.

## The design's shape

When the plan has a `design_figure`, or the picked approach has a figure: one `Flow` of it, framed with its title, or one `Table` for a schema. A node may have a shape (decision, start, end, store). It shows from the questions on, and stays after approval.

## Status

One `Prose` with the state of the doc: drafted, being checked, waiting for approval, approved and where it is saved, or handed to the agent run.
