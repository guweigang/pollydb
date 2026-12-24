import {studioEnv} from "./runtime-config.mjs";
// Namespace metadata lives beside Meta's publications. User names and login
// state always come from the role catalog, never from a profile form.
import fs from "node:fs";
import {validName,hash,fetchRecord,saveRecord,recordFiles} from "./access.mjs";

const reserved=new Set(["admin","api","assets","internal","login","logout","signup","explore","notifications","dashboard","guest","studio","settings","postgres","public","root","polly","polly.system","favicon.ico","robots.txt","sitemap.xml"]);
export const namespaceName=name=>validName(name)&&!reserved.has(name.toLowerCase());
const groupKey=name=>hash("group:"+name.toLowerCase());
function directory(){
  const root=studioEnv.STUDIO_PUBLICATION_DIR?.replace(/\/+$/,"");
  if(!root?.startsWith("/"))throw Error("Missing publication metadata");
  const dir=(root.endsWith("/publications")?root.slice(0,-13):root)+"/namespaces";
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  return dir;
}
export function group(name){
  if(!namespaceName(name))return null;
  const record=studioEnv.STUDIO_PUBLICATION_DIR&&fetchRecord(directory(),groupKey(name));
  if(record?.type==="group")return record;
  return name.toLowerCase()==="pollytree"?{type:"group",name:"pollytree",display:"PollyTree",version:0}:null;
}
export async function lockedNamespace(name,fn){
  if(!studioEnv.STUDIO_PUBLICATION_DIR)return fn();
  const lock=directory()+"/."+groupKey(name);
  try{fs.mkdirSync(lock,{mode:0o700})}catch{return {error:"Namespace busy",status:409}}
  try{return await fn()}finally{fs.rmSync(lock,{recursive:true,force:true})}
}
export async function roles(db){
  const result=await db.query("SELECT oid,rolname,rolcanlogin,rolsuper FROM pg_catalog.pg_roles");
  if(!result.ok)throw Error("No role catalog");
  return result.rows.map(r=>({name:r.rolname??r.ROLNAME,id:String(r.oid??r.OID),
    super:["true","1","t"].includes(String(r.rolsuper??r.ROLSUPER)),enabled:["true","1","t"].includes(String(r.rolcanlogin??r.ROLCANLOGIN))}));
}
export function resolveNamespace(name,users){
  if(!namespaceName(name))return null;
  const org=group(name);
  if(org)return org;
  const matches=users.filter(u=>u.name.toLowerCase()===name.toLowerCase());
  const u=matches.length===1?matches[0]:matches.find(u=>u.name===name);
  if(!u?.enabled||!/^\d+$/.test(u.id))return null;
  const profile=fetchRecord(directory(),hash("user:"+u.id));
  return {...profile,type:"user",name:u.name,id:u.id,version:profile?.version||0};
}
export async function saveNamespace(db,actor,input,create=false){
  const name=input?.name;
  if(!namespaceName(name))return {error:"Invalid namespace",status:422};
  return lockedNamespace(name,async()=>{
    const users=await roles(db),item=resolveNamespace(name,users);
    if(create){
      if(!actor.systemAdmin)return {error:"Access denied",status:403};
      if(item||users.some(u=>u.name.toLowerCase()===name.toLowerCase()))return {error:"Namespace unavailable",status:409};
    }else{
      if(!item||!(item.type==="group"?(controls(item,actor)||organizationRole(item,actor)==="admin"):actor.identity===item.id))return {error:"Access denied",status:403};
      if(item.version!==input.version)return {error:"Settings changed",status:409};
    }
    const {display="",bio="",readme=""}=input;
    if(![display,bio,readme].every(v=>typeof v==="string")||display.length>80||bio.length>300||readme.length>16384)
      return {error:"Invalid profile",status:422};
    const data={name:item?.name||name,type:item?.type||"group",display:display.trim(),bio:bio.trim(),readme,version:(item?.version||0)+1};
    if(data.type==="group")data.members=create?[{id:actor.identity,role:"owner",since:Date.now()}]:item.members||[];
    saveRecord(directory(),item?.type==="user"?hash("user:"+item.id):groupKey(name),data);
    return {ok:true,name:data.name};
  });
}

// Only a real, active personal account or a registered group may be selected.
export async function namespaceChoices(db,accounts){
  const users=accounts??await roles(db);
  const orgs=new Set(["pollytree"]);
  for(const file of recordFiles(directory())){
    if(!/^[a-f0-9]{64}\.json$/.test(file))continue;
    const r=fetchRecord(directory(),file.slice(0,-5));
    if(r?.type==="group")orgs.add(r.name);
  }
  return [...orgs,...users.filter(u=>u.enabled&&namespaceName(u.name)&&!group(u.name)).map(u=>u.name)].sort();
}

// Membership is tied to catalog identity. A recreated login cannot inherit it.
export function organizationRole(org,actor){
  if(!actor?.identity||org?.type!=="group")return null;
  return org.members?.find(m=>m.id===actor.identity)?.role||null;
}
export function controls(ns,actor){
  return !!ns&&!!actor?.identity&&(actor.systemAdmin||
    (ns.type==="user"?ns.id===actor.identity:organizationRole(ns,actor)==="owner"));
}
export async function editMember(db,actor,input){
  const {name,user,role,version,op}=input;
  if(!namespaceName(name)||!namespaceName(user)||!["add","change","remove"].includes(op)||
    (op!=="remove"&&!["owner","admin","member"].includes(role)))return {error:"Invalid member",status:422};
  return lockedNamespace(name,async()=>{
    const org=group(name),users=await roles(db);
    const manager=organizationRole(org,actor),owner=controls(org,actor);
    if(!org||(!owner&&manager!=="admin"))return {error:"Access denied",status:403};
    if(org.version!==version)return {error:"Settings changed",status:409};
    const members=[...org.members||[]];
    const target=users.find(u=>u.name===user);
    const index=members.findIndex(m=>m.id===target?.id);
    if(!owner&&((op!=="remove"&&role!=="member")||op==="change"||index>=0&&members[index].role!=="member"))
      return {error:"Access denied",status:403};
    if(!target||op!=="remove"&&(!target.enabled||group(user)))return {error:"Account unavailable",status:422};
    if((op==="add")!==(index<0))return {error:"Check membership",status:409};
    if(op==="remove")members.splice(index,1);
    else if(op==="add")members.push({id:target.id,role,since:Date.now()});
    else members[index]={...members[index],role};
    if(!members.some(m=>m.role==="owner"&&users.some(u=>u.enabled&&u.id===m.id)))
      return {error:"An active owner is required",status:409};
    saveRecord(directory(),groupKey(name),{...org,members,version:version+1});
    return {ok:true};
  });
}
