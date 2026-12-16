import { copyFile, mkdir, readFile, writeFile } from "node:fs/promises";
await mkdir("dist/debugger", { recursive: true });
await copyFile("manifest.json", "dist/manifest.json");
for (const asset of ["popup.html", "popup.css"]) {
  await copyFile("src/popup/" + asset, "dist/" + asset);
}
const page = await readFile("../engine/src/orbit/browser/page.js", "utf8");
// The extension package contains the exact same reviewed, fixed function as
// the isolated backend. No evaluator, downloaded script or model interpolation.
await writeFile(
  "dist/debugger/functions.js",
  "export const PAGE_FUNCTION = " + JSON.stringify(page) + ";\n",
);
