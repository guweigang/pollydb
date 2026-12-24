import {reviewMembers} from "./review-policy.mjs";
import {saveNamespace,namespaceChoices} from "./namespaces.mjs";
import {commitSchema} from "./schema-history.mjs";
import {instancePage,matrix,instanceJob} from "./instance.mjs";
import {valid} from "./database-requests.mjs";
import {writeAccount} from "./management.mjs";
import {identifier} from "./repository.mjs";
import {reviewStore} from "./reviews.mjs";
import {ddl} from "./schema.mjs";
import {createBranch,previewMerge,merge} from "./repository.mjs";
import {publishingPage} from "./publishing-page.mjs";
import {withSession,requestInbox} from "./session.mjs";
import {enrollment} from "./publication.mjs";
import {communityPage} from "./community.mjs";
import {manageUsers} from "./users.mjs";
import {storageAction,storageStatus} from "./objects.mjs";
import {workspace} from "./workspace.mjs";
import {tables} from "./catalog.mjs";

const consoleApp={
  id:"studio",prefix:"/admin",pages:["/","/community","/instance"],allowed:role=>role==="admin",
  operations:{
    "GET /api/preview":preview,
    "POST /api/branch":newBranch,
    "POST /api/schema":changeSchema,
    "POST /api/merge":mergeBranches,
    "POST /api/approve":mergeReview
  },
  canReview:branch=>branch==="main",
  canRead:()=>true,
  canWrite:branch=>!branch.startsWith("studio_fork_")&&!branch.startsWith("hub_pr_")
};

export function studio(ctx){
  return withSession(ctx,consoleApp,session=>adminRoutes(ctx,session));
}

async function adminRoutes(ctx,session){
  const {path,get,post,systemAdmin,user}=session;
  if(path==="/api/groups"&&post){
    if(!systemAdmin)return ctx.json({error:"Access denied"},403);
    if(ctx.bodyText("").length>4096)return ctx.json({error:"Invalid request"},413);
    const r=await saveNamespace(ctx.runtime.db,session,ctx.jsonBody(null),true);
    return ctx.json(r,r.status||201);
  }
  if(path==="/api/instance")return instanceJob(ctx,session);
  if(path==="/instance"||path==="/api/matrix"){
    if(!systemAdmin||!get)return ctx.json({error:"Access denied"},403);
    if(path==="/instance")return ctx.html(communityPage(instancePage,"PollyDB Studio","/admin"),200);
    try{return ctx.json(await matrix(ctx.runtime.db,session),200)}
    catch{return ctx.json({error:"Catalog unavailable"},503)}
  }
  if(path==="/api/storage"&&!systemAdmin)return ctx.json({error:"Storage unavailable"},403);
  if(post&&path==="/api/databases"){
    if(!systemAdmin)return ctx.json({error:"Access denied"},403);
    const name=ctx.jsonBody(null)?.name;
    if(!valid(name))return ctx.json({error:"Invalid database name"},422);
    try{
      await writeAccount("CREATE DATABASE "+identifier(name)+" ENGINE pollytree");
      return ctx.json({name},201);
    }catch{return ctx.json({error:"Could not create database"},409)}
  }
  if(path==="/api/database-requests"){
    if(!systemAdmin)return ctx.json({error:"Access denied"},403);
    return requestInbox(ctx,session,true);
  }
  if(path==="/community"||path==="/api/community"){
    if(!systemAdmin)return ctx.json({error:"Access denied"},403);
    if(path==="/community"&&get)return ctx.html(communityPage(publishingPage,"PollyDB Studio","/admin"),200);
    if(path!=="/api/community"||(!get&&!post)||ctx.bodyText("").length>65536)return ctx.json({error:"Invalid request"},400);
    try{
      const input=get?{op:"list"}:ctx.jsonBody(null);
      const result=await enrollment(session.db,input,user,tables);
      if(get){result.data.primary=session.db.primary;result.data.namespaces=await namespaceChoices(ctx.runtime.db)}
      return ctx.json(result.data,result.status);
    }catch{return ctx.json({error:"Settings unavailable"},503)}
  }
  if(path==="/api/users"){
    if(!systemAdmin)return ctx.json({error:"当前账号无权执行此操作"},403);
    if(!get&&!post)return ctx.json({error:"Method not allowed"},405);
    if(post&&ctx.bodyText("").length>8192)return ctx.json({error:"请求过大"},413);
    const input=post?ctx.jsonBody(null):null;
    if(post&&(!input||typeof input!=="object"))return ctx.json({error:"无效的用户操作"},400);
    try{
      const result=await manageUsers(session.db,user,input);
      return ctx.json(result,result.status||200);
    }catch{return ctx.json({error:"用户操作失败，请刷新核对账号和权限"},503)}
  }
  if(get&&path==="/api/storage"){
    const offset=ctx.queryParam("offset","0"),history=ctx.queryParam("history","0");
    if(![offset,history].every(v=>/^[0-9]{1,9}$/.test(v)))return ctx.json({error:"Invalid offset"},400);
    try{return ctx.json(await storageStatus(offset,history,session.db.name),200)}
    catch(e){return ctx.json({error:"Storage unavailable"},e.status===403?403:503)}
  }
  const bad=error=>ctx.json({error},400);
  if(post&&path==="/api/storage"){
    if(ctx.bodyText("").length>256)return bad("Invalid request");
    const command=ctx.jsonBody(null);
    if(!command||!["start","pause","resume","clear-cache","gc"].includes(command.action))return bad("Invalid action");
    if(["clear-cache","gc"].includes(command.action)&&command.confirm!==command.action)return bad("Confirmation required");
    try{
      await storageAction(command.action,session.db.name);
      return ctx.json({ok:true},200);
    }catch(e){return ctx.json({error:"Storage action failed"},[400,403,409].includes(e.status)?e.status:503)}
  }
  return workspace(ctx,session,consoleApp);
}

