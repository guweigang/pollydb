import assert from "node:assert/strict";
import {randomBytes} from "node:crypto";

const base="http://127.0.0.1:"+ (process.env.GUEST_PORT||19876) +"/api/";
async function api(token,path,body,status=200){
  const response=await fetch(base+path,{
    method:body?"POST":"GET",
    headers:{"X-Studio":"query","Content-Type":"application/json",...(token?{"X-Playground-Session":token}:{})},
    body:body?JSON.stringify(body):undefined
  });
  assert.equal(response.status,status,path);
  const result=await response.json();
  if(token)assert.ok(!JSON.stringify(result).includes(token),path);
  return result;
}
const open=async()=>(await api(null,"session",{random:randomBytes(24).toString("hex")})).token;
await api(null,"catalog",null,401);
const a=await open(),b=await open();
assert.notEqual(a,b);
const first=await api(a,"catalog");
assert.equal(first.database,"playground");
assert.deepEqual(first.branches.map(r=>r.BRANCH_NAME),["main"]);
const table=first.tables.find(t=>t.name==="docs").sqlName;
for(const path of ["schema","branch","sql","merge"])await api(a,path,{},403);
await api(a,"catalog?branch=other",null,403);
const native=await api(a,"search?table=docs",{terms:"促销"});
assert.match(native.engine,/POLLY_FTS/);
assert.equal(native.rows[0].id,"2");
const marker="sandbox"+randomBytes(6).toString("hex");
const change={table,head:first.head,branch:"main",action:"update",key:{id:"2"},values:{body:"# "+marker},message:"验证访客隔离"};
await api(a,"commit?snapshot="+first.head,change,400);
await api(a,"commit",change);
const next=await api(a,"history?parents=1");
assert.notEqual(first.head,next.head);
await api(a,"graph");
const past="&snapshot="+first.head;
assert.equal((await api(a,"search?table=docs",{terms:marker})).rows[0].body,change.values.body);
assert.equal((await api(a,"search?table=docs"+past,{terms:marker})).rows.length,0);
assert.match((await api(a,"rows?table=docs"+past)).rows[1].body,/促销/);
assert.equal((await api(b,"catalog")).head,first.head);
assert.equal((await api(b,"search?table=docs",{terms:marker})).rows.length,0);
await api(b,"rows?table=docs&snapshot="+next.head,null,403);
await api(b,"search?table=docs&snapshot="+next.head,{terms:marker},403);
const diff="diff?table="+encodeURIComponent(table)+"&from="+first.head+"&to="+next.head;
await api(b,diff,null,403);
assert.equal((await api(a,diff)).changes.length,1);
console.log("Visitor isolation, Markdown FTS, history, graph, snapshots and diff passed");
await api(a,"expire",{},403);
await api(a,"reset",{},400);
await api(a,"reset",{confirm:"reset",branch:b});
await api(a,"catalog",null,401);
assert.equal((await api(b,"catalog")).head,first.head);
await api(b,"reset",{confirm:"reset"});
const fresh=await open();
assert.equal((await api(fresh,"catalog")).head,first.head);
await api(fresh,"reset",{confirm:"reset"});
console.log("Visitor reset and clean restart passed");
