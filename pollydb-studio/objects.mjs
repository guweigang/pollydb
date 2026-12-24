import crypto from "node:crypto";
import {studioEnv,transferEndpoint} from "./runtime-config.mjs";

const encode=s=>encodeURIComponent(s).replace(/[!'()*]/g,c=>"%"+c.charCodeAt(0).toString(16).toUpperCase());
const hash=(bytes,format)=>crypto.createHash("sha256").update(bytes).digest(format);
// Workbench's vjsx node profile supplies SHA-256 but not createHmac.
function mac(key,text){
  const data=Buffer.from(text);
  const inner=new Uint8Array(64+data.length),outer=new Uint8Array(96);
  inner.fill(0x36);outer.fill(0x5c);
  for(let i=0;i<key.length;i++){inner[i]^=key[i];outer[i]^=key[i]}
  inner.set(data,64);outer.set(hash(inner),64);
  return hash(outer);
}

function authorize(target,method,suffix,params,headers,digest,presign=false){
  // The demo uses a separate listener. Workbench always supplies a
  // catalog-validated database name, never a browser-selected bucket.
  const demo=target===true;
  const bucket=demo?"playground":target===false?"studio":target;
  if(typeof bucket!=="string"||!/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}$/.test(bucket))throw Error("Invalid database");
  const credential=demo?(studioEnv.STUDIO_DEMO_S3_ACCESS_KEY_ID||"studio-playground"):
    (studioEnv.STUDIO_S3_ACCESS_KEY_ID||"studio-studio");
  const endpoint=transferEndpoint(demo),host=endpoint.host;
  const secret=target===true?studioEnv.STUDIO_S3_GUEST_KEY:studioEnv.STUDIO_S3_STUDIO_KEY;
  if(!secret)throw Error("S3 未配置");
  const date=new Date().toISOString().replace(/[-:]|\.\d{3}/g,""),day=date.slice(0,8);
  const proxy=!demo&&["/_parts","/_download"].includes(suffix);
  if(proxy&&bucket!=="studio")params={...params,"polly-db":bucket};
  const path="/"+(proxy?"studio":bucket)+suffix;
  const scope=day+"/us-east-1/s3/aws4_request";
  if(presign)params={...params,"X-Amz-Algorithm":"AWS4-HMAC-SHA256","X-Amz-Credential":credential+"/"+scope,
    "X-Amz-Date":date,"X-Amz-Expires":"300","X-Amz-SignedHeaders":"host"};
  const query=Object.keys(params).sort().map(k=>k+"="+encode(params[k])).join("&");
  const all=presign?{host}:{host,...headers,"x-amz-content-sha256":digest,"x-amz-date":date};
  const names=Object.keys(all).sort(),list=names.join(";");
  const canonical=[method,path,query,names.map(k=>k+":"+all[k]+"\n").join(""),list,digest].join("\n");
  const payload=["AWS4-HMAC-SHA256",date,scope,hash(canonical,"hex")].join("\n");
  let key=Buffer.from("AWS4"+secret);
  if(key.length>64)key=hash(key);
  for(const part of scope.split("/"))key=mac(key,part);
  const signature=Buffer.from(mac(key,payload)).toString("hex");
  if(presign)return path+"?"+query+"&X-Amz-Signature="+signature;
  delete all.host;
  all.authorization="AWS4-HMAC-SHA256 Credential="+credential+"/"+scope+", SignedHeaders="+list+", Signature="+signature;
  return {origin:endpoint.origin,url:path+(query?"?"+query:""),headers:all};
}

// Sign only a server-resolved immutable object. Leave Range unsigned so
// browsers can seek, retry and resume without exposing the S3 signing key.
export function downloadLinks(target,commit,source){
  const link=method=>authorize(target,method,"/_download",{commit,...source},{},"UNSIGNED-PAYLOAD",true);
  return {get:link("GET"),head:link("HEAD"),commit};
}

async function signed(target,method,suffix="",params={},headers={},body){
  const auth=authorize(target,method,suffix,params,headers,hash(body||Buffer.from(""),"hex"));
  const res=await fetch(auth.origin+auth.url,{method,headers:auth.headers,body,redirect:"error"});
  if(res.status>=300)throw Object.assign(Error("S3 "+res.status),{status:res.status});
  return res;
}
function tag(xml,key){
  return (xml.split("<"+key+">")[1]||"").split("</"+key+">")[0].replace(/&quot;|&#34;|&#x22;/g,'"');
}
export async function listObjects(target,cid,prefix="",cursor="",exact=false,recursive=false){
  const stem="commits/"+cid+"/";
  // vjsx encodes spaces in query strings as "+", whereas S3 signs "%20".
  // Scan the containing prefix in that case and match decoded names locally.
  const scan=prefix.includes(" ");
  const base=scan?prefix.split(" ")[0]:prefix;
  const args={"list-type":"2","encoding-type":"url",prefix:stem+base,"max-keys":scan||recursive?"1000":exact?"1":"100"};
  if(!exact&&!scan&&!recursive)args.delimiter="/";
  if(cursor)args["continuation-token"]=cursor;
  const xml=await (await signed(target,"GET","",args)).text();
  const files=[],folders=[];
  function strip(raw){
    const path=decodeURIComponent(raw);
    if(!path.startsWith(stem+base))throw Error("文件路径不匹配");
    return path.slice(stem.length);
  }
  for(const part of xml.split("<Contents>").slice(1)){
    const key=strip(tag(part,"Key"));
    if(!key.startsWith(prefix)||(exact&&key!==prefix))continue;
    if(scan&&!exact&&key.slice(prefix.length).includes("/")){
      const folder=prefix+key.slice(prefix.length).split("/")[0]+"/";
      if(!folders.includes(folder))folders.push(folder);
      continue;
    }
    files.push({key,etag:tag(part,"ETag"),size:Number(tag(part,"Size")),modified:tag(part,"LastModified")});
  }
  for(const part of xml.split("<CommonPrefixes>").slice(1))folders.push(strip(tag(part,"Prefix")));
  const next=tag(xml,"NextContinuationToken");
  if(exact&&!files.length&&next)throw Error("路径范围过大");
  return {files,folders,next};
}

// Compare immutable object listings only. Never download payloads or compare
// a partial listing as if missing entries were deleted.
export async function fileDiff(target,from,to,list=listObjects){
  async function snapshot(cid){
    const files=new Map();
    let cursor="";
    for(let page=0;page<2;page++){
      const result=await list(target,cid,"",cursor,false,true);
      for(const item of result.files)files.set(item.key,item);
      if(!result.next)return files;
      cursor=result.next;
    }
    throw Error("File listing exceeds the comparison limit");
  }
  const left=await snapshot(from),right=await snapshot(to),changes=[];
  for(const key of new Set([...left.keys(),...right.keys()])){
    const before=left.get(key),after=right.get(key);
    if(before&&after&&before.etag===after.etag&&before.size===after.size)continue;
    changes.push({key,action:!before?"新增":!after?"删除":"修改",before,after});
  }
  return changes;
}

export async function writeObject(target,branch,key,bytes,type,etag){
  const path=branchPath(branch,key);
  const headers=etag?{"if-match":etag}:{"if-none-match":"*"};
  if(bytes)headers["content-type"]=type;
  const r=await signed(target,bytes?"PUT":"DELETE",path,{},headers,bytes);
  return {commit:r.headers.get("x-polly-commit"),etag:r.headers.get("etag")};
}

export async function getObject(target,cid,key){
  const path="/commits/"+cid+"/"+key.split("/").map(encode).join("/");
  const info=(await listObjects(target,cid,key,"",true)).files[0];
  if(!info)throw Object.assign(Error("不存在"),{status:404});
  if(info.size>1048576)throw Object.assign(Error("文件过大"),{status:413});
  const r=await signed(target,"GET",path);
  const data=Buffer.from(await r.arrayBuffer());
  if(data.length!==info.size)throw Error("文件不完整");
  return {...info,data:data.toString("base64"),type:r.headers.get("content-type")};
}

function validPath(key,folder){
  if(typeof key!=="string"||/[\x00-\x1f\x7f\\]/.test(key)||Buffer.from(key).length>1024)return false;
  if(folder&&key==="")return true;
  if(folder!==key.endsWith("/"))return false;
  return (folder?key.slice(0,-1):key).split("/").every(s=>s&&s!=="."&&s!=="..");
}

const partBytes=5*1024*1024;
export const maxBytes=5*1024**3;
const isTag=v=>typeof v==="string"&&/^"[a-f0-9]{32}(-[0-9]+)?"$/.test(v);
const branchPath=(branch,key)=>"/branches/"+encode(encode(branch))+"/"+key.split("/").map(encode).join("/");

// Bind the original destination and overwrite condition to the upload.
// A resumed client cannot turn a create-only request into a replacement.
function proof(target,branch,key,id,total,etag){
  const secret=target===true?studioEnv.STUDIO_S3_GUEST_KEY:studioEnv.STUDIO_S3_STUDIO_KEY;
  const msg=JSON.stringify(["studio-multipart-v1",target==="studio"?false:target,branch,key,id,total,etag]);
  return Buffer.from(mac(hash(secret),msg)).toString("hex");
}
async function multipart(ctx,target,branch,head,body,fail){
  const {op,key,total,etag="",id,number,parts}=body;
  const blob=body.blob===true;
  const scope=blob?"blob\0"+key:key;
  if(!Number.isSafeInteger(total)||total<0||total>maxBytes||(etag!==""&&!isTag(etag)))
    return fail("文件大小或目标版本无效");
  const count=Math.max(1,Math.ceil(total/partBytes));
  const path=branchPath(branch,key);
  if(op==="begin"){
    if(!blob&&body.head!==head)return fail("分支已变化，请刷新文件库",409);
    const current=blob?null:(await listObjects(target,head,key,"",true)).files[0];
    if((current?.etag||"")!==etag)return fail("目标已存在或版本已变化，请刷新文件库",409);
    const type=typeof body.type==="string"&&/^[a-z0-9.+-]+\/[a-z0-9.+-]+$/i.test(body.type)?body.type:"application/octet-stream";
    const r=await signed(target,"POST",path,{uploads:""},{"content-type":type});
    const upload=tag(await r.text(),"UploadId");
    if(!/^[a-f0-9]{32}$/.test(upload))throw Error("无效的上传会话");
    return ctx.json({id:upload,partBytes,proof:proof(target,branch,scope,upload,total,etag)},200);
  }
  if(typeof id!=="string"||!/^[a-f0-9]{32}$/.test(id)||body.proof!==proof(target,branch,scope,id,total,etag))
    return fail("上传任务与当前分支或文件不符",403);
  const params={uploadId:id};
  if(op==="abort"){
    await signed(target,"DELETE",path,params);
    return ctx.json({ok:true},200);
  }
  if(op==="parts"){
    const list=[];
    for(let marker=0;marker<count;){
      const query=marker?{...params,"part-number-marker":String(marker)}:params;
      const xml=await (await signed(target,"GET",path,query)).text();
      for(const p of xml.split("<Part>").slice(1)){
        list.push({number:Number(tag(p,"PartNumber")),size:Number(tag(p,"Size")),etag:tag(p,"ETag")});
      }
      const next=Number(tag(xml,"NextPartNumberMarker"));
      if(!next)break;
      if(next<=marker||next>count)throw Error("分片分页异常");
      marker=next;
    }
    return ctx.json({parts:list},200);
  }
  if(op==="signPart"){
    if(!Number.isInteger(number)||number<1||number>count)return fail("分片序号无效");
    const length=Math.min(partBytes,total-partBytes*(number-1));
    if(typeof body.sha256!=="string"||!/^[0-9a-f]{64}$/.test(body.sha256))return fail("分片摘要无效");
    // The browser supplies Content-Length automatically. Sign it but never
    // ask the browser to set this forbidden header or expose the backend host.
    const {url,headers}=authorize(target,"PUT","/_parts",{...params,partNumber:String(number)},
      {"content-length":String(length)},body.sha256);
    delete headers["content-length"];
    ctx.header("cache-control","no-store");
    return ctx.json({url,headers},200);
  }
  if(!Array.isArray(parts)||parts.length!==count||!parts.every(isTag))return fail("分片清单不完整");
  const xml="<CompleteMultipartUpload>"+parts.map((v,i)=>"<Part><PartNumber>"+(i+1)+"</PartNumber><ETag>"+v+"</ETag></Part>").join("")+"</CompleteMultipartUpload>";
  if(blob){
    const r=await signed(target,"POST",path,{...params,"polly-blob":total>128*1024**2?"verify":"stage"},{"content-type":"application/xml"},Buffer.from(xml));
    if(r.status===202)return ctx.json({verifying:true},202);
    const response=await r.text(),ticket=tag(response,"Ticket"),sha256=tag(response,"Digest"),bytes=Number(tag(response,"Size"));
    if(!/^[a-f0-9]{96}$/.test(ticket)||!/^[a-f0-9]{64}$/.test(sha256)||bytes!==total)throw Error("BLOB 回执无效");
    return ctx.json({ticket,sha256,bytes},200);
  }
  const headers=etag?{"if-match":etag}:{"if-none-match":"*"};
  const r=await signed(target,"POST",path,params,{...headers,"content-type":"application/xml"},Buffer.from(xml));
  return ctx.json({commit:r.headers.get("x-polly-commit"),etag:r.headers.get("etag")},200);
}

// Called only after the SQL session has checked branch and snapshot access
// and released its transaction. The browser never supplies a bucket or URL.
export async function fileResponse(ctx,target,branch,head,cid,body,history){
  const {op,key="",cursor="",etag=""}=body;
  const fail=(error,status=400)=>ctx.json({error},status);
  if(!validPath(key,op==="list"))return fail("文件路径无效");
  try{
    if(["begin","parts","signPart","complete","abort"].includes(op))
      return await multipart(ctx,target,branch,head,body,fail);
    if(op==="download"){
      const info=(await listObjects(target,cid,key,"",true)).files[0];
      if(!info||info.key!==key)return fail("此版本没有文件",404);
      const type=body.preview?(await signed(target,"HEAD","/commits/"+cid+"/"+key.split("/").map(encode).join("/"))).headers.get("content-type"):"";
      return ctx.json({...downloadLinks(target,cid,{file:Buffer.from(key).toString("hex")}),type,bytes:info.size,etag:info.etag},200);
    }
    if(op==="range"){
      const {start,end}=body;
      if(!Number.isSafeInteger(start)||!Number.isSafeInteger(end)||start<0||end<start||end-start>=1048576||end>=maxBytes)
        return fail("读取范围无效");
      const path="/commits/"+cid+"/"+key.split("/").map(encode).join("/");
      const r=await signed(target,"GET",path,{},{range:"bytes="+start+"-"+end});
      const bytes=Buffer.from(await r.arrayBuffer());
      if(r.status!==206||bytes.length!==end-start+1)throw Error("不完整的文件范围");
      return ctx.json({data:bytes.toString("base64")},200);
    }
    if(op==="list"){
      if(typeof cursor!=="string"||cursor.length>8192)return fail("分页参数无效");
      return ctx.json({...await listObjects(target,cid,key,cursor),head,cid},200);
    }
    if(op==="read")return ctx.json(await getObject(target,cid,key),200);
    if(op==="history"){
      const start=body.start??0;
      if(!Number.isInteger(start)||start<0||start>100)return fail("历史分页无效");
      const versions=[];
      const slice=history.slice(start,start+9);
      for(const c of slice){
        const file=(await listObjects(target,c.COMMIT_CID,key,"",true)).files[0];
        versions.push({cid:c.COMMIT_CID,message:c.MESSAGE,file:file||null});
      }
      const more=versions.length>8;
      const changes=versions.slice(0,8).filter((v,i)=>{
        const prior=versions[i+1];
        return v.file?.etag!==prior?.file?.etag||v.file?.modified!==prior?.file?.modified;
      });
      return ctx.json({changes,more},200);
    }
    if(op!=="delete")return fail("无效文件操作");
    if(body.head!==head)return fail("分支已变化，请刷新文件列表",409);
    if(!isTag(etag))return fail("需要有效的文件版本");
    const result=await writeObject(target,branch,key,null,null,etag);
    return ctx.json(result,200);
  }catch(e){
    if(e.status===404&&["parts","signPart","complete","abort"].includes(op))return fail("上传会话已结束或过期，请刷新文件列表",410);
    if(e.status===400)return fail("分片无效，请重新核对分片清单");
    if(e.status===404)return fail("该版本中没有这个文件",404);
    if(e.status===413)return fail("文件超过 1 MiB，请使用下载",413);
    if(e.status===409||e.status===412)return fail("文件已存在或已变化，请刷新后再操作",409);
    return fail("文件服务不可用，请检查 S3 监听和签名配置",502);
  }
}

export async function storageStatus(offset,history,database){
  const response=await signed(database,"GET","/_storage",{offset,history});
  return JSON.parse(await response.text());
}

export async function storageAction(action,database){
  await signed(database,"POST","/_storage",{action},{},Buffer.from(""));
}
