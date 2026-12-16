import test from "node:test";
import assert from "node:assert/strict";
import { imageMessage, isImageType, setAssets, addAsset, assetFor, imageFiles, createImageChain } from "./image.js";
import { ImageNode } from "./image-node.js";

test("only image types are taken", () => {
  assert.equal(isImageType("image/png"), true);
  assert.equal(isImageType("text/plain"), false);
});
test("imageMessage carries the block after which the image goes", () => {
  assert.deepEqual(imageMessage({ afterBlockID: "b-1", filename: "sync.png", mediaType: "image/png", base64: "AA==" }),
    { type: "docImage", v: 1, afterBlockID: "b-1", filename: "sync.png", mediaType: "image/png", base64: "AA==" });
});
test("assets from loadDocument and applyBlock are found by path", () => {
  setAssets({ "/a.png": "data:a" });
  addAsset({ path: "/b.png", dataURL: "data:b" });
  addAsset(null);
  assert.equal(assetFor("/a.png"), "data:a");
  assert.equal(assetFor("/b.png"), "data:b");
  assert.equal(assetFor("/c.png"), undefined);
});
test("ImageNode is importable from its own plain module", () => {
  assert.equal(ImageNode.getType(), "image");
});

test("imageFiles returns every image file in order and skips the rest", () => {
  const a = { name: "a.png", type: "image/png" };
  const t = { name: "t.txt", type: "text/plain" };
  const b = { name: "b.jpg", type: "image/jpeg" };
  assert.deepEqual(imageFiles({ files: [a, t, b] }), [a, b]);
  assert.deepEqual(imageFiles(null), []);
});
test("each person image applyBlock sends the next image after its block, whatever insertAfter says", () => {
  const chain = createImageChain();
  const a = { name: "a.png" }, b = { name: "b.png" }, c = { name: "c.png" };
  assert.deepEqual(chain.start([a, b, c], "b-caret"), { file: a, afterBlockID: "b-caret" });
  // A paragraph, or an image written by the model, is not an answer.
  assert.equal(chain.applied({ blockID: "b-other", kind: "paragraph", insertAfter: null, by: "person" }), null);
  assert.equal(chain.applied({ blockID: "b-model", kind: "image", insertAfter: "b-caret", by: "model" }), null);
  assert.deepEqual(chain.applied({ blockID: "b-imga", kind: "image", insertAfter: "b-caret", by: "person" }),
    { file: b, afterBlockID: "b-imga" });
  // The anchor was gone, so Swift appended after the last block: still the answer.
  assert.deepEqual(chain.applied({ blockID: "b-imgb", kind: "image", insertAfter: "b-end", by: "person" }),
    { file: c, afterBlockID: "b-imgb" });
  assert.equal(chain.applied({ blockID: "b-imgc", kind: "image", insertAfter: "b-imgb", by: "person" }), null);
});
test("a load whose last block is an image continues the chain after it", () => {
  const chain = createImageChain();
  const a = { name: "a" }, b = { name: "b" }, c = { name: "c" };
  assert.deepEqual(chain.start([a, b, c], null), { file: a, afterBlockID: null });
  // The empty document's answer is a loadDocument holding the first image.
  assert.deepEqual(chain.loaded([{ id: "b-imga", kind: "image", markdown: "![](/x/a.png)" }]),
    { file: b, afterBlockID: "b-imga" });
  assert.deepEqual(chain.applied({ blockID: "b-imgb", kind: "image", insertAfter: "b-imga", by: "person" }),
    { file: c, afterBlockID: "b-imgb" });
});
test("a load whose last block is not an image clears the images still waiting", () => {
  const chain = createImageChain();
  chain.start([{ name: "a" }, { name: "b" }], "b-1");
  assert.equal(chain.loaded([{ id: "b-1", kind: "paragraph", markdown: "x" }]), null);
  assert.equal(chain.applied({ blockID: "b-x", kind: "image", insertAfter: "b-1", by: "person" }), null);
  assert.equal(chain.loaded([]), null);
});

test("a late preview of an existing image does not consume the next dropped image", () => {
  const chain = createImageChain();
  const a = { name: "a.png" }, b = { name: "b.png" };
  chain.start([a, b], "b-caret");
  assert.equal(chain.applied({ blockID: "b-old-image", kind: "image", insertAfter: null, by: "person" }), null);
  assert.deepEqual(chain.applied({ blockID: "b-new-image", kind: "image", insertAfter: "b-caret", by: "person" }),
    { file: b, afterBlockID: "b-new-image" });
});
