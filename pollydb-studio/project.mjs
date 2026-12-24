import {dataDirectory,fetchRecord,saveRecord,forkFor,hash} from "./access.mjs";
import {overviewCache} from "./native-resources.mjs";
import {commitGraph,metadata,inBranch} from "./repository.mjs";
import {graphHistory,compareGraph} from "./graph.mjs";
import {labelCommit} from "./schema-history.mjs";
import {getObject,writeObject} from "./objects.mjs";

const isFork=name=>/^studio_fork_[a-f0-9]{64}$/.test(name);
const forksDir=oid=>dataDirectory("forks-"+hash(String(oid)));
export function recordFork(db,own,user,head){
  saveRecord(forksDir(db.oid),hash(own),{user,base:head,at:Date.now()});
}
export function permissions(session,branch){
  const admin=session?.role==="admin",mine=session&&forkFor(session.identity)===branch;
  return {read:branch==="main"||admin||!!mine,write:!!mine||!!admin&&!isFork(branch)&&!branch.startsWith("hub_pr_"),admin:!!admin};
}
export function publicRefs(branches,session){
  return branches.filter(b=>permissions(session,b.BRANCH_NAME).read);
}
export function forkCount(branches){
  return branches.filter(b=>isFork(b.BRANCH_NAME)).length;
}
export async function branchList(query,db,branches,session,forks){
  const main=branches.find(b=>b.BRANCH_NAME==="main")?.HEAD_COMMIT;
  const refs=forks?branches.filter(b=>isFork(b.BRANCH_NAME)):publicRefs(branches,session);
  if(!refs.length)return [];
  const users=new Map();
  if(refs.some(b=>isFork(b.BRANCH_NAME))){
    for(const r of metadata((await query("SELECT oid,rolname FROM pg_catalog.pg_roles")).rows))
      users.set(forkFor(String(r.OID)),r.ROLNAME);
  }
  const {nodes}=await commitGraph(query,refs,main,512);
  const history=graphHistory(nodes,refs,main);
  const tips=new Map(nodes.map(c=>[c.COMMIT_CID,c]));
  return refs.map(({BRANCH_NAME:name,HEAD_COMMIT:head})=>{
    const stored=isFork(name)?fetchRecord(forksDir(db.oid),hash(name)):null;
    const user=users.get(name)||stored?.user||null;
    const comparison=head&&main?compareGraph(history,main,head):null;
    const canOpen=!!session&&permissions(session,name).read;
    return {user,created:stored?.at||null,updated:Number(tips.get(head)?.COMMIT_TIMESTAMP||0)*1000,
      ahead:comparison?.ahead.size??null,behind:comparison?.behind.size??null,
      ...(canOpen?{branch:name,head}:{})};
  }).sort((a,b)=>b.updated-a.updated);
}
export async function readme(database,head,legacy){
  if(!head)return {text:legacy||"",etag:"",legacy:!!legacy};
  try{
    const file=await getObject(database,head,"README.md");
    return {text:Buffer.from(file.data,"base64").toString("utf8"),etag:file.etag};
  }catch(e){
    if(e.status===404)return {text:legacy||"",etag:"",legacy:!!legacy};
    return {error:e.status===413?"large":"unavailable"};
  }
}
export async function saveReadme(ctx,session){
  const fail=(error,status=400)=>ctx.json({error},status);
  if(ctx.bodyText("").length>1200000)return fail("README exceeds 1 MiB",413);
  const body=ctx.jsonBody(null);
  if(!body||typeof body.branch!=="string"||typeof body.text!=="string"||typeof body.etag!=="string"||
     !body.text.trim()||Buffer.byteLength(body.text)>1048576)return fail("Invalid README");
  if(!permissions(session,body.branch).write)return fail("Access denied",403);
  try{
    const head=await inBranch(session.db,body.branch,async(q,id)=>id,{readOnly:true});
    if(body.head!==head)return fail("Branch changed",409);
    const file=await readme(session.db.name,head,"");
    if(file.error||file.etag!==body.etag)return fail("Branch changed",409);
    const result=await writeObject(session.db.name,body.branch,"README.md",Buffer.from(body.text),"text/markdown; charset=utf-8",file.etag);
    return ctx.json(result,200);
  }catch(e){return [409,412].includes(e.status)?fail("Branch changed",409):fail("README unavailable",503)}
}
export async function projectLog(query,branch,limit=101){
  return metadata((await query("SELECT * FROM POLLY_LOG('"+branch.replaceAll("'","''")+"', "+limit+")")).rows).map(labelCommit);
}
export function commitInfo(c){
  return c?[c.COMMIT_CID.slice(0,12),c.MESSAGE,c.AUTHOR,Number(c.COMMITTED_AT)*1000]:null;
}
// Count rows in bounded batches. Select at most one changed key per comparison,
// keeping the ordinal so empty results cannot shift another table's stats.
export async function tableStats(query,tables,log){
  const stats=tables.map(()=>({})),checks=[];
  for(let i=0;i<tables.length;i+=12){
    const sql=tables.slice(i,i+12).map((t,k)=>"SELECT "+(i+k)+" AS pos, count(*) AS n FROM "+t.sqlName);
    for(const row of metadata((await query(sql.join(" UNION ALL "))).rows))stats[Number(row.POS)].count=row.N;
  }
  const recent=log.slice(0,Math.min(12,Math.floor(48/tables.length)));
  for(const [index,t] of tables.entries()){
    if(![t.schema,t.name].every(v=>/^[\p{L}\p{N}_$-]+$/u.test(v)))continue;
    for(const c of recent){
      if(!c.PARENT_CID)break;
      const sql="SELECT "+checks.length+" AS pos FROM (SELECT * FROM POLLY_DIFF('"+t.schema+"."+t.name+"','"+c.PARENT_CID+"','"+c.COMMIT_CID+"') LIMIT 1) AS d";
      checks.push({index,c,sql});
    }
  }
  const hits=new Set();
  async function batch(items){
    try{
      const rows=metadata((await query(items.map(x=>x.sql).join(" UNION ALL "))).rows);
      for(const row of rows)hits.add(Number(row.POS));
    }catch{
      // An old schema can make one table unreadable. Isolate that comparison.
      if(items.length===1){items[0].failed=true;return}
      const mid=items.length>>1;
      await batch(items.slice(0,mid));await batch(items.slice(mid));
    }
  }
  for(let i=0;i<checks.length;i+=8)await batch(checks.slice(i,i+8));
  const blocked=new Set();
  for(const [pos,{index,c,failed}] of checks.entries()){
    if(failed)blocked.add(index);
    if(hits.has(pos)&&!blocked.has(index)&&!stats[index].last)stats[index].last=commitInfo(c);
  }
  return stats;
}

// One bounded slot per branch and audience. Recheck grants, publication, live
// schema and branch head before reuse. No table contents or credentials here.
export async function overviewStats(query,tables,log,db,branch,head,member,cache=overviewCache()){
  if(!head||!cache)return tableStats(query,tables,log);
  const key=hash(JSON.stringify([db.oid,db.name,branch,member]));
  const version=hash(JSON.stringify([head,tables,log.map(c=>c.COMMIT_CID)]));
  try{
    const saved=await cache.get(key);
    if(saved?.version===version&&saved.stats?.length===tables.length)return saved.stats;
  }catch{ /* Statistics remain available if the cache is offline. */ }
  const stats=await tableStats(query,tables,log);
  try{await cache.set(key,{version,stats})}catch{ /* best effort */ }
  return stats;
}
