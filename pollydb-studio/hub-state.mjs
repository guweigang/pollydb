import {studioEnv} from "./runtime-config.mjs";
import fs from "node:fs";
import path from "node:path";
import {setTimeout as sleep} from "node:timers/promises";
import {hubReadPool,bindHubGateway} from "./native-resources.mjs";
import {postgres} from "./pg-connection.mjs";

export const hubDatabaseName="pollyhub_internal";
export const hubStateMarker="hub-storage.json";
// vjsx has separate module instances per worker. Keep one active request
// per instance while synchronous domain helpers use its record snapshot.
let context,turn=Promise.resolve();
const dynamic=/^(?:reviews|merged|review-policy)(?:-\d+)?$|^(?:issues|watch)-\d+$|^(?:stars|schema|forks|enroll)-[a-f0-9]{64}$/;
const fixed=new Set(["database-requests","sessions","fork-base-catalogs","legacy-fork-migrations","notification-read"]);
const runtimeFiles=new Set(["live","instance-in","instance-out"]);
const idPattern=/^[a-f0-9]{64}$/;
let cache;

const queryTimings=new WeakMap();
export function startQueryTiming(ctx){
  if(ctx.header("x-studio-timing")!=="1"||!/^\/(?:admin\/)?api\/(?:rows|sql)$/.test(ctx.path))return;
  const started=Date.now();
  const durations=new Map();
  const trace={authorized:false,add(name,start){
    durations.set(name,(durations.get(name)||0)+Math.max(0,Date.now()-start));
  },addMicroseconds(name,value){
    if(Number.isFinite(value)&&value>=0)durations.set(name,(durations.get(name)||0)+value/1000);
  },finish(){
    if(!trace.authorized)return;
    trace.add("app",started);
    const metrics=[...durations].map(([name,ms])=>name+";dur="+Math.round(ms)).join(", ");
    ctx.header("server-timing",metrics);
    ctx.header("x-pollydb-timing",metrics);
  }};
  queryTimings.set(ctx,trace);
  return trace;
}

export const queryTiming=ctx=>queryTimings.get(ctx);
const queryGateways=new WeakMap();
export const queryGateway=ctx=>queryGateways.get(ctx);

export function hubStorage(){
  const dir=studioEnv.STUDIO_STATE_DIR;
  const required=studioEnv.STUDIO_REQUIRE_HUB_DATABASE==="1";
  if(!dir){
    if(required)throw Error("Missing Hub storage directory");
    return null;
  }
  let raw;
  try{raw=fs.readFileSync(path.join(dir,hubStateMarker),"utf8")}
  catch(error){
    if(error.code==="ENOENT"&&!required)return null;
    throw error;
  }
  const marker=JSON.parse(raw);
  if(marker.database!==hubDatabaseName||!/^\d+$/.test(marker.oid)||marker.version!==1)
    throw Error("Invalid Hub storage configuration");
  return marker;
}

export function stateBucket(name){
  return fixed.has(name)||dynamic.test(name);
}

export function namespaceDirectory(publication){
  return path.join(publication.endsWith("/publications")?publication.slice(0,-13):publication,"namespaces");
}

function bucketFor(dir){
  dir=path.resolve(dir);
  const publication=studioEnv.STUDIO_PUBLICATION_DIR;
  if(publication){
    const resolved=path.resolve(publication);
    if(dir===resolved)return "publications";
    if(dir===namespaceDirectory(resolved))return "namespaces";
  }
  if(!studioEnv.STUDIO_STATE_DIR)return null;
  const name=path.basename(dir);
  return path.dirname(dir)===path.resolve(studioEnv.STUDIO_STATE_DIR)&&stateBucket(name)?name:null;
}

function managed(dir){
  const bucket=bucketFor(dir);
  if(!bucket)return null;
  if(context)return {context,bucket};
  if(hubStorage())throw Error("Hub records require a database request context");
  return null;
}

function collection(context,bucket){
  return context.records.get(bucket)||new Map();
}

