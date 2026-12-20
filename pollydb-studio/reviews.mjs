import fs from "node:fs";
import {dataDirectory as directory,fetchRecord,saveRecord,hash,forkFor} from "./access.mjs";
import {previewMerge,merge,metadata,diff} from "./repository.mjs";

export function reviewStore(scope=""){
  const dataDirectory=kind=>directory(scope?kind+"-"+scope:kind);
// Serialize read-modify-write operations across vhttpd workers, including the
// interval between database publication and the final review journal entry.
function lockReviews(){
  const lock=dataDirectory("reviews")+"/.writing";
  try{fs.mkdirSync(lock,{mode:0o700})}
  catch(error){
    if(!fs.existsSync(lock))throw error;
    if(Date.now()-fs.statSync(lock).mtimeMs<120000)throw Error("申请正在更新，请稍后重试");
    fs.rmSync(lock,{recursive:true,force:true});fs.mkdirSync(lock,{mode:0o700});
  }
  return ()=>fs.rmSync(lock,{recursive:true,force:true});
}

const closed=r=>["merged","rejected","withdrawn","outdated"].includes(r.status);
const persist=r=>saveRecord(dataDirectory("reviews"),r.id,r);
function event(r,user,action,text="",extra={}){
  r.version++;
  r.events.push({user,action,text,at:Date.now(),...extra});
}
function read(id,identity=null){
  const r=fetchRecord(dataDirectory("reviews"),id);
  if(!r||r.branch!==forkFor(r.identity)||(identity!==null&&identity!==r.identity))throw Error("找不到合并申请");
  r.version??=1;
  r.events??=[{user:r.user,at:r.at,action:"pending"}];
  r.threads??=[];
  r.status??=fetchRecord(dataDirectory("merged"),id)?"merged":"pending";
  return r;
}
function snapshot(plan){
  return {SOURCE_COMMIT:plan.SOURCE_COMMIT,TARGET_COMMIT:plan.TARGET_COMMIT,BASE_COMMIT:plan.BASE_COMMIT,
    source:plan.source,target:"main",CONFLICT_COUNT:plan.CONFLICT_COUNT,conflicts:plan.conflicts};
}
function submitReview(user,identity,branch,head,body,plan){
  if(branch!==forkFor(identity)||body?.head!==head)throw Error("请刷新自己的分支后提交");
  const title=typeof body.title==="string"?body.title.trim():"";
  if(!title||title.length>120)throw Error("请填写 1–120 字的合并申请标题");
  const comment=body.comment??"";
  if(typeof comment!=="string"||comment.length>4000)throw Error("申请说明最多 4000 字");
  const id=hash(branch+":"+head);
  const previous=fetchRecord(dataDirectory("reviews"),id)?read(id,identity):null;
  if(previous){
    if(!["rejected","withdrawn"].includes(previous.status))return previous;
    if(body.version!==previous.version)throw Error("申请已更新，请刷新");
  }
  const request={id,title,comment:comment.trim(),user,identity,branch,head,at:Date.now(),
    status:"pending",version:previous?.version||0,events:previous?.events||[],threads:previous?.threads||[],
    plan:plan?snapshot(plan):null};
  event(request,user,previous?"resubmit":"pending",comment.trim(),{title});
  persist(request);
  return request;
}

function openReviews(branches,identity,history=false){
  const refs=new Map(branches.map(b=>[b.BRANCH_NAME,b.HEAD_COMMIT]));
  return fs.readdirSync(dataDirectory("reviews")).filter(name=>/^[a-f0-9]{64}\.json$/.test(name))
    .map(name=>read(name.slice(0,-5)))
    .filter(r=>!identity||r.identity===identity)
    .map(r=>{
      if(!closed(r)&&refs.get(r.branch)!==r.head)r.status="outdated";
      if(r.status==="approved"&&refs.get("main")!==r.approval?.target)r.status="pending";
      return r;
    })
    .filter(r=>history||!closed(r))
    .sort((a,b)=>Number(closed(a))-Number(closed(b))||b.at-a.at);
}

async function reviewPlan(query,id,identity=null,branches=null){
  const request=read(id,identity);
  if(branches&&!closed(request)&&!branches.some(b=>b.BRANCH_NAME===request.branch&&b.HEAD_COMMIT===request.head))
    request.status="outdated";
  if(closed(request)&&request.plan)return {request,plan:request.plan,merged:request.status==="merged",archived:true};
  const plan=await previewMerge(query,"main",request.branch);
  if(plan.SOURCE_COMMIT!==request.head)throw Error("来源分支已变化，请提交新的合并申请");
  const merged=plan.SOURCE_COMMIT===plan.BASE_COMMIT||plan.SOURCE_COMMIT===plan.TARGET_COMMIT;
  if(merged)request.status="merged";
  if(request.status==="approved"&&request.approval?.target!==plan.TARGET_COMMIT){
    request.status="pending";request.approval=null;
  }
  return {request,plan,merged,archived:closed(request)};
}

function validate(r,plan,body){
  if(closed(r)||body.version!==r.version||body.head!==plan.TARGET_COMMIT||body.sourceHead!==plan.SOURCE_COMMIT)
    throw Error("申请或分支已变化，请刷新");
}
function decisions(plan,choices){
  const entries=plan.conflicts||[];
  if(entries.length!==Number(plan.CONFLICT_COUNT)||Object.keys(choices||{}).length!==entries.length)
    throw Error("请逐行解决全部冲突");
  const result={};
  for(const c of entries){
    const k=c.ROW_KEY_HEX;
    if(!/^[a-f0-9]+$/.test(k)||!["SOURCE","TARGET"].includes(choices?.[k])||result[k])
      throw Error("请逐行解决全部冲突");
    result[k]=choices[k];
  }
  return result;
}

async function reviewAction(query,body,{user,identity,guest},catalog){
  const {request:r,plan}=await reviewPlan(query,body.id,guest?identity:null);
  validate(r,plan,body);
  const {action}=body;
  const text=typeof body.text==="string"?body.text.trim():"";
  if(text.length>2000)throw Error("评论最多 2000 字");
  const at=Date.now();
  let extra={};
  if(action==="comment"){
    const {table,side,page,key,field}=body;
    const t=(await catalog()).find(x=>x.sqlName===table);
    if(!t||!text||!["source","target"].includes(side)||!Number.isSafeInteger(page)||page<0||page>50000000)
      throw Error("请检查行和评论");
    const rows=await reviewRows(query,t,plan,side,page);
    const row=rows.changes.find(x=>x.key===key);
    if(!row||typeof field!=="string"||(field&&!row.fields?.includes(field)))throw Error("变更行已失效");
    const id=hash(r.id+":"+r.version);
    r.threads.push({id,table,side,key,field,page,commit:side==="source"?r.head:plan.TARGET_COMMIT,
      resolved:false,messages:[{text,user,at}]});
    extra={thread:id};
  }else if(["reply","resolve","reopen"].includes(action)){
    const thread=r.threads.find(x=>x.id===body.thread);
    if(!thread)throw Error("找不到评论");
    if(action==="reply"){
      if(!text)throw Error("请填写评论");
      thread.messages.push({text,user,at});
    }else thread.resolved=action==="resolve";
    extra={thread:thread.id};
  }else{
    const valid=guest?["withdrawn","resubmit"]:["changes","rejected","approved"];
    if(!valid.includes(action))throw Error("当前账号无权执行此操作");
    if(action==="resubmit"&&r.status!=="changes")throw Error("申请已更新，请刷新");
    if(action==="approved"&&r.status!=="pending")throw Error("请先重新提交申请");
    if(action==="changes"&&r.status==="changes")throw Error("申请已更新，请刷新");
    if(["changes","rejected"].includes(action)&&!text)throw Error("请填写审核意见");
    r.approval=null;
    if(action==="approved"){
      r.approval={target:plan.TARGET_COMMIT,source:r.head,choices:decisions(plan,body.choices),user,at};
      extra={approval:r.approval};
    }
    r.status=action==="resubmit"?"pending":action;
  }
  r.plan=snapshot(plan);
  event(r,user,action,extra.thread?"":text,extra);
  persist(r);
  return r;
}

async function approveReview(query,body){
  const {request,plan}=await reviewPlan(query,body?.id);
  validate(request,plan,body);
  if(request.status!=="approved"||request.approval?.source!==request.head||request.approval.target!==plan.TARGET_COMMIT)
    throw Error("请先批准当前版本");
  const choices=decisions(plan,request.approval.choices);
  await merge(query,"main",{source:request.branch,sourceHead:request.head,head:body.head,choices});
  return request;
}

function recordMerge(request,user,text){
  request.status="merged";
  event(request,user,"merged",typeof text==="string"?text.slice(0,2000):"");
  persist(request);
}

  return {lockReviews,submitReview,openReviews,reviewPlan,reviewAction,approveReview,recordMerge};
}
export const {lockReviews,submitReview,openReviews,reviewPlan,reviewAction,approveReview,recordMerge}=reviewStore();

