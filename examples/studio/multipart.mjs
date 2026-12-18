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
import {createHash} from "node:crypto";
const hash=bytes=>createHash("sha256").update(bytes).digest("hex");
const mb=1024*1024;
try{
  const {head}=await file(a,"list",{key:""});
  const bytes=randomBytes(5*mb+1037);
  const args={total:bytes.length,head};
  const task={...args,...await file(a,"begin",args)};
  assert.equal(task.partBytes,5*mb);
  const parts=[];
  for(let number=1;number<=2;number++){
    const piece=bytes.subarray((number-1)*task.partBytes,number*task.partBytes);
    const part={...task,number,sha256:hash(piece)};
    if(number===2){
      await file(a,"signPart",{...part,sha256:"bad"},"",400);
      await file(a,"signPart",part,head,400);
    }
    await file(b,"signPart",part,"",403);
    await file(a,"signPart",{...part,blob:true},"",403);
    await file(a,"part",{...part,data:"AA=="},"",400);
    const etag=await putPart(base,file,a,task,number,piece,number===2);
    parts.push(etag);
    if(number===1){
      assert.equal((await file(a,"list",{key:""})).head,head);
      await file(b,"parts",task,"",403);
      await file(a,"parts",{...task,key:"different"},"",403);
      await file(a,"complete",{...task,parts},"",400);
      assert.deepEqual((await file(a,"parts",task)).parts,[{number,size:piece.length,etag}]);
    }
  }
  const done=await file(a,"complete",{...task,parts});
  assert.notEqual(done.commit,head);
  const replay=await file(a,"complete",{...task,parts});
  assert.equal(replay.commit,done.commit);
  const recovered=createHash("sha256");
  for(let start=0;start<bytes.length;start+=mb){
    const chunk=await file(a,"range",{start,end:Math.min(start+mb,bytes.length)-1},done.commit);
    recovered.update(Buffer.from(chunk.data,"base64"));
  }
  assert.equal(recovered.digest("hex"),hash(bytes));
  await file(b,"range",{start:0,end:5},done.commit,403);
  const next={...args,head:done.commit,etag:done.etag};
  const stop={...next,...await file(a,"begin",next)};
  await file(a,"abort",stop);
  await file(a,"parts",stop,"",410);
  assert.equal((await file(a,"list",{key:""})).head,done.commit);
  const replacement={...next,total:mb+7};
  const rewrite={...replacement,...await file(a,"begin",replacement)};
  const single=bytes.subarray(0,mb+7);
  const receipt=await putPart(base,file,a,rewrite,1,single);
  const changed=await file(a,"complete",{...rewrite,parts:[receipt]});
  assert.notEqual(changed.commit,done.commit);
  const tail=await file(a,"range",{start:mb,end:mb+6},changed.commit);
  assert.equal(tail.data,single.subarray(mb).toString("base64"));
  console.log("Multipart resume, SHA-256, range download, isolation and abort passed");
}finally{for(const token of [a,b])await api(token,"reset",{confirm:"reset"})}
