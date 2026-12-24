import {mentionNames,mentionRecipients} from "./review-policy.mjs";
import {schemaSnapshot,structureChanges,schemaDiff} from "./schema-history.mjs";
import {syncBranches} from "./collaboration.mjs";
import {signal} from "./live.mjs";
import fs from "node:fs";
import crypto from "node:crypto";
import {forkFor,activeIdentity,dataDirectory,hash,fetchRecord,saveRecord,localAdmin} from "./access.mjs";
import {valid} from "./database-requests.mjs";
import {databases,accessibleDatabases} from "./databases.mjs";
import {writeAccount} from "./management.mjs";
import {namespaceName,group} from "./namespaces.mjs";
import {assignNewProject,profileFor} from "./publication.mjs";
import {postgres} from "./pg-connection.mjs";
import {identifier,inBranch,previewMerge,metadata,commitGraph} from "./repository.mjs";
import {reviewStore,reviewSummary,crossRef} from "./reviews.mjs";
import {tables} from "./catalog.mjs";
import {fileDiff} from "./objects.mjs";

const fail=(message,status=409)=>{throw Object.assign(Error(message),{publicStatus:status})};
const profile=db=>profileFor(db.name,db.oid);
const path=db=>"/"+profile(db).owner+"/"+db.name;
const baseDirectory=()=>dataDirectory("fork-base-catalogs");
const baseKey=(up,db,head)=>hash([up.oid,db.oid,head].join(":"));
function rememberBase(up,db,head,version){
  const key=baseKey(up,db,head);
  if(!fetchRecord(baseDirectory(),key))saveRecord(baseDirectory(),key,{head,catalog:version.bytes});
}
const legacyDirectory=()=>dataDirectory("legacy-fork-migrations");
const legacyKey=(db,identity)=>hash([db.oid,identity].join(":"));
export function legacyMigration(db,identity){
  return fetchRecord(legacyDirectory(),legacyKey(db,identity));
}
export function ownedFork(db,identity,choices){
  return choices.find(item=>{
    const origin=profile(item).origin;
    return item.role==="admin"&&origin?.oid===db.oid&&origin.database===db.name&&origin.identity===identity;
  });
}
export async function legacyMigrationPlan(query,{db,identity},main,branches){
  const branch=forkFor(identity);
  const head=branches.find(item=>item.BRANCH_NAME===branch)?.HEAD_COMMIT;
  if(!head||!main||profile(db).origin||legacyMigration(db,identity))return null;
  const requests=reviewStore(db.scope).openReviews(branches,identity)
    .filter(r=>!r.sourceDatabase&&r.branch===branch&&r.head===head);
  if(head===main&&!requests.length)return null;
  const [plan]=metadata((await query("SELECT base_commit,source_commit,target_commit FROM POLLY_MERGE_PREVIEW('main','"+branch+"')")).rows);
  if(!plan?.BASE_COMMIT||plan.SOURCE_COMMIT!==head||plan.TARGET_COMMIT!==main)fail("Branch changed");
  if(plan.BASE_COMMIT===head&&!requests.length)return null;
  return {branch,head,main,base:plan.BASE_COMMIT,reviews:requests.map(r=>r.number)};
}
async function legacyPreview(pool,session){
  const {db,user,identity,systemAdmin}=session;
  const comparison=await inBranch(db,"main",async(query,main,branches)=>{
    const plan=await legacyMigrationPlan(query,session,main,branches);
    if(!plan)fail("No personal changes to migrate",404);
    const changes=await reviewSummary(query,await tables(query),{BASE_COMMIT:plan.base,SOURCE_COMMIT:plan.head,TARGET_COMMIT:plan.main});
    const structure=await schemaDiff(query,db.oid,plan.branch,plan.base,plan.head).catch(()=>null);
    return {...plan,tables:changes.filter(row=>row.unavailable||row.source?.total),structure};
  },{readOnly:true});
  const choices=await accessibleDatabases(pool,user,systemAdmin,true);
  const existing=ownedFork(db,identity,choices);
  const files=await fileDiff(db.name,comparison.base,comparison.head).catch(()=>null);
  const params=new URLSearchParams({branch:comparison.branch,view:"diff",from:comparison.base,to:comparison.head});
  return {...comparison,existing:existing?path(existing):null,files:files?.slice(0,40)??null,
    moreFiles:(files?.length||0)>40,diff:path(db)+"/workspace?"+params};
}
function forkOperationLock(db,identity){
  return dataDirectory("database-forks")+"/."+hash(db.oid+":"+identity);
}
export function legacyMigrationBusy(db,identity){
  try{return Date.now()-fs.statSync(forkOperationLock(db,identity)).mtimeMs<120000}catch{return false}
}
async function head(db){
  return inBranch(db,"main",async(q,id,branches)=>{
    const [item]=metadata((await q("SELECT oid,datname FROM pg_catalog.pg_database WHERE datname=current_database()")).rows);
    if(item?.DATNAME!==db.name||String(item.OID)!==db.oid)fail("Database changed");
    return {id,branches};
  },{readOnly:true});
}
// All remote commands execute on the upstream, with a fresh server-selected
// remote. Never follow user-supplied remote definitions in an editable fork.
async function exchange(up,child,ref,seed,pushTo=null,review=null,sourceBranch="main"){
  const remote="hub_"+crypto.randomUUID().replaceAll("-","");
  const connection=postgres(up.name,up.oid);
  async function run(sql,params=[]){
    const r=await connection.query(sql,params);
    if(!r.ok&&review&&r.error?.includes("divergent data"))fail("Schema choice would discard data");
    if(!r.ok&&review&&r.error?.includes("changed"))fail("Sync changed");
    if(!r.ok)fail(/catalog|sequence/i.test(r.error)?"Incompatible catalogs":"Branch transfer failed");
  }
  const initial=ref||pushTo?null:await head(child);
  await run("CREATE REMOTE "+remote+" TO DATABASE "+identifier(child.name));
  try{
    await run(ref?"PULL BRANCH "+identifier(ref)+" FROM "+remote+" BRANCH "+identifier(sourceBranch):"PUSH BRANCH "+identifier(sourceBranch)+" TO "+remote+" BRANCH "+(pushTo||remote)+(review?" WITH CATALOG $1":""),review?[review]:[]);
    if(!ref&&!pushTo){
      // The empty database may have its own genesis. Only repoint the newly
      // created database with a lease on that exact initial commit.
      const dest=postgres(child.name,child.oid);
      const imported=await head(child);
      if(!imported.branches.some(b=>b.BRANCH_NAME===remote&&b.HEAD_COMMIT===seed))fail("Branch changed");
      const moved=await dest.query("ALTER BRANCH main RESET TO COMMIT $1 EXPECT "+(initial.id?"$2":"NULL"),initial.id?[seed,initial.id]:[seed]);
      if(!moved.ok)fail("Branch changed");
      await dest.query("DROP BRANCH "+remote);
    }
  }finally{await run("DROP REMOTE "+remote)}
}

