import assert from "node:assert/strict";
import {randomBytes} from "node:crypto";
const base="http://127.0.0.1:"+(process.env.GUEST_PORT||19876)+"/api/";
let token="";
async function api(path,body,status=200){
  const r=await fetch(base+path,{method:body?"POST":"GET",headers:{"X-Playground-Session":token,"X-Studio":"query","Content-Type":"application/json"},body:JSON.stringify(body)});
  const data=await r.json();
  assert.equal(r.status,status,path+" "+(data.error||""));
  return data;
}
token=(await api("session",{random:randomBytes(24).toString("hex")})).token;
try{
  const {commits}=await api("history");
  const prior=commits.find(c=>c.MESSAGE==="添加订单 JSON 和 Markdown 查询笔记").COMMIT_CID;
  const md={kind:"markdown",column:"body",path:"heading_text:2",compare:""};
  const json={kind:"json",column:"payload",path:"delivery.status",compare:""};
  const docs="nodes?table=docs",orders="nodes?table=shipments";
  const last=async(path,body)=>JSON.parse((await api(path,body)).rows.at(-1).value);
  assert.deepEqual(await last(docs,md),["准备数据","核对物流"]);
  assert.deepEqual(await last(docs,{...md,path:"code_block_lang"}),["python","sql"]);
  assert.deepEqual(await last(docs,{...md,path:"link_host",term:"github.com"}),["docs.python.org","github.com"]);
  assert.equal(await last(docs,{...md,path:"headings",term:"3"}),3);
  assert.equal(await last(orders,{...json,path:"items.0.quantity"}),3);
  assert.equal(await last(orders,{...json,term:"运输中"}),"运输中");
  assert.equal((await last(orders,{...json,path:"",term:"林晓"})).customer.city,"杭州");
  assert.equal(await last(orders+"&snapshot="+prior,{...json,term:"备货中",path:"delivery.status"}),"备货中");
  const diff=await api(orders,{...json,compare:prior});
  assert.deepEqual(diff.rows,[{key:["101"],before:'"备货中"',value:'"运输中"'}]);
  assert.equal((await api(docs,{...md,compare:prior})).rows.length,1);
  await api(orders,{...json,path:"bad'path"},400);
  await api(docs,{...md,column:"other"},400);
  await api(docs,{...md,compare:"0".repeat(64)},403);
  console.log("Node queries, filters, snapshots, diff and validation passed");
}finally{await api("reset",{confirm:"reset"})}
