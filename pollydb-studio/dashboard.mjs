import {forkFor} from "./access.mjs";
import {publication} from "./publication.mjs";
import {metadata} from "./repository.mjs";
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
  const profile=await publication(query);
  const main=branches.find(b=>b.BRANCH_NAME==="main")?.HEAD_COMMIT;
  const requests=reviewStore(scope).openReviews(branches,identity,true).map(r=>({
    number:r.number,id:r.id,title:r.title,status:r.status,head:r.head,at:r.at,
    updated:r.events.at(-1)?.at??r.at,unresolved:r.threads.filter(t=>!t.resolved).length,
    note:["changes","rejected","approved"].includes(r.status)?r.events.filter(e=>e.action===r.status).at(-1)?.text||"":""
  })).sort((a,b)=>b.updated-a.updated);
  const {database,owner,visibility,description,allowFork,allowPR}=profile;
  return {database,user,role,owner,visibility,description,allowFork,allowPR,main,requests};
}