export function readDatabaseRecord(dir,id){
  const m=managed(dir);
  if(!m)return undefined;
  const payload=collection(m.context,m.bucket).get(id);
  return payload===undefined?null:JSON.parse(payload);
}
export function writeDatabaseRecord(dir,id,value){
  const m=managed(dir);
  if(!m)return false;
  if(!m.context.writable)throw Error("Hub change was attempted on a read-only route");
  if(!idPattern.test(id))throw Error("Invalid Hub record ID");
  const payload=value===null?null:JSON.stringify(value);
  const current=collection(m.context,m.bucket);
  if(value===null?!current.has(id):current.get(id)===payload)return true;
  if(!m.context.changed.has(m.bucket)){
    m.context.records.set(m.bucket,new Map(current));
    m.context.changed.set(m.bucket,new Map());
  }
  const copy=m.context.records.get(m.bucket);
  if(value===null)copy.delete(id);
  else copy.set(id,payload);
  m.context.changed.get(m.bucket).set(id,payload);
  return true;
}
export function assertLocalRecordWrite(dir){
  const root=studioEnv.STUDIO_STATE_DIR;
  const resolved=path.resolve(dir);
  if(root&&path.dirname(resolved)===path.resolve(root)&&runtimeFiles.has(path.basename(resolved)))return;
  if(context||hubStorage())throw Error("Unconfigured Hub record directory");
}

export function databaseRecordFiles(dir){
  const m=managed(dir);
  if(!m)return null;
  return [...collection(m.context,m.bucket).keys()].map(id=>id+".json");
}

export function afterHubCommit(fn){
  if(context?.changed.size){context.effects.push(fn);return true}
  return false;
}

const first=result=>result.rows[0]||{};
const attr=(row,key)=>row[key]??row[key.toUpperCase()];
async function sql(tx,query,params=[]){
  const result=await tx.query(query,params);
  if(!result.ok)throw Error("Hub storage database rejected a request: "+result.error);
  return result;
}
function recordsFrom(rows){
  const records=new Map();
  for(const row of rows){
    const bucket=attr(row,"bucket"),id=attr(row,"record_key"),payload=attr(row,"payload");
    if(!records.has(bucket))records.set(bucket,new Map());
    records.get(bucket).set(id,payload);
  }
  return records;
}
async function checkDatabase(tx,oid){
  const identity=first(await sql(tx,"SELECT oid,datname FROM pg_catalog.pg_database WHERE datname=current_database()"));
  if(String(attr(identity,"oid"))!==oid||attr(identity,"datname")!==hubDatabaseName)
    throw Error("Hub storage identity changed");
}

async function readGeneration(tx){
  const row=first(await sql(tx,"SELECT generation FROM hub_state_clock WHERE id=1"));
  const generation=Number(attr(row,"generation"));
  if(!Number.isSafeInteger(generation)||generation<1)throw Error("Hub storage has not been initialized");
  return generation;
}

function remember(oid,generation,rows){
  const current={oid,generation,records:recordsFrom(rows)};
  if(cache?.oid!==oid||cache.generation<=generation)cache=current;
  return current;
}

function snapshotGeneration(row,oid){
  if(String(attr(row,"oid"))!==oid||attr(row,"datname")!==hubDatabaseName)
    throw Error("Hub storage identity changed");
  const generation=Number(attr(row,"generation"));
  if(!Number.isSafeInteger(generation)||generation<1)throw Error("Hub storage has not been initialized");
  return generation;
}

const snapshotIdentity=`FROM hub_state_clock h CROSS JOIN pg_catalog.pg_database d`;
const snapshotFilter=`WHERE h.id=1 AND d.datname=current_database()`;

async function nativeSnapshot(oid,tx,trace){
  const cached=cache?.oid===oid?cache:null;
  if(cached){
    const started=Date.now();
    const result=await sql(tx,`SELECT d.oid,d.datname,h.generation ${snapshotIdentity} ${snapshotFilter}`);
    trace?.add("hub_clock",started);
    if(snapshotGeneration(first(result),oid)===cached.generation)return cached;
  }
  // Fetch the clock and records from one statement snapshot on a reload.
  // The outer join keeps the identity row even when the record table is empty.
  const started=Date.now();
  const result=await sql(tx,`SELECT d.oid,d.datname,h.generation,r.bucket,r.record_key,r.payload
    ${snapshotIdentity} LEFT JOIN hub_records r ON 1=1 ${snapshotFilter}`);
  trace?.add("hub_reload",started);
  const generation=snapshotGeneration(first(result),oid);
  return remember(oid,generation,result.rows.filter(record=>attr(record,"bucket")));
}