async function create(pool,{db,user,identity},body){
  const name=body.name;
  if(!valid(name)||!namespaceName(user)||group(user))fail("Invalid database request",422);
  const source=profile(db);
  if(!source.allowFork||source.origin)fail("Access denied",403);
  const entries=await databases(pool);
  if(entries.some(d=>d.name.toLowerCase()===name.toLowerCase()))fail("Database unavailable");
  if(entries.some(d=>{const o=profile(d).origin;return o?.oid===db.oid&&o.identity===identity}))fail("Fork already exists");
  const {id}=await head(db);
  if(!id||id!==body.head)fail("Branch changed");
  await writeAccount("CREATE DATABASE "+identifier(name)+" ENGINE pollytree");
  const child=(await databases(pool)).find(d=>d.name===name);
  if(!child||child.oid===db.oid)fail("Database changed");
  const baseline=await catalogVersion(db,id);
  await exchange(db,child,null,id);
  const copied=await head(child);
  if(!copied.id||copied.id!==id||await activeIdentity(pool,user)!==identity)fail("Branch changed");
  await assignNewProject(pool,name,user,{oid:db.oid,database:db.name,identity,user,base:id,at:Date.now()},child.oid);
  await writeAccount("GRANT ADMIN ON DATABASE "+identifier(name)+" TO "+identifier(user));
  rememberBase(db,child,id,baseline);
  signal(db.scope,"branches",child.oid);
  return {path:path(child),head:id};
}

