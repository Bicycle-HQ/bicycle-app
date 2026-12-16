---
name: decision-log
description: Keep a decision log while you work on a task that Bicycle sent you. Append one row each time you or a helper you started makes a decision - what you chose, why, the evidence, and what happened. Use on every task from Bicycle, and whenever the brief asks for a decision log.
---

# Decision log

A person who sent you work wants to see how you got to the result, not only the result.
A decision log lets them check your reasoning without reading every step.
It is also how Bicycle tells the person the status of the work from proof, not from claims.

## Where the log lives

- Write the log to `.bicycle/decisions.md` in the folder you work in. Create the folder and the file when they do not exist.
- When the brief names another path for the log, use that path.
- Add the log file to nothing else: do not commit it unless the brief asks you to.

## When to write a row

Write a row when you make a choice that changes the work:

- you pick one approach over another;
- you decide where a change goes, or what not to change;
- you find the cause of a problem;
- you decide that a check proves the work, or that it does not;
- you stop, or you need the person.

Do not write a row for a step that has no choice in it, such as reading a file.

## The row

Append one line to the table. Never edit or delete an earlier row: a later row can correct it.

```
| time | who | what | why | evidence | result | cost if wrong |
|------|-----|------|-----|----------|--------|---------------|
```

- `time`: the local time, as `HH:MM`.
- `who`: `main` for you, or the helper's short name, for example `helper-tests`.
- `what`: the decision, in one short sentence.
- `why`: the reason, in one short sentence.
- `evidence`: what you saw that supports it: a file and line, a command and its output, a test name. Write `none` when there is none, and say so in `why`.
- `result`: what happened after: `kept`, `reverted`, `proved by <check>`, `failed: <what>`, or `open` until you know.
- `cost if wrong`: what it costs when this decision is wrong, in a few words: for example `one file to revert`, `saved data lost`, `a day of rework`. Keep this column last.

When the file is new, write the heading `# Decision log` and the table header first.

## Helpers

When you start a helper (a subagent), tell it to keep rows in the same log, with its own `who` name.
Each helper writes its own rows. You do not write rows for a helper.

## At the end

Before you report that you are done, read the log once.
Change each `open` result that you now know to a new row with the result.
In your final report, give the path of the log and the number of rows.
