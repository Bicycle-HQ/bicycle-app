import React from "react";
import { defineComponent, useTriggerAction } from "@openuidev/react-lang";
import { chatLibrary as openuiChatLibrary } from "../chat-library.js";
import { z } from "zod/v4";
import { TaggedItem } from "./TaggedItem.js";

const h = React.createElement;

const shipped = openuiChatLibrary.components;

/**
 * `ListBlock`, re-defined so a `TaggedItem` may sit beside a `ListItem`, and so a row reads as what
 * it is.
 * The shipped `items` is not a union, and the shipped ListBlock draws its children itself, so the
 * renderer is ours and calls `renderNode` for non-ListItems.
 *
 * - Numbers only for `variant: "number"` (ordered steps).
 * - A row with an action is visibly a link: link-coloured title, a trailing "Open ↗" (or actionLabel), hover ground, focus ring, Enter and Space activate it.
 * - A title starting with an id-like token (`ABC-123`, `#42`) shows it as a small chip.
 *
 * The shipped class names stay on the row so `show.js` and older styles still find it.
 */
const ID_TOKEN = /^\s*((?:[A-Z][A-Z0-9]*-\d+)|(?:#\d+))\b\s*[—–:·-]?\s*/;

function splitIdToken(title) {
  const match = ID_TOKEN.exec(title);
  if (!match || match[0].length >= title.length) return { token: null, rest: title };
  return { token: match[1], rest: title.slice(match[0].length) };
}

export const ListBlock = defineComponent({
  name: "ListBlock",
  description:
    "A list of rows: ListItem for a title with an optional subtitle and action, TaggedItem for a short tag beside one line of text. Mix them freely. Rows carry no numbers; pass variant \"number\" only for ordered steps a reader follows in sequence.",
  props: z.object({
    ...shipped.ListBlock.props.shape,
    items: z.array(z.union([shipped.ListItem.ref, TaggedItem.ref])),
  }),
  component: ({ props, renderNode, statementId }) => {
    const triggerAction = useTriggerAction();
    const items = props.items ?? [];
    const variant = props.variant ?? "plain";

    return h(
      "div",
      { className: "openui-list-block cm-list", "data-block-id": statementId },
      items.map((item, index) => {
        // Anything that is not a ListItem renders itself, dispatched on the parsed node's
        // `typeName`.
        // Item n is `<list>:i<n>`. A TaggedItem carries its own statement id; show.js finds it as
        // the nth child.
        if (item?.typeName !== "ListItem") return h(React.Fragment, { key: index }, renderNode(item));

        const title = String(item?.props?.title ?? "");
        const subtitle = item?.props?.subtitle ? String(item.props.subtitle) : undefined;
        const image = item?.props?.image;
        const action = item?.props?.action;
        const actionLabel = item?.props?.actionLabel ? String(item.props.actionLabel) : "Open";
        return h(Row, {
          key: index,
          partId: statementId ? `${statementId}:i${index + 1}` : undefined,
          variant,
          index,
          title,
          subtitle,
          image: variant === "image" ? image : undefined,
          actionLabel: action ? actionLabel : undefined,
          onActivate: action ? () => triggerAction(title, undefined, action) : undefined,
        });
      }),
    );
  },
});

function Row({ partId, variant, index, title, subtitle, image, actionLabel, onActivate }) {
  const clickable = !!onActivate;
  const { token, rest } = splitIdToken(title);
  const indicator =
    variant === "number"
      ? h("span", { className: "cm-row-number" }, String(index + 1))
      : image && (image.src || image.alt)
        ? h("img", { className: "cm-row-image", src: image.src, alt: image.alt, width: 40, height: 40 })
        : null;

  return h(
    "div",
    {
      className: "openui-list-item-wrapper cm-row" + (clickable ? " cm-row-action" : ""),
      "data-block-id": partId,
      "data-block-part": partId ? "" : undefined,
      role: clickable ? "link" : undefined,
      tabIndex: clickable ? 0 : undefined,
      onClick: onActivate,
      onKeyDown: clickable
        ? (event) => {
            if (event.key === "Enter" || event.key === " ") {
              event.preventDefault();
              onActivate();
            }
          }
        : undefined,
    },
    indicator,
    h(
      "div",
      { className: "cm-row-text" },
      h(
        "div",
        { className: "openui-list-item-title cm-row-title" },
        token ? h("span", { className: "cm-row-id" }, token) : null,
        h("span", { className: "cm-row-title-text" }, rest),
      ),
      subtitle ? h("div", { className: "openui-list-item-subtitle cm-row-subtitle" }, subtitle) : null,
    ),
    clickable ? h("span", { className: "cm-row-open", "aria-hidden": "true" }, `${actionLabel} ↗`) : null,
  );
}