async function migrateLegacy(pool,session,body){
  const {db,identity,user,systemAdmin}=session;
  const previous=legacyMigration(db,identity);
  const accessible=await accessibleDatabases(pool,user,systemAdmin,true);
  if(previous){
    if(!accessible.some(item=>item.oid===previous.child))fail("Access denied",403);
    return previous;
  }
  const own=forkFor(identity);
  const before=await head(db);
  const plan=await inBranch(db,"main",(q,id,branches)=>legacyMigrationPlan(q,session,id,branches),{readOnly:true});
  if(!plan)fail("No personal changes to migrate",404);
  if(plan.head!==body.legacyHead||plan.main!==before.id||(body.head!==undefined&&body.head!==plan.main))fail("Branch changed");
  const legacyHead=plan.head;
  let child=ownedFork(db,identity,accessible);
  const branch=child?"legacy_personal":"main";
  if(!child){
    const name=body.name;
    if(!valid(name)||!namespaceName(user)||group(user))fail("Invalid database request",422);
    if((await databases(pool)).some(item=>item.name.toLowerCase()===name.toLowerCase()))fail("Database unavailable");
    await writeAccount("CREATE DATABASE "+identifier(name)+" ENGINE pollytree");
    child=(await databases(pool)).find(item=>item.name===name);
    if(!child)fail("Database changed");
    await exchange(db,child,null,legacyHead,null,null,own);
    await assignNewProject(pool,name,user,{oid:db.oid,database:db.name,identity,user,base:plan.base,at:Date.now()},child.oid);
    await writeAccount("GRANT ADMIN ON DATABASE "+identifier(name)+" TO "+identifier(user));
  }else{
    const refs=(await head(child)).branches;
    const existing=refs.find(ref=>ref.BRANCH_NAME===branch);
    if(existing&&existing.HEAD_COMMIT!==legacyHead)fail("Destination branch already exists");
    if(!existing)await exchange(db,child,null,null,branch,null,own);
  }
  const copied=(await head(child)).branches.find(ref=>ref.BRANCH_NAME===branch)?.HEAD_COMMIT;
  if(copied!==legacyHead||await activeIdentity(pool,user)!==identity)fail("Branch changed");
  const current=await head(db);
  if(current.branches.find(ref=>ref.BRANCH_NAME===own)?.HEAD_COMMIT!==legacyHead)fail("Branch changed");
  if(plan.base===current.id)rememberBase(db,child,current.id,await catalogVersion(db,current.id));
  const store=reviewStore(db.scope),unlock=store.lockReviews();
  try{
    if(store.openReviews(current.branches,identity).some(review=>!review.sourceDatabase&&review.branch===own)){
      const source={oid:child.oid,database:child.name,owner:profile(child).owner,branch};
      const ref=crossRef(identity,source,legacyHead);
      const connection=postgres(db.name,db.oid);
      if(!current.branches.some(item=>item.BRANCH_NAME===ref&&item.HEAD_COMMIT===legacyHead)){
        const result=await connection.query("CREATE BRANCH "+identifier(ref)+" FROM COMMIT $1",[legacyHead]);
        if(!result.ok)fail("Branch transfer failed");
      }
      await inBranch(db,"main",async(q,target,branches)=>{
        if(branches.find(item=>item.BRANCH_NAME===own)?.HEAD_COMMIT!==legacyHead)fail("Branch changed");
        const plan=await previewMerge(q,"main",ref);
        if(plan.SOURCE_COMMIT!==legacyHead||plan.TARGET_COMMIT!==target)fail("Branch changed");
        store.migrateLegacyReviews(branches,identity,own,source,ref,legacyHead,plan);
      },{readOnly:true});
    }
    const record={child:child.oid,branch,head:legacyHead,path:path(child)+(branch==="main"?"":"?ref="+encodeURIComponent(branch))};
    saveRecord(legacyDirectory(),legacyKey(db,identity),record);
    signal(db.scope,"branches",Date.now());
    return record;
  }finally{unlock()}
}

