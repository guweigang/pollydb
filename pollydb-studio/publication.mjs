import {studioEnv} from "./runtime-config.mjs";
import {flushHubRecords} from "./hub-state.mjs";
import {group,namespaceName,lockedNamespace,controls,resolveNamespace} from "./namespaces.mjs";
import {starState,connectionGuide} from "./collaboration.mjs";
import {listObjects} from "./objects.mjs";
import {publicRefs,permissions,branchList,forkCount,readme,projectLog,commitInfo,overviewStats} from "./project.mjs";
import fs from "node:fs";
import crypto from "node:crypto";
import {forkFor,validName,hash,fetchRecord,saveRecord,dataDirectory} from "./access.mjs";
import {recordFiles} from "./access.mjs";
import {inBranch,metadata,readRows,identifier} from "./repository.mjs";
import {reviewStore} from "./reviews.mjs";
import {manageUsers} from "./users.mjs";

const fail=(status,error)=>({status,data:{error}});
const ok=data=>({status:200,data});
const week=7*86400000;
const schemaKey=t=>hash(JSON.stringify([t.sqlName,t.columns,t.keys]));
const summary=t=>({name:t.schema+"."+t.name,id:schemaKey(t),columns:t.columns,keys:t.keys});
const username=s=>validName(s)&&!s.includes(".")&&!["postgres","public","polly","root"].includes(s.toLowerCase());
const modes=["review","open","invite"];
function directory(){
  const path=studioEnv.STUDIO_PUBLICATION_DIR;
  if(!path?.startsWith("/"))throw Error("No publication directory");
  fs.mkdirSync(path,{recursive:true,mode:0o700});
  return path;
}

export async function publication(query){
  const [current]=metadata((await query("SELECT current_database() AS db_name")).rows);
  const database=current.DB_NAME;
  if(!validName(database))throw Error("Invalid database");
  const [row]=metadata((await query("SELECT oid,datname FROM pg_catalog.pg_database WHERE datname='"+database+"'")).rows);
  if(!row||row.DATNAME!==database||current.DB_NAME!==database||!/^\d+$/.test(String(row.OID)))throw Error("Wrong catalog");
  return profileFor(database,String(row.OID));
}

export function profileFor(database,oid){
  const key=hash(oid+":"+database);
  const p=studioEnv.STUDIO_PUBLICATION_DIR?fetchRecord(directory(),key):null;
  if(p&&p.oid===oid&&p.database===database)return {key,...p};
  return {key,oid,database,owner:"pollytree",description:"",license:"",readme:"",visibility:"private",
    registration:"review",tables:[],history:false,reviews:false,version:0,allowFork:true,allowPR:true};
}

// An approved new database starts private in the applicant's namespace.
// Namespace assignment alone never grants SQL access.
export async function assignNewProject(pool,name,owner,origin=null,expected=null){
  if(!namespaceName(owner)||group(owner))throw Error("Invalid namespace");
  const result=await pool.query("SELECT oid,datname FROM pg_catalog.pg_database");
  const row=result.ok&&metadata(result.rows).find(r=>r.DATNAME===name);
  if(!row||!/^\d+$/.test(String(row.OID)))throw Error("Unknown database");
  const {key,...p}=profileFor(name,String(row.OID));
  if((expected&&p.oid!==expected)||p.version||fetchRecord(directory(),key))throw Error("Already registered");
  saveRecord(directory(),key,{...p,owner,version:1,...(origin?{origin,allowFork:false}:{})});
}

