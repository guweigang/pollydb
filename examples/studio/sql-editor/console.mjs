import assert from "node:assert/strict";
import {consoleSelect} from "../../../pollydb-studio/console.mjs";
import {inBranch} from "../../../pollydb-studio/repository.mjs";
import {page,guestPage} from "../../../pollydb-studio/page.mjs";
const tables=["products","customers","_polly_s3_objects"].map(name=>({schema:"public",name}));
for(const sql of [
  'SELECT * FROM "public"."products" LIMIT 20',
  "select count(*) from products where id in (1,2)",
  "SELECT p.id, c.name FROM products p JOIN customers c ON c.id=p.id",
  "SELECT * FROM (SELECT id FROM products) AS sub",
  "SELECT current_database() AS database_name",
  "SELECT 'it''s; a -- string' AS label"
])assert.equal(consoleSelect(sql+"; ",tables),sql);
for(const sql of [
  null,"", "select 1; select 2", "select 1 -- comment", "select 1 /* comment */",
  "UPDATE products SET price=5", "SELECT * INTO x FROM products", "SELECT next value for seq",
  "select pg_export_snapshot()", "select * from polly_branches()", "select * from pg_catalog.pg_roles",
  'SELECT * FROM "_polly_s3_objects"', 'SELECT * FROM products, "other"',
  "SELECT * FROM products AS OF COMMIT 'abc'", "SELECT * FROM unknown",
  "SELECT * FROM products WHERE id IN (SELECT id FROM hidden)",
  "SELECT POLLY_BLOB_UPLOAD('ticket')", "SELECT 'unclosed", "SELECT 1) UNION SELECT (2",
  "SELECT 1"+" ".repeat(16000)
])assert.equal(consoleSelect(sql,tables),null,sql);
const calls=[];
const db={transaction:fn=>fn({query:async sql=>{
  calls.push(sql);
  return {ok:true,rows:[{BRANCH_NAME:"main",IS_CURRENT:"t"}]};
}})};
await inBranch(db,"main",q=>q("SELECT 1"),{readOnly:true});
assert.deepEqual(calls.slice(0,4),["ROLLBACK",'SWITCH BRANCH "main"',"BEGIN","SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY"]);
for(const html of [page,guestPage]){
  assert.match(html,/id="sql".*SQL Console/);
  assert.doesNotMatch(html,/#sql[,\s{]/);
}
console.log("Console validation and read-only transaction checks passed");

const {activeIdentity,localAdmin}=await import("../../../pollydb-studio/access.mjs");
const original=process.env.STUDIO_LOCAL_SYSADMIN;
try{
  delete process.env.STUDIO_LOCAL_SYSADMIN;
  assert.equal(localAdmin("bootstrap"),false);
  process.env.STUDIO_LOCAL_SYSADMIN="bootstrap";
  assert.equal(localAdmin("other"),false);
  const account={oid:"16384",rolcanlogin:"t",rolsuper:"t"};
  const source={query:async()=>({ok:true,rows:[account]})};
  assert.equal(await activeIdentity(source,"bootstrap"),"16384");
  account.rolsuper="f";
  assert.equal(await activeIdentity(source,"bootstrap"),null);
  account.rolsuper="t";
  account.rolcanlogin="f";
  assert.equal(await activeIdentity(source,"bootstrap"),null);
}finally{
  if(original===undefined)delete process.env.STUDIO_LOCAL_SYSADMIN;
  else process.env.STUDIO_LOCAL_SYSADMIN=original;
}
console.log("Local administrator account checks passed");
