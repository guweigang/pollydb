import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { preview, publish, scenario, snapshot } from "./price-data.mjs";

const here = new URL("./", import.meta.url);
const polly = process.env.POLLY_BIN ? resolve(process.env.POLLY_BIN) : fileURLToPath(new URL("../../build/polly", here));
const schema = readFileSync(new URL("schema.sql", here), "utf8");
const workspace = mkdtempSync(join(tmpdir(), "polly-price-release-"));
const env = { ...process.env, POLLYTREE_META_DIR: join(workspace, "meta"), NO_COLOR: "1" };
let repo;
let generation = 0;
let review;
let release;

process.on("exit", () => rmSync(workspace, { recursive: true, force: true }));
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => process.exit(0));

function run(args, input) {
  return execFileSync(polly, args, { env, input, encoding: "utf8", maxBuffer: 4 * 1024 * 1024, timeout: 10000 });
}

function sql(branch, script) {
  const result = JSON.parse(run(["sql", "--json", repo, branch], script)).at(-1);
  return result.rows.map((cells) => Object.fromEntries(result.columns.map((key, i) => [key.toLowerCase(), cells[i]])));
}

function reset() {
  repo = join(workspace, `pricing-${++generation}`);
  run(["init", repo, "main"]);
  scenario(sql, schema);
  review = preview(sql);
  release = null;
}

function state() {
  return { ...review, release, generation };
}

async function readBody(req) {
  let body = "";
  for await (const chunk of req) {
    body += chunk;
    if (body.length > 4096) return null;
  }
  try { return JSON.parse(body); } catch { return null; }
}

const staticFiles = new Map([
  ["/", ["index.html", "text/html"]],
  ["/app.js", ["app.js", "text/javascript"]],
  ["/styles.css", ["styles.css", "text/css"]],
  ["/logo.png", ["../assets/pollydb_logo.png", "image/png"]],
]);

reset();
if (process.argv.includes("--check")) {
  assert.equal(review.promoCount, 500);
  assert.equal(review.onlineCount, 12);
  assert.equal(review.conflicts.length, 3);
  assert.equal(review.preserved.length, 9);
  const choices = { "SKU-001": "online", "SKU-002": "draft", "SKU-003": "draft" };
  const result = publish(sql, review, choices);
  assert.deepEqual(result.parents, [review.online, result.source]);
  const onlineBefore = new Map(snapshot(sql, review.online).map(({ sku, price }) => [sku, price]));
  const draftBefore = new Map(snapshot(sql, review.proposed).map(({ sku, price }) => [sku, price]));
  const final = snapshot(sql, result.commit);
  assert.equal(final.length, 509);
  for (const { sku, price } of final) {
    assert.equal(price, choices[sku] === "online" || sku >= "SKU-501" ? onlineBefore.get(sku) : draftBefore.get(sku), sku);
  }
  assert.equal(onlineBefore.get("SKU-001"), 13900);
  assert.equal(draftBefore.get("SKU-001"), 11900);
  console.log("Verified: 509 rows, all 3 decisions, 9 protected online changes, two merge parents, and historical reads.");
  process.exit(0);
}

const server = createServer(async (req, res) => {
  function json(code, value) {
    res.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
    res.end(JSON.stringify(value));
  }
  const localHost = `127.0.0.1:${server.address().port}`;
  if (req.headers.host !== localHost) return json(403, { error: "请使用本地演示地址。" });
  const path = req.url;
  try {
    if (req.method === "GET") {
      if (path === "/api/review") return json(200, state());
      if (!staticFiles.has(path)) return json(404, { error: "未找到页面。" });
      const [file, type] = staticFiles.get(path);
      const content = readFileSync(new URL(file, here));
      res.writeHead(200, { "Content-Type": `${type}${type.startsWith("text/") ? "; charset=utf-8" : ""}` });
      return res.end(content);
    }
    if (req.method !== "POST" || !["/api/reset", "/api/publish"].includes(path)) return json(404, { error: "未找到操作。" });
    if (req.headers["content-type"] !== "application/json" || (req.headers.origin && req.headers.origin !== `http://${localHost}`)) {
      return json(403, { error: "请求不是来自当前演示。" });
    }
    const body = await readBody(req);
    if (!body || body.generation !== generation) return json(409, { error: "演示状态已变化，请刷新页面。" });
    if (path === "/api/reset") {
      const previous = repo;
      reset();
      rmSync(previous, { recursive: true, force: true });
      return json(200, state());
    }
    if (release) return json(409, { error: "这份价表已经发布，请刷新查看。" });
    const choices = body.choices;
    if (!choices || Object.keys(choices).length !== review.conflicts.length || !review.conflicts.every(({ sku }) => ["online", "draft"].includes(choices[sku]))) {
      return json(422, { error: "请先确认每一条冲突报价。" });
    }
    release = publish(sql, review, choices);
    if (!release) return json(409, { error: "审核版本已变化；未发布任何价格，请重置演示。" });
    return json(200, state());
  } catch (error) {
    console.error(error.message);
    json(500, { error: "PollyDB 操作失败，请查看服务日志。" });
  }
});

server.listen(Number(process.env.PORT || 4178), "127.0.0.1", () => {
  console.log(`PollyDB price review: http://127.0.0.1:${server.address().port}/`);
});