export async function explore(db,ctx,catalog,session=null){
  const branch=ctx.queryParam("branch","main");
  const access=permissions(session,branch);
  if(!access.read)return fail(404,"Not found");
  const result=await inBranch(db,branch,async(query,head,branches)=>{
    const [current]=metadata((await query("SELECT oid,datname FROM pg_catalog.pg_database WHERE datname=current_database()")).rows);
    if(!current||current.DATNAME!==db.name||String(current.OID)!==String(db.oid))throw Error("Wrong catalog");
    const p=profileFor(db.name,db.oid);
    const {owner,database,license,description,registration,reviews}=p;
    const history=!!session||p.history,showForks=!!session||!!p.forkList;
    const info={owner,database,license,description,history,reviews:reviews||!!session,visibility:p.visibility};
    const slug=ctx.queryParam("repo",""),section=ctx.queryParam("section","");
    if(!slug)return ok({registration,items:p.visibility==="public"?[info]:[]});
    const missing=fail(404,"Not found");
    if((p.visibility!=="public"&&!session)||slug!==owner+"/"+database)return missing;
    if(section==="history"){
      if(!history)return missing;
      const id=ctx.queryParam("commit","");
      if(id&&!/^[a-f0-9]{64}$/.test(id))return missing;
      const log=await projectLog(query,branch,id?10000:101);
      const visible=id?log.filter(c=>c.COMMIT_CID===id):log.slice(0,100);
      if(id&&!visible.length)return missing;
      return ok({items:visible.map(c=>[...commitInfo(c),c.COMMIT_CID,c.PARENT_CID])});
    }
    if(section==="forks"||section==="branches"){
      if(section==="forks"?!showForks:!session)return missing;
      return ok({items:await branchList(query,db,branches,session,section==="forks")});
    }
    if(section==="reviews"){
      if(!reviews&&!session)return missing;
      const all=reviewStore(db.scope).openReviews(branches,null,true)
        .filter(r=>reviews||access.admin||r.identity===session?.identity||
          r.reviewers?.some(person=>person.id===session?.reviewIdentity));
      const id=ctx.queryParam("pull","");
      const visible=id?all.filter(r=>String(r.number)===id||r.id===id):all;
      if(id&&!visible.length)return missing;
      return ok({admin:access.admin,items:visible.map(r=>{
        const details=access.admin||session?.identity===r.identity||r.reviewers?.some(person=>person.id===session?.reviewIdentity);
        return [r.title,r.user,r.status,r.at,r.number,details?r.id:null,details?r.sourceDatabase||null:null];
      })});
    }
    const allowed=(await catalog(query)).filter(t=>session||p.allTables===true||p.tables.includes(schemaKey(t)));
    if(!section){
      const log=history?await projectLog(query,branch):[];
      const outline=ctx.queryParam("outline","")==="1";
      const stats=outline?[]:await overviewStats(query,allowed,log,db,branch,head,!!session);
      const refs=publicRefs(branches,session);
      const mine=session?forkFor(session.identity):null;
      return ok({...info,outline,...starState(db.oid,session?.identity),connection:session?connectionGuide(db,session.user):null,
        branch,head,settings:access.admin,admin:access.admin,editable:access.write,member:!!session,
        branches:refs.map(b=>b.BRANCH_NAME).filter(name=>!name.startsWith("studio_fork_")||name===branch),mine:refs.some(b=>b.BRANCH_NAME===mine)?mine:null,
        mineHead:refs.find(b=>b.BRANCH_NAME===mine)?.HEAD_COMMIT,main:refs.find(b=>b.BRANCH_NAME==="main")?.HEAD_COMMIT,allowFork:p.allowFork,
        forkCount:forkCount(branches),showForks,latest:commitInfo(log[0]),commitCount:Math.min(log.length,100),more:log.length>100,
        tables:allowed.map((t,i)=>({...summary(t),...stats[i]})),legacy:branch==="main"?p.readme:""});
    }
    if(section!=="data")return missing;
    const table=allowed.find(t=>schemaKey(t)===ctx.queryParam("table",""));
    if(!table)return missing;
    const page=Number(ctx.queryParam("page","1"));
    if(!Number.isSafeInteger(page)||page<1||page>10000)return fail(400,"Invalid page");
    const order=table.keys.length?" ORDER BY "+table.keys.map(identifier).join(","):"";
    const {rows}=await readRows(query,table,order+" LIMIT 26 OFFSET "+(page-1)*25);
    return ok({more:rows.length>25,rows:rows.slice(0,25).map(r=>table.columns.map(c=>{
      const value=r[c.name];
      if(value==null)return null;
      if(c.type==="blob")return "BLOB · "+value.bytes+" B";
      return String(value).slice(0,2000);
    }))});
  },{readOnly:true});
  if(result.data.tables){
    const data=result.data;
    if(!data.outline){
      const [doc,listing]=await Promise.all([
        readme(data.database,data.head,data.legacy),
        data.member&&data.head?listObjects(data.database,data.head,"","",false,true).catch(()=>null):null
      ]);
      data.document=doc;
      if(listing)data.fileCount=String(listing.files.length)+(listing.next?"+":"");
    }
    delete data.legacy;
    if(!data.member){delete data.head;delete data.main;if(data.document)delete data.document.etag}
  }
  return result;
}

function records(dir){
  return recordFiles(dir).filter(n=>/^[a-f0-9]{64}\.json$/.test(n)).map(n=>fetchRecord(dir,n.slice(0,-5))).filter(Boolean);
}
function safe(r){
  return {id:r.id,user:r.user,reason:r.reason,at:r.at,expires:r.expires,status:r.expires<Date.now()&&
    ["pending","approved","invited"].includes(r.status)?"expired":r.status};
}

