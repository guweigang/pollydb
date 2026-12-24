import {mentionNames,mentionRecipients,reviewMembers} from "./review-policy.mjs";
import {refreshReviews} from "./database-forks.mjs";
import {publication} from "./publication.mjs";
import fs from "node:fs";
import {activeIdentity,dataDirectory,validName,forkFor,roleFor,localAdmin} from "./access.mjs";
import {inBranch,metadata,previewMerge} from "./repository.mjs";
import {databases} from "./databases.mjs";
import {reviewStore,reviewSummary,reviewRows} from "./reviews.mjs";

const failure=(status,message)=>({status,data:{message}});
const ok=data=>({status:200,data});
const closed=r=>["withdrawn","rejected","outdated","merged"].includes(r.status);
function describe(r,plan=r.plan){
  return {id:r.id,title:r.title,body:r.comment,user:{login:r.user},state:closed(r)?"closed":"open",
    status:r.status,version:r.version,merged:r.status==="merged",created_at:new Date(r.at).toISOString(),
    head:{ref:r.branch,sha:r.head,...(r.sourceDatabase?{repo:{full_name:r.sourceDatabase.owner+"/"+r.sourceDatabase.database},source_ref:"main"}:{})},base:{ref:"main",sha:plan?.TARGET_COMMIT},
    merge_base:plan?.BASE_COMMIT,conflicts:Number(plan?.CONFLICT_COUNT||0)};
}

// Only pollyd can issue tickets in the private, database-specific state directory.
// Rename before reading so concurrent workers cannot use the same ticket twice.
function consume(key){
  if(!/^[a-f0-9]{64}$/.test(key))return null;
  const path=dataDirectory("pr-tickets")+"/"+key+".json";
  try{fs.renameSync(path,path+".used")}catch{return null}
  try{
    const t=JSON.parse(fs.readFileSync(path+".used","utf8"));
    if(validName(t.database)&&validName(t.user)&&t.expires*1000>Date.now())return t;
  }finally{fs.rmSync(path+".used",{force:true})}
  return null;
}

