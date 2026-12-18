// Use only with the disposable sample instance. Creates persistent test branches.
import assert from "node:assert/strict";
const port=Number(process.env.STUDIO_PORT||19875);
const prefix="merge-test-"+Date.now();
async function api(branch,path,body,status=200){
  const url=new URL("/api/"+path,"http://127.0.0.1:"+port);
  url.searchParams.set("branch",branch);
  const res=await fetch(url,body?{method:"POST",headers:{"Content-Type":"application/json","X-Studio":"query"},
    body:JSON.stringify({...body,branch})}:{});
  const data=await res.json();
  assert.equal(res.status,status,path+": "+JSON.stringify(data).slice(0,300));
  return data;
}
const main=await api("main","catalog");
const table=main.tables.find(t=>t.name==="products").sqlName;
const source=prefix+"-s",target=prefix+"-t",clean=prefix+"-c";
for(const name of [source,target,clean])await api("main","branch",{name,head:main.head});
const price=async b=>(await api(b,"sql",{sql:"SELECT price FROM products WHERE id=1"})).rows[0].price;
const edit=(b,value,head=main.head)=>api(b,"commit",{table,head,key:{id:"1"},action:"update",values:{price:value},message:"price "+value});
await edit(source,"822");
await edit(target,"755");
const preview=b=>api(b,"preview?source="+source);
const first=await preview(target);
assert.equal(first.conflicts.length,1);
const plan={head:first.TARGET_COMMIT,sourceHead:first.SOURCE_COMMIT,source};
await api(target,"merge",plan,400);
await edit(source,"814",plan.sourceHead);
await api(target,"merge",{...plan,resolution:"SOURCE"},409);
const next=await preview(target);
await api(target,"merge",{...plan,sourceHead:next.SOURCE_COMMIT,resolution:"SOURCE"});
assert.equal(await price(target),"814");
const graph=await api(target,"graph");
const node=graph.nodes.find(n=>n.COMMIT_CID===graph.head);
assert.deepEqual(node.parents,[plan.head,next.SOURCE_COMMIT]);
const history=await api(target,"history?parents=1");
assert.deepEqual(history.commits[0].parents,node.parents);
await api(target,"revert",{head:graph.head,commit:graph.head},400);
const mergePlan=await preview(clean);
await api(clean,"merge",{source,head:main.head,sourceHead:mergePlan.SOURCE_COMMIT});
assert.equal(await price(clean),"814");
await api(source,"revert",{head:next.SOURCE_COMMIT,commit:next.SOURCE_COMMIT});
assert.equal(await price(source),"822");
const reverted=await api(source,"history");
assert.equal(reverted.commits[0].PARENT_CID,next.SOURCE_COMMIT);
assert.equal((await api("main","history")).head,main.head);
console.log("Merge, conflicts, stale head, graph, revert and isolation passed");
