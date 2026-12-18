import assert from "node:assert/strict";
import {randomBytes,createHash} from "node:crypto";
import {putPart} from "./proxy-part.mjs";
const origin="http://127.0.0.1:"+(process.env.GUEST_PORT||19876);
async function api(path,body,status=200){
 const r=await fetch(origin+"/api/"+path,{method:"POST",headers:{"X-Playground-Session":token,"X-Studio":"query","Content-Type":"application/json"},body:JSON.stringify(body)});
 const data=await r.json();
 assert.equal(r.status,status,path+" "+(data.error||""));
 return data;
}
let token="";
token=(await api("session",{random:randomBytes(24).toString("hex")})).token;
const key="test/测试 & 1.bin";
const file=(_,op,args={})=>api("files",{branch:"main",key,op,...args});
const sha=b=>createHash("sha256").update(b).digest("hex");
async function check(link,data){
 assert(!link.get.includes(token));
 const get=(headers={})=>fetch(origin+link.get,{headers});
 const head=await fetch(origin+link.head,{method:"HEAD"});
 const tag=head.headers.get("etag");
 console.log("HEAD",head.status,head.headers.get("content-length"),head.headers.get("accept-ranges"));
 assert.equal(head.status,200);
 assert.equal(head.headers.get("content-length"),String(data.length));
 assert.equal(head.headers.get("accept-ranges"),"bytes");
 assert(tag);
 const r=await get({Range:"bytes=1-3","If-Range":tag});
 assert.equal(r.status,206);
 assert.equal(r.headers.get("content-range"),"bytes 1-3/"+data.length);
 assert.deepEqual(Buffer.from(await r.arrayBuffer()),data.subarray(1,4));
 const tail=await get({Range:"bytes=-3"});
 assert.deepEqual(Buffer.from(await tail.arrayBuffer()),data.subarray(-3));
 const invalid=await get({Range:"bytes="+data.length+"-"});
 assert.equal(invalid.status,416);
 assert.equal(invalid.headers.get("content-range"),"bytes */"+data.length);
 const full=await get({Range:"bytes=1-","If-Range":'"stale"'});
 assert.equal(full.status,200);
 assert.equal(sha(Buffer.from(await full.arrayBuffer())),sha(data));
 const bad=await fetch(origin+link.get.replace("commit=","commit=f"));
 assert.equal(bad.status,403);
}
try{
 const {head}=await file(token,"list",{key:""});
 const bytes=randomBytes(1024*1024+101);
 const meta={head,total:bytes.length};
 const task={...meta,...await file(token,"begin",meta)};
 const tag=await putPart(origin,file,token,task,1,bytes);
 const done=await file(token,"complete",{...task,parts:[tag]});
 await file(token,"delete",{head:done.commit,etag:done.etag});
 const request={op:"download",key,branch:"main"};
 const link=await api("files?snapshot="+done.commit,request);
 await check(link,bytes);
 console.log("PASS historical file");
 const body={key:{id:"1"},column:"content"};
 const blob=await api("blob?table=blob_assets",{...body,op:"download"});
 const png=await api("blob?table=blob_assets",{...body,op:"read"});
 await check(blob,Buffer.from(png.hex,"hex"));
 console.log("PASS BLOB");
 const empty=await api("blob?table=blob_assets",{...body,key:{id:"3"},op:"download"});
 assert.equal((await fetch(origin+empty.get)).status,200);
 assert.equal((await fetch(origin+empty.get,{headers:{Range:"bytes=0-"}})).status,416);
 console.log("PASS empty, signature, range and If-Range");
}finally{await api("reset",{confirm:"reset"})}
