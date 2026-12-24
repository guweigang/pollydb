import {footerPageCSS,siteChromeCSS,siteFooter} from "./site-chrome.mjs";
import {projectNavigation} from "./project-navigation.mjs";
import {mentionNames,mentionRecipients,reviewMembers,reviewPolicy,saveReviewPolicy} from "./review-policy.mjs";
import {notifications,readIssues,setWatch,watchState,writeIssue} from "./issues.mjs";
import {mark} from "./brand.mjs";
import {publishingPage} from "./publishing-page.mjs";
import {changeSchema,mergeReview} from "./studio.mjs";
import {signal} from "./live.mjs";
import {databaseFork,forkInfo,refreshReviews,legacyMigration,legacyMigrationPlan,ownedFork} from "./database-forks.mjs";
import {hubRoutes} from "./hub-routes.mjs";
import {namespaceName,resolveNamespace,roles,namespaceChoices} from "./namespaces.mjs";
import {namespaceAPI} from "./profile.mjs";
import {profilePage} from "./profile-page.mjs";
import {starState,setStar,syncUpstream} from "./collaboration.mjs";
import {saveReadme} from "./project.mjs";
import {readmeJS} from "./sql-vendor.mjs";
import {hubPages} from "./hub-pages.mjs";
import {withSession,requestInbox,registrationDatabase} from "./session.mjs";
import {explore,enrollment,publication,approvedLogin} from "./publication.mjs";
import {activeIdentity,currentUser,localAdmin,loginPage} from "./access.mjs";
import {personalWorkspace} from "./dashboard.mjs";
import {databases,accessibleDatabases} from "./databases.mjs";
import {profileFor} from "./publication.mjs";
import {reviewStore} from "./reviews.mjs";
import {inBranch,previewMerge} from "./repository.mjs";
import {tables} from "./catalog.mjs";
import {workspace} from "./workspace.mjs";
import {communityPage,registrationPage} from "./community.mjs";

const hub={
  id:"pollyhub",prefix:"",pages:["/"],allowed:role=>["reader","writer","admin"].includes(role),
  activate:(db,user,password)=>approvedLogin(db,user,password,tables),
  operations:{
    "GET /api/dashboard":dashboardData,
    "POST /api/branch":fork,
    "POST /api/schema":changeSchema,
    "POST /api/reviews":newReview,
    "POST /api/approve":mergeReview
  },
  canReview:(branch,own,action)=>branch===own&&(!action||["comment","reply","resolve","reopen","withdrawn","resubmit"].includes(action)),
  canRead:(branch,own)=>branch==="main"||branch===own,
  canWrite:(branch,own)=>branch===own
};

function unavailablePage(ctx,viewer,status=404){
  const en=/(?:^|;\s*)pollydb_locale=en(?:;|$)/.test(ctx.header("cookie")||"");
  const args=new URLSearchParams(ctx.query).toString();
  const requested=ctx.path+(args?"?"+args:"");
  const login="/login?returnTo="+encodeURIComponent(requested);
  const title=status===503?(en?"PollyHub is temporarily unavailable":"暂时无法打开页面"):
    (en?"This page is unavailable":"无法访问此页面");
  const detail=status===503?(en?"Try reloading in a moment.":"请稍后刷新页面。"):
    (en?"This page may be unavailable to your account or the link may be incorrect.":"当前账号可能没有访问权限，链接也可能有误。");
  const action=viewer?(en?"Sign in with another account":"换个账号登录"):(en?"Sign in":"登录 PollyHub");
  return ctx.html(`<!doctype html><html lang="${en?"en":"zh-CN"}"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${title} · PollyHub</title><style>
*{box-sizing:border-box}body{margin:0;background:#f4f8fa;color:#173247;font:16px system-ui,sans-serif}
header{padding:14px clamp(18px,5vw,64px);background:white;border-top:3px solid #00796e;border-bottom:1px solid #d5e3ea}
header a{display:inline-flex;gap:8px;align-items:center;color:inherit;font-weight:700;text-decoration:none}header img{width:30px;height:30px}
main{max-width:35rem;margin:clamp(48px,12vh,130px) auto 0;padding:0 22px}h1{font-size:clamp(24px,5vw,34px);line-height:1.25}p{color:#425d70;line-height:1.6}
nav{display:flex;gap:16px;align-items:center;flex-wrap:wrap;margin-top:24px}nav a{color:#006b60}.primary{background:#006b60;color:white;padding:9px 14px;border-radius:6px;text-decoration:none}
${footerPageCSS}
${siteChromeCSS}
</style><header><a href="/"><img src="${mark}" alt="">PollyHub</a></header>
<main><h1>${title}</h1><p>${detail}</p><nav>
${status===404?`<a class="primary" href="${login}">${action}</a>`:""}
<a href="/explore">${en?"Browse public databases":"浏览公开数据库"}</a></nav></main>${siteFooter}</html>`,status);
}

