import test from "node:test";
import assert from "node:assert/strict";
import { createBlockShower, statementParents, SHOW_CLASS, PENDING_MS, EMPHASIS_MS } from "./show.js";

// `node --test` has no DOM, so the shower takes everything it touches as
// arguments: a lookup for blocks, the viewport height, the reduced-motion
// preference and the timer functions. These fakes stand in for each.

function fakeClock() {
  let now = 0;
  let nextId = 1;
  const timers = new Map();
  return {
    now: () => now,
    setTimeout(fn, ms) {
      const id = nextId++;
      timers.set(id, { fn, at: now + ms });
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
    advance(ms) {
      const until = now + ms;
      for (;;) {
        let due = null;
        for (const [id, t] of timers) if (t.at <= until && (!due || t.at < due[1].at)) due = [id, t];
        if (!due) break;
        timers.delete(due[0]);
        now = due[1].at;
        due[1].fn();
      }
      now = until;
    },
  };
}

function fakeBlock(id, height = 100) {
  const classes = new Set();
  return {
    dataset: { blockId: id },
    style: {},
    scrolls: [],
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
    },
    getBoundingClientRect: () => ({ height }),
    scrollIntoView(options) {
      this.scrolls.push(options);
    },
  };
}

function setup({ reducedMotion = false, viewportHeight = 600 } = {}) {
  const clock = fakeClock();
  const blocks = new Map();
  const shower = createBlockShower({
    findBlock: (id) => blocks.get(id) ?? null,
    viewportHeight: () => viewportHeight,
    prefersReducedMotion: () => reducedMotion,
    now: clock.now,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  return { clock, blocks, shower };
}

test("a block already rendered is scrolled to, centred, and highlighted", () => {
  const { blocks, shower } = setup();
  const block = fakeBlock("p1", 100);
  blocks.set("p1", block);
  assert.equal(shower.show({ blockID: "p1", emphasis: "highlight" }), true);
  assert.deepEqual(block.scrolls, [{ behavior: "smooth", block: "center" }]);
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), true);
});

test("a block taller than the viewport is top-aligned", () => {
  const { blocks, shower } = setup({ viewportHeight: 400 });
  const block = fakeBlock("tall", 900);
  blocks.set("tall", block);
  shower.show({ blockID: "tall", emphasis: "none" });
  assert.deepEqual(block.scrolls, [{ behavior: "smooth", block: "start" }]);
});

test("the highlight class comes off once the fade ends", () => {
  const { clock, blocks, shower } = setup();
  const block = fakeBlock("p1");
  blocks.set("p1", block);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  clock.advance(EMPHASIS_MS.highlight - 1);
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), true);
  clock.advance(1);
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), false);
});

test("pulse uses its own shorter class; none scrolls only", () => {
  const { clock, blocks, shower } = setup();
  const a = fakeBlock("a");
  const b = fakeBlock("b");
  blocks.set("a", a);
  blocks.set("b", b);
  shower.show({ blockID: "a", emphasis: "pulse" });
  assert.equal(a.classList.contains(SHOW_CLASS.pulse), true);
  assert.ok(EMPHASIS_MS.pulse < EMPHASIS_MS.highlight);
  clock.advance(EMPHASIS_MS.pulse);
  assert.equal(a.classList.contains(SHOW_CLASS.pulse), false);
  shower.show({ blockID: "b", emphasis: "none" });
  assert.equal(b.scrolls.length, 1);
  assert.equal(b.classList.contains(SHOW_CLASS.highlight), false);
  assert.equal(b.classList.contains(SHOW_CLASS.pulse), false);
});

test("a block not yet rendered is queued, then shown once it renders", () => {
  const { clock, blocks, shower } = setup();
  assert.equal(shower.show({ blockID: "late", emphasis: "highlight" }), false);
  clock.advance(1000);
  shower.documentChanged();
  const block = fakeBlock("late");
  blocks.set("late", block);
  clock.advance(500);
  shower.documentChanged();
  assert.deepEqual(block.scrolls, [{ behavior: "smooth", block: "center" }]);
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), true);
});

