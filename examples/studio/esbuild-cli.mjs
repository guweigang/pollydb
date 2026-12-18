import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

let outputDirectory;

export function studioFile(path) {
  return resolve(process.cwd(), path);
}

export function setVendorOutput(directory) {
  outputDirectory = directory;
}

export function writeVendor(name, contents) {
  writeFileSync(join(outputDirectory || studioFile("pollydb-studio"), name), contents);
}

function esbuildExecutable() {
  if (process.env.ESBUILD_BINARY_PATH) return process.env.ESBUILD_BINARY_PATH;
  const platform = process.platform + "-" + process.arch;
  const binary = process.platform === "win32" ? "esbuild.exe" : "bin/esbuild";
  const executable = studioFile("build/sqlvendor/node_modules/@esbuild/" + platform + "/" + binary);
  if (!existsSync(executable)) {
    throw Error("Missing native esbuild. Prepare the Studio frontend dependencies first.");
  }
  return executable;
}

export function bundleBrowser(entry, { nodePaths, globalName, production = false }) {
  const binary = esbuildExecutable();
  const temporary = mkdtempSync(join(tmpdir(), "studio-esbuild-"));
  try {
    const outfile = join(temporary, "bundle.js");
    const metafile = join(temporary, "metadata.json");
    const args = ["./" + entry, "--bundle", "--minify", "--format=iife", "--target=es2022",
      "--legal-comments=inline", "--global-name=" + globalName,
      "--outfile=" + outfile, "--metafile=" + metafile];
    if (production) args.push('--define:process.env.NODE_ENV="production"');
    const result = spawnSync(binary, args, {
      encoding: "utf8", cwd: process.cwd(),
      env: { ...process.env, NODE_PATH: nodePaths.join(process.platform === "win32" ? ";" : ":") },
    });
    if (result.error) throw result.error;
    if (result.status !== 0) throw Error(result.stderr || "esbuild failed");
    return { script: readFileSync(outfile, "utf8"), inputs: JSON.parse(readFileSync(metafile, "utf8")).inputs };
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}
