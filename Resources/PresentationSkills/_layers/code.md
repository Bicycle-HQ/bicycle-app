---
says: The code: short runnable code, walked line by line over the same example with its values.
label: The code, walked line by line
walks: true
parts: code=CodeBlock
voice: One sentence: what this code does to the example's values. Never speak about what is or is not written or drawn.
---
A shared layer. A pack takes it by listing `code` in its contract's `layers`. Write it only when Bicycle asks for this section.
One `CodeBlock` with the process as short runnable code (Python unless the person names a language): one statement per line, at most twelve lines, running on exactly the example's values. Use the names and labels of the example already on the island.
Then one `Loop` that walks the same example as the walk already on the island, one `Frame` for each line that runs, in order, three to nine frames. Draw that example's figure again as its own `Flow`, with the same ids and labels.
Give each `Frame` its `line`: the number of the code line the step runs (line 1 is the first line). Each caption says what that line does at this step. Each readout holds the state after the line, for example "queue: B, C · visited: A".
Write `Loop(<a short title>, [<flow>], [<frames>], 0, "")`.