test("a queued request is dropped silently after the wait", () => {
  const { clock, blocks, shower } = setup();
  shower.show({ blockID: "never", emphasis: "highlight" });
  clock.advance(PENDING_MS);
  const block = fakeBlock("never");
  blocks.set("never", block);
  shower.documentChanged();
  assert.equal(block.scrolls.length, 0);
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), false);
});

test("a second show moves the highlight to the new block", () => {
  const { blocks, shower } = setup();
  const a = fakeBlock("a");
  const b = fakeBlock("b");
  blocks.set("a", a);
  blocks.set("b", b);
  shower.show({ blockID: "a", emphasis: "highlight" });
  shower.show({ blockID: "b", emphasis: "highlight" });
  assert.equal(a.classList.contains(SHOW_CLASS.highlight), false);
  assert.equal(b.classList.contains(SHOW_CLASS.highlight), true);
});

test("a found show replaces a queued one", () => {
  const { blocks, shower } = setup();
  const b = fakeBlock("b");
  blocks.set("b", b);
  shower.show({ blockID: "a", emphasis: "highlight" });
  shower.show({ blockID: "b", emphasis: "highlight" });
  const a = fakeBlock("a");
  blocks.set("a", a);
  shower.documentChanged();
  assert.equal(a.scrolls.length, 0);
  assert.equal(b.classList.contains(SHOW_CLASS.highlight), true);
});

test("reduced motion scrolls instantly", () => {
  const { blocks, shower } = setup({ reducedMotion: true });
  const block = fakeBlock("p1");
  blocks.set("p1", block);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  assert.deepEqual(block.scrolls, [{ behavior: "auto", block: "center" }]);
});

test("a re-render that keeps the block keeps the highlight, on the new element", () => {
  const { blocks, shower } = setup();
  const before = fakeBlock("p1");
  blocks.set("p1", before);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  const after = fakeBlock("p1");
  blocks.set("p1", after);
  shower.documentChanged();
  assert.equal(after.classList.contains(SHOW_CLASS.highlight), true);
  assert.equal(after.scrolls.length, 0, "keeping the highlight does not scroll again");
});

test("a re-render that removes the block clears the highlight", () => {
  const { clock, blocks, shower } = setup();
  const block = fakeBlock("p1");
  blocks.set("p1", block);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  blocks.delete("p1");
  shower.documentChanged();
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), false);
  // It does not come back if the block is re-added later.
  const again = fakeBlock("p1");
  blocks.set("p1", again);
  shower.documentChanged();
  clock.advance(10);
  assert.equal(again.classList.contains(SHOW_CLASS.highlight), false);
});

test("a missing or empty blockID is ignored", () => {
  const { shower } = setup();
  assert.equal(shower.show({ blockID: "", emphasis: "highlight" }), false);
  assert.equal(shower.show(undefined), false);
});