async function preview({query,branch,ctx}){
  return ctx.json(await previewMerge(query,branch,ctx.queryParam("source","")),200);
}

async function newBranch({ctx,query,branch,body,head,denied}){
  if(/^(studio_fork_|hub_pr_)/.test(String(body?.name)))return denied();
  if(!body || body.branch!==branch || body.head!==head) return ctx.json({error:"分支已更新，请刷新后重试"},409);
  await createBranch(query,body.name,branch);
  return ctx.json({ok:true},200);
}

export async function changeSchema({ctx,query,branch,body,head,bad,session}){
  if(!body || body.branch!==branch || body.head!==head)return ctx.json({error:"版本已更新，请刷新"},409);
  const sql=ddl(body.spec);
  if(body.preview!==sql || body.databaseWide!==true)return bad("请确认全库结构变更");
  if(["createIndex","dropIndex"].includes(body.spec.action)){
    const spec=body.spec;
    const table=(await tables(query)).find(t=>t.schema===spec.schema && t.name===spec.name);
    if(!table)return bad("目标表不存在");
    if(spec.action==="dropIndex" && !table.indexes.some(i=>i.name===spec.index && !i.primary && !i.unique))
      return bad("只能删除此表上的普通索引");
    if(spec.action==="createIndex" && !spec.fields.every(k=>table.columns.some(c=>c.name===k)))
      return bad("索引字段不存在");
  }
  if(body.spec.action.startsWith("drop") && body.confirm!==(body.spec.action==="dropIndex"?body.spec.index:body.spec.column||body.spec.name||body.spec.schema))
    return bad("删除前需输入完整名称");
  await commitSchema(query,session.db.oid,head,body.spec,sql);
  return ctx.json({ok:true},200);
}

async function mergeBranches({ctx,query,branch,branches,body,head,denied}){
  if(!body || body.branch!==branch || head!==body.head)
    return ctx.json({error:"目标分支已变化，请刷新后重试"},409);
  if(branch==="main")return denied();
  if(!branches.some(b=>b.BRANCH_NAME===body.source && b.HEAD_COMMIT===body.sourceHead))
    return ctx.json({error:"来源分支已变化，请重新预览"},409);
  await merge(query,branch,body);
  return ctx.json({ok:true},200);
}

export async function mergeReview({ctx,query,branch,body,session,onCommit,denied}){
  if(branch!=="main"||session.role!=="admin")return denied();
  const {approveReview,recordMerge}=reviewStore(session.db.scope);
  const request=await approveReview(query,body,await reviewMembers(ctx.runtime.db,session.db));
  onCommit(()=>recordMerge(request,session.user,body.text));
  return ctx.json({ok:true},200);
}
