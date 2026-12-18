// Explicitly opt in: this integration test creates a new branch in the sample DB.
import assert from "node:assert/strict";
const name=process.argv[2];
assert.match(name||"",/^studio-test-[0-9]+$/);
const port=Number(process.env.STUDIO_PORT||19874);
async function call(branch,path,body,status=200){
  const url=new URL("/api/"+path,"http://127.0.0.1:"+port);
  url.searchParams.set("branch",branch);
  const r=await fetch(url,body?{method:"POST",headers:{"X-Studio":"query","Content-Type":"application/json"},
    body:JSON.stringify({...body,branch})}:{});
  const result=await r.json();
  assert.equal(r.status,status,path+" "+JSON.stringify(result).slice(0,250));
  return result;
}
const main=await call("main","catalog");
const table=main.tables.find(t=>t.name==="products").sqlName;
await call("main","branch",{head:main.head,name});
const history=()=>call(name,"history");
let head=main.head;
const key={id:"910002"};
async function commit(action,values){
  const message=action+" · 设备 'A'";
  await call(name,"commit",{action,table,values,key,message,head});
  const {commits}=await history();
  assert.equal(commits[0].MESSAGE,message);
  assert.equal(commits[0].PARENT_CID,head);
  const {changes}=await call(name,"diff?"+new URLSearchParams({table,from:head,to:commits[0].COMMIT_CID}));
  assert.equal(changes.length,1);
  head=commits[0].COMMIT_CID;
  return changes[0];
}
const row={...key,name:"Test's device",category:null,price:"915",stock:"0",status:"缺货"};
assert.deepEqual((await commit("insert",row)).after,row);
await call(name,"commit",{action:"delete",table,key,message:"stale",head:main.head},409);
await call(name,"commit",{action:"insert",table,values:row,message:"duplicate",head},400);
assert.equal((await history()).head,head);
const update=await commit("update",{price:"717"});
assert.deepEqual(update.fields,["price"]);
assert.equal(update.before.price,"915");
assert.equal(update.after.price,"717");
for(const branch of ["main",name,"main",name]){
  const data=await call(branch,"sql",{sql:"SELECT price FROM products WHERE id=910002"});
  assert.equal(data.rows.length,branch==="main"?0:1);
}
assert.equal((await commit("delete")).before.price,"717");
assert.equal((await call("main","history")).head,main.head);
console.log("Verified branch, insert, stale head, duplicate, update, isolation, delete and diffs",name);
