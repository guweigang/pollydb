import {dataDirectory,forkFor,hash,saveRecord,recordFiles,removeRecord} from "./access.mjs";
import {inBranch,previewMerge,merge} from "./repository.mjs";
import {studioEnv,pgHost,publicOrigin} from "./runtime-config.mjs";

function stars(oid){
  if(!/^\d+$/.test(String(oid)))throw Error("Invalid database");
  return dataDirectory("stars-"+hash(String(oid)));
}
export function starState(oid,identity){
  const dir=stars(oid);
  const files=recordFiles(dir).filter(n=>/^[a-f0-9]{64}\.json$/.test(n));
  return {stars:files.length,starred:!!identity&&files.includes(hash(String(identity))+".json")};
}
export function setStar(oid,identity,value){
  if(typeof value!=="boolean"||!/^\d+$/.test(String(identity)))throw Error("Invalid star");
  const dir=stars(oid),id=hash(String(identity));
  if(value)saveRecord(dir,id,{at:Date.now()});
  else removeRecord(dir,id);
  return starState(oid,identity);
}
export function connectionGuide(db,user){
  const production=!!publicOrigin();
  const host=studioEnv.STUDIO_PUBLIC_PG_HOST||(production?"":pgHost());
  const pg=Number(studioEnv.STUDIO_PUBLIC_PG_PORT||(production?"":studioEnv.STUDIO_AUTH_PGPORT));
  const base=studioEnv.STUDIO_PUBLIC_REPO_ORIGIN||(production?"":"http://127.0.0.1:"+(studioEnv.STUDIO_REPO_PORT||19174));
  const port=value=>Number.isInteger(value)&&value>0&&value<=65535;
  let repo=null;
  try{
    const url=new URL(base);
    if((url.protocol==="https:"||(!production&&url.protocol==="http:"))&&base.replace(/\/$/,"")===url.origin)
      repo=url.origin+"/repos/pollytree/"+encodeURIComponent(db.name);
  }catch{}
  return {user,host,pg:/^[A-Za-z0-9.-]+$/.test(host)&&port(pg)?pg:null,repo};
}

// Both refs are server-selected. No caller-supplied destination, source or
// blanket conflict policy can turn a fork sync into an upstream write.
export async function syncUpstream(db,identity,input=null){
  return syncBranches(db,forkFor(identity),"main",input);
}

export function syncBranches(db,target,source,input=null){
  return inBranch(db,target,async(query,head,branches)=>{
    const main=branches.find(b=>b.BRANCH_NAME===source)?.HEAD_COMMIT;
    if(!head||!main)throw Error("Fork unavailable");
    const plan=await previewMerge(query,target,source);
    if(plan.TARGET_COMMIT!==head||plan.SOURCE_COMMIT!==main)throw Error("Sync changed");
    const current=head===main||plan.BASE_COMMIT===main;
    const count=Number(plan.CONFLICT_COUNT);
    if(!Number.isSafeInteger(count)||count<0||plan.conflicts.length!==count)throw Error("Incomplete preview");
    if(!input)return {head,main,current,changes:Number(plan.CHANGED_KEYS),
      conflicts:plan.conflicts.map(c=>({table:c.TABLE_NAME,key:c.ROW_KEY_HEX,local:c.TARGET_ROW,upstream:c.SOURCE_ROW}))};
    if(head!==input.head||main!==input.main)throw Error("Sync changed");
    if(current)return {current:true};
    if(count&&(!input.choices||typeof input.choices!=="object"||Array.isArray(input.choices)||
        plan.conflicts.some(c=>!["SOURCE","TARGET"].includes(input.choices[c.ROW_KEY_HEX]))))
      throw Error("Unresolved conflicts");
    await merge(query,target,{head,source,sourceHead:main,choices:count?input.choices:null});
    return {merged:true};
  },{readOnly:!input});
}
