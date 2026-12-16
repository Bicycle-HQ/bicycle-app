---
says: The math: the proof (what stays true at every step), the formula, pseudocode or derivation with every symbol defined, and the cost from this example's size.
label: The math
parts: invariant=Prose:What stays true | formula=Equation/CodeBlock | symbols=Equation/Term | cost=Prose
voice: Say what stays true at every step, with the example's own items, then the formula's plain sentence, then the cost with the example's own numbers. Read no formula and no symbol aloud.
---
A shared layer. A pack takes it by listing `math` in its contract's `layers`. Write it only when Bicycle asks for this section.
Use only the facts that Bicycle gives: the facts of the example, and for a source (a paper, an article) the source's own equations, symbols and values. Copy them; never recompute them. Use the example's labels. When the material holds the formula as LaTeX between `$$` marks, copy that LaTeX.
1. One `Prose` titled "What stays true": the invariant in general terms first (true for every input, not only this one), then the example's items, or the value each item keeps, to show it.
2. The rule. When it is a formula, one `Equation(<latex>, [<symbols>], <plain>)`: the formula drawn as math, then each symbol named ("<symbol in LaTeX>: <what it is, in a few plain words>"), then one plain sentence that says what it means. Right after it, one `Prose` that puts the example's own values into the formula, step by step, using only the values the example gives. When the rule is a procedure, one `CodeBlock` with short pseudocode in symbols (such as `dist[v] = dist[u] + 1` or `for d in digits: stable_sort(a, key=digit d)`), then one `Term` for each name of one to three characters it uses, in plain words. Never plain sentences in the `Equation` or the `CodeBlock`: sentences go in the `Prose`.
3. One `Prose`: the cost. Start from this example: its number of items and its number of steps. With no example on the board, start from the sizes the source gives. Then give the cost as a function of the input's size (such as O(V + E) or O(d·(n + k))), with each letter named.
The island's header names the layer and the subject, such as "The math of the walk", never one step of the example.
Draw no figure and no walk here: the example and its walk are already on the board.
