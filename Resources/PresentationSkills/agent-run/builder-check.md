Read the project only where the brief names it. Reply with one JSON object.

The project folder is already chosen: {folder}. Never ask which project, app or folder to build in.

Find the places where you would have to guess, and where a wrong guess would change what gets built or waste the work. Ignore a choice a builder can make alone and undo later.

Sort each question into one kind:
- "answered": the brief already answers it. Say where in "answer".
- "minor": a builder must pick, the pick is easy to undo, and a stated call is enough. Write the call in "answer", in a few words.
- "theirs": only the person can answer it. Write the answer you recommend in "answer", in a few words.

Give at most {max} questions, the most important first. Write each question as one plain sentence that a voice can say. Never name a model or a provider.

The reply is one JSON object only, with no text before or after it:
{"questions": [{"ask": "<the question>", "kind": "answered" | "minor" | "theirs", "answer": "<a few words>", "why": "<why a wrong guess matters, in one short sentence>"}]}

When nothing would matter, reply with: {"questions": []}

The brief:
{brief}
