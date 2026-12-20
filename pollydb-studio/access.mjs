import crypto from "node:crypto";
import fs from "node:fs";
import {execFile} from "node:child_process";

const usernamePattern=/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}$/;
const idPattern=/^[a-f0-9]{64}$/;
const sessionMs=30*60*1000;

export function validName(value){
  return typeof value==="string" && usernamePattern.test(value);
}

export function hash(value){
  return crypto.createHash("sha256").update(value).digest("hex");
}

export function forkFor(identity){
  return "studio_fork_"+hash(identity);
}

export function dataDirectory(kind){
  const root=process.env.STUDIO_STATE_DIR;
  if(!root || !root.startsWith("/"))throw Error("需配置绝对路径 STUDIO_STATE_DIR");
  const dir=root.replace(/\/+$/,"")+"/"+kind;
  fs.mkdirSync(dir,{recursive:true,mode:0o700});
  return dir;
}

export function saveRecord(dir,id,data){
  if(!idPattern.test(id))throw Error("无效记录标识");
  const temp=dir+"/"+crypto.randomUUID()+".tmp";
  fs.writeFileSync(temp,JSON.stringify(data),{mode:0o600});
  try{fs.renameSync(temp,dir+"/"+id+".json")}
  finally{if(fs.existsSync(temp))fs.rmSync(temp)}
}

export function fetchRecord(dir,id){
  if(typeof id!=="string" || !idPattern.test(id))return null;
  const file=dir+"/"+id+".json";
  return fs.existsSync(file)?JSON.parse(fs.readFileSync(file,"utf8")):null;
}

export function roleFor(rows,user){
  const row=rows.find(r=>(r.USER_NAME??r.user_name)===user);
  return String(row?.ROLE??row?.role??"").toLowerCase();
}

// Legacy named databases may have a bootstrap administrator and no
// database grants. Require an explicit account AND live superuser status.
export function localAdmin(user){
  return validName(user) && user===process.env.STUDIO_LOCAL_SYSADMIN;
}

export function grantDatabase(){
  const name=process.env.STUDIO_GRANT_DATABASE||process.env.STUDIO_AUTH_DATABASE;
  if(!validName(name))throw Error("Invalid grant database");
  return name;
}

export function invalidateSessions(user){
  const dir=dataDirectory("sessions");
  for(const file of fs.readdirSync(dir)){
    if(!/^[a-f0-9]{64}\.json$/.test(file))continue;
    const key=file.slice(0,-5);
    if(fetchRecord(dir,key)?.user===user)fs.rmSync(dir+"/"+file,{force:true});
  }
}

// Delegate password verification to the PollyDB PostgreSQL endpoint.
export function verifyLogin(user,password,database=process.env.STUDIO_AUTH_DATABASE){
  const port=process.env.STUDIO_AUTH_PGPORT;
  const psql=process.env.STUDIO_PSQL || "psql";
  if(!validName(database) || !/^\d{1,5}$/.test(port??"") || Number(port)<1 || Number(port)>65535)
    throw Error("需配置 STUDIO_AUTH_DATABASE 和 STUDIO_AUTH_PGPORT");
  if(!validName(user) || typeof password!=="string" || !password || password.length>1024 || password.includes("\0"))
    return Promise.reject(Error("登录信息无效"));
  return new Promise((resolve,reject)=>{
    execFile(psql,["-X","-w","-q","-A","-t","-F","\t","-v","ON_ERROR_STOP=1",
      "-h","127.0.0.1","-p",port,"-d",database,"-U",user,
      "-c",localAdmin(user)?"SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = '"+user+"'":"SELECT * FROM POLLY_GRANTS('"+database+"')"],
    {encoding:"utf8",timeout:7000,maxBuffer:262144,
      env:{PATH:process.env.PATH||"/usr/bin:/bin",PGPASSWORD:password,PGCONNECT_TIMEOUT:"4",PGPASSFILE:"/dev/null"}},
    (error,out)=>{
      if(error){reject(Error("PollyDB 登录失败"));return}
      if(localAdmin(user)){
        resolve(out.trim()==="t"?"admin":"");
        return;
      }
      const rows=out.trim().split("\n").map(line=>{
        const [USER_NAME,,ROLE]=line.split("\t");
        return {USER_NAME,ROLE};
      });
      resolve(roleFor(rows,user));
    });
  });
}

function cookieToken(ctx){
  return /(?:^|;\s*)pollydb_studio=([a-f0-9]{64})(?:;|$)/.exec(ctx.header("cookie")??"")?.[1];
}

function setCookie(ctx,value,maxAge){
  ctx.header("set-cookie","pollydb_studio="+value+"; Path=/; HttpOnly; SameSite=Strict; Max-Age="+maxAge);
}

