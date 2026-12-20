import {forkFor} from "./access.mjs";
import {publication} from "./publication.mjs";
import {commitGraph,metadata} from "./repository.mjs";
import {graphHistory,compareGraph} from "./graph.mjs";
import {reviewStore} from "./reviews.mjs";

// Resolve only published refs. Never send the role catalog to a guest.
export async function forkLabels(query,branches,database,user,identity,guest){
  const refs=new Set(branches.map(b=>b.BRANCH_NAME).filter(name=>name.startsWith("studio_fork_")));
  const labels={};
  if(!refs.size)return labels;
  const roles=guest?[{OID:identity,ROLNAME:user}]:metadata((await query("SELECT oid,rolname FROM pg_catalog.pg_roles")).rows);
  for(const row of roles){
    const ref=forkFor(String(row.OID));
    if(refs.has(ref))labels[ref]=row.ROLNAME+" / "+database;
  }
  return labels;
}

export async function personalWorkspace(query,branches,user,identity,role,scope){
  const profile=await publication(query),own=forkFor(identity);
  const refs=branches.filter(b=>b.BRANCH_NAME==="main"||b.BRANCH_NAME===own);
  const main=refs.find(b=>b.BRANCH_NAME==="main")?.HEAD_COMMIT;
  const fork=refs.find(b=>b.BRANCH_NAME===own);
  const requests=reviewStore(scope).openReviews(refs,identity,true).map(r=>({
    id:r.id,title:r.title,status:r.status,head:r.head,at:r.at,
    updated:r.events.at(-1)?.at??r.at,unresolved:r.threads.filter(t=>!t.resolved).length,
    note:["changes","rejected","approved"].includes(r.status)?r.events.filter(e=>e.action===r.status).at(-1)?.text||"":""
  })).sort((a,b)=>b.updated-a.updated);
  const {database,owner,visibility,description,allowFork,allowPR}=profile;
  const result={database,user,role,owner,visibility,description,allowFork,allowPR,main,
    fork:null,requests,commits:[],comparison:null};
  if(!fork)return result;
  const head=fork.HEAD_COMMIT;
  result.fork={head};
  if(!head||!main)return result;
  const {nodes}=await commitGraph(query,refs,head);
  const history=graphHistory(nodes,refs,head);
  const comparison=compareGraph(history,main,head);
  if(comparison)result.comparison={ahead:comparison.ahead.size,behind:comparison.behind.size};
  const log=metadata((await query("SELECT * FROM POLLY_LOG('"+own+"', 8)")).rows);
  result.commits=log.map(c=>({id:c.COMMIT_CID,message:c.MESSAGE,author:c.AUTHOR,at:Number(c.COMMITTED_AT)*1000,
    unique:comparison?.ahead.has(c.COMMIT_CID)??false}));
  return result;
}