async function submit(pool,{db,user,identity,role,systemAdmin},body){
  const p=profile(db),origin=p.origin;
  if(!origin||role!=="admin"||(!systemAdmin&&p.owner!==user))fail("Access denied",403);
  const [up]=await accessibleDatabases(pool,user,systemAdmin,true,origin.database);
  if(!up||up.oid!==origin.oid||!profile(up).allowPR)fail("Access denied",403);
  const existing=reviewStore(up.scope).tracking().find(r=>r.sourceDatabase.oid===db.oid);
  if(existing)return {path:path(up)+"/pulls/"+existing.number,number:existing.number,existing:true};
  const {id}=await head(db);
  if(!id||body.head!==id)fail("Branch changed");
  if(id===origin.base)fail("No changes");
  const source={oid:db.oid,database:db.name,owner:p.owner,branch:"main"};
  const ref=crossRef(identity,source,id);
  const before=await head(up);
  if(body.op==="submit"&&body.targetHead!==before.id)fail("Branch changed");
  if(!before.branches.some(b=>b.BRANCH_NAME===ref)){
    if(body.op!=="preview")fail("Preview required");
    await exchange(up,db,ref);
  }
  const store=reviewStore(up.scope),unlock=store.lockReviews();
  try{
    return await inBranch(up,"main",async(q,target,branches)=>{
      if(!branches.some(b=>b.BRANCH_NAME===ref&&b.HEAD_COMMIT===id)||!profile(up).allowPR)fail("Branch changed");
      const plan=await previewMerge(q,"main",ref);
      if(plan.SOURCE_COMMIT!==id||plan.TARGET_COMMIT!==target)fail("Branch changed");
      if(plan.BASE_COMMIT===id||id===target)fail("No changes");
      if(body.op==="preview"){
        const summary=await reviewSummary(q,await tables(q),plan);
        return {head:id,targetHead:target,summary,conflicts:Number(plan.CONFLICT_COUNT),upstream:path(up)};
      }
      if(target!==body.targetHead)fail("Branch changed");
      if(typeof body.title!=="string"||!body.title.trim()||body.title.length>120||typeof body.comment!=="string"||body.comment.length>4000)fail("Invalid pull request",422);
      const open=store.tracking().find(r=>r.sourceDatabase.oid===db.oid);
      if(open)return {path:path(up)+"/pulls/"+open.number,number:open.number,existing:true};
      const mentions=await mentionRecipients(pool,mentionNames(body.title,body.comment));
      const r=store.submitReview(user,identity,ref,id,body,plan,source,null,mentions);
      return {path:path(up)+"/pulls/"+r.number,number:r.number,id:r.id,status:r.status};
    },{readOnly:true});
  }finally{unlock()}
}

async function catalogVersion(db,id,includeGraph=false){
  return inBranch(db,"main",async(query,head,branches)=>{
    if(head!==id)fail("Sync changed");
    const [row]=metadata((await query("SELECT * FROM POLLY_REPOSITORY_CATALOG()")).rows);
    const fingerprint=crypto.createHash("sha256").update(Buffer.from(row.CATALOG_BASE64,"base64")).digest("hex");
    const bytes=row.CATALOG_BASE64;
    if(!includeGraph)return {fingerprint,bytes};
    const catalog=await schemaSnapshot(query);
    const graph=await commitGraph(query,[],head,512);
    return {fingerprint,bytes,catalog,graph,branches};
  },{readOnly:true});
}

