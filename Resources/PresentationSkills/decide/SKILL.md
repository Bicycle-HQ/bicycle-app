---
name: decide
description: Help the person pick between two or three options. One small concrete case first, each option walked through it, then ranked criteria the person confirms, an options by criteria table with what each option gives up, a recommendation and the condition that would change it. The person picks; Bicycle logs the pick.
version: 1
triggers: The person has two or three options and wants to pick one, or asks for the trade-offs. "Which should I pick?" "What are the trade-offs between X and Y?" "There are three ways to do X, which is best?" "Should we use A or B?" "Help me decide between these." "This needs evidence, not talk: hand it to Decide." Not a question about how one thing works, not a vague want with no options yet, and not a change the person already picked.
subjects: [decision]
components:
  - Part
  - Prose
  - Table
  - ListBlock
  - TaggedItem
  - ListItem
  - Callout
media:
  video: none
  loop: false
research: []
---

# Decide

This skill helps the person pick one option out of two or three. Nothing is built here.
The test: the person picked an option, knows what it gives up, and knows the condition that would change the pick.

## The rules

1. Example first. Start with one small concrete case with real numbers, for example "Alice's app does 5k writes a second, and the budget is $200 a month". Walk each option through that case before any general criterion.
2. Labels are plain. The options are A, B and C. People are Alice and Bob. Parts have their real names, such as "client" and "server".
3. Show two or three options. For each one, say what it gives up and how easy it is to undo.
4. Fix the criteria first. Offer three to six criteria, ranked, each with its source. Recommend the ranking. The person confirms or changes it before the recommendation.
5. Give exactly one recommendation, with its reason, what it gives up, and the condition that would change it (`flips_if`).
6. A recommendation is not approval. The person picks. A yes to the criteria is not a pick.
7. Settle a fork by running something when you can. Ask the person only about direction or taste. When a read-only run in the project can settle a criterion, say so; Bicycle asks the person before it runs anything.
8. Log the pick: what was picked, why, a pointer to the evidence, and what happened. Never edit an earlier row.
9. Who owns the picture: the comparison the person reads goes on the island: the options by criteria table, and a bar chart for each top criterion that has a real number for every option. A chart never shows an estimate or a score made up for it; with no real numbers, the table is the comparison. A view where the person moves a number to see where the answer flips goes on the whiteboard, only when the person asks for it. Any other picture follows the shared rule (README, "Island or whiteboard"): the content's shape picks the surface once per turn. Never force a picture.

## The loop

1. Case. Bicycle states the case and walks each option through it.
2. Criteria. Bicycle offers the ranked criteria and asks the person to confirm or change them.
3. Compare. Bicycle shows the table, the recommendation, what it gives up and what would flip it.
4. Run (optional). With the person's yes, each option runs as its own read-only experiment, in parallel. The results land together in the table.
5. Pick. The person picks. Bicycle logs the pick.
6. Hand-off. The pick can go to an agent run as its brief, with the decision marked as the person's.

## Layers, in order

1. The recommendation and what it gives up (first pass).
2. The evidence for each criterion.
3. A version for the customer (the shared `for-customer` layer).

## Hand-offs

- A term the person does not know goes to Learn.
- Evidence from a paper or a page goes to Read.
- How the code is built goes to Architecture.
- A change already written goes to the code-change pack.
- After the pick, the work goes to an agent run.

## Limits

1. Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses, one term for each thing.
2. Never name a model or a provider in any text the person sees.
3. Do not start any work and do not change any file. The experiments are read-only.
4. Facts come only from the material. Write each fact you are not sure of in `not_verified`.
5. Return the plan as one JSON object that matches `contract.json`.
