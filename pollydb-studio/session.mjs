import {databases,accessibleDatabases} from "./databases.mjs";
import {databaseRequests} from "./database-requests.mjs";
import {activeIdentity,localAdmin,loginPage,logout,newSession,currentUser,verifyLogin} from "./access.mjs";

// Share credentials and session cookies. The selected application supplies
// its own role gate and page routes, rechecked on every authenticated call.
export async function withSession(ctx,{prefix,allowed,pages,activate},dispatch){
  const path=ctx.path.slice(prefix.length)||"/";
  const en=/(?:^|;\s*)pollydb_locale=en(?:;|$)/.test(ctx.header("cookie")||"");
  const get=ctx.method==="GET",post=ctx.method==="POST";
  if(post && path==="/api/login"){
    if(ctx.bodyText("").length>4096)return ctx.json({error:"登录请求过大"},413);
    const body=ctx.jsonBody(null);
    try{
      let role;
      try{
        const choices=await accessibleDatabases(ctx.runtime.db,body?.user,localAdmin(body?.user));
        const target=choices.find(d=>allowed(d.role))||choices[0];
        role=await verifyLogin(body?.user,body?.password,localAdmin(body?.user)?"postgres":target?.name);
      }
      catch(error){
        if(!activate)throw error;
        const db=await registrationDatabase(ctx);
        if(!db)throw error;
        const approval=await activate(db,body?.user,body?.password);
        if(approval?.data?.error==="Pending approval")return ctx.json({error:"账号正在等待管理员审核",pending:true},403);
        if(approval?.data?.status!=="active")throw error;
        role=await verifyLogin(body.user,body.password,db.name);
      }
      if(!allowed(role))return ctx.json({error:"该账号无权访问此入口"},403);
      const identity=await activeIdentity(ctx.runtime.db,body.user);
      if(!identity)return ctx.json({error:"该账号不可登录"},403);
      newSession(ctx,body.user,identity);
      return ctx.json({ok:true},200);
    }catch{return ctx.json({error:"无法使用该 PollyDB 账号登录"},401)}
  }
  if(post && path==="/api/logout"){
    logout(ctx);
    return ctx.json({ok:true},200);
  }
  const session=currentUser(ctx);
  const pageRequest=get&&pages.includes(path);
  if(!session)return pageRequest?ctx.html(loginPage(prefix),200):ctx.json({error:"请登录"},401);
  const {user,identity}=session;
  const systemAdmin=localAdmin(user);
  let db,choices;
  try{
    const instance=systemAdmin&&prefix==="/admin"&&["/instance","/api/matrix","/api/instance","/api/databases"].includes(path);
    const target=instance?null:ctx.queryParam("db",null);
    const list=path==="/api/catalog"||path==="/api/dashboard"||path==="/api/matrix";
    choices=(await accessibleDatabases(ctx.runtime.db,user,systemAdmin,!prefix,list?null:target)).filter(d=>allowed(d.role));
    db=target===null?choices[0]:choices.find(d=>d.name===target);
    const owner=ctx.queryParam("owner",null),oid=ctx.queryParam("oid",null);
    const emptyAdmin=systemAdmin&&prefix==="/admin"&&pageRequest&&path==="/"&&target===null&&!choices.length;
    if((!db&&!instance&&!emptyAdmin) || (owner!==null&&owner!==identity)||(oid!==null&&oid!==db?.oid)|| await activeIdentity(ctx.runtime.db,user)!==identity)
      return pageRequest?ctx.html(loginPage(prefix,true),403):ctx.json({error:"该账号无权访问此入口"},403);
    if(emptyAdmin)return dispatch({db,databases:[],user,identity,role:"admin",systemAdmin,path:"/instance",pageRequest,get,post,en,prefix});
  }catch{return ctx.json({error:"无法读取 PollyDB 权限"},503)}
  const databases=choices.map(({name,role})=>({name,role}));
  return dispatch({db,databases,user,identity,role:db?.role||"admin",systemAdmin,path,pageRequest,get,post,en,prefix});
}

export async function registrationDatabase(ctx){
  const entries=await databases(ctx.runtime.db),target=ctx.queryParam("db",null);
  return target===null?(entries.find(d=>d.primary)||entries[0]):entries.find(d=>d.name===target);
}

export async function requestInbox(ctx,{user,identity,get,post},review){
  if((!get&&!post)||ctx.bodyText("").length>4096)return ctx.json({error:"Invalid request"},400);
  const input=post?ctx.jsonBody(null):null;
  if(post&&(!input||typeof input!=="object"))return ctx.json({error:"Invalid request"},400);
  try{
    const result=await databaseRequests(ctx.runtime.db,user,identity,review,input);
    return ctx.json(result.data,result.status);
  }catch{return ctx.json({error:"Database requests unavailable"},503)}
}
