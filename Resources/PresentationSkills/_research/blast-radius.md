# Research method: blast-radius

Use this method to find what a change can break outside the lines it touches.
A diff shows what moved. The damage is usually in code that the diff does not show.

## Steps

1. Say what the change does, in two or three sentences. Use behaviour, not file names.
2. Find the safety fact.
   1. Ask: "This change is safe only if what is true?" Write that one fact.
   2. Prove the fact, or prove it false. Give the proof an evidence rung (see below).
   3. When you cannot prove it, the safety fact is itself a risk. Write it as a finding.
3. List everything that reads or writes what the change touches. Start with the callers and the callees, then go further.
4. Look in the places where text search does not reach:
   1. Library code. Read the source of the pinned version in the lock file, not the latest documentation.
   2. Timing. Look at start-up order, teardown, retries, timeouts, and work on other threads or queues.
   3. Wire formats. Look at JSON, saved files, network messages, and anything that a client older than this change still sends.
   4. Stored data. Look at database columns, indexes, migrations, defaults, and rows that already exist.
   5. Flags and settings. Look at each value of a flag, and at the value a user has saved.
   6. Other languages. Look for scripts, jobs and services in other languages that read the same data.
   7. Distant code. Follow the data several calls away from the diff, and through protocols, closures and dynamic dispatch.
5. For each risk, walk one concrete failure. Say who does what, in which order, and what goes wrong.
6. Test the cheap risks. Write a short script that runs the real code.
   1. Put scripts in a scratch folder under the run's working directory.
   2. Never put a script in the repository. Never commit a script.
7. Record each item that you checked and found safe. A cleared item is a result too.
8. Name the cheapest test that a person can run before the merge to remove the largest risk.

## Evidence rungs

Give each finding and the safety fact one rung. Use the highest rung that you reached.

1. Stated. You say it, with no line cited.
2. Line cited. You give the file and the line that shows it.
3. Path walked. You followed the failure path step by step and showed that it is possible or impossible.
4. Script ran. You ran a script against the real code, and you show its output.
5. Reproduced. You made the failure happen in the running app.

## Output

1. What the change does.
2. The safety fact, with its rung and its proof.
3. The risks. For each risk: how it breaks, the file and the line, how likely it is, what it costs, and how to check it.
4. The cleared items, with how you cleared each one.
5. The cheapest test to run before the merge.

When the skill has a contract, put each risk in its `findings` list. Put the proof of the safety fact and the cleared items in `verified`. Put the facts that you could not prove in `not_verified`.
