import assert from "node:assert/strict";

const base = "http://127.0.0.1:19874";
async function api(path, status = 200, options) {
  const r = await fetch(base + "/api/" + path, options);
  const result = await r.json();
  assert.equal(r.status, status, path + ": " + JSON.stringify(result));
  return result;
}
function sql(statement, status, headers = {"X-Studio":"query"}) {
  return api("sql",status,{method:"POST", headers:{"Content-Type":"application/json",...headers},
    body:JSON.stringify({sql:statement})});
}

assert.match(await (await fetch(base)).text(), /PollyDB Studio/);
const health = await api("health");
const catalog = await api("catalog");
assert.equal(health.database, catalog.database);
assert.ok(catalog.tables.some(t=>t.name==="products" && t.columns.some(c=>c.name==="price")));
const second = await api("rows?table=products&offset=10");
assert.equal(second.total,24);
assert.equal(second.rows[0].id,"11");
assert.equal((await api("rows?table=products&sort=3&dir=desc")).rows[0].price,"3199");
await api("rows?table=products&offset=-1",400);
await api("rows?table=unknown_table",404);
assert.equal((await sql("SELECT COUNT(*) AS n FROM orders;")).rows[0].n,"4");
await sql("SELECT * FROM products; SELECT 1",400);
await sql("UPDATE products SET stock=stock",400);
await sql("SELECT * FROM no_such_table",400);
await sql("SELECT 1",403,{});
console.log("Studio smoke tests passed:", health.database);