async function mixedSchemaSync(up,db,main,head,source,target,base,body){
  const entry=base&&fetchRecord(baseDirectory(),baseKey(up,db,base.COMMIT_CID));
  const choices=value=>value&&typeof value==="object"&&!Array.isArray(value)?value:{};
  const input={
    source_head:main,target_head:head,source_catalog:source.fingerprint,target_catalog:target.fingerprint,
    base_head:entry?.head||"",base_catalog:entry?.catalog||"",
    schema:choices(body.schemaChoices),rows:choices(body.choices)
  };
  const result=await postgres(db.name,db.oid).query("SELECT * FROM POLLY_CROSS_MERGE_PREVIEW($1,$2)",[up.name,JSON.stringify(input)]);
  if(!result.ok){
    const detail=result.error||"";
    fail(detail.includes("changed")?"Sync changed":
      detail.includes("Too many records")?"Too many records for one mixed review":"Mixed sync unavailable");
  }
  const [row]=metadata(result.rows);
  const plan=JSON.parse(row.PREVIEW_JSON);
  if(!entry&&plan.base&&plan.base!==base?.COMMIT_CID){
    const saved=fetchRecord(baseDirectory(),baseKey(up,db,plan.base));
    if(saved)return mixedSchemaSync(up,db,main,head,source,target,{COMMIT_CID:plan.base},body);
  }
  const revision=hash(JSON.stringify([main,head,source.fingerprint,target.fingerprint,plan.base,plan.base_schema,
    Object.entries(input.schema).sort(([a],[b])=>a.localeCompare(b))]));
  if(body.op==="sync-preview")return {head,main,mixed:{...plan,revision}};
  if(body.schemaRevision!==revision)fail("Sync changed");
  if(plan.blocked)fail(plan.blocked);
  if(plan.schema.some(c=>c.conflict&&!["TARGET","SOURCE"].includes(input.schema[c.key]))||
     plan.rows.some(c=>!(c.allowed?.length?c.allowed:["TARGET","SOURCE"]).includes(input.rows[c.key])))fail("Unresolved conflicts");
  await exchange(up,db,null,null,"main",JSON.stringify({...input,base_schema:plan.base_schema}));
  rememberBase(up,db,main,source);
  signal(db.scope,"main",Date.now());
  return {merged:true};
}

async function schemaSync(up,db,main,head,body){
  const [source,target]=await Promise.all([catalogVersion(up,main,true),catalogVersion(db,head,true)]);
  const theirRoot=source.graph.nodes.find(c=>c.COMMIT_CID===main)?.ROOT_CID;
  const ourRoot=target.graph.nodes.find(c=>c.COMMIT_CID===head)?.ROOT_CID;
  const common=new Set(source.graph.nodes.map(c=>c.COMMIT_CID));
  const base=target.graph.nodes.find(c=>common.has(c.COMMIT_CID));
  const accepted="[upstream-schema:"+main+":"+source.fingerprint+"]";
  const current=target.graph.nodes.some(c=>c.COMMIT_CID===main)&&
    target.graph.nodes.some(c=>c.MESSAGE?.endsWith(accepted));
  const sameData=typeof theirRoot==="string"&&theirRoot===ourRoot;
  const choices=[];
  if(!current&&base){
    if((sameData||ourRoot===base.ROOT_CID)&&target.branches.length===1)choices.push("source");
    if(sameData||theirRoot===base.ROOT_CID)choices.push("target");
  }
  if(!current&&target.branches.length===1&&(choices.length===0||base?.COMMIT_CID!==head&&base?.COMMIT_CID!==main))
    return mixedSchemaSync(up,db,main,head,source,target,base,body);
  const revision=hash([main,head,source.fingerprint,target.fingerprint].join(":"));
  if(body.op==="sync-preview")return {main,head,current,conflicts:[],schema:{
    revision,choices,changes:structureChanges(target.catalog,source.catalog),
    divergent:base?.COMMIT_CID!==head,extraBranches:target.branches.length>1
  }};
  if(revision!==body.schemaRevision)fail("Sync changed");
  if(current)return {current:true};
  if(!choices.includes(body.schemaChoice))fail("Schema choice would discard data");
  const review=[body.schemaChoice,main,head,source.fingerprint,target.fingerprint].join(":");
  await exchange(up,db,null,null,"main",review);
  rememberBase(up,db,main,source);
  signal(db.scope,"main",Date.now());
  return {merged:true};
}