// Only use catalog names and server-resolved commits. The history function
// expects schema.table as text, not a pair of quoted SQL identifiers.
function nativeDiff(table,from,to){
  if(![from,to].every(id=>/^[a-f0-9]{64}$/.test(id))||
    ![table.schema,table.name].every(value=>/^[\p{L}\p{N}_$-]+$/u.test(value)))
    throw Error("无法读取该表的版本");
  return "POLLY_DIFF('"+table.schema+"."+table.name+"','"+from+"','"+to+"')";
}

export async function reviewSummary(query,tables,plan){
  const base=plan.BASE_COMMIT;
  async function count(table,to){
    const counts={INSERT:0,UPDATE:0,DELETE:0,total:0};
    if(base===to)return counts;
    const sql="SELECT operation, count(*) AS n FROM "+nativeDiff(table,base,to)+" GROUP BY operation";
    for(const row of metadata((await query(sql)).rows)){
      counts[row.OPERATION]=Number(row.N);
      counts.total+=Number(row.N);
    }
    return counts;
  }
  const summary=[];
  for(const t of tables){
    const item={table:t.sqlName,name:t.schema+"."+t.name};
    try{
      item.source=await count(t,plan.SOURCE_COMMIT);
      item.target=await count(t,plan.TARGET_COMMIT);
    }catch{item.unavailable=true}
    summary.push(item);
  }
  return summary;
}

export async function reviewRows(query,table,plan,side,page){
  const from=plan.BASE_COMMIT,to=side==="target"?plan.TARGET_COMMIT:plan.SOURCE_COMMIT;
  const offset=page*40;
  if(table.keys.length){
    try{
      const rows=await diff(query,table,from,to);
      return {changes:rows.slice(offset,offset+40),keys:table.keys,more:rows.length>offset+40};
    }catch(error){
      if(!error.message.includes("超过 2000 行"))throw error;
    }
  }
  const rows=metadata((await query("SELECT * FROM "+nativeDiff(table,from,to)+" LIMIT 41 OFFSET "+offset)).rows);
  return {keyOnly:true,more:rows.length>40,changes:rows.slice(0,40).map(row=>({
    key:row.ROW_KEY_HEX,action:({INSERT:"新增",UPDATE:"修改",DELETE:"删除"})[row.OPERATION]
  }))};
}
