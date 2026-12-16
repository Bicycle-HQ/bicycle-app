// Pure helpers for images in the document page: the docImage message, the
// media type check, and the preview registry (file path -> data URL). Swift
// saves the file and answers with an image block; the page shows the preview
// from this registry, filled by loadDocument.assets and applyBlock.asset.

import { CONTRACT_VERSION } from "./contract.js";

/** True for an image media type (image/png, image/jpeg, ...). */
export function isImageType(mediaType) {
  return typeof mediaType === "string" && mediaType.startsWith("image/");
}

/** The docImage message for a pasted or dropped image. */
export function imageMessage({ afterBlockID, filename, mediaType, base64 }) {
  return { type: "docImage", v: CONTRACT_VERSION, afterBlockID: afterBlockID ?? null, filename, mediaType, base64 };
}

/** The base64 part of a `data:<type>;base64,<data>` URL. */
export function base64OfDataURL(dataURL) {
  const comma = dataURL.indexOf(",");
  return comma < 0 ? "" : dataURL.slice(comma + 1);
}

let assets = new Map();

/** Replaces the registry with `map` ({path: dataURL}), as loadDocument does. */
export function setAssets(map) {
  assets = new Map();
  if (map == null || typeof map !== "object") return;
  for (const [path, dataURL] of Object.entries(map)) {
    if (typeof dataURL === "string") assets.set(path, dataURL);
  }
}

/** Adds one `{path, dataURL}` (applyBlock.asset); null or a malformed asset is ignored. */
export function addAsset(asset) {
  if (asset == null || typeof asset.path !== "string" || typeof asset.dataURL !== "string") return;
  assets.set(asset.path, asset.dataURL);
}

/** The data URL for a file path, or undefined. */
export function assetFor(path) {
  return assets.get(path);
}

const IMAGE_TYPES = { png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp", heic: "image/heic", heif: "image/heif", tiff: "image/tiff", tif: "image/tiff", bmp: "image/bmp", avif: "image/avif", svg: "image/svg+xml" };
export function imageMediaType(file) {
  if (isImageType(file.type)) return file.type;
  return IMAGE_TYPES[file.name?.split(".").pop()?.toLowerCase()] ?? (file.type ? "" : "application/octet-stream");
}

/** Every image file in a DataTransfer (clipboard or drop), in order. */
export function imageFiles(transfer) {
  const files = [...(transfer?.files ?? [])];
  const candidates = files.length ? files : [...(transfer?.items ?? [])]
    .filter(item => item.kind === "file").map(item => item.getAsFile()).filter(Boolean);
  // Finder can omit the MIME type. Swift decodes bytes before accepting the
  // image, so unnamed/unknown files still get a meaningful failure message.
  return candidates.filter(file => Boolean(imageMediaType(file)));
}

/**
 * True for the applyBlock that answers a pasted or dropped image: an image
 * block by the person, inserted after a block. A late preview for an image
 * already shown replaces its block, so its insertAfter is null.
 */
export function isImageInsert({ kind, by, insertAfter }) {
  return kind === "image" && by === "person" && insertAfter != null;
}

/**
 * Several images from one paste or drop, sent one at a time so they keep their order. The first
 * goes after `afterBlockID`; each later one goes after the block Swift answered the previous one
 * with.
 * An answer is an applyBlock with kind "image", by "person" and a non-null insertAfter (its value
 * is not checked: Swift appends when the anchor is gone).
 * A load whose last block is an image also continues the chain; any other load clears it. `start`,
 * `applied` and `loaded` return the next `{file, afterBlockID}`, or null.
 */
export function createImageChain() {
  let waiting = [];
  const next = afterBlockID => (waiting.length === 0 ? null : { file: waiting.shift(), afterBlockID });
  return {
    start(files, afterBlockID) {
      if (files.length === 0) return null;
      waiting = files.slice(1);
      return { file: files[0], afterBlockID: afterBlockID ?? null };
    },
    applied(p) {
      return isImageInsert(p) ? next(p.blockID) : null;
    },
    loaded(blocks) {
      const last = Array.isArray(blocks) && blocks.length > 0 ? blocks[blocks.length - 1] : null;
      if (last?.kind === "image") return next(last.id);
      waiting = [];
      return null;
    },
    failed(afterBlockID) {
      return next(afterBlockID);
    },
    reset() {
      waiting = [];
    },
  };
}