async function sync(pool,{db,user,systemAdmin,role},body){
  const project=profile(db),origin=project.origin;
  if(!origin||role!=="admin"||(!systemAdmin&&project.owner!==user))fail("Access denied",403);
  const [up]=await accessibleDatabases(pool,user,systemAdmin,true,origin.database);
  if(!up||up.oid!==origin.oid)fail("Access denied",403);
  const {id:main}=await head(up),local=await head(db);
  if(!main||!local.id||body.op==="sync-apply"&&(body.main!==main||body.head!==local.id))fail("Sync changed");
  const [sourceCatalog,targetCatalog]=await Promise.all([catalogVersion(up,main),catalogVersion(db,local.id)]);
  if(sourceCatalog.fingerprint!==targetCatalog.fingerprint)
    return schemaSync(up,db,main,local.id,body);
  if(body.schemaRevision)fail("Sync changed");
  rememberBase(up,db,main,sourceCatalog);
  if(main===local.id)return {head:local.id,main,current:true,conflicts:[]};
  // An import uses a server-chosen staging ref. The source head is verified
  // after transfer and the actual merge also leases both local branch heads.
  const ref="hub_pr_sync_"+main;
  if(!local.branches.some(b=>b.BRANCH_NAME===ref&&b.HEAD_COMMIT===main)){
    if(body.op==="sync-apply")fail("Sync changed");
    await exchange(up,db,null,null,ref);
  }
  try{
    const result=await syncBranches(db,"main",ref,body.op==="sync-apply"?body:null);
    if(result.merged){
      rememberBase(up,db,main,sourceCatalog);
      signal(db.scope,"main",Date.now());
      await postgres(db.name,db.oid).query("DROP BRANCH "+ref);
    }
    if(!result.merged&&result.main!==undefined&&result.main!==main)fail("Sync changed");
    return result;
  }catch(e){
    if(["Sync changed","Unresolved conflicts","Incomplete preview"].includes(e.message))fail(e.message);
    throw e;
  }
}

export async function databaseFork(ctx,session){
  if(session.get&&ctx.queryParam("op","")==="legacy-preview"){
    try{return ctx.json(await legacyPreview(ctx.runtime.db,session),200)}
    catch(e){return ctx.json({error:e.publicStatus?e.message:"Database fork operation failed"},e.publicStatus||503)}
  }
  if(!session.post||ctx.bodyText("").length>32768)return ctx.json({error:"Invalid request"},400);
  const body=ctx.jsonBody(null);
  if(!["create","migrate","preview","submit","sync-preview","sync-apply"].includes(body?.op))return ctx.json({error:"Invalid request"},400);
  const lock=forkOperationLock(session.db,session.identity);
  try{if(fs.existsSync(lock)&&Date.now()-fs.statSync(lock).mtimeMs>120000)fs.rmSync(lock,{recursive:true,force:true});fs.mkdirSync(lock,{mode:0o700})}catch{return ctx.json({error:"Busy, retry shortly"},409)}
  try{
    const action=body.op==="migrate"?migrateLegacy:body.op==="create"?create:body.op.startsWith("sync-")?sync:submit;
    return ctx.json(await action(ctx.runtime.db,session,body),200);
  }catch(e){
    return ctx.json({error:e.publicStatus?e.message:"Database fork operation failed"},e.publicStatus||503);
  }finally{fs.rmSync(lock,{recursive:true,force:true})}
}

// Resolve links by OID and filter before exposing private names or counts.
export async function forkInfo(pool,session,data,section){
  const {db,user,identity,systemAdmin}=session;
  const p=profile(db);
  const visible=await accessibleDatabases(pool,user,systemAdmin,true);
  if(p.origin){
    const up=visible.find(d=>d.oid===p.origin.oid&&d.name===p.origin.database);
    if(up){
      data.upstream=path(up);
      const active=reviewStore(up.scope).tracking().find(r=>r.sourceDatabase.oid===db.oid&&(r.identity===identity||systemAdmin));
      if(active)data.activePull=path(up)+"/pulls/"+active.number;
      data.canSync=session.role==="admin"&&(systemAdmin||p.owner===user);
      data.canSubmit=profile(up).allowPR&&data.canSync;
    }
  }
  const lineage=d=>inBranch(d,"main",async(q,h)=>{
    const graph=await commitGraph(q,[],h,512);
    return graph.truncated?null:new Set(graph.nodes.map(c=>c.COMMIT_CID));
  },{readOnly:true});
  if(data.upstream&&!data.outline&&section!=="forks"){
    const up=visible.find(d=>d.oid===p.origin.oid&&d.name===p.origin.database);
    try{
      const [a,b]=await Promise.all([lineage(db),lineage(up)]);
      if(a&&b)data.upstreamComparison={ahead:[...a].filter(id=>!b.has(id)).length,behind:[...b].filter(id=>!a.has(id)).length};
    }catch{/* Keep counts absent when history is unavailable. */}
  }
  let parent;
  for(const child of visible){
    const o=profile(child).origin;
    if(!o||o.oid!==db.oid||o.database!==db.name)continue;
    if(section==="forks"){
      const row={user:o.user,created:o.at,href:path(child),ahead:null};
      try{
        parent??=await lineage(db);
        const other=await lineage(child);
        if(parent&&other){
          row.ahead=[...other].filter(k=>!parent.has(k)).length;
          row.behind=[...parent].filter(k=>!other.has(k)).length;
        }
      }catch{/* An incomplete graph must not appear synchronized. */}
      data.items.push(row);
    }
    else{
      data.forkCount++;
      if(o.identity===identity)data.child=path(child);
    }
  }
}

