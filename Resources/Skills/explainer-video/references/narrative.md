# Narrative structures for explainers

Pick one structure per video and keep it. Splicing two arcs is the most common
way a script loses its spine.

## Contents
- The two axes (from explaining-technical-concepts)
- Structure A: Question chain (discovery order)
- Structure B: Slow-motion moment
- Structure C: Story spine (cause and effect)
- Structure D: Contract first (for decision-makers)
- Moves every structure uses
- Pacing numbers
- Sources

## The two axes

Decide first why the viewer is watching (see the `explaining-technical-concepts`
skill, step 1):

- To **understand** → discovery order: concrete instance, then pattern, then name.
  Use A, B or C.
- To **decide or act** → contract first: the guarantee, then the mechanism, then
  the failure modes. Use D.

The two can combine: put the stakes or the motivating question first, then give
the mechanism in discovery order.

## A. Question chain (discovery order, 3Blue1Brown)

Each scene answers the question the last scene raised, and ends by raising the
next one.

1. **Hook**: a concrete anomaly or question in the first 15 seconds. "Your query
   takes 3 ms. Your request takes 340."
2. **Naive attempt**: the obvious answer, stated as if it might work.
3. **It breaks**: show the concrete case where the obvious answer fails. This is
   the "but".
4. **The fix, felt before named**: show the mechanism working on one instance.
5. **Name it**: only now give the term.
6. **Where it breaks**: the limit of the fix.
7. **Landing**: call back to the hook with the new understanding, and hand over
   one question the viewer can carry away.

## B. Slow-motion moment (used for the Canvas course, Style B)

Follow a few seconds of one real person doing one real thing, slowed down.

- The viewer is "you", in a concrete place, with one detail that matters to the
  mechanism (for example, "no headphones").
- Set up one everyday **yardstick** in scene 2: a friend on speakerphone, a
  waiter, a librarian. At each beat ask "what would the waiter do here?".
  - It must already do the job well without thinking.
  - If it needs its own explanation, pick another.
  - Keep the same yardstick for the whole video.
  - Where the system differs from the yardstick, say so. That difference is
    usually the interesting design choice.
- Some beats end on the question with a short "think about it" pause
  (`pause_after: 2.5`). The next scene answers it.
- Use the real example (a real log, a real number) as the moment itself.
- End with a rewind: replay the moment at full speed with every part named.

## C. Story spine (cause and effect, Pixar / Kenn Adams)

For histories, incidents, "how did we get here".

Once upon a time … / Every day … / But one day … / Because of that … (repeat) /
Until finally … / Ever since then …

Every "because of that" must be causal, not just the next thing in time. If a
beat could be deleted without breaking the chain, delete it.

## D. Contract first (Gaurav Sen, product and decision explainers)

1. **Hook**: the problem as the viewer feels it, in their words.
2. **The guarantee**: what the system promises, in one sentence.
3. **Mechanism**: one request walked end to end, three steps at most.
4. **Proof**: a real number, a before and after.
5. **Where it breaks**: failure modes and what it does not do.
6. **Next step**: the decision or action.

## Moves every structure uses

- **And, But, Therefore** (Randy Olson). The whole script, each act and each
  scene join should read "X and Y, but Z, therefore W". Replace "and then" joins
  with "but" or "therefore". The linter reports the Narrative Index
  (buts per hundred ands); 20 or more is strong.
- **Voice the misconception, then break it.** Derek Muller's thesis found clear
  videos felt clear but taught little. Videos that stated the common wrong idea
  and then disproved it did better.
- **Concrete before abstract.** Every new term comes after a specific instance
  with real numbers or objects.
- **One job per scene.** Each scene has one `key_message`. If the scene could go
  and the story would still hold, cut it.
- **Name the confusion out loud.** "This is the part that looks like magic."
- **Close every loop you open.** A question raised in the hook is answered by the
  end.
- **The picture follows the voice.** Narration never describes the screen ("as
  you can see"). Each line names the visual it rides on, and that visual starts
  as the line names it.

## Pacing numbers

These are rules of thumb from practitioners, not standards.

- Speech rate: 150 words per minute by default; 120 to 135 for dense technical
  material; 160 to 170 for light content. 60 seconds is about 150 words.
- Sentences: 15 words or fewer on average, never over 25. Vary the length (the
  coefficient of variation should be above 0.5), so it does not sound machine-made.
- On-screen text or a number needs at least 3 seconds; a mechanism shot needs 5
  to 8 seconds.
- Change something on screen (a re-hook) every 60 to 90 seconds in videos over
  2 minutes.
- Music sits 6 to 12 dB under the voice.
- Write for the ear:
  - Spell numbers as spoken ("three hundred and forty milliseconds").
  - Write symbols out ("percent", "and").
  - Use punctuation for pauses: a full stop gives a longer pause than a comma.

## Sources

- heygen-com/hyperframes `faceless-explainer` and `hyperframes-creative/references/story-spine.md`
  (installed locally): one arc per video, deletion tests, hook types.
- inference-sh `explainer-video-guide`: pacing numbers.
- Randy Olson, ABT and the Narrative Index: sesync.org ABT toolkit; abtagenda.substack.com.
- 3Blue1Brown, Summer of Math Exposition judging criteria: 3blue1brown.com/blog/some1.
- Grant Sanderson, "Math's pedagogical curse" checklist.
- Derek Muller's thesis on misconceptions (reported in The Journal, 2015).
- Kenn Adams, Story Spine (NPR interview).
- Neelshah1810/Claude-Video-Skills `explainer-video`: one question, three ideas at most, one picture for each sentence.
- The Canvas course style notes: `~/canvas-course/course2/video-styles/`.
