import fs from "node:fs";
import crypto from "node:crypto";
import {validName,hash,fetchRecord,saveRecord,dataDirectory} from "./access.mjs";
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
  const path=process.env.STUDIO_PUBLICATION_DIR;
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
  const p=process.env.STUDIO_PUBLICATION_DIR?fetchRecord(directory(),key):null;
  if(p&&p.oid===oid&&p.database===database)return {key,...p};
  return {key,oid,database,owner:"pollytree",description:"",license:"",readme:"",visibility:"private",
    registration:"review",tables:[],history:false,reviews:false,version:0,allowFork:true,allowPR:true};
}

export async function explore(db,ctx,catalog){
  return inBranch(db,"main",async(query,head,branches)=>{
    const p=await publication(query);
    const {owner,database,license,description,readme,registration,history,reviews}=p;
    const info={owner,database,license,description,readme,history,reviews};
    const slug=ctx.queryParam("repo",""),section=ctx.queryParam("section","");
    if(!slug)return ok({registration,items:p.visibility==="public"?[info]:[]});
    const missing=fail(404,"Not found");
    if(p.visibility!=="public"||slug!==owner+"/"+database)return missing;
    if(section==="history"){
      if(!history)return missing;
      const log=metadata((await query("SELECT * FROM POLLY_LOG('main', 100)")).rows);
      return ok({items:log.map(c=>[c.COMMIT_CID.slice(0,12),c.MESSAGE,c.AUTHOR,c.COMMITTED_AT])});
    }
    if(section==="reviews"){
      if(!reviews)return missing;
      return ok({items:reviewStore(db.scope).openReviews(branches,null,true).map(r=>[r.title,r.user,r.status,r.at])});
    }
    const allowed=(await catalog(query)).filter(t=>p.allTables===true||p.tables.includes(schemaKey(t)));
    if(!section)return ok({...info,tables:allowed.map(summary)});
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
}

function records(dir){
  return fs.readdirSync(dir).filter(n=>/^[a-f0-9]{64}\.json$/.test(n)).map(n=>fetchRecord(dir,n.slice(0,-5))).filter(Boolean);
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

export async function enrollment(db,body,actor,catalog,login=false){
  const admin=!!actor,op=body?.op;
  const profile=await inBranch(db,"main",async query=>({p:await publication(query),
    tables:admin?(await catalog(query)).map(summary):[]}));
  const {p,tables}=profile;
  const dir=dataDirectory("enroll-"+p.key);
  if(admin&&op==="list")return ok({profile:p,tables,requests:records(dir).map(safe).sort((a,b)=>b.at-a.at)});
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
    for(const request of requests){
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
      const {owner,description,license,readme,visibility,registration}=body;
      if(!username(owner)||["admin","guest","api","internal","assets","studio"].includes(owner.toLowerCase())||!["private","public"].includes(visibility)||!modes.includes(registration)||
        ![description,license,readme].every(x=>typeof x==="string")||description.length>300||license.length>100||
        readme.length>10000||
        (registration==="open"&&visibility!=="public"))return fail(422,"Invalid settings");
      saveRecord(directory(),p.key,{database:p.database,oid:p.oid,owner,description,license,readme,visibility,registration,
        allTables:body.allTables===true,tables:body.tables,history:body.history===true,reviews:body.reviews===true,version:p.version+1,
        allowFork:body.allowFork===true,allowPR:body.allowPR===true});
      return ok({ok:true});
    }
    if((!admin&&op==="apply")||(admin&&op==="invite")){
      if(!admin&&p.registration==="invite")return fail(403,"Invitation required");
      if(!admin&&!validPassword(body.password))return fail(422,"Password must be 12–1024 bytes");
      const user=body.user,reason=body.reason??"";
      if(!username(user)||typeof reason!=="string"||reason.length>500)return fail(422,"Invalid username or note");
      if(!admin&&requests.filter(r=>r.at>Date.now()-60000).length>=12)return fail(429,"Too many requests");
      if(requests.some(r=>r.user===user&&["pending","approved","invited","creating"].includes(safe(r).status)))
        return fail(409,"Username unavailable");
      const {users}=await manageUsers(db,actor);
      if(users.some(u=>u.user===user))return fail(409,"Username unavailable");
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
