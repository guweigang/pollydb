import { mkdtempSync, renameSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { setVendorOutput } from "../examples/studio/esbuild-cli.mjs";

const app = fileURLToPath(new URL(".", import.meta.url));
const stage = mkdtempSync(join(app, ".desktop-frontend-"));
try {
  process.chdir(resolve(app, ".."));
  setVendorOutput(stage);
  const files = ["sql", "files", "uploads", "graph", "grid"];
  await import("../examples/studio/sql-editor/bundle.mjs");
  await import("../examples/studio/file-manager/bundle.mjs");
  await import("../examples/studio/uploads/bundle.mjs");
  await import("../examples/studio/bundle-graph.mjs");
  await import("../examples/studio/bundle-grid.mjs");
  for (const name of files) {
    const asset = name + "-vendor.mjs";
    renameSync(join(stage, asset), join(app, asset));
  }
  console.log("Built " + files.length + " Studio vendor modules");
} finally {
  rmSync(stage, { recursive: true, force: true });
}
