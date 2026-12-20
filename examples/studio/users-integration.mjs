// Real named-mode daemon with throwaway Meta. No Workbench registration or
// access to the local Studio instance. Requires polly, pollyd and psql 16+.
import {execFileSync,spawn} from "node:child_process";
import {mkdtempSync,writeFileSync,rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {randomBytes} from "node:crypto";
import {createServer} from "node:net";
import {once} from "node:events";
import {setTimeout as sleep} from "node:timers/promises";
import assert from "node:assert/strict";
import {manageUsers} from "../../pollydb-studio/users.mjs";
import {verifyLogin} from "../../pollydb-studio/access.mjs";

const dir=mkdtempSync(join(tmpdir(),"studio-user-test-"));
const daemon=process.env.TEST_POLLYD||"build/pollyd";
const admin=randomBytes(20).toString("hex");
const env={...process.env,POLLYTREE_META_DIR:join(dir,"meta"),PGSSLMODE:"disable"};
const run=(cmd,args,input)=>execFileSync(cmd,args,{env,input,stdio:["pipe","pipe","pipe"]});
async function freePort(){
  const server=createServer().listen(0,"127.0.0.1");
  await once(server,"listening");
  const port=server.address().port;
  server.close();await once(server,"close");
  return String(port);
}
let service;
try{
  const port=await freePort(),http=await freePort();
  const passfile=join(dir,"pgpass");
  const data=join(dir,"studio-data");
  run("build/polly",["init",data]);
  run(daemon,["auth-bootstrap","studio_admin"],admin+"\n");
  writeFileSync(passfile,"127.0.0.1:"+port+":postgres:studio_admin:"+admin+"\n",{mode:0o600});
  Object.assign(process.env,{STUDIO_AUTH_DATABASE:"studio",STUDIO_GRANT_DATABASE:"studio-data",
    STUDIO_DB_USER:"studio_admin",STUDIO_LOCAL_SYSADMIN:"studio_admin",STUDIO_STATE_DIR:join(dir,"state"),
    STUDIO_AUTH_PGPORT:port,STUDIO_MANAGEMENT_PASSFILE:passfile});
  service=spawn(daemon,["--db","studio=pollytree:"+data,"--pg-port",port,"--http-addr","127.0.0.1:"+http],{env,stdio:"ignore"});
  const psql=(sql,user="studio_admin",password=admin,database="studio")=>execFileSync("psql",
    ["-XwqAt","-v","ON_ERROR_STOP=1","-F","\t","-h","127.0.0.1","-p",port,"-U",user,"-d",database,"-c",sql],
    {encoding:"utf8",timeout:6000,env:{...env,PGPASSWORD:password},stdio:"pipe"}).trim();
  for(let n=0;n<50;n++){
    if(service.exitCode!==null)throw Error("named pollyd failed to start");
    try{if(psql("SELECT 1")==="1")break}catch{}
    await sleep(120);
  }
  assert.equal(psql("SELECT current_database()"),"studio");
  const db={async query(sql){
    const keys=sql.includes("current_database")?["db_name"]:sql.includes("POLLY_GRANTS")?["user_name","database_name","role"]:["rolname","rolsuper","rolcanlogin"];
    const out=psql(sql);
    return {ok:true,rows:out?out.split("\n").map(line=>Object.fromEntries(line.split("\t").map((x,i)=>[keys[i],x]))):[]};
  }};
  const user="compat_guest",password=randomBytes(20).toString("hex")+" ' \\ :test $1 中文";
  const change=body=>manageUsers(db,"studio_admin",{user,...body});
  assert.equal((await change({op:"create",password})).ok,true);
  assert.equal((await change({op:"create",password})).status,409);
  assert.equal((await change({op:"grant",previous:"none",role:"reader"})).ok,true);
  assert.equal(await verifyLogin(user,password),"reader");
  assert.throws(()=>psql("SELECT 1",user,password,"postgres"));
  assert.equal((await change({op:"disable"})).ok,true);
  await assert.rejects(verifyLogin(user,password));
  const account=async()=>(await manageUsers(db,"studio_admin")).users.find(u=>u.user===user);
  assert.equal((await account()).enabled,false);
  assert.equal((await account()).role,"reader");
  assert.equal((await change({op:"enable"})).ok,true);
  assert.equal((await account()).enabled,true);
  assert.equal(await verifyLogin(user,password),"reader");
  const fresh=randomBytes(20).toString("hex");
  assert.equal((await change({op:"password",password:fresh})).ok,true);
  await assert.rejects(verifyLogin(user,password));
  assert.equal(await verifyLogin(user,fresh),"reader");
  assert.equal((await change({op:"grant",previous:"reader",role:"none"})).ok,true);
  await assert.rejects(verifyLogin(user,fresh));
  assert.equal(psql("SELECT current_database()"),"studio");
  console.log("Named-mode creation, grant, login, management denial, password reset and revoke OK");
}finally{
  if(service&&service.exitCode===null){service.kill();await once(service,"exit")}
  rmSync(dir,{recursive:true,force:true});
}
