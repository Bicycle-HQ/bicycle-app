---
says: The real code of the change: one hunk from the diff, with its path, its lines and its changed lines marked.
label: The code of the change
walks: false
source: code
---
A shared layer for a source that is code (a pull request, a diff). A pack takes it by listing `source-code` in its contract's `layers`.
Bicycle writes this section itself, straight from the diff: `Part("code-<unit>", [CodeBlock(<language>, <the hunk>), Evidence(["<path>:L<start>–L<end>"])])`. No model writes code here.
When you rewrite the island, keep every `code-<unit>` section as it is, in its place. Never shorten its hunk, never replace it with a short runnable version, and never write code that is not in the diff.
