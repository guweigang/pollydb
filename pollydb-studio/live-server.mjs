// The Workbench launcher owns this loopback-only notification upstream alongside studio-pg.
import {createServer} from "node:http";
import {rmSync} from "node:fs";
import {dataDirectory,hash,fetchRecord,currentUser,activeIdentity,localAdmin,validName} from "./access.mjs";
import {accessibleDatabases,databases} from "./databases.mjs";
import {profileFor} from "./publication.mjs";
import {postgres} from "./pg-connection.mjs";
import {withHubRecords} from "./hub-state.mjs";
import {studioEnv,requestOrigin} from "./runtime-config.mjs";

const dir=dataDirectory("live"),parent=process.ppid;
const pool=postgres(studioEnv.STUDIO_AUTH_DATABASE);
const authorize=(req,name)=>withHubRecords(()=>authorizeDatabase(req,name));
async function authorizeDatabase(req,name){
  const account=currentUser({header:k=>req.headers[k]});
  let db,related=[];
  if(account&&await activeIdentity(pool,account.user)===account.identity){
    related=await accessibleDatabases(pool,account.user,localAdmin(account.user),true);
    db=related.find(d=>d.name===name);
  }
  db??=(await databases(pool)).find(d=>d.name===name);
  if(!db)return;
  const p=profileFor(name,db.oid);
  if(!db.role&&p.visibility!=="public")return;
  const topics=["main"];
  if(db.role||p.forkList)topics.push("branches");
  if(p.reviews)topics.push("pulls");
  if(db.role)topics.push(db.role==="admin"?"reviews":"reviews-"+account.identity);
  const keys=topics.map(t=>hash("live:"+db.scope+":"+t));
  for(const d of related){
    if(profileFor(d.name,d.oid).origin?.oid===db.oid)keys.push(hash("live:"+d.scope+":main"));
  }
  return {keys,account:db.role?account:null};
}
function revision(keys){
  return hash(keys.map(k=>fetchRecord(dir,k)?.revision||"-").join(":"));
}
const pending=new Map();
const checked=new Map();
async function currentRevision(req,name){
  const key=hash(name+"|"+(req.headers.cookie||""));
  const cached=checked.get(key);
  if(cached&&cached.until>Date.now()&&revision(cached.keys)===cached.id)return cached.id;
  checked.delete(key);
  let check=pending.get(key);
  if(!check){
    if(pending.size>=16)throw Error("Notification checks are busy");
    check=authorize(req,name).then(auth=>{
      if(!auth)return null;
      // Recheck permissions before publishing any new revision. An unchanged
      // revision can be echoed only to the same previously authorized client.
      const id=revision(auth.keys);
      const until=Math.min(Date.now()+30000,auth.account?.until??Infinity);
      if(checked.size>=512)checked.delete(checked.keys().next().value);
      checked.set(key,{id,until,keys:auth.keys});
      return id;
    }).finally(()=>pending.delete(key));
    pending.set(key,check);
  }
  return check;
}
const server=createServer(async(req,res)=>{
  let u;
  try{u=new URL(req.url,"http://localhost")}catch{return res.writeHead(400).end()}
  const name=u.searchParams.get("db"),origin=requestOrigin(req.headers.host);
  if(req.method!=="GET"||u.pathname!=="/studio/_events"||!validName(name)||
    !origin||(req.headers.origin&&req.headers.origin!==origin))return res.writeHead(403).end();
  try{
    const id=await currentRevision(req,name);
    if(!id)return res.writeHead(403).end();
    if(res.destroyed)return;
    const snapshot=u.searchParams.get("mode")==="revision";
    // Legacy tabs reconnect automatically. Finish their response immediately
    // so a waiting subscriber never owns a Workbench HTTP worker.
    const body=snapshot?JSON.stringify({revision:id}):"retry: 8000\nid: "+id+"\nevent: ready\ndata: {}\n\n";
    res.writeHead(200,{"Content-Type":snapshot?"application/json":"text/event-stream",
      "Content-Length":Buffer.byteLength(body),"Cache-Control":"private, no-store"}).end(body);
  }catch{res.writeHead(503).end()}
});
setInterval(()=>{
  if(process.ppid===parent)return;
  const dir=studioEnv.STUDIO_HUB_LOCK_DIR;
  if(dir&&/\/pollyhub-runtime\.[a-zA-Z0-9]+$/.test(dir))rmSync(dir,{recursive:true,force:true});
  process.exit(0);
},500);
const start=()=>server.listen(Number(studioEnv.STUDIO_EVENTS_BIND_PORT||19783),studioEnv.STUDIO_EVENTS_BIND_HOST||"127.0.0.1");
let retries=0;
server.on("error",e=>{
  if(e.code==="EADDRINUSE"&&retries++<20)return setTimeout(start,500);
  throw e;
});
start();
