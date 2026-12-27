import {projectNavigation,projectNavigationCSS} from "./project-navigation.mjs";
import {mentionNames,mentionRecipients,reviewMembers} from "./review-policy.mjs";
import {schemaDiff,labelCommit} from "./schema-history.mjs";
import {consoleTables,tables} from "./catalog.mjs";
import {publication} from "./publication.mjs";
import {signal} from "./live.mjs";
import {refreshReviews,legacyMigration,legacyMigrationBusy} from "./database-forks.mjs";
import {forkFor} from "./access.mjs";
import {forkLabels} from "./dashboard.mjs";
import {consoleSelect} from "./console.mjs";
import {english} from "./locale.mjs";
import {downloadWorker} from "./transfers.mjs";
import {inspectBlob} from "./blobs.mjs";
import {uploadsJS} from "./uploads-vendor.mjs";
import {sqlJS} from "./sql-vendor.mjs";
import {filesJS} from "./files-vendor.mjs";
import {fileDiff,fileResponse} from "./objects.mjs";
import {nodePlan,queryNodes} from "./nodes.mjs";
import {accessible,textSearch} from "./experience.mjs";
import {historyForUI,previewMerge,revert,commitGraph,metadata,identifier,inBranch,changeRows,whereClause,readRows,diff} from "./repository.mjs";
import {page,guestPage,pageEnglish,guestEnglish} from "./page.mjs";
import {reviewStore,reviewRows,reviewSummary} from "./reviews.mjs";
import {queryGateway,queryTiming} from "./hub-state.mjs";

const reads=["catalog","history","diff","graph","rows","reviews","review","health"];
const writes=["sql","blob","files","nodes","rows","search","commit","revert","review-action"];

