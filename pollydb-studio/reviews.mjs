import {approvalsFor,reviewPolicy,reviewerNames} from "./review-policy.mjs";
import {signal} from "./live.mjs";
import fs from "node:fs";
import {dataDirectory as directory,fetchRecord,saveRecord,hash,forkFor} from "./access.mjs";
import {recordFiles} from "./access.mjs";
import {previewMerge,merge,metadata,diff} from "./repository.mjs";

export function crossRef(identity,source,head){
  return "hub_pr_"+hash([identity,source.oid,head].join(":"));
}
function sourceRef(identity,source,head){
  return source?crossRef(identity,source,head):forkFor(identity);
}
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
function persist(r){
  saveRecord(dataDirectory("reviews"),r.id,r);
  const token=r.id+":"+r.version;
  signal(scope,"reviews",token);
  signal(scope,"reviews-"+r.identity,token);
  if(!["comment","reply","resolve","reopen"].includes(r.events.at(-1)?.action))signal(scope,"pulls",token);
}
function event(r,user,action,text="",extra={}){
  r.version++;
  r.events.push({user,action,text,at:Date.now(),...extra});
}
function read(id,identity=null,assigned=false){
  const r=fetchRecord(dataDirectory("reviews"),id);
  if(!r||r.branch!==sourceRef(r.identity,r.sourceDatabase,r.head)||(identity!==null&&identity!==r.identity&&!(assigned&&r.reviewers?.some(person=>person.id===identity))))throw Error("找不到合并申请");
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
function submitReview(user,identity,branch,head,body,plan,sourceDatabase=null,reopenId=null,mentions=[]){
  if(branch!==sourceRef(identity,sourceDatabase,head)||body?.head!==head)throw Error("请刷新自己的分支后提交");
  const title=typeof body.title==="string"?body.title.trim():"";
  if(!title||title.length>120)throw Error("请填写 1–120 字的合并申请标题");
  const comment=body.comment??"";
  if(typeof comment!=="string"||comment.length>4000)throw Error("申请说明最多 4000 字");
  const id=reopenId||hash(branch+":"+head);
  if(reopenId&&read(id,identity).branch!==branch)throw Error("申请已更新，请刷新");
  const previous=fetchRecord(dataDirectory("reviews"),id)?read(id,identity):null;
  if(previous){
    if(!["rejected","withdrawn"].includes(previous.status))return previous;
    if(body.version!==previous.version)throw Error("申请已更新，请刷新");
  }
  const journal=openReviews([],null,true);
  const number=journal.find(r=>r.id===id)?.number??(journal.reduce((n,r)=>Math.max(n,r.number),0)+1);
  const request={id,number,...(sourceDatabase?{sourceDatabase}:{}),title,comment:comment.trim(),user,identity,branch,head,at:Date.now(),
    reviewers:previous?.reviewers||[],status:"pending",version:previous?.version||0,events:previous?.events||[],threads:previous?.threads||[],
    plan:plan?snapshot(plan):null};
  event(request,user,previous?"resubmit":"pending",comment.trim(),{title,mentions});
  persist(request);
  return request;
}

function openReviews(branches,identity,history=false,assigned=false){
  const refs=new Map(branches.map(b=>[b.BRANCH_NAME,b.HEAD_COMMIT]));
  const entries=recordFiles(dataDirectory("reviews")).filter(name=>/^[a-f0-9]{64}\.json$/.test(name))
    .map(name=>read(name.slice(0,-5)))
    .sort((a,b)=>(a.events[0]?.at??a.at)-(b.events[0]?.at??b.at)||a.id.localeCompare(b.id));
  // Number the complete repository journal before filtering by viewer.
  const used=new Set(entries.filter(r=>r.number).map(r=>r.number));
  let legacy=0;
  return entries.map(r=>{
    if(r.number)return r;
    do{legacy++}while(used.has(legacy));
    return {...r,number:legacy};
  })
    .filter(r=>!identity||r.identity===identity||assigned&&r.reviewers?.some(person=>person.id===identity))
    .map(r=>{
      if(!closed(r)&&refs.get(r.branch)!==r.head)r.status="outdated";
      if(r.status==="approved"&&refs.get("main")!==r.approval?.target)r.status="pending";
      return r;
    })
    .filter(r=>history||!closed(r))
    .sort((a,b)=>Number(closed(a))-Number(closed(b))||b.at-a.at);
}

async function reviewPlan(query,id,identity=null,branches=null,assigned=false,members=null){
  const request=read(id,identity,assigned);
  if(branches&&!closed(request)&&!branches.some(b=>b.BRANCH_NAME===request.branch&&b.HEAD_COMMIT===request.head))
    request.status="outdated";
  if(closed(request)&&request.plan)return {request,plan:request.plan,merged:request.status==="merged",archived:true};
  const plan=await previewMerge(query,"main",request.branch);
  if(plan.SOURCE_COMMIT!==request.head)throw Error("来源分支已变化，请提交新的合并申请");
  const merged=plan.SOURCE_COMMIT===plan.BASE_COMMIT||plan.SOURCE_COMMIT===plan.TARGET_COMMIT;
  if(merged)request.status="merged";
  const policy=reviewPolicy(scope);
  const approvals=approvalsFor(request,plan,policy,members);
  if(["pending","approved"].includes(request.status)){
    request.status=approvals.ready?"approved":"pending";
    request.approval=approvals.approvals[0]||null;
  }
  return {request,plan,merged,archived:closed(request),approvalProgress:progress(approvals,policy)};
}

function approvalProgress(request,plan,members=null){
  const policy=reviewPolicy(scope);
  return progress(approvalsFor(request,plan,policy,members),policy);
}
function progress(result,policy){
  const {count,minimum,needReviewer,missingAssigned,unresolved,ready}=result;
  return {count,minimum,needReviewer,missingAssigned:missingAssigned.map(person=>person.user),unresolved,ready,preventSelf:policy.preventSelf};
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

async function reviewAction(query,body,{user,identity,guest,admin=!guest,members=null,mentions=[]},catalog){
  const member=members?.find(item=>item.id===identity);
  const {request:r,plan}=await reviewPlan(query,body.id,admin?null:identity,null,!!member,members);
  const author=r.identity===identity;
  const reviewer=!!member&&!!r.reviewers?.some(person=>person.id===identity);
  const policy=reviewPolicy(scope);
  validate(r,plan,body);
  const {action}=body;
  const text=typeof body.text==="string"?body.text.trim():"";
  if(text.length>2000)throw Error("评论最多 2000 字");
  const at=Date.now();
  let extra={};
  if(action==="reviewers"){
    if(!admin&&!author)throw Error("无权指定 Reviewer");
    const names=reviewerNames(body.reviewers);
    const selected=names.map(name=>members?.find(person=>person.user===name&&person.id!==r.identity));
    if(selected.some(person=>!person))throw Error("Reviewer 必须是有库权限的其他启用账号");
    const previous=new Set((r.reviewers||[]).map(person=>person.id));
    r.reviewers=selected.map(({id,user})=>({id,user,since:r.reviewers?.find(person=>person.id===id)?.since??at}));
    extra={reviewers:r.reviewers,recipients:r.reviewers.filter(person=>!previous.has(person.id)).map(person=>person.id)};
  }else if(action==="comment"){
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
    const allowed=(author&&["withdrawn","resubmit"].includes(action))||
      (admin&&["rejected","changes","approved"].includes(action))||
      (reviewer&&["changes","approved"].includes(action));
    if(!allowed)throw Error("当前账号无权执行此操作");
    if(action==="resubmit"&&r.status!=="changes")throw Error("申请已更新，请刷新");
    if(action==="approved"&&!["pending","approved"].includes(r.status))throw Error("请先重新提交申请");
    if(action==="changes"&&r.status==="changes")throw Error("申请已更新，请刷新");
    if(["changes","rejected"].includes(action)&&!text)throw Error("请填写审核意见");
    if(action==="approved"){
      if(policy.preventSelf&&author)throw Error("审批规则禁止作者批准自己的 PR");
      const choices=decisions(plan,body.choices);
      const prior=approvalsFor(r,plan,policy,members).approvals.filter(person=>(person.identity||person.user)!==(identity||user));
      const fingerprint=value=>JSON.stringify(Object.entries(value).sort(([a],[b])=>a.localeCompare(b)));
      if(prior.some(person=>fingerprint(person.choices)!==fingerprint(choices)))
        throw Error("冲突选择与已有审批不一致，请先要求修改");
      const approval={target:plan.TARGET_COMMIT,source:r.head,choices,user,identity,at};
      r.approvals=[...prior,approval];
      r.approval=approval;
      extra={approval};
    }else{
      r.approval=null;r.approvals=[];
      r.status=action==="resubmit"?"pending":action;
    }
  }
  if(["pending","approved"].includes(r.status)){
    const result=approvalsFor(r,plan,policy,members);
    r.status=result.ready?"approved":"pending";
    r.approval=result.approvals[0]||null;
  }
  r.plan=snapshot(plan);
  event(r,user,action,extra.thread?"":text,{...extra,mentions});
  persist(r);
  return r;
}

async function approveReview(query,body,members=null){
  const {request,plan,approvalProgress}=await reviewPlan(query,body?.id,null,null,false,members);
  validate(request,plan,body);
  if(request.status!=="approved"||request.approval?.source!==request.head||request.approval.target!==plan.TARGET_COMMIT)
    throw Error("请先批准当前版本"+(approvalProgress?" · "+approvalProgress.count+"/"+approvalProgress.minimum+"，并满足全部审批规则":""));
  const choices=decisions(plan,request.approval.choices);
  await merge(query,"main",{source:request.branch,sourceHead:request.head,head:body.head,choices});
  return request;
}

function recordMerge(request,user,text){
  request.status="merged";
  event(request,user,"merged",typeof text==="string"?text.slice(0,2000):"");
  persist(request);
}

function migrateLegacyReviews(branches,identity,oldBranch,source,ref,head,plan){
  for(const request of openReviews(branches,identity)){
    if(request.sourceDatabase||request.branch!==oldBranch||request.head!==head)continue;
    request.branch=ref;
    request.sourceDatabase=source;
    request.plan=snapshot(plan);
    request.approval=null;request.approvals=[];
    if(request.status==="approved")request.status="pending";
    event(request,request.user,"migration","",{previousBranch:oldBranch});
    persist(request);
  }
}

function activity(){
  return openReviews([],null,true);
}
function tracking(){
  return recordFiles(dataDirectory("reviews")).filter(f=>/^[a-f0-9]{64}\.json$/.test(f))
    .map(f=>read(f.slice(0,-5))).filter(r=>r.sourceDatabase&&!closed(r));
}
async function advance(query,r,branch,plan,catalog){
  const current=read(r.id);
  if(closed(current)||current.version!==r.version)throw Error("申请已更新，请刷新");
  const previous=r.plan,source=plan.SOURCE_COMMIT,target=plan.TARGET_COMMIT;
  if(r.head===source&&previous?.TARGET_COMMIT===target)return;
  const changes=new Map();
  for(const t of r.threads){
    const next=t.side==="source"?source:target;
    if(t.outdated||t.commit===next&&previous?.BASE_COMMIT===plan.BASE_COMMIT)continue;
    // Re-anchor only when both the old and new row images are identical.
    const key=t.table+":"+t.side;
    if(!changes.has(key)){
      let pair;
      try{
        const table=(await catalog()).find(x=>x.sqlName===t.table);
        pair=[await diff(query,table,previous.BASE_COMMIT,t.side==="source"?r.head:previous.TARGET_COMMIT),
          await diff(query,table,plan.BASE_COMMIT,next)];
      }catch{pair=[[],[]]}
      changes.set(key,pair);
    }
    const [before,after]=changes.get(key),i=after.findIndex(x=>x.key===t.key);
    const old=before.find(x=>x.key===t.key);
    if(i<0||!old||JSON.stringify(old)!==JSON.stringify(after[i]))t.outdated=true;
    else{t.originalCommit??=t.commit;t.commit=next;t.page=Math.floor(i/40)}
  }
  const from=r.head;
  event(r,"PollyHub",from===source?"base_updated":"synchronized","",
    {before:from,after:source,previousTarget:previous?.TARGET_COMMIT,target,previousBranch:r.branch});
  r.branch=branch;r.head=source;r.plan=snapshot(plan);r.approval=null;r.approvals=[];
  if(r.status==="approved"||from!==source)r.status="pending";
  if(source===plan.BASE_COMMIT||source===target)r.status="merged";
  persist(r);
}
  return {activity,approvalProgress,migrateLegacyReviews,tracking,advance,lockReviews,submitReview,openReviews,reviewPlan,reviewAction,approveReview,recordMerge};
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
