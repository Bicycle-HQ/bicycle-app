import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

/**
 * A term and its one-line hover explanation. Data, not UI: its renderer is `() => null`, and it is
 * in no children union, so the prompt never offers it in a `Card`.
 * Passed only in `Prose`'s second argument.
 */
export const Term = defineComponent({
  name: "Term",
  props: z.object({
    text: z.string(),
    explanation: z.string(),
  }),
  description:
    "A term and its one-line explanation. Never used on its own — pass it in Prose's second argument to make that word hoverable.",
  component: () => null,
});
