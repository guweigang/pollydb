import {putPart} from "./proxy-part.mjs";
import assert from "node:assert/strict";
import {randomBytes} from "node:crypto";
const base="http://127.0.0.1:"+(process.env.GUEST_PORT||19876)+"/api/";
async function api(token,path,body,status=200){
  const r=await fetch(base+path,{method:"POST",headers:{"X-Playground-Session":token,"X-Studio":"query","Content-Type":"application/json"},body:JSON.stringify(body)});
  const data=await r.json();
  assert.equal(r.status,status,path+" "+(data.error||""));
  if(token)assert.ok(!JSON.stringify(data).includes(token));
  return data;
}
const open=async()=>(await api("","session",{random:randomBytes(24).toString("hex")})).token;
const a=await open(),b=await open();
const key="test/测试 & 1.bin";
const file=(token,op,args={},version="",status=200)=>api(token,"files"+(version?"?snapshot="+version:""),{key,branch:"main",op,...args},status);
async function put(token,{data,...meta}){
  const bytes=Buffer.from(data,"base64");
  const args={...meta,total:bytes.length};
  const task={...args,...await file(token,"begin",args)};
  const tag=await putPart(base,file,token,task,1,bytes);
  return file(token,"complete",{...task,parts:[tag]});
}
try{
  const first=await file(a,"list",{key:""});
  const data=Buffer.concat([Buffer.from([0,255,1,2]),randomBytes(4096)]).toString("base64");
  const v1=await put(a,{head:first.head,data});
  assert.ok(v1.commit&&v1.etag);
  assert.equal((await file(a,"read")).data,data);
  const listing=await file(a,"list",{key:"test/"});
  assert.equal(listing.files[0].key,key);
  assert.equal(listing.files[0].etag,v1.etag);
  await file(a,"begin",{head:v1.commit,total:1},"",409);
  await file(b,"read",{},"",404);
  await file(b,"read",{},v1.commit,403);
  await put(b,{head:first.head,data:"Yg=="});
  const v2=await put(a,{head:v1.commit,data:"YQ==",etag:v1.etag});
  assert.equal((await file(a,"read")).data,"YQ==");
  assert.equal((await file(b,"read")).data,"Yg==");
  assert.equal((await file(a,"read",{},v1.commit)).data,data);
  await file(a,"delete",{head:v2.commit,etag:v1.etag},"",409);
  await file(a,"delete",{head:v2.commit,etag:v2.etag},v1.commit,400);
  await file(a,"delete",{head:v2.commit,etag:v2.etag});
  await file(a,"read",{},"",404);
  assert.equal((await file(a,"read",{},v2.commit)).data,"YQ==");
  const history=await file(a,"history");
  assert.equal(history.changes.length,3);
  await file(a,"read",{key:"../bad"},"",400);
  const beforeLarge=await file(a,"list",{key:""});
  const large=Buffer.alloc(1048576,42).toString("base64");
  await put(a,{head:beforeLarge.head,data:large});
  assert.ok((await file(a,"read")).data===large);
  await put(a,{head:(await file(a,"list",{key:""})).head,key:"empty.bin",data:""});
  console.log("S3 binary roundtrip, Unicode, concurrency, two isolated branches, history, delete and snapshots passed");
}finally{for(const token of [a,b])await api(token,"reset",{confirm:"reset"})}