async function conversationActor(ctx){
  const session=currentUser(ctx);
  if(!session||await activeIdentity(ctx.runtime.db,session.user)!==session.identity)return null;
  return {...session,systemAdmin:localAdmin(session.user)};
}

async function conversation(ctx){
  const pool=ctx.runtime.db,post=ctx.method==="POST";
  if(!post&&ctx.method!=="GET")return ctx.json({error:"Method not allowed"},405);
  if(post&&ctx.bodyText("").length>65536)return ctx.json({error:"Request too large"},413);
  try{
    const actor=await conversationActor(ctx);
    const input=post?ctx.jsonBody(null):null;
    if(post&&!actor)return ctx.json({error:"Sign in required"},401);
    if(post&&(!input||typeof input!=="object"||Array.isArray(input)))return ctx.json({error:"Invalid request"},400);
    if(ctx.path==="/api/notifications"){
      if(!actor)return ctx.json({error:"Sign in required"},401);
      const granted=new Map((await accessibleDatabases(pool,actor.user,actor.systemAdmin,false)).map(d=>[d.oid,d.role]));
      const projects=[];
      for(const db of await databases(pool)){
        const profile=profileFor(db.name,db.oid),role=granted.get(db.oid);
        if(profile.visibility!=="public"&&!role)continue;
        const reviews=reviewStore(db.scope).activity();
        projects.push({db,profile,role,reviews});
      }
      return ctx.json(notifications(projects,actor,{
        unread:ctx.queryParam("unread","")==="1",page:Number(ctx.queryParam("page","1"))
      },input),200);
    }
    const name=ctx.queryParam("db",""),slug=ctx.queryParam("repo","");
    const db=(await databases(pool)).find(entry=>entry.name===name);
    if(!db)return ctx.json({error:"Not found"},404);
    const profile=profileFor(db.name,db.oid);
    if(profile.owner+"/"+db.name!==slug)return ctx.json({error:"Not found"},404);
    const role=actor&&(await accessibleDatabases(pool,actor.user,actor.systemAdmin,true,name))[0]?.role;
    if(profile.visibility!=="public"&&!role)return ctx.json({error:"Not found"},404);
    if(ctx.path==="/api/watch"){
      if(!actor)return ctx.json({error:"Sign in required"},401);
      return ctx.json(post?setWatch(db,actor,input.watching):{watching:watchState(db,actor.identity)},200);
    }
    if(post){
      const names=input.op==="comment"?mentionNames(input.body):["create","edit"].includes(input.op)?mentionNames(input.title,input.description):[];
      const mentions=await mentionRecipients(pool,names);
      return ctx.json(writeIssue(db,{...actor,mentions},role==="admin",input),input.op==="create"?201:200);
    }
    return ctx.json({...readIssues(db,actor,role==="admin",{
      number:ctx.queryParam("number","")?Number(ctx.queryParam("number","")):null,
      state:ctx.queryParam("state","open"),page:Number(ctx.queryParam("page","1")),search:ctx.queryParam("q","")
    }),visibility:profile.visibility},200);
  }catch(error){
    return ctx.json({error:error.status?error.message:"Discussion unavailable"},error.status||503);
  }
}