export function newSession(ctx,user,identity){
  const directory=dataDirectory("sessions");
  for(const name of fs.readdirSync(directory).filter(x=>/^[a-f0-9]{64}\.json$/.test(x))){
    const key=name.slice(0,-5), old=fetchRecord(directory,key);
    if(old && old.until<=Date.now())try{fs.rmSync(directory+"/"+name)}catch{}
  }
  const token=hash(crypto.randomUUID()+crypto.randomUUID());
  saveRecord(directory,hash(token),{user,identity,until:Date.now()+sessionMs});
  setCookie(ctx,token,sessionMs/1000);
}

export function currentUser(ctx){
  const token=cookieToken(ctx);
  if(!token)return null;
  const data=fetchRecord(dataDirectory("sessions"),hash(token));
  return data && data.until>Date.now() && validName(data.user) && /^\d+$/.test(data.identity)?data:null;
}

export function logout(ctx){
  const token=cookieToken(ctx);
  if(token){
    const file=dataDirectory("sessions")+"/"+hash(token)+".json";
    if(fs.existsSync(file))try{fs.rmSync(file)}catch{}
  }
  setCookie(ctx,"",0);
}

export async function activeIdentity(db,user){
  const result=await db.query("SELECT oid, rolcanlogin, rolsuper FROM pg_catalog.pg_roles WHERE rolname = $1",[user]);
  if(!result.ok)throw Error("无法读取 PollyDB 账号状态");
  const row=result.rows[0];
  if(localAdmin(user)&&!["t","true","1"].includes(String(row?.ROLSUPER??row?.rolsuper)))return null;
  return row&&["t","true","1"].includes(String(row.ROLCANLOGIN??row.rolcanlogin))
    ?String(row.OID??row.oid):null;
}

export function loginPage(prefix,forbidden=false){
  const brand=prefix?"PollyDB Studio":"PollyHub";
  return `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${brand}</title><style>
body{font:16px system-ui;color:#19312c;background:#f1f6f3;min-height:90vh;display:grid;place-items:center}
main{width:min(22rem,86vw);background:white;border:1px solid #c4dad0;border-radius:12px;padding:2rem}
h1{margin-top:0} label{display:grid;gap:.4rem;margin:.9rem 0} input,button{font:inherit;padding:.6rem} button{background:#006c58;color:#fff;border:0;border-radius:6px}
nav{display:flex;flex-wrap:wrap;gap:1rem;margin-top:1rem}a{color:#006c58} #lang{position:absolute;right:16px;top:14px;color:#006c58;background:white;border:1px solid #d3dfe7;cursor:pointer}
</style><button id="lang">English</button><main><h1>${brand}</h1><p>${prefix==="/admin"?"管理员登录":"协作登录"}</p>
<form id="login"><label>用户名<input name="user" autocomplete="username" maxlength="63" required></label>
<label>密码<input name="password" type="password" autocomplete="current-password" maxlength="1024" required></label>
<button>登录</button></form><p id="message" role="status">${forbidden?"当前账号没有管理权限。":""}</p>
<nav>${prefix?'<a href="/">PollyHub ↗</a>':'<a href="/explore">公开数据库</a><a href="/signup">注册 / 申请账号</a>'}</nav></main><script>
const form=document.querySelector("#login"), message=document.querySelector("#message"),button=form.querySelector("button");
const lang=document.querySelector("#lang");
let en=document.cookie.split("; ").includes("pollydb_locale=en");
function language(){
  document.documentElement.lang=en?"en":"zh-CN";
  lang.textContent=en?"中文":"English";
  document.querySelector("main p").textContent=en?"${prefix==="/admin"?"Administrator sign-in":"Contributor sign-in"}":"${prefix==="/admin"?"管理员登录":"协作登录"}";
  const labels=document.querySelectorAll("#login label");
  labels[0].firstChild.data=en?"Username":"用户名";labels[1].firstChild.data=en?"Password":"密码";
  button.textContent=en?"Sign in":"登录";
  document.querySelectorAll("nav a:not([href='/'])").forEach((a,i)=>a.textContent=(en?["Explore","Sign up"]:["公开数据库","注册 / 申请账号"])[i]);
}
lang.onclick=()=>{en=!en;language();document.cookie="pollydb_locale="+document.documentElement.lang+"; Max-Age=31536000; Path=/; SameSite=Lax"};
language();
form.onsubmit=async event=>{
  event.preventDefault();button.disabled=true;message.textContent="";
  try{
    const db=new URLSearchParams(location.search).get("db");
    const suffix=db?"?db="+encodeURIComponent(db):"";
    const response=await fetch("${prefix}/api/login"+suffix,{
      method:"POST",headers:{"Content-Type":"application/json","X-Studio":"query"},
      body:JSON.stringify(Object.fromEntries(new FormData(form)))
    });
    if(!response.ok){
      const result=await response.json();
      throw Error(en?(result.pending?"Awaiting administrator approval.":"Sign-in failed. Check your credentials and access."):result.error);
    }
    if(location.pathname==="/login")location.replace("/"+suffix);else location.reload();
  }catch(error){message.textContent=error.message}
  finally{button.disabled=false}
};
</script></html>`;
}