async function consistentSnapshot(db,oid){
  return db.transaction(async tx=>{
    if(!tx.preparedBranch)await sql(tx,"SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY");
    await checkDatabase(tx,oid);
    const generation=await readGeneration(tx);
    if(cache?.oid===oid&&cache.generation===generation)return cache;
    const all=await sql(tx,"SELECT bucket,record_key,payload FROM hub_records");
    return remember(oid,generation,all.rows);
  },{branchSetup:true,branch:"main",readOnly:true});
}

export async function flushHubRecords(){
  if(!context?.changed.size)return;
  const {db,oid,generation,changed,records,original}=context;
  await db.transaction(async tx=>{
    await checkDatabase(tx,oid);
    if(await readGeneration(tx)!==generation)throw Error("Hub state changed");
    for(const [bucket,data] of changed){
      for(const [id,payload] of data){
        if(payload===null)await sql(tx,"DELETE FROM hub_records WHERE bucket=$1 AND record_key=$2",[bucket,id]);
        else if(original.get(bucket)?.has(id))
          await sql(tx,"UPDATE hub_records SET payload=$3 WHERE bucket=$1 AND record_key=$2",[bucket,id,payload]);
        else await sql(tx,"INSERT INTO hub_records (bucket,record_key,payload) VALUES($1,$2,$3)",[bucket,id,payload]);
      }
    }
    await sql(tx,"UPDATE hub_state_clock SET generation=$1 WHERE id=1 AND generation=$2",[String(generation+1),String(generation)]);
  },{branchSetup:true,branch:"main",readOnly:false});
  context.generation++;
  cache={oid,generation:context.generation,records:new Map(records)};
  context.original=new Map(records);
  changed.clear();
  for(const effect of context.effects.splice(0))effect();
}

async function writerLock(){
  const dir=path.join(studioEnv.STUDIO_HUB_LOCK_DIR||studioEnv.STUDIO_STATE_DIR,".hub-database-write");
  const deadline=Date.now()+10000;
  for(;;){
    try{
      fs.mkdirSync(dir,{mode:0o700});
      return ()=>fs.rmSync(dir,{recursive:true,force:true});
    }catch(error){
      if(error.code!=="EEXIST"&&!fs.existsSync(dir))throw error;
      if(Date.now()>=deadline)throw Error("Hub storage is busy");
      await sleep(30);
    }
  }
}

export async function withHubRecords(action,writable=false,{trace,dbApi,queryContext}={}){
  const marker=hubStorage();
  if(!marker)return action();
  const prior=turn;
  let next;
  turn=new Promise(resolve=>{next=resolve});
  const queued=Date.now();
  await prior;
  trace?.add("hub_queue",queued);
  let release;
  bindHubGateway(dbApi);
  try{
    const db=postgres(marker.database,marker.oid);
    if(writable){
      const started=Date.now();
      release=await writerLock();
      trace?.add("hub_writer",started);
    }
    const started=Date.now();
    const dispatch=async current=>{
      trace?.add("hub_snapshot",started);
      context={...current,db,writable,records:new Map(current.records),original:current.records,changed:new Map(),effects:[]};
      const result=await action();
      await flushHubRecords();
      return result;
    };
    const native=hubReadPool();
    if(!native)return await dispatch(await consistentSnapshot(db,marker.oid));
    if(!queryContext)return await dispatch(await native(tx=>nativeSnapshot(marker.oid,tx)));
    return await native(async gateway=>{
      const current=await nativeSnapshot(marker.oid,gateway,trace);
      queryGateways.set(queryContext,gateway);
      return dispatch(current);
    },trace);
  }finally{
    bindHubGateway(null);
    if(queryContext)queryGateways.delete(queryContext);
    context=undefined;
    try{release?.()}finally{next()}
  }
}
