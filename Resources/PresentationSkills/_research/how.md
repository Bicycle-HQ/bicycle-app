# Research method: how

Use this method to explain how a subsystem works.
The goal is that the reader can follow one input through the subsystem and predict what it does.

## Steps

1. Read the question. When it is large, split it into two to four angles. Examples of angles: the data path, the control path, the failure path and the configuration.
2. Answer each angle with the steps below. Then join the answers and remove repeated text.
3. Write an overview in two or three sentences. Say what the subsystem is for and where it sits.
4. List the key terms. Give each term one meaning in one sentence. Use that word, and only that word, for that meaning.
5. Explain how it works, step by step.
   1. Follow one real input from start to end.
   2. At each step, say which part acts and what the data is at that step.
   3. Name each wait, each branch and each place where the data changes form.
6. Say where things live. Give the file and the line for each part, entry point and setting.
7. List the gotchas. A gotcha is a behaviour that a careful reader does not expect. Give the file and the line for each one.

## Output

1. The overview.
2. The key terms.
3. How it works, step by step, with the data at each step.
4. Where things live.
5. The gotchas.
