import { writeFileSync, mkdirSync } from "node:fs";
import { chatPromptOptions as openuiChatPromptOptions } from "../src/chat-library.js";
import { canvasIslandLibrary } from "../src/library.js";

// The shipped system prompt is `library.prompt(openuiChatPromptOptions)`, react-ui's one-call form,
// which adds the chat library's examples and rules (not `.toSpec()`).
// The library is `src/library.js`: the chat catalogue plus Term/Prose/Diff, with container children
// unions widened to offer them (CONTRACT.md section 8).
// The options come from `src/chat-library.js`, without examples and rules for components this
// island does not offer.
// Three chat rules contradict Canvas and are dropped: islands show real data only; Canvas adds
// follow-ups itself; an editable table is offered for any data the person may change.
const DROPPED_RULES = [
  "When asked about data, generate realistic/plausible data",
  "Use FollowUpBlock at the END of a Card to suggest what the user can do or ask next.",
  "Use EditableTable ONLY when the user or app explicitly asks for an editable table; default to Table for read-only data.",
];
const additionalRules = openuiChatPromptOptions.additionalRules.filter(
  (rule) => !DROPPED_RULES.includes(rule),
);
if (additionalRules.length !== openuiChatPromptOptions.additionalRules.length - DROPPED_RULES.length) {
  throw new Error("generate-prompt: a dropped library rule was not found; check openuiChatPromptOptions.additionalRules");
}
const prompt = canvasIslandLibrary.prompt({ ...openuiChatPromptOptions, additionalRules });
// The picsum note is a component-group note that src/chat-library.js replaces. Fail loudly if an
// upgrade brings it back.
if (prompt.includes("picsum")) {
  throw new Error("generate-prompt: the prompt still sends the model to picsum; check notesFor in src/chat-library.js");
}
mkdirSync("dist", { recursive: true });
writeFileSync("dist/system-prompt.txt", prompt);
console.log(`system prompt: ${prompt.length} chars`);
