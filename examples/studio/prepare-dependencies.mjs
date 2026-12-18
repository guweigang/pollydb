import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../../", import.meta.url));
const packages = [
  ["sql-editor", "sqlvendor"],
  ["file-manager", "filesvendor"],
  ["uploads", "uploadvendor"],
  ["graph", "graphvendor"],
  ["grid", "gridvendor"],
];
const windows = process.platform === "win32";
const npm = windows ? process.env.ComSpec || "cmd.exe" : "npm";
const args = [...(windows ? ["/d", "/c", "npm.cmd"] : []), "ci", "--ignore-scripts", "--no-audit", "--no-fund"];

for (const [source, name] of packages) {
  const input = join(root, "examples/studio", source);
  const target = join(root, "build", name);
  mkdirSync(target, { recursive: true });
  for (const manifest of ["package.json", "package-lock.json"]) {
    copyFileSync(join(input, manifest), join(target, manifest));
  }
  const result = spawnSync(npm, args, { cwd: target, stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0) throw Error("Failed to prepare " + source + " dependencies");
}
