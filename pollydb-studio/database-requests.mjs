import {flushHubRecords} from "./hub-state.mjs";
import {assignNewProject} from "./publication.mjs";
import fs from "node:fs";
import crypto from "node:crypto";
import {activeIdentity,dataDirectory,fetchRecord,hash,saveRecord,recordFiles} from "./access.mjs";
import {writeAccount} from "./management.mjs";
import {identifier} from "./repository.mjs";

const ok=data=>({data,status:200});
const fail=(error,status=409)=>({data:{error},status});
export const valid=name=>typeof name==="string"&&/^[A-Za-z_][A-Za-z0-9_-]{0,62}$/.test(name)&&
  !/^(postgres|template[01]|db_[0-9a-f]{32})$/i.test(name);

export async function databaseRequests(db,user,identity,admin,body){
  const dir=dataDirectory("database-requests");
  const list=()=>recordFiles(dir).filter(f=>/^[0-9a-f]{64}\.json$/.test(f))
    .map(f=>fetchRecord(dir,f.slice(0,-5))).filter(Boolean);
  if(!body){
    const items=list().filter(r=>admin||r.identity===identity).sort((a,b)=>b.at-a.at)
      .map(({id,user,name,reason,status,at})=>({id,user,name,reason,status,at}));
    return ok({items});
  }
  const lock=dir+"/.lock";
  try{
    if(fs.existsSync(lock)&&Date.now()-fs.statSync(lock).mtimeMs>120000)fs.rmdirSync(lock);
    fs.mkdirSync(lock,{mode:0o700});
  }catch{return fail("Busy, retry shortly")}
  try{
    if(!admin){
      const {op,name,reason=""}=body;
      if(op!=="apply")return fail("Access denied",403);
      if(!valid(name)||typeof reason!=="string"||reason.length>500)return fail("Invalid database request",422);
      if(list().some(r=>r.identity===identity&&r.status==="pending"&&r.name===name))return fail("Already requested");
      const existing=await db.query("SELECT datname FROM pg_catalog.pg_database");
      if(!existing.ok)throw Error("Catalog unavailable");
      if(existing.rows.some(r=>(r.datname??r.DATNAME)===name))return fail("Database unavailable");
      const id=hash(crypto.randomUUID());
      saveRecord(dir,id,{id,user,identity,name,reason:reason.trim(),at:Date.now(),status:"pending"});
      return ok({id,status:"pending"});
    }
    const r=fetchRecord(dir,body.id);
    if(!r||r.status!=="pending"||!["approve","reject"].includes(body.op))return fail("Status changed");
    r.actor=user;r.decided=Date.now();
    function finish(status){
      r.status=status;saveRecord(dir,r.id,r);
      return ok({id:r.id,status});
    }
    if(body.op==="reject")return finish("rejected");
    if(!valid(r.name)||await activeIdentity(db,r.user)!==r.identity)return fail("Account unavailable");
    // Never grant on a name collision or replay a partially completed approval.
    finish("creating");
    await flushHubRecords();
    try{
      await writeAccount("CREATE DATABASE "+identifier(r.name)+" ENGINE pollytree");
    }catch{return finish("failed")}
    try{
      await assignNewProject(db,r.name,r.user);
      await writeAccount("GRANT ADMIN ON DATABASE "+identifier(r.name)+" TO "+identifier(r.user));
    }catch{return finish("ungranted")}
    return finish("created");
  }finally{fs.rmSync(lock,{recursive:true,force:true})}
}
