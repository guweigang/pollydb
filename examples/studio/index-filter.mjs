// Run only against a disposable Workbench preview with the products sample.
import assert from "node:assert/strict";
import {ddl} from "../../pollydb-studio/schema.mjs";
async function call(path,body,status=200){
  const r=await fetch("http://127.0.0.1:19875/api/"+path,body?{method:"POST",headers:{"X-Studio":"query","Content-Type":"application/json"},body:JSON.stringify(body)}:{});
  const data=await r.json();
  assert.equal(r.status,status,path+" "+JSON.stringify(data).slice(0,350));
  return data;
}
const query=(rules,mode="AND",status)=>call("rows?table=products&size=10&sort=3&dir=desc",{filter:{rules,mode}},status);
const text={column:"name",op:"contains",value:"耳机"},price={column:"price",op:">=",value:"1000"};
assert.equal((await query([text,price])).total,2);
assert.equal((await query([text,price],"OR")).total,6);
assert.equal((await query([{...text,op:"prefix",value:"Studio"}])).total,1);
assert.equal((await query([{...text,value:"%' OR 1=1 --"}])).total,0);
await query([{...text,op:"bad"}],"AND",400);
await query([{...text,column:"unknown"}],"AND",400);
assert.equal((await query([{column:"id",op:"present"}])).total,24);
const idx="idx_test_"+Date.now();
const get=async()=>{const {tables,head}=await call("catalog");return {head,indexes:tables.find(t=>t.name==="products").indexes}};
async function change(action,index,status){
  const {head}=await get();
  const spec={schema:"public",name:"products",index,fields:["category","price"],action};
  await call("schema",{spec,head,branch:"main",databaseWide:true,preview:ddl(spec),confirm:index},status);
}
await change("dropIndex","products_pkey",400);
await change("createIndex",idx);
assert.deepEqual((await get()).indexes.find(i=>i.name===idx).columns,["category","price"]);
await change("dropIndex",idx);
assert.ok(!(await get()).indexes.some(i=>i.name===idx));
console.log("Index lifecycle, protected key, filters passed");