export async function pollyHub(ctx){
  const publicGet=ctx.method==="GET";
  if(ctx.path==="/api/namespace")return namespaceAPI(ctx);
  if(["/api/issues","/api/watch","/api/notifications"].includes(ctx.path))return conversation(ctx);
  const viewer=currentUser(ctx)?.user||"";
  const page=(project=null,chrome="")=>ctx.html(communityPage(hubPages,"PollyHub","/",!!viewer,project,viewer,null,chrome),200);
  const missing=()=>unavailablePage(ctx,viewer);
  const redirect=target=>{
    const query=Object.entries(ctx.query).map(([k,v])=>encodeURIComponent(k)+"="+encodeURIComponent(v)).join("&");
    ctx.header("location",target+(query?"?"+query:""));
    return ctx.text("",302);
  };
  if(publicGet&&ctx.path==="/notifications"){
    if(viewer)return page();
    ctx.header("location","/login?returnTo=%2Fnotifications");
    return ctx.text("",302);
  }
  if(publicGet&&ctx.path==="/assets/readme.js"){
    ctx.header("content-type","application/javascript; charset=utf-8");
    return ctx.text(readmeJS,200);
  }
  // Preserve bookmarks, including review fragments, without serving a second workspace.
  if(publicGet&&["/guest","/guest/","/dashboard"].includes(ctx.path)){
    const args=Object.entries(ctx.query).map(([k,v])=>encodeURIComponent(k)+"="+encodeURIComponent(v));
    if(ctx.path!=="/dashboard"&&!ctx.queryParam("view",""))args.push("view=data");
    ctx.header("location","/"+(args.length?"?"+args.join("&"):""));
    return ctx.text("",302);
  }
  const dashboard=publicGet&&ctx.path==="/"&&
    !["view","fork","pr","files","sql","blobs"].some(key=>ctx.queryParam(key,null)!==null);
  if(publicGet&&ctx.path==="/signup")return ctx.html(registrationPage(hubPages,viewer),200);
  if(publicGet&&(ctx.path==="/explore"||dashboard)){
    const signedIn=!!currentUser(ctx);
    if(!dashboard||!signedIn)return page();
  }
  if(publicGet&&ctx.path==="/login")return ctx.html(loginPage(""),200);
  if(publicGet&&ctx.path==="/api/explore"){
    try{
      const entries=await databases(ctx.runtime.db);
      const slug=ctx.queryParam("repo","");
      const profiles=entries.map(d=>profileFor(d.name,d.oid));
      if(!slug){
        const target=ctx.queryParam("db",null);
        const selected=target===null?(entries.find(d=>d.primary)||entries[0]):entries.find(d=>d.name===target);
        const registration=profiles.find(p=>p.database===selected?.name)?.registration||"review";
        const items=profiles.filter(p=>p.visibility==="public").map(({owner,database,description,license,history,reviews,oid})=>({owner,database,description,license,history,reviews,stars:starState(oid).stars}));
        return ctx.json({items,registration},200);
      }
      const db=entries[profiles.findIndex(p=>p.visibility==="public"&&p.owner+"/"+p.database===slug)];
      if(!db)return ctx.json({error:"Not found"},404);
      const result=await explore(db,ctx,tables);
      return ctx.json(result.data,result.status);
    }catch{return ctx.json({error:"Catalog unavailable"},503)}
  }
  if(ctx.method==="POST"&&ctx.path==="/api/signup"){
    if(ctx.bodyText("").length>4096)return ctx.json({error:"Invalid request"},403);
    try{
      const db=await registrationDatabase(ctx);
      if(!db)return ctx.json({error:"Not found"},404);
      const input=ctx.jsonBody(null);
      if(!db.primary&&input?.op==="apply"&&profileFor(db.name,db.oid).visibility!=="public")return ctx.json({error:"Not found"},404);
      const result=await enrollment(db,input,null,tables);
      return ctx.json(result.data,result.status);
    }catch{return ctx.json({error:"Registration unavailable"},503)}
  }
  if(["/api/star","/api/stars","/api/sync"].includes(ctx.path)){
    return withSession(ctx,hub,async({db,identity,get,post,path,choices})=>{
      if(post&&ctx.bodyText("").length>131072)return ctx.json({error:"Invalid request"},413);
      const input=post?ctx.jsonBody(null):null;
      if(get&&path==="/api/stars"){
        const items=choices.filter(d=>starState(d.oid,identity).starred).map(d=>{
          const {owner,database,description,visibility}=profileFor(d.name,d.oid);
          return {owner,database,description,visibility};
        });
        return ctx.json({items},200);
      }
      if(post&&path==="/api/star"&&typeof input?.starred==="boolean")
        return ctx.json(setStar(db.oid,identity,input.starred),200);
      if(path==="/api/sync"&&(get||post&&input?.confirm===true)){
        if(legacyMigration(db,identity))return ctx.json({error:"个人分支已迁移，请在独立 Fork 中同步"},409);
        try{const result=await syncUpstream(db,identity,input);if(post)signal(db.scope,"branches",Date.now());return ctx.json(result,200)}
        catch(e){
          const message=["Sync changed","Unresolved conflicts","Incomplete preview"].includes(e.message)?e.message:"Sync unavailable";
          return ctx.json({error:message},409);
        }
      }
      return ctx.json({error:"Invalid request"},400);
    });
  }
  if(ctx.path==="/api/review-rules")return withSession(ctx,hub,session=>{
    if(session.role!=="admin")return ctx.json({error:"Access denied"},403);
    if(session.get)return ctx.json(reviewPolicy(session.db.scope),200);
    if(!session.post||ctx.bodyText("").length>4096)return ctx.json({error:"Invalid request"},400);
    let unlock;
    try{
      unlock=reviewStore(session.db.scope).lockReviews();
      return ctx.json(saveReviewPolicy(session.db.scope,ctx.jsonBody(null)),200);
    }catch(error){return ctx.json({error:error.message},409)}
    finally{unlock?.()}
  });
  if(ctx.path==="/api/project-settings")return withSession(ctx,hub,async session=>{
    if(session.role!=="admin")return ctx.json({error:"Access denied"},403);
    if(!session.get&&!session.post)return ctx.json({error:"Method not allowed"},405);
    if(session.post&&ctx.bodyText("").length>65536)return ctx.json({error:"Invalid request"},400);
    const result=await enrollment(session.db,session.get?{op:"list"}:ctx.jsonBody(null),session.user,tables,false,!session.systemAdmin);
    if(session.get&&result.status===200){
      result.data.instanceAdmin=session.systemAdmin;
      if(session.systemAdmin)result.data.namespaces=await namespaceChoices(ctx.runtime.db);
    }
    return ctx.json(result.data,result.status);
  });
  if(ctx.path==="/api/database-fork")return withSession(ctx,hub,session=>databaseFork(ctx,session));
  if(ctx.path==="/api/project"||ctx.path==="/api/readme"){
    return withSession(ctx,hub,async session=>{
      if(session.post&&session.path==="/api/readme")return saveReadme(ctx,session);
      if(!session.get||session.path!=="/api/project")return ctx.json({error:"Access denied"},403);
      try{
        if(ctx.queryParam("section","")==="reviews"){
          await refreshReviews(ctx.runtime.db,session.db);
          session.reviewIdentity=(await reviewMembers(ctx.runtime.db,session.db)).some(person=>person.id===session.identity)?session.identity:null;
        }
        const result=await explore(session.db,ctx,tables,session);
        const section=ctx.queryParam("section","");
        if(result.status===200&&(!section||section==="forks"))await forkInfo(ctx.runtime.db,session,result.data,section);
        return ctx.json(result.data,result.status);
      }catch{return ctx.json({error:"Catalog unavailable"},503)}
    });
  }
  const workspacePath=ctx.path==="/"||ctx.path.startsWith("/api/")||ctx.path.startsWith("/assets/");
  if(publicGet&&!workspacePath){
    const route=hubRoutes().parse(ctx.path);
    if(!route||!namespaceName(route.owner))return missing();
    if(!route.db){
      const ns=resolveNamespace(route.owner,await roles(ctx.runtime.db));
      if(!ns)return missing();
      if(ctx.path!=="/"+ns.name+"/")return redirect("/"+ns.name+"/");
      return ctx.html(communityPage(profilePage,"PollyHub","/",!!viewer,null,viewer,ns),200);
    }
    const db=(await databases(ctx.runtime.db)).find(d=>d.name===route.db);
    if(!db)return missing();
    const p=profileFor(db.name,db.oid);
    if(p.owner.toLowerCase()!==route.owner.toLowerCase()&&!p.transfers?.some(t=>t.from.toLowerCase()===route.owner.toLowerCase()))return missing();
    const projectWorkspace=["overview","workspace","data","schema","files","issues","reviews"].includes(route.tab)&&
      !(route.tab==="overview"&&ctx.queryParam("tab",""));
    function serve(session){
      if(p.owner!==route.owner||ctx.path.endsWith("/"))return redirect("/"+p.owner+ctx.path.slice(route.owner.length+1).replace(/\/$/,""));
      if(session&&projectWorkspace){
        return workspace(ctx,{...session,pageRequest:true,project:"/"+p.owner+"/"+db.name,projectView:route.tab,projectViewer:viewer},hub);
      }
      if(route.tab==="settings"){
        if(session?.role!=="admin")return missing();
        return ctx.html(communityPage(publishingPage,"PollyHub","/",true,p,viewer),200);
      }
      return page(p,projectNavigation(ctx,route.base,route.tab,viewer));
    }
    const publicPage=p.visibility==="public"&&!["settings","workspace","files"].includes(route.tab);
    if(publicPage&&(!viewer||!projectWorkspace))return serve(null);
    if(!viewer&&p.visibility==="public"&&["workspace","files"].includes(route.tab)){
      ctx.header("location","/login");
      return ctx.text("",302);
    }
    if(!viewer)return missing();
    return withSession(ctx,hub,session=>session.db.name===db.name?serve(session):missing(),
      status=>publicPage&&status!==503?serve(null):unavailablePage(ctx,viewer,status===503?503:404));
  }
  if(!workspacePath)return ctx.json({error:"Not found"},404);
  return withSession(ctx,hub,async session=>{
    if(dashboard)return page();
    if(session.get&&session.pageRequest&&ctx.queryParam("fork","")==="mine"&&!ctx.queryParam("pr","")){
      const moved=legacyMigration(session.db,session.identity);
      if(moved&&(await accessibleDatabases(ctx.runtime.db,session.user,session.systemAdmin,true)).some(db=>db.oid===moved.child)){
        const target=new URL(moved.path,"http://local");
        const view=ctx.queryParam("view","");
        const section=ctx.queryParam("files",null)!==null?"files":
          view==="history"?"commits":view==="structure"?"schema":
          ["graph","diff"].includes(view)||ctx.queryParam("sql",null)!==null?"workspace":"data";
        target.pathname+="/"+section;
        for(const key of ["view","table","from","to","sql","blobs"]){
          const value=ctx.queryParam(key,null);
          if(value!==null)target.searchParams.set(key,value);
        }
        ctx.header("location",target.pathname+target.search);
        return ctx.text("",302);
      }
    }
    if(session.path==="/api/database-requests")return requestInbox(ctx,session,false);
    return workspace(ctx,session,hub);
  });
}

