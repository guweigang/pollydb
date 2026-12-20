// Real named-mode daemon with throwaway Meta. No Workbench registration or
// access to the local Studio instance. Requires polly, pollyd and psql 16+.
import {execFileSync,spawn} from "node:child_process";
import {mkdtempSync,rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {randomBytes} from "node:crypto";
import {createServer} from "node:net";
import {once} from "node:events";
import {setTimeout as sleep} from "node:timers/promises";
import assert from "node:assert/strict";

const dir=mkdtempSync(join(tmpdir(),"studio-compare-test-"));
const cli=process.env.TEST_POLLY||"build/polly";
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

  const data=join(dir,"studio-data");
  run(cli,["init",data]);
  const sql=(branch,statement)=>run(cli,["sql",data,branch,statement]);
  sql("main","CREATE TABLE item (id INTEGER PRIMARY KEY, price INTEGER)");
  sql("main","INSERT INTO item VALUES (1,100)");
  run(cli,["create-branch",data,"feature/test","main"]);
  sql("main","UPDATE item SET price=101 WHERE id=1");
  sql("feature/test","UPDATE item SET price=102 WHERE id=1");
  sql("feature/test","INSERT INTO item VALUES (2,200)");
  const pair="main...feature/test";
  const local=JSON.parse(run(cli,["compare",data,pair,"--json"]));
  assert.equal(local.status,"diverged");
  assert.equal(local.ahead_by,2);
  assert.equal(local.behind_by,1);
  run(cli,["create-branch",data,"merged","main"]);
  run(cli,["create-branch",data,"side","main"]);
  sql("merged","INSERT INTO item VALUES (3,300)");
  sql("side","INSERT INTO item VALUES (4,400)");
  run(cli,["merge-branch",data,"merged","side"]);
  const merged=JSON.parse(run(cli,["compare",data,"main...merged","--json"]));
  assert.equal(merged.ahead_by,3);
  assert.equal(merged.behind_by,0);
  assert.equal(merged.commits.at(-1).parents.length,2);
  assert.equal(new Set(merged.commits.map(c=>c.sha)).size,3);
  for(const strategy of ["ours","theirs"]){
    run(cli,["create-branch",data,strategy,"main"]);
    const merge=["merge-branch",data,strategy,"feature/test"];
    assert.throws(()=>run(cli,merge));
    run(cli,[...merge,strategy]);
    const resolved=JSON.parse(run(cli,["compare",data,"feature/test..."+strategy,"--json"]));
    assert.equal(resolved.behind_by,0);
    assert.equal(resolved.head_commit.parents.length,2);
  }
  const secondary=join(dir,"secondary");
  run(cli,["init",secondary]);
  run(cli,["sql",secondary,"main","CREATE TABLE item (id INTEGER PRIMARY KEY, price INTEGER)"]);
  run(cli,["sql",secondary,"main","INSERT INTO item VALUES (1,100)"]);
  run(cli,["create-branch",secondary,"current_test","main"]);
  run(cli,["sql",secondary,"current_test","INSERT INTO item VALUES (5,500)"]);
  execFileSync(join(process.cwd(),cli),["merge","current_test"],{cwd:secondary,env,stdio:"pipe"});
  const current=JSON.parse(run(cli,["compare",secondary,"current_test...main","--json"]));
  assert.equal(current.head_commit.parents.length,2);

  run(daemon,["auth-bootstrap","studio_admin"],admin+"\n");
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
  const url="http://127.0.0.1:"+http+"/repos/pollytree/studio";
  assert.equal((await fetch(url+"/compare/"+pair)).status,401);
  env.POLLYHUB_TOKEN=psql("CREATE TOKEN compare_test UNTIL '"+new Date(Date.now()+3600000).toISOString().split(".")[0]+"Z'",undefined,undefined,"postgres");
  const remote=JSON.parse(run(cli,["remote","compare",url,pair,"--json"]));
  assert.equal(remote.status,local.status);
  assert.deepEqual(remote.commits.map(c=>c.sha),local.commits.map(c=>c.sha));
  assert.equal(remote.merge_base_commit.sha,local.merge_base_commit.sha);
  const get=path=>fetch(url+"/compare/"+path,{headers:{authorization:"Bearer "+env.POLLYHUB_TOKEN}});
  const byId=await (await get(local.base_commit.sha+"..."+local.head_commit.sha)).json();
  assert.equal(byId.ahead_by,2);
  assert.equal(byId.behind_by,1);
  const page=await (await get(pair+"?per_page=1&page=2")).json();
  assert.equal(page.commits.length,1);
  assert.equal(page.commits[0].sha,local.head_commit.sha);
  assert.equal(page.total_commits,2);
  assert.equal((await get("main...missing")).status,404);
  assert.equal((await get("main...main?page=0")).status,422);
  console.log("Local and authenticated remote CLI, divergence, pagination and access checks passed");
}finally{
  if(service&&service.exitCode===null){service.kill();await once(service,"exit")}
  rmSync(dir,{recursive:true,force:true});
}
