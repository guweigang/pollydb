import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {manageUsers} from "../../pollydb-studio/users.mjs";
import {saveRecord,dataDirectory,fetchRecord} from "../../pollydb-studio/access.mjs";

const state=fs.mkdtempSync(path.join(os.tmpdir(),"studio-account-test-"));
Object.assign(process.env,{STUDIO_STATE_DIR:state,STUDIO_AUTH_DATABASE:"studio",STUDIO_GRANT_DATABASE:"studio-data",STUDIO_DB_USER:"service"});
const changes=[];
const db={async query(sql,args){
  if(sql.startsWith("SELECT current_database"))return {ok:true,rows:[{db_name:"studio"}]};
  if(sql==="SELECT * FROM POLLY_GRANTS('studio-data')")return {ok:true,rows:[{USER_NAME:"alice",ROLE:"reader"}]};
  if(sql.startsWith("SELECT rolname"))return {ok:true,rows:["root","service","alice","inactive","polly.system"].map(rolname=>({rolname,rolsuper:rolname==="root",rolcanlogin:rolname!=="inactive"}))};
  assert.fail("Unexpected business connection statement: "+sql);
}};
const write=async(sql,args=[])=>{
  assert.ok(!sql.startsWith("SELECT"));
  changes.push([sql,args]);
};
const call=body=>manageUsers(db,"root",body,write);
try{
  const {users}=await call();
  assert.equal(users.find(u=>u.user==="alice").role,"reader");
  const password="test'only $1 abc";
  for(const user of ["root","service","missing"])assert.equal((await call({op:"password",user,password})).status,403);
  assert.equal((await call({op:"create",user:'abc"; --',password})).status,400);
  assert.equal((await call({op:"create",user:"bob",password:"short"})).status,400);
  assert.equal(users.length,4);
  assert.equal(users.find(u=>u.user==="inactive").enabled,false);
  assert.equal((await call({op:"create",user:"inactive",password})).status,409);
  for(const user of ["root","service","missing"])for(const op of ["disable","enable"])
    assert.equal((await call({op,user})).status,403);
  const grant={op:"grant",user:"alice",previous:"reader"};
  assert.equal((await call({...grant,role:"sysadmin"})).status,400);
  assert.equal((await call({...grant,previous:"admin",role:"none"})).status,409);
  assert.equal(changes.length,0);
  await call({op:"create",user:"bob",password});
  assert.deepEqual(changes.pop(),['CREATE USER "bob" WITH PASSWORD $1',[password]]);
  const dir=dataDirectory("sessions"),key="a".repeat(64);
  saveRecord(dir,key,{user:"alice"});
  await call({op:"disable",user:"alice"});
  assert.equal(changes.pop()[0],'ALTER USER "alice" NOLOGIN');
  assert.equal(fetchRecord(dir,key),null);
  await call({op:"enable",user:"inactive"});
  assert.equal(changes.pop()[0],'ALTER USER "inactive" LOGIN');
  saveRecord(dir,key,{user:"alice"});
  await call({op:"password",user:"alice",password});
  assert.deepEqual(changes.pop(),['ALTER USER "alice" WITH PASSWORD $1',[password]]);
  assert.equal(fetchRecord(dir,key),null);
  for(const role of ["writer","admin","none"]){
    saveRecord(dir,key,{user:"alice"});
    await call({...grant,role,database:"elsewhere"});
    assert.equal(changes.pop()[0],role==="none"?'REVOKE READER ON DATABASE "studio-data" FROM "alice"':'GRANT '+role.toUpperCase()+' ON DATABASE "studio-data" TO "alice"');
    assert.equal(fetchRecord(dir,key),null);
  }
  console.log("Account SQL, role checks and session invalidation OK");
}finally{fs.rmSync(state,{recursive:true,force:true})}