export async function pullRequest(pool,key,catalog){
  let unlock,merged;
  try{
    const ticket=consume(key);
    if(!ticket||await activeIdentity(pool,ticket.user)!==ticket.identity)return failure(403,"Invalid Studio identity");
    const {action,user,identity,id}=ticket;
    const db=(await databases(pool)).find(d=>d.name===ticket.database&&d.oid===ticket.oid);
    if(!db)return failure(403,"Database mismatch");
    const {reviewAction,lockReviews,openReviews,submitReview,reviewPlan,approveReview,recordMerge}=reviewStore(db.scope);
    const role=localAdmin(user)?"admin":roleFor((await pool.query("SELECT * FROM POLLY_GRANTS('"+db.name+"')")).rows,user);
    if(!["reader","writer","admin"].includes(role)||(action==="pr_merge"&&role!=="admin"))
      return failure(403,"Access denied");
    const owner=role==="admin"?null:identity;
    const params=new URLSearchParams(ticket.query);
    let body={};
    const writing=action==="pr_write_reviews"||action==="pr_write_comments";
    if(writing||action==="pr_create"||action==="pr_merge"){
      try{body=JSON.parse(ticket.body)}catch{return failure(400,"Invalid JSON")}
      if(!body||typeof body!=="object"||Array.isArray(body))return failure(400,"Invalid JSON");
      unlock=lockReviews();
    }
    await refreshReviews(pool,db,!!unlock);
    const result=await inBranch(db,"main",async(query,head,branches)=>{
      const [current]=metadata((await query("SELECT current_database() AS db_name")).rows);
      if(current.DB_NAME!==ticket.database)return failure(403,"Database mismatch");
      const requests=openReviews(branches,owner,true,true);
      if(action==="pr_list"){
        const state=params.get("state")??"open";
        if(!["open","closed","all"].includes(state))return failure(422,"Invalid state");
        return ok(requests.filter(r=>state==="all"||closed(r)===(state==="closed")).map(r=>describe(r)));
      }
      if((action==="pr_create"||(action==="pr_write_reviews"&&["resubmit","reopen"].includes(body.event)))&&
          !(await publication(query)).allowPR)return failure(403,"New pull requests disabled");
      if(action==="pr_create"){
        const source=forkFor(identity);
        if((body.head!==undefined&&body.head!==source)||(body.base!==undefined&&body.base!=="main"))
          return failure(403,"Use your own Studio fork and main");
        if(!branches.some(b=>b.BRANCH_NAME===source))return failure(422,"Create your fork in Studio first");
        const plan=await previewMerge(query,"main",source);
        const sha=plan.SOURCE_COMMIT;
        if((body.sha!==undefined&&body.sha!==sha)||head!==plan.TARGET_COMMIT)return failure(409,"Branch changed");
        if(sha===plan.BASE_COMMIT||sha===head)return failure(422,"No new commits");
        const existing=requests.find(r=>r.branch===source&&r.head===sha);
        if(existing)return failure(409,"Pull request already exists: "+existing.id);
        const mentions=await mentionRecipients(pool,mentionNames(body.title,body.body));
        const r=submitReview(user,identity,source,sha,{title:body.title,comment:body.body,head:sha},plan,null,null,mentions);
        return {status:201,data:describe(r)};
      }
      const matches=requests.filter(r=>r.id.startsWith(id));
      if(matches.length!==1)return failure(matches.length?409:404,matches.length?"Ambiguous ID":"Pull request not found");
      const members=await reviewMembers(pool,db);
      const {request:r,plan,approvalProgress}=await reviewPlan(query,matches[0].id,owner,branches,true,members);
      const pr=describe(r,plan);
      if(action==="pr_show")return ok({...pr,threads:r.threads,events:r.events,
        conflict_rows:plan.conflicts,approval:r.status==="approved"?r.approval:null,approval_progress:approvalProgress,reviewers:r.reviewers||[]});
      if(action==="pr_read_reviews")return ok(r.events);
      if(action==="pr_read_comments")return ok(r.threads);
      if(writing){
        const comment=action==="pr_write_comments";
        if(!comment&&body.event==="close")body.event=r.identity===identity?"withdraw":"reject";
        const allowed=comment?["comment","reply","resolve","reopen"]:
          ["approve","request-changes","reject","withdraw","resubmit","reopen","assign-reviewers"];
        if(!allowed.includes(body.event))return failure(422,"Invalid event");
        const author=!comment&&["withdraw","resubmit","reopen"].includes(body.event);
        const assigned=!!r.reviewers?.some(person=>person.id===identity);
        if((author&&r.identity!==identity)||(!author&&!comment&&role!=="admin"&&
          !(assigned&&["approve","request-changes"].includes(body.event))&&!(r.identity===identity&&body.event==="assign-reviewers")))
          return failure(403,"Access denied");
        if(body.sha!==r.head||body.base_sha!==plan.TARGET_COMMIT||body.version!==r.version)
          return failure(409,"Stale review or branch");
        if(!comment&&body.event==="reopen"){
          if(!["withdrawn","rejected"].includes(r.status))return failure(409,"Request cannot be reopened");
          if(r.sourceDatabase&&requests.some(x=>!closed(x)&&x.sourceDatabase?.oid===r.sourceDatabase.oid))
            return failure(409,"Pull request already exists");
          const fresh=await previewMerge(query,"main",r.branch);
          if(fresh.SOURCE_COMMIT!==r.head||fresh.TARGET_COMMIT!==body.base_sha||
             fresh.SOURCE_COMMIT===fresh.BASE_COMMIT||fresh.SOURCE_COMMIT===fresh.TARGET_COMMIT)
            return failure(409,"Branch changed or already merged");
          return ok(describe(submitReview(user,identity,r.branch,r.head,
            {head:r.head,title:r.title,comment:r.comment,version:r.version},fresh,r.sourceDatabase,r.id)));
        }
        if(closed(r))return failure(409,"Request is closed");
        const event=({approve:"approved","request-changes":"changes",reject:"rejected",withdraw:"withdrawn","assign-reviewers":"reviewers"})[body.event]||body.event;
        const input={action:event,id:r.id,version:r.version,head:body.base_sha,sourceHead:body.sha,
          text:body.body,thread:body.thread,choices:body.choices,reviewers:body.reviewers};
        if(event==="comment"){
          const table=(await catalog(query)).find(t=>t.schema+"."+t.name===body.table);
          if(!table)return failure(422,"Unknown table");
          Object.assign(input,{table:table.sqlName,key:body.key,side:body.side??"source",
            page:(body.page??1)-1,field:body.field??""});
        }
        const mentions=await mentionRecipients(pool,mentionNames(body.body));
        const updated=await reviewAction(query,input,{user,identity,guest:role!=="admin",admin:role==="admin",members,mentions},()=>catalog(query));
        return ok({...describe(updated),event:updated.events.at(-1)});
      }
      if(action==="pr_merge"){
        if(r.status!=="approved")return failure(409,"Current revision does not meet the approval rules");
        if(body.sha!==r.head||body.base_sha!==head||body.version!==r.version)return failure(409,"Stale approval or branch");
        merged=await approveReview(query,{id:r.id,head,sourceHead:r.head,version:r.version},members);
        return ok({...pr,state:"closed",merged:true,status:"merged",version:r.version+1});
      }
      if(action!=="pr_diff")return failure(404,"Unknown operation");
      const tables=await catalog(query);
      const table=params.get("table");
      if(!table){
        const summary=await reviewSummary(query,tables,plan);
        return ok({pull:pr,tables:summary.filter(t=>t.unavailable||t.source.total||t.target.total)});
      }
      const selected=tables.find(t=>t.schema+"."+t.name===table);
      const page=Number(params.get("page")??"1"),side=params.get("side")??"source";
      if(!selected||!Number.isSafeInteger(page)||page<1||page>50000000||!["source","target"].includes(side))
        return failure(422,"Invalid table, page or side");
      return ok({pull:pr,table,side,page,...await reviewRows(query,selected,plan,side,page-1)});
    });
    if(merged)recordMerge(merged,user,"");
    return result;
  }catch(e){
    if(/^(申请|分支已|来源分支|请逐行|请先|请填写|找不到合并申请|变更行|请检查行|找不到评论|评论最多|审批规则|冲突选择|Reviewer|无权指定)/.test(e.message))return failure(409,e.message);
    return failure(503,"Studio request failed. Refresh before retrying.");
  }finally{unlock?.()}
}