function validPassword(value){
  return typeof value==="string"&&Buffer.byteLength(value)>=12&&Buffer.byteLength(value)<=1024&&!value.includes("\0");
}
// Use Web Crypto in both Workbench's vjsx runtime and Node.
async function applicationKey(password,salt){
  const base=await crypto.subtle.importKey("raw",Buffer.from(password),"PBKDF2",false,["deriveBits"]);
  const bits=await crypto.subtle.deriveBits({name:"PBKDF2",hash:"SHA-256",iterations:600000,salt:Buffer.from(salt)},base,256);
  return crypto.subtle.importKey("raw",bits,{name:"HMAC",hash:"SHA-256"},false,["sign","verify"]);
}
async function provision(db,dir,r,password){
  const id=r.id;delete r.proof;
  r.status="creating";saveRecord(dir,id,r);
  await flushHubRecords();
  let created=false;
  try{
    const result=await manageUsers(db,null,{op:"create",user:r.user,password});
    if(!result.ok)throw Error("Creation failed");
    created=true;
    const grant=await manageUsers(db,null,{op:"grant",user:r.user,role:"reader",previous:"none"});
    if(!grant.ok)throw Error("Grant failed");
    r.status="active";saveRecord(dir,id,r);
    return ok(safe(r));
  }catch{
    if(created)await manageUsers(db,null,{op:"disable",user:r.user}).catch(()=>{});
    r.status="failed";saveRecord(dir,id,r);
    return fail(409,"Activation failed. Contact administrator.");
  }
}

// Only the login handler may redeem a password-based approval. A public
// signup request cannot select this path by supplying an operation name.
export async function approvedLogin(db,user,password,catalog){
  if(!username(user)||!validPassword(password))return null;
  return enrollment(db,{user,password},null,catalog,true);
}