export async function workspace(ctx,session,app){
  const {user,identity,role,systemAdmin,path,get,post,en,prefix,pageRequest}=session;
  const {reviewAction,lockReviews,openReviews,reviewPlan,approvalProgress}=reviewStore(session.db.scope);
  const guest=app.id==="pollyhub";
  const independent=guest&&role==="admin";
  if(pageRequest){
    const project=session.project;
    const view=session.projectView;
    const discussion=["issues","reviews"].includes(view);
    const communityPanel=view==="overview"||discussion;
    const template=guest?(en?guestEnglish:guestPage):(en?pageEnglish:page);
    const layout=project?template.replace("/* project navigation styles */",projectNavigationCSS).replace(/<header>\s*<div class="headerControls">([\s\S]*?)<\/div>\s*<button[^>]+id="language"[^>]*>[^<]*<\/button>\s*<\/header>/,(_,toolbar)=>
      projectNavigation(ctx,project,session.projectView,session.projectViewer||user,false)
      +'<div class="row workspaceToolbar">'+toolbar.replace(/<img class="logo".*?<\/div>\n/s,"")+'</div><div id="projectOverview"'+(view==="overview"?"":" hidden")+'></div><div id="projectDiscussions"'+(discussion?"":" hidden")+'></div>'):template;
    const initial=communityPanel?layout.replace('class="row workspaceToolbar"','class="row workspaceToolbar" hidden')
      .replace("<aside>","<aside hidden>").replace("<main>","<main hidden>"):layout;
    return ctx.html(initial.replace('<html','<html data-project-view="'+(session.projectView||"")+'" '+(independent?'data-independent="yes" ':'')+'data-fork="'+(guest?forkFor(identity):'')+'" data-owner="'+identity+'" data-oid="'+session.db.oid+'" data-database="'+session.db.name+'"').replaceAll('src="/assets/', 'src="'+prefix+'/assets/'),200);
  }
  if(get && ["/assets/studio-files.js","/assets/studio-editors.js","/assets/studio-uploads.js"].includes(path)){
    ctx.header("content-type","application/javascript; charset=utf-8");
    if(path==="/assets/studio-uploads.js")return ctx.text(uploadsJS,200);
    return ctx.text(path==="/assets/studio-files.js"?filesJS:sqlJS,200);
  }
  if(get&&path==="/assets/transfer-worker.js"){
    ctx.header("content-type","application/javascript; charset=utf-8");
    const worker="("+downloadWorker.toString()+")()";
    return ctx.text(en?english(worker):worker,200);
  }
  const operation=app.operations[ctx.method+" "+path];
  const routes=get?reads:post?writes:[];
  if(!operation&&
      (!path.startsWith("/api/")||!routes.includes(path.slice(5))))
    return ctx.json({error:"Access denied"},403);
  const bad=error=>ctx.json({error},400);
  const files=post&&path==="/api/files";
  if(files&&ctx.bodyText("").length>131072)return ctx.json({error:"文件控制请求限 128 KiB"},413);
  if(post && path==="/api/commit" && ctx.bodyText("").length>3000000)return bad("单次提交过大，请分批提交");
  if(guest && post && !files && ctx.bodyText("").length>131072)return bad("每次请求限 128 KiB");
  const consoleRequest=post&&path==="/api/sql";
  if(consoleRequest&&ctx.bodyText("").length>100000)return ctx.json({error:"请输入 16000 字符以内的 SQL"},413);
  const body=post?ctx.jsonBody(null):null;
  if(files&&(!body||body.data!==undefined||!["delete","read","list","history","begin","parts","signPart","complete","abort","range","download"].includes(body.op)))return bad("文件操作无效");
  const writing=files&&["delete","begin","signPart","complete","abort"].includes(body.op);
  const branch=ctx.queryParam("branch","main"), own=forkFor(identity);
  const denied=()=>ctx.json({error:"当前账号无权执行此操作"},403);
  const adminBranch=independent&&!branch.startsWith("studio_fork_")&&!branch.startsWith("hub_pr_");
  if(!app.canRead(branch,own)&&!adminBranch)return denied();
  const writable=(app.canWrite(branch,own)||adminBranch)&&!(guest&&branch===own&&legacyMigration(session.db,identity));
  if(guest&&branch===own&&post&&(writing||["/api/commit","/api/revert"].includes(path))&&legacyMigrationBusy(session.db,identity))
    return ctx.json({error:"Fork migration in progress"},409);
  if(guest&&path==="/api/schema"&&(!independent||!adminBranch))return denied();
  if(!writable && post && (writing||["/api/commit","/api/revert","/api/schema","/api/merge"].includes(path)))
    return denied();
  if(post && ctx.queryParam("snapshot","") && (!files||writing) && !["/api/blob","/api/nodes","/api/rows","/api/search"].includes(path))
    return bad("历史快照只读");
  let unlock;
  try {
    if(post&&["/api/review-action","/api/reviews","/api/approve"].includes(path)){
      if(!body||typeof body!=="object"||ctx.bodyText("").length>3000000)return bad("申请参数无效");
      const reviewActionRoute=path==="/api/review-action"&&guest&&(branch==="main"||branch===own);
      const mergeRoute=path==="/api/approve"&&guest&&branch==="main"&&role==="admin";
      if(!reviewActionRoute&&!mergeRoute&&!app.canReview(branch,own,path==="/api/review-action"?body.action:null))return denied();
      unlock=lockReviews();
    }
    if(["/api/review","/api/reviews","/api/review-action","/api/approve","/api/dashboard"].includes(path))
      await refreshReviews(ctx.runtime.db,session.db,!!unlock);
    let fileTask,afterCommit;
    const rowsRequest=path==="/api/rows";
    const headOnly=rowsRequest||consoleRequest;
    const response=await inBranch(session.db,branch,async(query,head,branches)=>{
      const database=headOnly?session.db.name:metadata((await query("SELECT current_database() AS db_name")).rows)[0].DB_NAME;
      if(database!==session.db.name)throw Error("数据源与登录数据库不一致");
      if(operation)return operation({ctx,query,branch,branches,head,own,body,session,bad,denied,onCommit:fn=>{afterCommit=fn}});
      if(consoleRequest){
        if(typeof body?.sql!=="string"||body.sql.length>16000)return bad("请输入 16000 字符以内的 SQL");
        const trace=queryTiming(ctx),catalogStarted=Date.now();
        const sources=await consoleTables(query);
        trace?.add("console_catalog",catalogStarted);
        const sql=consoleSelect(body.sql,sources);
        if(!sql)return bad("仅允许查询当前分支的用户表，请使用单条只读 SELECT 和受支持的函数。");
        const start=Date.now();
        const result=await query("SELECT * FROM ("+sql+") AS studio_result LIMIT 201");
        trace?.add("console_select",start);
        return ctx.json({columns:result.columns,rows:result.rows.slice(0,200),truncated:result.rows.length>200,ms:Date.now()-start},200);
      }
      if(guest&&post&&path==="/api/review-action"&&body.action==="resubmit"&&!(await publication(query)).allowPR)return denied();
      if(path==="/api/reviews" && get){
        const member=role==="admin"||(await reviewMembers(ctx.runtime.db,session.db)).some(person=>person.id===identity);
        const requests=openReviews(branches,role==="admin"?null:identity,true,member).map(({id,number,title,user,head,status,at})=>({id,number,title,user,head,status,at}));
        return ctx.json({requests},200);
      }
      if(path==="/api/review-action"&&post){
        const members=await reviewMembers(ctx.runtime.db,session.db);
        const mentions=await mentionRecipients(ctx.runtime.db,mentionNames(body.text));
        const updated=await reviewAction(query,body,{user,identity,guest,admin:role==="admin",members,mentions},()=>tables(query));
        return ctx.json({request:updated,approvalProgress:approvalProgress(updated,updated.plan,members)},200);
      }
      if(path==="/api/review" && get){
        const id=ctx.queryParam("id",""),source=ctx.queryParam("source","");
        let result;
        if(guest){
          if((branch!==own&&!(branch==="main"&&id))||source)return denied();
          if(id){
            const members=await reviewMembers(ctx.runtime.db,session.db);
            result=await reviewPlan(query,id,role==="admin"?null:identity,branches,members.some(person=>person.id===identity),members);
          }
          else{
            const plan=await previewMerge(query,"main",own);
            const pending=openReviews(branches,identity,true).find(r=>r.head===plan.SOURCE_COMMIT);
            result=pending&&!["withdrawn","rejected"].includes(pending.status)?
              await reviewPlan(query,pending.id,identity,branches):{plan,previousVersion:pending?.version};
          }
        }else{
          if(branch!=="main")return bad("请切换到 main 审核");
          if(id)result=await reviewPlan(query,id,null,branches,false,await reviewMembers(ctx.runtime.db,session.db));
          else if(source!=="main"&&branches.some(b=>b.BRANCH_NAME===source))
            result={plan:await previewMerge(query,"main",source)};
          else return bad("请选择不同的分支");
        }
        const {plan}=result;
        const catalog=await tables(query);
        const name=ctx.queryParam("table","");
        if(name){
          if(plan.SOURCE_COMMIT!==ctx.queryParam("from","")||plan.TARGET_COMMIT!==ctx.queryParam("to",""))
            return ctx.json({error:"分支已变化，请重新预览"},409);
          const table=catalog.find(t=>t.sqlName===name);
          const page=Number(ctx.queryParam("page","0"));
          if(!table||!Number.isSafeInteger(page)||page<0||page>50000000)return bad("分页或排序参数无效");
          return ctx.json(await reviewRows(query,table,plan,ctx.queryParam("side","source"),page),200);
        }
        if(result.request){
          const author=result.request.identity===identity;
          result.viewer={canAssign:role==="admin"||author,canMerge:role==="admin"&&branch==="main",
            canApprove:(role==="admin"||result.request.reviewers?.some(person=>person.id===identity))&&
              !(author&&result.approvalProgress?.preventSelf),
            canReject:role==="admin",canResubmit:guest&&author&&(await publication(query)).allowPR,author};
        }
        result.merged=result.merged||plan.SOURCE_COMMIT===plan.BASE_COMMIT||plan.SOURCE_COMMIT===plan.TARGET_COMMIT;
        result.summary=await reviewSummary(query,catalog,plan);
        return ctx.json(result,200);
      }
      if(guest){
        branches=branches.filter(ref=>ref.BRANCH_NAME==="main"||ref.BRANCH_NAME===own||
          independent&&!ref.BRANCH_NAME.startsWith("hub_pr_")&&!ref.BRANCH_NAME.startsWith("studio_fork_"));
        if(path==="/api/diff"){
          const ids=[ctx.queryParam("from",""),ctx.queryParam("to","")];
          const visibleHeads=new Set(branches.map(ref=>ref.HEAD_COMMIT));
          if(!ids.every(id=>visibleHeads.has(id))&&!await accessible(query,branch,ids))return denied();
        }
        if(writing && (!writable||body.branch!==branch))return denied();
      }
      if(files){
        const id=ctx.queryParam("snapshot","")||head;
        if(id!==head&&(!/^[a-f0-9]{64}$/.test(id)||(guest&&!await accessible(query,branch,[id]))))
          return ctx.json({error:"不可访问该版本"},403);
        let log=[];
        if(body.op==="history"){
          log=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 100)")).rows);
          const start=log.findIndex(c=>c.COMMIT_CID===id);
          if(start<0)return bad("仅显示最近 100 次提交以内的历史");
          log=log.slice(start);
        }
        fileTask=()=>fileResponse(ctx,database,branch,head,id,body,log);
        return null;
      }
      if(get && path==="/api/graph"){
        const graph=await commitGraph(query,branches,head);
        return ctx.json({branches,head,...graph,nodes:graph.nodes.map(labelCommit)},200);
      }
      if(post&&path==="/api/revert"){
        if(!body || body.branch!==branch || head!==body.head)
          return ctx.json({error:"目标分支已变化，请刷新后重试"},409);
        await revert(query,branch,body);
        return ctx.json({ok:true},200);
      }
      if (get && path==="/api/history"){
        const commits=metadata((await query("SELECT * FROM POLLY_LOG('"+branch.replace(/'/g,"''")+"', 100)")).rows);
        const items=ctx.queryParam("parents","")==="1"?await historyForUI(query,commits):commits;
        return ctx.json({commits:items.map(labelCommit),branches,head},200);
      }
      if (get && path==="/api/diff"){
        const from=ctx.queryParam("from",""),to=ctx.queryParam("to","");
        if(!guest&&ctx.queryParam("scope","")==="summary"&&[from,to].includes("before")){
          const other=from==="before"?to:from;
          if(!/^[a-f0-9]{64}$/.test(other))return bad("请选择要对比的两个提交");
          const structure=await schemaDiff(query,session.db.oid,branch,from==="before"?"":from,to==="before"?"":to);
          return ctx.json({structure,summary:[],files:[],structureOnly:true},200);
        }
        if(![from,to].every(id=>/^[a-f0-9]{64}$/.test(id)))return bad("请选择要对比的两个提交");
        const catalog=await tables(query),plan={BASE_COMMIT:from,SOURCE_COMMIT:to,TARGET_COMMIT:from};
        if(ctx.queryParam("scope","")==="summary"){
          let structure=null;
          try{structure=await schemaDiff(query,session.db.oid,branch,from,to)}catch{ /* keep rows and files available */ }
          const summary=await reviewSummary(query,catalog,plan);
          // Release the SQL connection before listing immutable file metadata.
          fileTask=async()=>{
            let files=null;
            try{files=await fileDiff(database,from,to)}catch{ /* show incomplete coverage in the UI */ }
            return ctx.json({summary,files,structure},200);
          };
          return null;
        }
        const table=catalog.find(t=>t.sqlName===ctx.queryParam("table",""));
        if(ctx.queryParam("scope","")==="rows"){
          const page=Number(ctx.queryParam("page","0"));
          if(!table||!Number.isSafeInteger(page)||page<0||page>50000000)return bad("分页或排序参数无效");
          return ctx.json(await reviewRows(query,table,plan,"source",page),200);
        }
        return ctx.json({changes:await diff(query,table,from,to)},200);
      }
      if(post&&path==="/api/commit"){
        if(!body || body.branch!==branch || body.head!==head) return ctx.json({error:"分支已更新，请刷新后重试"},409);
        await changeRows(query,await tables(query),body,guest);
        return ctx.json({ok:true},200);
      }
      if (get && ["/api/health","/api/catalog"].includes(path)) {
        const info = {ok:true,project:"pollydb-studio",database};
        if (path === "/api/catalog") {
          const schemas=metadata((await query("SELECT nspname FROM pg_catalog.pg_namespace ORDER BY nspname")).rows)
            .map(r=>r.NSPNAME).filter(n=>!n.startsWith("pg_") && n!=="information_schema");
          const policy=await publication(query);
          info.forkLabels=await forkLabels(query,branches,database,user,identity,guest);
          info.allowFork=policy.allowFork;info.allowPR=policy.allowPR;
          const visibleBranches=guest?branches.filter(b=>!b.BRANCH_NAME.startsWith("studio_fork_")||b.BRANCH_NAME===branch):branches;
          Object.assign(info,{databases:session.databases,primary:session.db.primary,tables:await tables(query),schemas,branches:visibleBranches,head,branch,guest,writable,
            account:{user,role:systemAdmin?"sysadmin":role}});
        }
        return ctx.json(info,200);
      }
      if (((get || post) && path === "/api/rows") || (post && ["/api/blob","/api/search","/api/nodes"].includes(path))) {
        const schema=ctx.queryParam("schema","public"),name=ctx.queryParam("table","");
        const table = (await tables(query,false,rowsRequest?{schema,name}:null)).find(t=>t.schema===schema&&t.name===name);
        if (!table) return ctx.json({error:"找不到表"},404);
        const snapshot=ctx.queryParam("snapshot","");
        if(snapshot && (!/^[a-f0-9]{64}$/.test(snapshot) || (guest && !await accessible(query,branch,[snapshot]))))
          return ctx.json({error:"不可访问该版本"},403);
        const asOf=snapshot?" AS OF COMMIT '"+snapshot+"'":"";
        if(path==="/api/blob"){
          return ctx.json(await inspectBlob(query,table,branch,snapshot||head,body,database),200);
        }
        if(path==="/api/nodes"){
          if(!body || typeof body.compare!=="string")return bad("查询参数不完整");
          if(body.compare && (!/^[a-f0-9]{64}$/.test(body.compare) || (guest&&!await accessible(query,branch,[body.compare]))))
            return ctx.json({error:"不可访问该版本"},403);
          try{nodePlan(table,body,snapshot)}catch(e){return bad(e.message)}
          return ctx.json(await queryNodes(query,table,body,snapshot,head),200);
        }
        if(path==="/api/search")return ctx.json({...await textSearch(query,table,body?.terms,asOf,guest && !body?.scan),head},200);
        const offset = Number(ctx.queryParam("offset","0"));
        const size = Number(ctx.queryParam("size","10"));
        const sort = Number(ctx.queryParam("sort","0"));
        if (!Number.isSafeInteger(offset) || offset<0 || ![10,25,50].includes(size) ||
            !Number.isInteger(sort) || !table.columns[sort]) return bad("分页或排序参数无效");
        const order = identifier(table.columns[sort].name) + (ctx.queryParam("dir","")==="desc" ? " DESC":" ASC");
        const tie = table.keys.filter(k=>k!==table.columns[sort].name).map(k=>", "+identifier(k)).join("");
        if(post && !body?.filter)return bad("缺少筛选条件");
        const {sql,params}=whereClause(table,body?.filter);
        const result = await readRows(query,table,asOf+sql+` ORDER BY ${order}${tie} LIMIT ${size} OFFSET ${offset}`,params);
        if(offset===0 && result.rows.length<size)
          return ctx.json({...result,head,total:result.rows.length},200);
        const total = (await query("SELECT COUNT(*) AS total FROM "+table.sqlName+asOf+sql,params)).rows[0];
        return ctx.json({...result,head,total:Number(total.TOTAL ?? total.total)},200);
      }
      return ctx.json({error:"not_found"},404);
    },{readOnly:headOnly||get&&!operation,headOnly,loadHead:!consoleRequest||!!operation,trace:queryTiming(ctx),gateway:queryGateway(ctx)});
    if(afterCommit)afterCommit();
    const result=fileTask?await fileTask():response;
    if(post&&((files&&["complete","delete"].includes(body.op))||["/api/branch","/api/commit","/api/revert","/api/schema","/api/merge","/api/approve"].includes(path)))
      signal(session.db.scope,branch==="main"&&path!=="/api/branch"?"main":"branches",Date.now());
    return result;
  } catch (err) {
    if(["/api/review-action","/api/approve","/api/reviews","/api/review"].includes(path)){
      const reason=String(err.message);
      if(/^(申请|分支已|来源分支已|请逐行|请先|请填写|评论最多|变更行|请检查行|找不到评论|当前账号|找不到合并申请|审批规则|Reviewer|无权指定|冲突选择)/.test(reason))
        return ctx.json({error:reason},409);
    }
    if(consoleRequest&&guest)return bad("查询失败，请检查 SQL 语法、表名和字段名。");
    const reason=guest?"访客请求失败，请检查字段值、主键或版本后重试":String(err.message).slice(0,400);
    return ctx.json({ok:false,error:reason},post || path==="/api/diff" ? 400:503);
  }finally{unlock?.()}
}