test("onScroll is told about every scroll, including a queued one applied later", () => {
  const clock = fakeClock();
  const blocks = new Map();
  let scrolls = 0;
  const shower = createBlockShower({
    findBlock: (id) => blocks.get(id) ?? null,
    viewportHeight: () => 600,
    prefersReducedMotion: () => false,
    onScroll: () => scrolls++,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  blocks.set("a", fakeBlock("a"));
  shower.show({ blockID: "a", emphasis: "none" });
  shower.show({ blockID: "b", emphasis: "none" });
  assert.equal(scrolls, 1);
  blocks.set("b", fakeBlock("b"));
  shower.documentChanged();
  assert.equal(scrolls, 2);
});

test("a queued show still applies at 2999 ms and is dropped at 3001 ms", () => {
  {
    const { clock, blocks, shower } = setup();
    shower.show({ blockID: "late", emphasis: "highlight" });
    clock.advance(2999);
    const block = fakeBlock("late");
    blocks.set("late", block);
    shower.documentChanged();
    assert.equal(block.scrolls.length, 1);
    assert.equal(block.classList.contains(SHOW_CLASS.highlight), true);
  }
  {
    const { clock, blocks, shower } = setup();
    shower.show({ blockID: "late", emphasis: "highlight" });
    clock.advance(3001);
    const block = fakeBlock("late");
    blocks.set("late", block);
    shower.documentChanged();
    assert.equal(block.scrolls.length, 0);
    assert.equal(block.classList.contains(SHOW_CLASS.highlight), false);
  }
});

test("a highlight React's className rewrite dropped is put back, mid-fade", () => {
  const { clock, blocks, shower } = setup();
  const block = fakeBlock("p1");
  blocks.set("p1", block);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  clock.advance(500);
  block.classList.remove(SHOW_CLASS.highlight); // what a className rewrite does
  shower.documentChanged();
  assert.equal(block.classList.contains(SHOW_CLASS.highlight), true);
  assert.equal(block.style.animationDelay, "-500ms", "the fade resumes where it was, not at 0%");
});

test("a highlight carried to a replaced element keeps its elapsed time", () => {
  const { clock, blocks, shower } = setup();
  const before = fakeBlock("p1");
  blocks.set("p1", before);
  shower.show({ blockID: "p1", emphasis: "highlight" });
  clock.advance(700);
  const after = fakeBlock("p1");
  blocks.set("p1", after);
  shower.documentChanged();
  assert.equal(after.style.animationDelay, "-700ms");
  clock.advance(EMPHASIS_MS.highlight - 700);
  assert.equal(after.classList.contains(SHOW_CLASS.highlight), false);
  assert.equal(after.style.animationDelay, "", "the inline delay is cleared when the fade ends");
});

test("a moved highlight clears the inline delay it left on the old block", () => {
  const { clock, blocks, shower } = setup();
  const a = fakeBlock("a");
  const b = fakeBlock("b");
  blocks.set("a", a);
  blocks.set("b", b);
  shower.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(300);
  a.classList.remove(SHOW_CLASS.highlight);
  shower.documentChanged();
  assert.equal(a.style.animationDelay, "-300ms");
  shower.show({ blockID: "b", emphasis: "highlight" });
  assert.equal(a.style.animationDelay, "");
  assert.equal(b.style.animationDelay, "-200ms", "a highlight that replaces one on screen skips its fade in");
});

function loggingSetup() {
  const clock = fakeClock();
  const blocks = new Map();
  const events = [];
  const shower = createBlockShower({
    findBlock: (id) => blocks.get(id) ?? null,
    viewportHeight: () => 600,
    prefersReducedMotion: () => false,
    log: (event, fields) => events.push([event, fields]),
    now: clock.now,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  return { clock, blocks, events, shower };
}

test("log reports a queued show applied later, with how long it waited", () => {
  const { clock, blocks, events, shower } = loggingSetup();
  shower.show({ blockID: "late", emphasis: "highlight" });
  clock.advance(120);
  blocks.set("late", fakeBlock("late"));
  shower.documentChanged();
  assert.deepEqual(events, [
    ["received", { blockID: "late", emphasis: "highlight" }],
    ["queued", { blockID: "late", emphasis: "highlight" }],
    ["applied-later", { blockID: "late", emphasis: "highlight", waitedMs: 120 }],
    ["emphasis", { blockID: "late", emphasis: "highlight", className: SHOW_CLASS.highlight, added: true }],
  ]);
});

test("log reports a queued show dropped at the timeout", () => {
  const { clock, events, shower } = loggingSetup();
  shower.show({ blockID: "never", emphasis: "pulse" });
  clock.advance(PENDING_MS + 1);
  assert.deepEqual(events.at(-1), ["dropped", { blockID: "never", emphasis: "pulse", waitedMs: PENDING_MS }]);
});

// A block in the document with no element of its own (a StepsItem, a closed tab) shows the nearest
// statement above it once the page has caught up.
test("a block with no element of its own falls back to its nearest ancestor on the page", () => {
  const doc = ['root = Card([steps])', "steps = Steps([s1, s2])", 's1 = StepsItem("one", "d")', 's2 = StepsItem("two", "d")'].join("\n");
  const clock = fakeClock();
  const blocks = new Map([["root", fakeBlock("root")], ["steps", fakeBlock("steps")]]);
  const events = [];
  const shower = createBlockShower({
    findBlock: (id) => blocks.get(id) ?? null,
    parentsOf: (id) => statementParents(doc, id),
    isSettled: () => true,
    viewportHeight: () => 600,
    prefersReducedMotion: () => false,
    log: (event, fields) => events.push([event, fields]),
    now: clock.now,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  assert.equal(shower.show({ blockID: "s2", emphasis: "highlight" }), true);
  assert.equal(blocks.get("steps").scrolls.length, 1);
  assert.equal(blocks.get("steps").classList.contains(SHOW_CLASS.highlight), true);
  assert.deepEqual(
    events.find(([e]) => e === "fallback"),
    ["fallback", { blockID: "s2", to: "steps", emphasis: "highlight" }],
  );
});

// ── Rapid shows and reduced motion ─────────────────────

test("rapid shows keep one highlight: each replaces the last, skips its fade in and ends on time", () => {
  const { clock, blocks, shower } = setup();
  const ids = ["a", "b", "c"];
  for (const id of ids) blocks.set(id, fakeBlock(id));
  shower.show({ blockID: "a", emphasis: "highlight" });
  assert.equal(blocks.get("a").style.animationDelay, "", "the first one fades in");
  clock.advance(400);
  shower.show({ blockID: "b", emphasis: "highlight" });
  clock.advance(400);
  shower.show({ blockID: "c", emphasis: "highlight" });
  const lit = ids.filter((id) => blocks.get(id).classList.contains(SHOW_CLASS.highlight));
  assert.deepEqual(lit, ["c"], "no stacking");
  assert.equal(blocks.get("c").style.animationDelay, "-200ms");
  assert.equal(blocks.get("a").style.animationDelay, "");
  assert.equal(blocks.get("b").style.animationDelay, "");
  clock.advance(EMPHASIS_MS.highlight - 200 - 1);
  assert.equal(blocks.get("c").classList.contains(SHOW_CLASS.highlight), true);
  clock.advance(1);
  assert.equal(blocks.get("c").classList.contains(SHOW_CLASS.highlight), false);
});

test("a show after the last highlight ended fades in from the start", () => {
  const { clock, blocks, shower } = setup();
  blocks.set("a", fakeBlock("a"));
  blocks.set("b", fakeBlock("b"));
  shower.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(EMPHASIS_MS.highlight);
  shower.show({ blockID: "b", emphasis: "highlight" });
  assert.equal(blocks.get("b").style.animationDelay, "");
});

test("reduced motion: a replacing highlight jumps, has no fade delay and keeps its full length", () => {
  const { clock, blocks, shower } = setup({ reducedMotion: true });
  blocks.set("a", fakeBlock("a"));
  blocks.set("b", fakeBlock("b"));
  shower.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(300);
  shower.show({ blockID: "b", emphasis: "highlight" });
  assert.deepEqual(blocks.get("b").scrolls, [{ behavior: "auto", block: "center" }]);
  assert.equal(blocks.get("b").style.animationDelay, "");
  clock.advance(EMPHASIS_MS.highlight - 1);
  assert.equal(blocks.get("b").classList.contains(SHOW_CLASS.highlight), true);
  clock.advance(1);
  assert.equal(blocks.get("b").classList.contains(SHOW_CLASS.highlight), false);
});