async function dashboardData({ctx,query,branches,branch,session,denied}){
  if(branch!=="main")return denied();
  const {user,identity,systemAdmin,role,db}=session;
  const info=await personalWorkspace(query,branches,user,identity,systemAdmin?"sysadmin":role,db.scope);
  const child=ownedFork(db,identity,session.choices);
  const forkPath=child?"/"+profileFor(child.name,child.oid).owner+"/"+child.name:null;
  const migration=await legacyMigrationPlan(query,session,info.main,branches).catch(()=>null);
  return ctx.json({...info,databases:session.databases,primary:db.primary,forkPath,canMigrate:!!migration},200);
}

async function fork({ctx,query,branches,branch,body,head,own,bad,denied,session,onCommit}){
  if(legacyMigration(session.db,session.identity)||!(await publication(query)).allowFork)return denied();
  if(branch!=="main" || body?.branch!=="main" || head!==body.head)return bad("请在最新的 main 上创建分支");
  if(!branches.some(ref=>ref.BRANCH_NAME===own))
    return ctx.json({error:"请从数据库首页创建独立 Fork"},409);
  return ctx.json({branch:own},200);
}

async function newReview({ctx,query,branch,body,head,own,session,bad,denied}){
  const {user,identity}=session;
  if(legacyMigration(session.db,identity)||body.branch!==own||!(await publication(query)).allowPR)return denied();
  const plan=await previewMerge(query,"main",branch);
  if(body.head!==head||plan.SOURCE_COMMIT!==head||plan.TARGET_COMMIT!==body.targetHead)
    return ctx.json({error:"分支已变化，请重新预览"},409);
  if(plan.SOURCE_COMMIT===plan.BASE_COMMIT || plan.SOURCE_COMMIT===plan.TARGET_COMMIT)
    return bad("分支没有可提交的变更");
  const mentions=await mentionRecipients(ctx.runtime.db,mentionNames(body.title,body.comment));
  return ctx.json({request:reviewStore(session.db.scope).submitReview(user,identity,branch,head,body,plan,null,null,mentions)},200);
}
