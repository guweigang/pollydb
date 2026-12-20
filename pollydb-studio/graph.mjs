// Adapt PollyDB's breadth-first response to Gitgraph's newest-first git2json import.
export function graphHistory(nodes,branches,head){
  const pending=new Map(nodes.map(n=>[n.COMMIT_CID,n]));
  const firstParents=new Set(nodes.map(n=>n.parents[0]));
  const history=[];
  while(pending.size){
    const parents=new Set([...pending.values()].flatMap(n=>n.parents));
    const next=[...pending.values()].filter(n=>!parents.has(n.COMMIT_CID))
      .sort((a,b)=>Number(b.COMMIT_CID===head)-Number(a.COMMIT_CID===head)||b.COMMIT_TIMESTAMP-a.COMMIT_TIMESTAMP)[0];
    if(!next)throw Error("提交关系异常");
    const hash=next.COMMIT_CID;
    pending.delete(hash);
    const labels=branches.filter(b=>b.HEAD_COMMIT===hash).map(b=>b.BRANCH_NAME);
    // Namespace refs so Gitgraph doesn't interpret database names as HEAD or tags.
    const refs=labels.map(label=>"refs/heads/"+label);
    // Keep merged histories visible even after the source branch was removed.
    if(!refs.length&&!firstParents.has(hash))refs.push("archive/"+hash);
    history.push({node:next,labels,commit:{hash,parents:next.parents,refs,subject:"",
      author:{name:next.AUTHOR||"",email:""}}});
  }
  return history;
}

// The graph is bounded. Never infer divergence from a missing parent.
export function compareGraph(history,base,head){
  const sides=new Map([[base,1]]);
  sides.set(head,(sides.get(head)||0)|2);
  const ahead=new Set(),behind=new Set();
  for(const {node} of history){
    const id=node.COMMIT_CID,side=sides.get(id);
    if(!side)continue;
    sides.delete(id);
    if(side===1)behind.add(id);
    if(side===2)ahead.add(id);
    for(const parent of node.parents)sides.set(parent,(sides.get(parent)||0)|side);
  }
  if(sides.size&&base!==head)return null;
  return {ahead,behind};
}