export async function enrollment(db,body,actor,catalog,login=false,settingsOnly=false){
  const admin=!!actor,op=body?.op;
  if(settingsOnly&&(!admin||!["settings","list"].includes(op)))return fail(403,"Access denied");
  const profile=await inBranch(db,"main",async query=>({p:await publication(query),
    tables:admin?(await catalog(query)).map(summary):[]}));
  const {p,tables}=profile;
  const dir=dataDirectory("enroll-"+p.key);
  if(admin&&op==="list")return ok({profile:p,tables,requests:settingsOnly?[]:records(dir).map(safe).sort((a,b)=>b.at-a.at)});
  if(!login&&!admin&&!["apply","status","activate"].includes(op))return fail(403,"Access denied");
  const lock=dir+"/.lock";
  try{
    if(fs.existsSync(lock)&&Date.now()-fs.statSync(lock).mtimeMs>120000)fs.rmSync(lock,{force:true,recursive:true});
    fs.mkdirSync(lock,{mode:0o700});
  }catch{return fail(409,"Busy, retry shortly")}
  try{
    const fresh=fetchRecord(directory(),p.key);
    if((fresh?.version??0)!==p.version)return fail(409,"Settings changed");
    // Scrub expired verifiers under the same lock as approval and first login.
    const requests=records(dir);
    for(const request of settingsOnly?[]:requests){
      if(request.proof&&safe(request).status==="expired"){
        delete request.proof;saveRecord(dir,request.id,request);
      }
    }
    if(login){
      const r=requests.find(x=>x.user===body.user&&x.proof&&["pending","approved"].includes(safe(x).status));
      if(!r)return null;
      const key=await applicationKey(body.password,r.proof.salt);
      if(!await crypto.subtle.verify("HMAC",key,Buffer.from(r.proof.tag,"hex"),Buffer.from(r.id)))return null;
      if(r.status==="pending")return fail(403,"Pending approval");
      if(!r.actor)return null;
      return await provision(db,dir,r,body.password);
    }
    if(admin&&op==="settings"){
      if(body.version!==p.version)return fail(409,"Settings changed");
      const {owner,description,license,readme,visibility}=body;
      const registration=settingsOnly?(visibility==="private"&&p.registration==="open"?"review":p.registration):body.registration;
      const allowed=new Set(tables.map(table=>table.id));
      if(!Array.isArray(body.tables)||body.tables.some(id=>!allowed.has(id)))return fail(422,"Invalid settings");
      if(owner!==p.owner||!["private","public"].includes(visibility)||!modes.includes(registration)||
        ![description,license,readme].every(x=>typeof x==="string")||description.length>300||license.length>100||
        readme.length>10000||
        (registration==="open"&&visibility!=="public"))return fail(422,"Invalid settings");
      saveRecord(directory(),p.key,{...p,database:p.database,oid:p.oid,owner,description,license,readme,visibility,registration,
        allTables:body.allTables===true,tables:body.tables,history:body.history===true,forkList:body.forkList===true,reviews:body.reviews===true,version:p.version+1,
        allowFork:body.allowFork===true,allowPR:body.allowPR===true});
      return ok({ok:true});
    }
    if((!admin&&op==="apply")||(admin&&op==="invite")){
      if(!admin&&p.registration==="invite")return fail(403,"Invitation required");
      if(!admin&&!validPassword(body.password))return fail(422,"Password must be 12–1024 bytes");
      const user=body.user,reason=body.reason??"";
      if(!username(user)||!namespaceName(user)||typeof reason!=="string"||reason.length>500)return fail(422,"Invalid username or note");
      if(!admin&&requests.filter(r=>r.at>Date.now()-60000).length>=12)return fail(429,"Too many requests");
      if(requests.some(r=>r.user===user&&["pending","approved","invited","creating"].includes(safe(r).status)))
        return fail(409,"Username unavailable");
      const {users}=await manageUsers(db,actor);
      if(group(user)||users.some(u=>u.user.toLowerCase()===user.toLowerCase()))return fail(409,"Username unavailable");
      const token=hash(crypto.randomUUID()+crypto.randomUUID()),id=hash(token);
      const r={user,reason:reason.trim(),at:Date.now(),expires:Date.now()+week,id,
        status:admin?"invited":p.registration==="open"?"approved":"pending",mode:p.registration,actor};
      if(!admin){
        if(p.registration==="open"){
          if(p.visibility!=="public")return fail(403,"Registration policy changed");
          return await provision(db,dir,r,body.password);
        }
        const salt=crypto.randomUUID(),key=await applicationKey(body.password,salt);
        r.proof={salt,tag:Buffer.from(await crypto.subtle.sign("HMAC",key,Buffer.from(id))).toString("hex")};
      }
      saveRecord(dir,id,r);
      return ok(admin?{...safe(r),token}:safe(r));
    }
    const id=admin?body.id:hash(String(body.token??""));
    const r=fetchRecord(dir,id);
    if(!r)return fail(404,"Not found");
    if(!admin&&op==="status")return ok(safe(r));
    const status=safe(r).status;
    if(admin&&["approve","reject"].includes(op)){
      if(status!=="pending"&&(op!=="reject"||!["approved","invited"].includes(status)))return fail(409,"Status changed");
      if(op==="reject")delete r.proof;
      else if(r.proof)r.expires=Date.now()+week;
      r.status=op==="approve"?"approved":"rejected";r.actor=actor;
      saveRecord(dir,id,r);
      return ok(safe(r));
    }
    if(admin||op!=="activate"||!["approved","invited"].includes(status))return fail(403,"Activation unavailable");
    if(!r.actor&&(p.visibility!=="public"||p.registration!=="open"))return fail(403,"Registration policy changed");
    const password=body.password;
    if(!validPassword(password))
      return fail(422,"Password must be 12–1024 bytes");
    if(r.proof)return fail(403,"Activation unavailable");
    return await provision(db,dir,r,password);
  }finally{fs.rmSync(lock,{recursive:true,force:true})}
}

// Move only PollyHub ownership. Share the settings lock so concurrent
// publishing edits cannot undo a move or restore a prior access policy.
export async function transferProject(db,actor,users,input){
  const {name,to,version,confirm}=input;
  const invalid={error:"Invalid transfer",status:422};
  if(!namespaceName(name)||!namespaceName(to)||name.toLowerCase()===to.toLowerCase()||
     confirm!==name+"/"+db.name||input.oid!==db.oid)return invalid;
  return lockedNamespace(name,()=>lockedNamespace(to,()=>{
    const source=resolveNamespace(name,users),target=resolveNamespace(to,users);
    if((!actor.systemAdmin&&!controls(source,actor))||!controls(target,actor)||target.name!==to)return {error:"Access denied",status:403};
    const p=profileFor(db.name,db.oid),lock=dataDirectory("enroll-"+p.key)+"/.lock";
    try{fs.mkdirSync(lock,{mode:0o700})}catch{return {error:"Busy, retry shortly",status:409}}
    try{
      const {key,...fresh}=profileFor(db.name,db.oid);
      if(fresh.version!==version||fresh.owner!==name)return {error:"Settings changed",status:409};
      const event={from:name,to,by:actor.identity,at:Date.now()};
      saveRecord(directory(),key,{...fresh,owner:to,version:version+1,transfers:[...fresh.transfers||[],event]});
      return {ok:true,path:"/"+to+"/"+db.name};
    }finally{fs.rmSync(lock,{recursive:true,force:true})}
  }));
}
