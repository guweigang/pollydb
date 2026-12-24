import assert from "node:assert/strict";
import {fileDiff} from "../../pollydb-studio/objects.mjs";

const file=(key,etag="v1",size=8)=>({key,etag,size});
const pages={
  before:[[file("gone"),file("same")],[file("dir/data")]],
  after:[[file("same"),file("dir/data","v2")],[file("dir/new")]]
};
async function list(target,cid,prefix,cursor,exact,recursive){
  assert.deepEqual([target,prefix,exact,recursive],["db","",false,true]);
  return {files:pages[cid][Number(cursor)],next:cursor?"":"1"};
}
const changes=await fileDiff("db","before","after",list);
assert.deepEqual(changes.map(c=>[c.key,c.action]),[
  ["gone","删除"],["dir/data","修改"],["dir/new","新增"]
]);
assert.equal(changes[1].before.etag,"v1");
assert.equal(changes[1].after.etag,"v2");
assert.deepEqual(await fileDiff("db","before","before",list),[]);
// Truncated listings must never masquerade as a complete comparison.
await assert.rejects(fileDiff("db","before","after",async()=>({files:[],next:"more"})),/limit/);
console.log("Studio file diff OK");
