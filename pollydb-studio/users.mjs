import {studioEnv} from "./runtime-config.mjs";
import {namespaceName,group,lockedNamespace} from "./namespaces.mjs";
import {writeAccount} from "./management.mjs";
import {grantDatabase,roleFor,validName,invalidateSessions} from "./access.mjs";
import {identifier} from "./repository.mjs";

const roles=["reader","writer","admin"];
const enabled=value=>["1","t","true"].includes(String(value));
const fail=(error,status=400)=>({error,status});

export async function manageUsers(db,actor,body=null,write=writeAccount){
  if(body?.op==="create"){
    if(!namespaceName(body.user)||body.user.includes("."))return fail("用户名不可用");
    return lockedNamespace(body.user,()=>account(db,actor,body,write));
  }
  return account(db,actor,body,write);
}
async function account(db,actor,body,write){
  const database=db.name||studioEnv.STUDIO_AUTH_DATABASE;
  const grants=db.name||grantDatabase();
  async function run(sql,params=[]){
    const result=await db.query(sql,params);
    if(!result.ok)throw Error("Account operation failed");
    return result.rows||[];
  }
  const [current]=await run("SELECT current_database() AS db_name");
  if(!validName(database)||(current.db_name??current.DB_NAME)!==database)throw Error("Database mismatch");
  const memberships=await run("SELECT * FROM POLLY_GRANTS('"+grants+"')");
  const users=[];
  for(const row of await run("SELECT rolname,rolsuper,rolcanlogin FROM pg_catalog.pg_roles")){
    const user=row.rolname??row.ROLNAME;
    if(!validName(user)||user==="polly.system")continue;
    const system=enabled(row.rolsuper??row.ROLSUPER);
    users.push({user,enabled:enabled(row.rolcanlogin??row.ROLCANLOGIN),role:system?"sysadmin":roleFor(memberships,user)||"none",
      protected:system||user===actor||user===studioEnv.STUDIO_DB_USER});
  }
  if(body===null)return {database,users:users.sort((a,b)=>a.user.localeCompare(b.user))};
  const {op,user,password,role}=body;
  if(!validName(user)||!/^[A-Za-z0-9_-]+$/.test(user))return fail("用户名仅支持字母、数字、下划线和短横线");
  const target=users.find(item=>item.user===user);
  if(op==="create"){
    if(group(user)||users.some(u=>u.user.toLowerCase()===user.toLowerCase()))return fail("用户名已存在",409);
  }else if(!target||target.protected)return fail("此账号受保护或不存在",403);
  if(op==="create"||op==="password"){
    const length=typeof password==="string"?Buffer.byteLength(password):0;
    if(length<12||length>1024||password.includes("\0"))return fail("密码长度须为 12 至 1024 字节");
    try{
      await write((op==="create"?"CREATE":"ALTER")+" USER "+identifier(user)+" WITH PASSWORD $1",[password]);
    }catch(error){
      if(error.message==="Username already exists")return fail("用户名已存在",409);
      throw error;
    }
    if(op==="password")invalidateSessions(user);
  }else if(op==="enable"||op==="disable"){
    const login=op==="enable";
    if(target.enabled!==login){
      await write("ALTER USER "+identifier(user)+(login?" LOGIN":" NOLOGIN"));
    }
    if(!login)invalidateSessions(user);
  }else if(op==="grant"){
    if(!roles.includes(role)&&role!=="none")return fail("无效的数据库角色");
    if(target.role!==body.previous)return fail("权限已变更，请刷新后重试",409);
    if(role===target.role)return {ok:true};
    const revoke=role==="none";
    const chosen=revoke?target.role:role;
    if(!roles.includes(chosen))return fail("无效的数据库角色");
    await write((revoke?"REVOKE ":"GRANT ")+chosen.toUpperCase()+" ON DATABASE "+identifier(grants)+
      (revoke?" FROM ":" TO ")+identifier(user));
    invalidateSessions(user);
  }else return fail("无效的用户操作");
  return {ok:true};
}
