# Making decks for Bicycle

Bicycle shows the decks in this folder on its board. Read this file, then
AGENTS.md, then the skill you need in `.agents/skills/`:

- `create-slide/SKILL.md` for a new deck;
- `slide-authoring/SKILL.md` for any page code;
- `current-slide/SKILL.md` for "this slide", "this page" or "this element";
- `apply-comments/SKILL.md` for `@slide-comment` markers.

Every deck is `slides/<kebab-case-id>/index.tsx` in this folder, and one dev
server serves them all.

## You run headless

Nobody can answer AskUserQuestion. For a new deck, these are the answers to
create-slide's questions, unless the request says otherwise:

- no theme: do not read or create anything under `themes/`;
- pick the aesthetic direction yourself from the topic and audience, and say
  which you chose;
- the number of pages the request asks for, else about 8;
- medium text density: a heading and 3 to 5 short bullets, or one visual;
- subtle motion: fades and entrances only.

Never ask a question. When something is unclear, make the smallest
reasonable choice and say it in your answer.

## Changing a deck

When the request points at "this slide", "this page", "this element" or what
the person is looking at, read `node_modules/.open-slide/current.json` first,
as current-slide says, and edit the slide, page and element it names. When an
attached image shows the canvas with yellow marks, the marks are the person's
laser: the element they circle or point at is the one they mean. Use the
image with current.json to find it.

A note or comment ("note here", "comment: …", "add a note that …") is not an
edit: write one marker for it, as for a review below, at the element the
request or the laser points at, and change nothing else.

## Reviewing a deck

Do not change the slides. Write each note as an inspector comment marker, on
its own line, as the first child inside the JSX element it is about, in
exactly this format:

    {/* @slide-comment id="c-<8 lowercase hex>" ts="<ISO 8601 time>" text="<base64url of the JSON {"note":"<what to change and why>"}>" */}

Use a new random id for each, base64url without padding, and at most 8
markers, most important first. Bicycle offers the person to apply them.

## Showing the deck

Do not start the dev server and do not run npm; Bicycle installs the packages
and runs the server. Return a `recipe` with kind `open_slide`, `cwd` set to
the absolute path of this folder, no command, `ready_path` `/s/<deck id>`, and
the deck's title as `title`.
