import { defineComponent } from "@openuidev/react-lang";
import { openuiChatLibrary, openuiChatPromptOptions } from "@openuidev/react-ui/genui-lib";
import { z } from "zod/v4";
import { EditableTable, EDITABLE_TABLE_NOTES } from "./components/EditableTable.js";
import { PieChart } from "./components/PieChart.js";
import { BarChart, HorizontalBarChart } from "./components/BarChart.js";

// The stock chat catalogue this island builds on, kept to the components
// `@openuidev/react-ui@0.13.10` shipped.
// react-ui 0.18 added components that would change what the author draws and grow the prompt by
// about 34,000 characters, so they are removed here.
// `Icon` stays: it is the only type of `Tag`'s `icon` slot.
// `EditableTable` is Canvas's own (src/components/EditableTable.js).
export const REMOVED_STOCK_COMPONENTS = [
  "InlineHeader",
  "Chips",
  "ChipItem",
  "OptionCards",
  "OptionCard",
  "IconButton",
  "EntityList",
  "SnippetCardBlock",
  "SnippetCardItem",
  "OverviewCardBlock",
  "OverviewCardItem",
  "ContextCardBlock",
  "ContextCardItem",
  "CompositeCardBlock",
  "CompositeCardItem",
  "VisualCardBlock",
  "VisualCardItem",
  "Text",
  "BoldText",
  "IconText",
  "ImageText",
  "ImageTextLarge",
  "MetricIndicatorInline",
  "MetricIndicatorWithStrikethrough",
];

// react-ui 0.17 gave the D3 charts a pixel `height`. The island lays blocks out itself and the
// author never gives a coordinate, so the prop is removed and the charts keep their 0.13
// signatures.
const REMOVED_STOCK_PROPS = {
  LineChart: ["height"],
  AreaChart: ["height"],
};

// lang-core's `library.extend({ components: { remove } })` needs `zod/v4/core`'s `util.mergeDefs`,
// which the pinned zod lacks, so removal is done here:
// a component whose props name a removed component is rebuilt without it, and every parent is
// rebuilt to point at the new one (a stale `.ref` would be inlined and rejected; see `pointAt`).
const removed = new Set(REMOVED_STOCK_COMPONENTS);
// Stock components Canvas replaces with its own of the same name; every parent is rebuilt to point
// at the replacement.
// PieChart: one hue per slice. BarChart and HorizontalBarChart: the stock props plus `counts`
// (components/BarChart.js).
const REPLACED_STOCK_COMPONENTS = { EditableTable, PieChart, BarChart, HorizontalBarChart };
const stock = openuiChatLibrary.components;
const nameOf = new Map(Object.values(stock).map((c) => [c.props, c.name]));
const rebuilt = new Map();

function component(name) {
  if (!rebuilt.has(name) && REPLACED_STOCK_COMPONENTS[name]) rebuilt.set(name, REPLACED_STOCK_COMPONENTS[name]);
  if (!rebuilt.has(name)) {
    const original = stock[name];
    const shape = {};
    let changed = false;
    for (const [key, schema] of Object.entries(original.props.shape)) {
      if (REMOVED_STOCK_PROPS[name]?.includes(key)) {
        changed = true;
        continue;
      }
      shape[key] = rebind(schema);
      if (shape[key] !== schema) changed = true;
    }
    rebuilt.set(
      name,
      changed
        ? defineComponent({ name, description: original.description, component: original.component, props: z.object(shape) })
        : original,
    );
  }
  return rebuilt.get(name);
}

// `undefined` means nothing of the schema is left.
function rebind(schema) {
  const name = nameOf.get(schema);
  if (name !== undefined) return removed.has(name) ? undefined : component(name).ref;
  const def = schema?._zod?.def;
  switch (def?.type) {
    case "optional": {
      const inner = rebind(def.innerType);
      return inner === def.innerType ? schema : inner && inner.optional();
    }
    case "default": {
      const inner = rebind(def.innerType);
      return inner === def.innerType ? schema : inner && inner.default(def.defaultValue);
    }
    case "array": {
      const element = rebind(def.element);
      return element === def.element ? schema : element && z.array(element);
    }
    case "union": {
      const options = def.options.map(rebind);
      if (options.every((option, i) => option === def.options[i])) return schema;
      const kept = options.filter(Boolean);
      return kept.length > 1 ? z.union(kept) : kept[0];
    }
    default:
      return schema;
  }
}

// A note, rule or example that names a removed component (or its plural)
// teaches something the island cannot draw. Two lines are about removed
// components without naming one: EditableTable's data note, and the rule for
// the card blocks' shared action.
const namesRemoved = new RegExp(`\\b(${REMOVED_STOCK_COMPONENTS.join("|")})s?\\b`);
const ABOUT_REMOVED = ["data is an array of { id, values } rows", "The card-block action is BLOCK-LEVEL"];
const keep = (text) => !namesRemoved.test(text) && !ABOUT_REMOVED.some((phrase) => text.includes(phrase));

// The stock EditableTable notes describe the stock component; Canvas's own
// replace them.
const aboutStockEditableTable = (text) =>
  text.includes("EditableTable") || text.includes("data is an array of { id, values } rows");
// The stock Layout note sends the model to picsum for image URLs; Canvas's images are real ones the
// agent found (house rule 3I), so the note is replaced.
const aboutPlaceholderImages = (text) => text.includes("picsum.photos");
const CANVAS_IMAGE_NOTE =
  "- Image URLs come only from the Images section of the material, copied exactly. Never a placeholder service or an invented URL; with no Images section, use no images.";
function notesFor(group) {
  const notes = group.notes.filter(keep).map((note) => (aboutPlaceholderImages(note) ? CANVAS_IMAGE_NOTE : note));
  if (!group.components.includes("EditableTable")) return notes;
  return [...notes.filter((note) => !aboutStockEditableTable(note)), ...EDITABLE_TABLE_NOTES];
}

/** `openuiChatLibrary`'s components and groups, without the removed components. */
export const chatLibrary = {
  components: Object.fromEntries(
    Object.keys(stock)
      .filter((name) => !removed.has(name))
      .map((name) => [name, component(name)]),
  ),
  componentGroups: openuiChatLibrary.componentGroups
    .map((group) => ({
      ...group,
      components: group.components.filter((name) => !removed.has(name)),
      ...(group.notes ? { notes: notesFor(group) } : {}),
    }))
    .filter((group) => group.components.length),
};

/** `openuiChatPromptOptions`, without the examples and rules that use a removed component. */
export const chatPromptOptions = {
  ...openuiChatPromptOptions,
  examples: (openuiChatPromptOptions.examples ?? [])
    .filter(keep)
    .map((example, i) => example.replace(/^Example \d+ —/, `Example ${i + 1} —`)),
  additionalRules: (openuiChatPromptOptions.additionalRules ?? []).filter(keep),
};
