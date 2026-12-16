// The image block node. Plain .js (no JSX) so node --test can import it
// through editor.js. Its markdown is `![](src)`; the page renders it with the
// view set by setImageView (ImageView.jsx), which shows the preview from the
// asset registry.

import { DecoratorNode } from "lexical";
import { createElement } from "react";

function PlainImageView({ src }) {
  return createElement("img", { src, alt: "" });
}

let ImageView = PlainImageView;

/** The React component that renders an image block; main.jsx sets ImageView.jsx. */
export function setImageView(component) {
  ImageView = component;
}

/** A block image. Its markdown is `![](src)`. */
export class ImageNode extends DecoratorNode {
  static getType() {
    return "image";
  }
  static clone(node) {
    return new ImageNode(node.__src, node.__key);
  }
  static importJSON(json) {
    return $createImageNode(json.src);
  }
  constructor(src, key) {
    super(key);
    this.__src = src;
  }
  exportJSON() {
    return { type: "image", version: 1, src: this.__src };
  }
  getSrc() {
    return this.getLatest().__src;
  }
  getTextContent() {
    return `![](${this.getSrc()})`;
  }
  createDOM() {
    const div = document.createElement("div");
    div.className = "doc-image";
    return div;
  }
  updateDOM() {
    return false;
  }
  isInline() {
    return false;
  }
  decorate() {
    return createElement(ImageView, { src: this.__src });
  }
}

export function $createImageNode(src) {
  return new ImageNode(src);
}

export function $isImageNode(node) {
  return node instanceof ImageNode;
}

// A saved filesystem path can contain spaces and balanced parentheses.
const IMAGE_LINE = /^!\[[^\]]*\]\((.+)\)\s*$/;

export function imageSource(markdown) {
  const match = markdown.trim().match(IMAGE_LINE);
  if (!match) return null;
  const path = match[1].trim();
  return path.startsWith("<") && path.endsWith(">") ? path.slice(1, -1) : path;
}

export const IMAGE = {
  dependencies: [ImageNode],
  type: "element",
  regExp: IMAGE_LINE,
  replace(parentNode, _children, match) {
    parentNode.replace($createImageNode(imageSource(match[0])));
  },
  export(node) {
    return $isImageNode(node) ? `![](${node.getSrc()})` : null;
  },
};
