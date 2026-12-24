// Real named-mode daemon with throwaway Meta. No Workbench registration or
// access to the local Studio instance. Requires polly, pollyd and psql 16+.
// Set TEST_VHTTPD for the native scoped PostgreSQL integration checks.
import {execFileSync,spawn} from "node:child_process";
import {existsSync,mkdtempSync,rmSync,writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {randomBytes} from "node:crypto";
import {createServer} from "node:net";
import {once} from "node:events";
import {setTimeout as sleep} from "node:timers/promises";
import assert from "node:assert/strict";

const dir=mkdtempSync(join(tmpdir(),"studio-schema-test-"));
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
let service,pool;
delete process.env.STUDIO_SCOPED_READ_SOCKET;
delete process.env.STUDIO_SCOPED_WRITE_SOCKET;
try{
  const port=await freePort(),http=await freePort();

  const data=join(dir,"studio-data");
  run(cli,["init",data]);
  const sql=(branch,statement)=>run(cli,["sql",data,branch,statement]);
  sql("main","CREATE TABLE item (id INTEGER PRIMARY KEY, price INTEGER)");
  sql("main","INSERT INTO item VALUES (1,100)");
  const second=join(dir,"secondary");
  run(cli,["init",second]);
  run(cli,["sql",second,"main","CREATE TABLE another (id INTEGER PRIMARY KEY)"]);
  run(daemon,["auth-bootstrap","studio_admin"],admin+"\n");
  service=spawn(daemon,["--db","studio=pollytree:"+data,"--db","secondary=pollytree:"+second,"--pg-port",port,"--http-addr","127.0.0.1:"+http],{env,stdio:"ignore"});
  const psql=(sql,user="studio_admin",password=admin,database="studio")=>execFileSync("psql",
    ["-XwqAt","-v","ON_ERROR_STOP=1","-F","\t","-h","127.0.0.1","-p",port,"-U",user,"-d",database,"-c",sql],
    {encoding:"utf8",timeout:6000,env:{...env,PGPASSWORD:password},stdio:"pipe"}).trim();
  for(let n=0;n<50;n++){
    if(service.exitCode!==null)throw Error("named pollyd failed to start");
    try{if(psql("SELECT 1")==="1")break}catch{}
    await sleep(120);
  }
  const pass=join(dir,"pass");
  writeFileSync(pass,"127.0.0.1:"+port+":postgres:studio_admin:"+admin+"\n",{mode:0o600});
  Object.assign(process.env,{STUDIO_STATE_DIR:dir,STUDIO_AUTH_PGPORT:port,STUDIO_DB_USER:"studio_admin",STUDIO_MANAGEMENT_PASSFILE:pass,STUDIO_PG_CLIENT:process.env.TEST_STUDIO_PG||join(process.cwd(),"build/studio-pg")});
  const {postgres}=await import('../../pollydb-studio/pg-connection.mjs');
  const {inBranch}=await import('../../pollydb-studio/repository.mjs');
  const databaseOID=name=>psql("SELECT oid FROM pg_catalog.pg_database WHERE datname='"+name+"'");
  const db={...postgres("studio",databaseOID("studio")),direct:true};
  if(process.env.TEST_PARSER){
    for(const fields of ["a.*,a.id","a.id,a.*","*,a.id"]){
      assert.throws(()=>psql("SELECT "+fields+" FROM item a"),/wildcard must be the only select item/);
      assert.equal(psql("SELECT 1"),"1");
    }
    assert.throws(()=>psql("SELECT b.*,d.oid,d.datname FROM POLLY_BRANCHES() b JOIN pg_catalog.pg_database d ON d.datname=current_database()"),/wildcard must be the only select item/);
    assert.equal(psql("SELECT 1"),"1");
    console.log("Mixed wildcard handled without losing the server");
  }
  if(process.env.TEST_VHTTPD){
    const portVHTTPD=await freePort(),portAdmin=await freePort();
    writeFileSync(join(dir,"app.mjs"),'export default ctx=>ctx.text("ok",200)');
    writeFileSync(join(dir,"vhttpd.toml"),`version=2
[listeners.app]
protocol="http"
transport="tcp"
host="127.0.0.1"
port=${portVHTTPD}
[listeners.admin]
protocol="http"
transport="tcp"
host="127.0.0.1"
port=${portAdmin}
[control]
listener="listener:admin"
token="${randomBytes(32).toString("hex")}"
[resources.db.studio]
kind="pgsql"
host="127.0.0.1"
port=${port}
username="studio_admin"
password="${admin}"
database="studio"
pool_size=2
options={socket="scope.sock",scoped_reads="true",scoped_writes="true"}
[engines.app]
kind="vjsx"
entry="app.mjs"
resources=["resource:db/studio"]
[adapters.app]
kind="http-handler"
engine="engine:app"
[[pipelines]]
id="app"
ingress="listener:app"
match.paths=["*"]
egress="adapter:app"
`,{mode:0o600});
    process.env.STUDIO_SCOPED_READ_SOCKET=join(dir,"scope.sock");
    process.env.STUDIO_SCOPED_WRITE_SOCKET=process.env.STUDIO_SCOPED_READ_SOCKET;
    pool=spawn(process.env.TEST_VHTTPD,["--config","vhttpd.toml"],{cwd:dir,stdio:["ignore","ignore","inherit"]});
    for(let i=0;i<80&&!existsSync(process.env.STUDIO_SCOPED_READ_SOCKET);i++)await sleep(50);
    assert.ok(existsSync(process.env.STUDIO_SCOPED_READ_SOCKET));
    const secondary={...postgres("secondary",databaseOID("secondary")),direct:true};
    const {tables}=await import("../../pollydb-studio/catalog.mjs");
    const read=(database,branch,fn)=>inBranch(database,branch,fn,{readOnly:true});
    const names=async q=>(await tables(q)).map(t=>t.name);
    await db.transaction(async tx=>{
      assert.equal(tx.preparedBranch,true,"expected pooled handshake");
      assert.ok((await tx.query("SELECT 1")).ok);
    },{branchSetup:true,branch:"main"});
    assert.deepEqual(await read(db,"main",names),["item"]);
    assert.deepEqual(await read(secondary,"main",names),["another"]);
    await assert.rejects(read(db,"main",q=>q("SELECT * FROM missing_table")));
    await assert.rejects(read({...postgres("studio","1"),direct:true},"main",names));
    await assert.rejects(read(db,"missing_branch",names));
    await assert.rejects(read(db,"main",q=>q("SELECT 1; SELECT 2")));
    assert.deepEqual(await read(db,"main",names),["item"]);
    const {createBranch}=await import("../../pollydb-studio/repository.mjs");
    await inBranch(db,"main",q=>createBranch(q,"pooled","main"));
    await inBranch(db,"pooled",q=>q("UPDATE item SET price=500 WHERE id=1"));
    const price=async q=>Number(Object.values((await q("SELECT price FROM item WHERE id=1")).rows[0])[0]);
    for(let i=0;i<3;i++){
      assert.deepEqual(await Promise.all([read(db,"pooled",price),read(db,"main",price),read(secondary,"main",names)]),[500,100,["another"]]);
    }
    await assert.rejects(read(db,"main",q=>q("UPDATE item SET price=99 WHERE id=1")));
    assert.equal(await read(db,"main",price),100);
    const branchDB=oid=>postgres("studio",oid);
    await branchDB(databaseOID("studio")).transaction(async tx=>{
      assert.equal(tx.preparedBranch,true,"expected native write lease");
      assert.ok((await tx.query("UPDATE item SET price=501 WHERE id=1")).ok);
      tx.setCommitMessage("native pooled write");
    },{branchSetup:true,branch:"pooled",readOnly:false});
    const recorded=await read(db,"pooled",q=>q("SELECT * FROM POLLY_LOG('pooled',1)"));
    assert(Object.values(recorded.rows[0]).includes("native pooled write"));
    await assert.rejects(inBranch(db,"pooled",async q=>{
      await q("UPDATE item SET price=502 WHERE id=1");
      await q("INSERT INTO item VALUES (1,777)");
    }));
    await assert.rejects(inBranch(db,"pooled",async q=>{
      await q("UPDATE item SET price=503 WHERE id=1");
      await q.setCommitMessage("this must roll back");
      throw Error("cancel transaction");
    }));
    await assert.rejects(inBranch(db,"pooled",q=>q("SWITCH BRANCH main")));
    await assert.rejects(inBranch(db,"pooled",q=>q("SELECT 1; COMMIT")));
    assert.equal(await read(db,"pooled",price),501);
    assert.equal(await read(db,"main",price),100);
    assert.deepEqual(await read(secondary,"main",names),["another"]);
    const {bridge}=await import("../../pollydb-studio/bridge.mjs");
    await bridge(process.env.STUDIO_PG_CLIENT,["--vhttpd-wire",process.env.STUDIO_SCOPED_WRITE_SOCKET],{},async send=>{
      const scope={mode:"db_scoped_write",database:"studio",database_oid:databaseOID("studio"),branch:"pooled"};
      const start=await send({...scope,op:"begin",timeout_ms:200});
      assert.ok(start.ok);
      const session_id=start.session_id;
      const differentBranch=await send({...scope,branch:"main",op:"commit",session_id});
      assert.equal(differentBranch.ok,false);
      const wrongMode=await send({...scope,mode:"db_scoped_read",op:"commit",session_id});
      assert.equal(wrongMode.ok,false);
      assert.ok((await send({...scope,op:"query",session_id,sql:"UPDATE item SET price=504 WHERE id=1"})).ok);
      await sleep(400);
      assert.equal((await send({...scope,op:"commit",session_id})).ok,false);
    });
    assert.equal(await read(db,"pooled",price),501);
    await assert.rejects(inBranch(db,"pooled",async q=>{
      await q("UPDATE item SET price=505 WHERE id=1");
      await inBranch(db,"pooled",winner=>winner("UPDATE item SET price=506 WHERE id=1"));
    }));
    assert.equal(await read(db,"pooled",price),506);
    assert.equal(await read(db,"main",price),100);
    console.log("Native writes preserve commit messages and roll back on SQL errors, expiry and competing commits");
    const {index}=await read(db,"main",async q=>({index:(await tables(q))[0].keys}));
    assert.deepEqual(index,["id"]);
    // A pinned reader must not see another connection's DDL until COMMIT.
    await read(db,"main",async q=>{
      assert.deepEqual(await names(q),["item"]);
      await inBranch(db,"main",w=>w("CREATE TABLE catalog_probe (id INTEGER PRIMARY KEY)"));
      assert.deepEqual(await names(q),["item"]);
    });
    assert.deepEqual(await read(db,"main",names),["catalog_probe","item"]);
    await inBranch(db,"main",async q=>{
      assert.deepEqual(await names(q),["catalog_probe","item"]);
      await q("DROP TABLE catalog_probe");
      assert.deepEqual(await names(q),["item"]);
    });
    assert.deepEqual(await read(db,"main",names),["item"]);
    console.log("Pooled reads, concurrent branches, catalog isolation, read-only guard and error recovery OK");
  }
  const {commitSchema,schemaDiff}=await import('../../pollydb-studio/schema-history.mjs');
  const {ddl}=await import('../../pollydb-studio/schema.mjs');
  const changes=[
    {action:"createSchema",schema:"lab"},
    {action:"createTable",columns:[{name:"id",type:"INTEGER",key:true},{name:"cost",type:"DECIMAL(12,2)"}]},
    {action:"addColumn",columns:[{name:"note",type:"VARCHAR",length:50}]},
    {action:"renameColumn",column:"note",next:"memo"},
    {action:"createIndex",index:"memo_ix",fields:["memo"]},
    {action:"dropIndex",index:"memo_ix"},
    {action:"dropColumn",column:"memo"},
    {action:"renameTable",next:"renamed"},
    {action:"dropTable",name:"renamed"},
    {action:"dropSchema",schema:"lab"}
  ];
  let start;
  for(const change of changes){
    const spec={schema:"lab",name:"notes",...change};
    const parent=await inBranch(db,"main",async(q,id)=>{
      start??=id;
      await commitSchema(q,1,id,spec,ddl(spec));return id;
    });
    await inBranch(db,"main",async(q,id)=>{
      const d=await schemaDiff(q,1,"main",parent,id);
      assert.ok(d?.length,spec.action);
      if(spec.action.startsWith("rename"))assert.equal(d[0].action,"修改");
      if(spec.action==="createTable")assert.ok(d.some(x=>x.after?.includes("NUMERIC(12,2)")));
      if(spec.action==="addColumn")assert.match(d[0].after,/VARCHAR\(50\)/);
      const r=await schemaDiff(q,1,"main",id,parent);
      assert.deepEqual(d.map(x=>x.before),r.map(x=>x.after));
      assert.equal(await schemaDiff(q,2,"main",parent,id),null);
      if(spec.action==="createIndex")assert.ok((await schemaDiff(q,1,"main",start,id)).some(x=>x.kind==="索引"));
    });
  }
  const {testCollaboration}=await import("./collaboration.mjs");
  await testCollaboration(db);
  console.log("Studio schema changes, reverse diff, ranges and database isolation OK");
}finally{
  delete process.env.STUDIO_SCOPED_READ_SOCKET;
  delete process.env.STUDIO_SCOPED_WRITE_SOCKET;
  if(pool&&pool.exitCode===null){
    pool.kill();
    await once(pool,"exit");
  }
  if(service&&service.exitCode===null){const stopped=once(service,"exit");service.kill();await stopped}
  rmSync(dir,{recursive:true,force:true});
}
