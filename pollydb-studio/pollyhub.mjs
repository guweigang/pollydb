import {hubPages} from "./hub-pages.mjs";
import {withSession,requestInbox,registrationDatabase} from "./session.mjs";
import {explore,enrollment,publication,approvedLogin} from "./publication.mjs";
import {currentUser,loginPage} from "./access.mjs";
import {personalWorkspace} from "./dashboard.mjs";
import {databases} from "./databases.mjs";
import {profileFor} from "./publication.mjs";
import {reviewStore} from "./reviews.mjs";
import {inBranch,createBranch,previewMerge} from "./repository.mjs";
import {tables} from "./catalog.mjs";
import {workspace} from "./workspace.mjs";
import {communityPage} from "./community.mjs";

const hub={
  id:"pollyhub",prefix:"",pages:["/"],allowed:role=>["reader","writer","admin"].includes(role),
  activate:(db,user,password)=>approvedLogin(db,user,password,tables),
  operations:{
    "GET /api/dashboard":dashboardData,
    "POST /api/branch":fork,
    "POST /api/reviews":newReview
  },
  canReview:(branch,own,action)=>branch===own&&(!action||["comment","reply","resolve","reopen","withdrawn","resubmit"].includes(action)),
  canRead:(branch,own)=>branch==="main"||branch===own,
  canWrite:(branch,own)=>branch===own
};

export async function pollyHub(ctx){
  const publicGet=ctx.method==="GET";
  // Preserve bookmarks, including review fragments, without serving a second workspace.
  if(publicGet&&["/guest","/guest/","/dashboard"].includes(ctx.path)){
    const args=Object.entries(ctx.query).map(([k,v])=>encodeURIComponent(k)+"="+encodeURIComponent(v));
    if(ctx.path!=="/dashboard"&&!ctx.queryParam("view",""))args.push("view=data");
    ctx.header("location","/"+(args.length?"?"+args.join("&"):""));
    return ctx.text("",302);
  }
  const dashboard=publicGet&&ctx.path==="/"&&
    !["view","fork","pr","files","sql","blobs"].some(key=>ctx.queryParam(key,null)!==null);
  if(publicGet&&(["/explore","/signup"].includes(ctx.path)||dashboard)){
    const signedIn=!!currentUser(ctx);
    if(!dashboard||!signedIn)return ctx.html(communityPage(hubPages,"PollyHub","/",signedIn),200);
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
        const items=profiles.filter(p=>p.visibility==="public").map(({owner,database,description,license,readme,history,reviews})=>({owner,database,description,license,readme,history,reviews}));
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
  const workspacePath=ctx.path==="/"||ctx.path.startsWith("/api/")||ctx.path.startsWith("/assets/");
  if(publicGet&&!workspacePath&&/^\/[a-zA-Z0-9_-]+\/[a-zA-Z0-9_.-]+$/.test(ctx.path)){
    const p=(await databases(ctx.runtime.db)).map(d=>profileFor(d.name,d.oid)).find(p=>ctx.path==="/"+p.owner+"/"+p.database);
    if(p?.visibility==="public"&&ctx.path==="/"+p.owner+"/"+p.database)return ctx.html(communityPage(hubPages,"PollyHub","/",!!currentUser(ctx)),200);
  }
  if(!workspacePath)return ctx.json({error:"Not found"},404);
  return withSession(ctx,hub,session=>{
    if(dashboard)return ctx.html(communityPage(hubPages,"PollyHub","/",true),200);
    if(session.path==="/api/database-requests")return requestInbox(ctx,session,false);
    return workspace(ctx,session,hub);
  });
}

async function dashboardData({ctx,query,branches,branch,session,denied}){
  if(branch!=="main")return denied();
  const {user,identity,systemAdmin,role}=session;
  return ctx.json({...await personalWorkspace(query,branches,user,identity,systemAdmin?"sysadmin":role,session.db.scope),databases:session.databases,primary:session.db.primary},200);
}

async function fork({ctx,query,branches,branch,body,head,own,bad,denied}){
  if(!(await publication(query)).allowFork)return denied();
  if(branch!=="main" || body?.branch!=="main" || head!==body.head)return bad("请在最新的 main 上创建分支");
  if(!branches.some(ref=>ref.BRANCH_NAME===own))await createBranch(query,own,"main");
  return ctx.json({branch:own},200);
}

async function newReview({ctx,query,branch,body,head,own,session,bad,denied}){
  const {user,identity}=session;
  if(body.branch!==own||!(await publication(query)).allowPR)return denied();
  const plan=await previewMerge(query,"main",branch);
  if(body.head!==head||plan.SOURCE_COMMIT!==head||plan.TARGET_COMMIT!==body.targetHead)
    return ctx.json({error:"分支已变化，请重新预览"},409);
  if(plan.SOURCE_COMMIT===plan.BASE_COMMIT || plan.SOURCE_COMMIT===plan.TARGET_COMMIT)
    return bad("分支没有可提交的变更");
  return ctx.json({request:reviewStore(session.db.scope).submitReview(user,identity,branch,head,body,plan)},200);
}