// The journal is authoritative even while Studio is offline. Reconcile on
// daemon notifications and before reviews, including REST/CLI writes.
export async function refreshReviews(pool,up,locked=false){
  const store=reviewStore(up.scope);
  if(!store.tracking().length)return;
  let release;
  try{
    const before=await head(up);
    for(const r of store.tracking()){
      const src=r.sourceDatabase;
      if(!["main","legacy_personal"].includes(src.branch)||!profile(up).allowPR)continue;
      if(src.branch!=="main"&&legacyMigration(up,r.identity)?.child!==src.oid)continue;
      if(await activeIdentity(pool,r.user)!==r.identity)continue;
      const admin=localAdmin(r.user);
      const access=await accessibleDatabases(pool,r.user,admin,true);
      const child=access.find(d=>d.oid===src.oid&&d.name===src.database&&d.role==="admin");
      if(!child||!access.some(d=>d.oid===up.oid))continue;
      const p=profile(child);
      if(p.origin?.oid!==up.oid||p.owner!==src.owner||(!admin&&p.owner!==r.user))continue;
      const source=(await head(child)).branches.find(item=>item.BRANCH_NAME===src.branch)?.HEAD_COMMIT;
      if(!source)fail("Branch changed");
      if(r.head===source&&r.plan?.TARGET_COMMIT===before.id)continue;
      if(!locked&&!release)release=store.lockReviews();
      const fresh=store.tracking().find(x=>x.id===r.id);
      if(!fresh)continue;
      if(fresh.version!==r.version){
        if(fresh.head===source&&fresh.plan?.TARGET_COMMIT===before.id)continue;
        fail("Branch changed");
      }
      const ref=crossRef(r.identity,src,source);
      if(!before.branches.some(b=>b.BRANCH_NAME===ref))await exchange(up,child,ref,null,null,null,src.branch);
      await inBranch(up,"main",async(q,target)=>{
        const plan=await previewMerge(q,"main",ref);
        if(plan.SOURCE_COMMIT!==source||plan.TARGET_COMMIT!==target)fail("Branch changed");
        await store.advance(q,r,ref,plan,()=>tables(q));
      },{readOnly:true});
    }
  }finally{if(release)release()}
}

export async function reviewEvent(ctx){
  const key=ctx.bodyText(""),dir=dataDirectory("review-events");
  if(!/^[a-f0-9]{64}$/.test(key))return ctx.json({error:"Access denied"},403);
  try{
    const token=fetchRecord(dir,key);
    if(!token||!(token.until>Date.now()/1000))return ctx.json({error:"Access denied"},403);
    fs.rmSync(dir+"/"+key+".json");
    const pool=ctx.runtime.db;
    let retry=false;
    for(const db of await databases(pool)){
      try{
        await refreshReviews(pool,db);
        const state=await head(db);
        signal(db.scope,"main",state.id);
        signal(db.scope,"branches",JSON.stringify(state.branches.filter(b=>b.BRANCH_NAME.startsWith("studio_fork_"))));
      }catch{retry=true}
    }
    return ctx.json({ok:!retry},retry?503:200);
  }catch{return ctx.json({ok:false},503)}
}
