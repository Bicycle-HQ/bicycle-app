import { assetFor } from "./image.js";

/** An image block: the preview from the asset registry, with the file name as a caption when there is none. */
export function ImageView({ src }) {
  const dataURL = assetFor(src);
  return (
    <>
      <img src={dataURL ?? ""} alt="" style={{ maxWidth: "100%" }} />
      {dataURL == null && <div className="doc-image-missing">{String(src).split("/").pop()}</div>}
    </>
  );
}
