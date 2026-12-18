import assert from "node:assert/strict";
import {createHash} from "node:crypto";

export async function putPart(base,file,token,task,number,bytes,check=false){
  const sha256=createHash("sha256").update(bytes).digest("hex");
  const {url,headers}=await file(token,"signPart",{...task,number,sha256});
  const target=new URL(url,base);
  assert.equal(target.origin,new URL(base).origin);
  assert.equal(target.pathname,"/playground/_parts");
  assert.equal(target.searchParams.get("uploadId"),task.id);
  assert.equal(target.searchParams.get("partNumber"),String(number));
  assert.equal(headers["x-amz-content-sha256"],sha256);
  assert(!url.includes(token));
  const put=(body,auth=headers)=>fetch(target,{method:"PUT",headers:auth,body,redirect:"error"});
  if(check){
    const wrong=Buffer.from(bytes);wrong[0]^=1;
    assert.equal((await put(wrong)).status,403);
    assert.equal((await put(bytes,{})).status,403);
    assert.equal((await put(bytes.subarray(1))).status,403);
  }
  const result=await put(bytes);
  assert.equal(result.status,200);
  const tag=result.headers.get("etag");
  assert.match(tag,/^"[a-f0-9]{32}"$/);
  return tag;
}
