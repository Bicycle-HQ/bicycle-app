# Decide island

Bicycle writes this island from the session. No model writes it. The contract's `x-bicycle.phases` names the sections each phase shows.

## Case

One `Prose` with the case. One `ListBlock` with one `TaggedItem(<option id>, <the option walked through the case>)` for each option. This comes before any criterion.

## Criteria

One `ListBlock` with one `TaggedItem(<rank>, <criterion: why · source>)` for each criterion, in rank order. While the criteria wait for the person, one `ListItem("Use these criteria", ..., null, "Confirm", Action([@ToAssistant("Use these criteria.")]))`.

## Compare

One `Table` with a `Col` for the criteria and one `Col` for each option, then the rows "Gives up" and "Undo". A measured value is marked "(measured)". Then, for up to two ranked criteria where every option has a real number in the same unit (measured, or with evidence that is not an estimate), one bar `Chart` of the options on that criterion. Bicycle reads the numbers from the cells; no model writes the chart. With no such criterion, the table is the comparison.

## Recommendation

One `TaggedItem("Recommended", <option and why>)`, one `TaggedItem("Gives up", ...)`, one `TaggedItem("Changes if", <flips_if>)`, and one `Callout` that says the person picks. After the pick, the pick replaces the recommendation.

## Pick one

One `ListBlock` of `ListItem(<id: title>, <summary · gives up · undo>, null, "Pick", Action([@ToAssistant("Pick option <id>: <title>")]))`. Then "Run the options" when the plan is runnable, and "Show where it flips" when `flips_if` has a number.

## Experiments

One `TaggedItem` for each option's run: running, done with its summary, or failed.

## The evidence for each criterion

One `TaggedItem(<criterion>, <source and each option's evidence>)` for each criterion. A layer: shown when the person asks.

## For the customer

The shared `for-customer` layer: one `Prose` with the summary and a `ListBlock` of the points.

## Questions you might ask

One `ListBlock` of `ListItem(<question>, "", null, "Ask", Action([@ToAssistant(<question>)]))`.

## Status

One `Prose`: the pick, where it is logged, and whether it went to an agent run.
