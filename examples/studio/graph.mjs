import assert from "node:assert/strict";
import {graphHistory,compareGraph} from "../../pollydb-studio/graph.mjs";
import {graphJS} from "../../pollydb-studio/graph-vendor.mjs";
import {runInNewContext} from "node:vm";

const context={};
runInNewContext(graphJS,context);
assert.equal(typeof context.GitgraphJS.createGitgraph,"function");
const node=(COMMIT_CID,...parents)=>({COMMIT_CID,parents,COMMIT_TIMESTAMP:1,AUTHOR:"studio"});
const ref=(BRANCH_NAME,HEAD_COMMIT)=>({BRANCH_NAME,HEAD_COMMIT});
const nodes=[node("a","outside"),node("b","a"),node("c","a"),node("d","b","c"),node("e","d"),node("f","b")];
const branches=[ref("main","e"),ref("release","e"),ref("test","f")];
const ordered=graphHistory(nodes,branches,"e");
assert.deepEqual(ordered[0].labels,["main","release"]);
assert.deepEqual(ordered.find(n=>n.commit.hash==="d").commit.parents,["b","c"]);
assert.equal(ordered.find(n=>n.commit.hash==="c").labels.length,0);
assert.equal(ordered.find(n=>n.commit.hash==="c").commit.refs.length,1);
assert.equal(ordered.length,nodes.length);
const seen=new Set();
for(const {commit} of ordered){
  assert.ok(commit.parents.every(p=>!seen.has(p)));
  seen.add(commit.hash);
}
assert.deepEqual(ordered.at(-1).commit.parents,["outside"]);
assert.throws(()=>graphHistory([node("x","y"),node("y","x")],[],"x"),/异常/);
assert.deepEqual(graphHistory([],[],null),[]);
console.log("Gitgraph bundle, refs, merges, ordering and truncated history passed");

assert.equal(compareGraph(ordered,"e","f"),null);
const full=graphHistory([...nodes,node("outside")],branches,"e");
const delta=compareGraph(full,"e","f");
assert.deepEqual([...delta.ahead],["f"]);
assert.deepEqual([...delta.behind].sort(),["c","d","e"]);
assert.equal(compareGraph(full,"e","e").ahead.size,0);
assert.equal(compareGraph(full,"b","e").ahead.size,3);
