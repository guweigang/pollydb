// Real named-mode daemon with throwaway Meta. No Workbench registration or
// access to the local Studio instance. Requires polly, pollyd and psql 16+.
import {execFileSync,spawn} from "node:child_process";
import {mkdtempSync,readdirSync,rmSync} from "node:fs";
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
let service,listener;
try{
  const port=await freePort(),http=await freePort();

  const data=join(dir,"studio-data");
  run(cli,["init",data]);
  const sql=(branch,statement)=>run(cli,["sql",data,branch,statement]);
  sql("main","CREATE TABLE item (id INTEGER PRIMARY KEY, price INTEGER)");
  sql("main","INSERT INTO item VALUES (1,100)");
  run(daemon,["auth-bootstrap","studio_admin"],admin+"\n");
  run(daemon,["attach","studio",data]);
  const hook=await freePort();
  const {writeFileSync}=await import("node:fs");
  writeFileSync(join(dir,"db.toml"),`pg_port = ${port}
http_addr = "127.0.0.1:${http}"
[studio]
database = "studio"
state_dir = "${dir}"
port = ${hook}
`);
  service=spawn(daemon,["--config",join(dir,"db.toml")],{env,stdio:["ignore","ignore","inherit"]});
  const psql=(sql,user="studio_admin",password=admin,database="studio")=>execFileSync("psql",
    ["-XwqAt","-v","ON_ERROR_STOP=1","-F","\t","-h","127.0.0.1","-p",port,"-U",user,"-d",database,"-c",sql],
    {encoding:"utf8",timeout:6000,env:{...env,PGPASSWORD:password},stdio:"pipe"}).trim();
  for(let n=0;n<50;n++){
    if(service.exitCode!==null)throw Error("named pollyd failed to start");
    try{if(psql("SELECT 1")==="1")break}catch{}
    await sleep(120);
  }
  const pass=join(dir,"pass");
  writeFileSync(pass,"127.0.0.1:"+port+":*:studio_admin:"+admin+"\n",{mode:0o600});
  Object.assign(process.env,{STUDIO_STATE_DIR:dir,STUDIO_AUTH_PGPORT:port,STUDIO_DB_USER:"studio_admin",STUDIO_MANAGEMENT_PASSFILE:pass,STUDIO_PG_CLIENT:process.env.TEST_STUDIO_PG||join(process.cwd(),"build/studio-pg")});
  const {postgres}=await import('../../pollydb-studio/pg-connection.mjs');
  const {inBranch}=await import('../../pollydb-studio/repository.mjs');
  Object.assign(process.env,{STUDIO_PUBLICATION_DIR:join(dir,"publications"),STUDIO_AUTH_DATABASE:"studio",STUDIO_LOCAL_SYSADMIN:"studio_admin"});
  delete process.env.STUDIO_SCOPED_READ_SOCKET;
  const {databaseFork,reviewEvent}=await import("../../pollydb-studio/database-forks.mjs");
  const {accessibleDatabases}=await import("../../pollydb-studio/databases.mjs");
  const {reviewStore}=await import("../../pollydb-studio/reviews.mjs");
  const {activeIdentity}=await import("../../pollydb-studio/access.mjs");
  const pool=postgres("studio"),user="studio_admin",identity=await activeIdentity(pool,user);
  const find=async n=>(await accessibleDatabases(pool,user,true,true,n))[0];
  const up=await find("studio");
  async function action(db,body,status=200){
    const ctx={bodyText:()=>JSON.stringify(body),jsonBody:()=>body,runtime:{db:pool},json:(r,s)=>{assert.equal(s,status,JSON.stringify(r));return r}};
    return databaseFork(ctx,{post:true,user,identity,systemAdmin:true,db,role:"admin"});
  }
  async function migrationPreview(db,status=200,actor=identity){
    const ctx={queryParam:()=> "legacy-preview",runtime:{db:pool},
      json:(result,code)=>{assert.equal(code,status,JSON.stringify(result));return result}};
    return databaseFork(ctx,{get:true,user,identity:actor,systemAdmin:true,db,role:"admin"});
  }
  psql("CREATE TABLE docs (id INTEGER PRIMARY KEY, val BLOB)");
  psql("INSERT INTO docs VALUES(1,X'00FF')");
  const main=db=>inBranch(db,"main",async(q,h)=>h,{readOnly:true});
  const before=await main(up);
  await action(up,{op:"create",head:before,name:"copied"});
  const fork=await find("copied");
  assert.equal(await main(fork),before);
  const local=sql=>psql(sql,user,admin,"copied");
  assert.equal(local("SELECT POLLY_BLOB_HEX(val,CAST(0 AS INTEGER),CAST(2 AS INTEGER)) FROM docs"),"00ff");
  local("UPDATE item SET price=105 WHERE id=1");
  const head=await main(fork);
  const plan=await action(fork,{op:"preview",head});
  assert.equal(plan.targetHead,before);
  const input={op:"submit",head,targetHead:before,title:"Test",comment:""};
  await action(fork,{...input,targetHead:"invalid"},409);
  const pr=await action(fork,input);
  assert.equal(pr.status,"pending");
  assert.equal(psql("SELECT price FROM item"),"100");
  const store=reviewStore(up.scope);
  const decision={id:pr.id,head:before,sourceHead:head,version:1,action:"approved",choices:{}};
  const {tables}=await import("../../pollydb-studio/catalog.mjs");
  const commented=await inBranch(up,"main",q=>store.reviewAction(q,{...decision,action:"comment",text:"Check price",table:plan.summary.find(t=>t.name==="public.item").table,side:"source",page:0,key:'["1"]',field:"price"},{user,identity,guest:false},()=>tables(q)));
  decision.version=commented.version;
  const approved=await inBranch(up,"main",q=>store.reviewAction(q,decision,{user,identity,guest:false}));
  const httpModule=await import("node:http");
  let deliveries=0;
  listener=httpModule.createServer(async(req,res)=>{
    deliveries++;
    let key="";
    for await(const chunk of req)key+=chunk;
    await reviewEvent({runtime:{db:pool},bodyText:()=>key,json:(data,status)=>{res.writeHead(status);res.end(JSON.stringify(data))}});
  }).listen(+hook,"127.0.0.1");
  await once(listener,"listening");
  async function waitFor(test){
    for(let i=0;i<120;i++){
      const r=store.tracking()[0];
      if(test(r))return r;
      await sleep(100);
    }
    throw Error("Missed daemon notification");
  }
  local("UPDATE item SET price=109 WHERE id=1");
  const next=await main(fork);
  const updated=await waitFor(r=>r?.head===next);
  assert.equal(updated.id,pr.id);
  assert.equal(updated.threads[0].outdated,true);
  assert.equal(updated.threads[0].messages[0].text,"Check price");
  assert.equal(updated.status,"pending");
  assert.equal(updated.approval,null);
  assert.equal((await action(fork,{...input,head:next})).number,pr.number);
  await assert.rejects(inBranch(up,"main",q=>store.approveReview(q,{...decision,version:approved.version})));
  psql("INSERT INTO item VALUES (2,200)");
  const target=await main(up);
  const changed=await waitFor(r=>r?.plan.TARGET_COMMIT===target);
  const idle=deliveries;
  await sleep(1300);
  assert.ok(deliveries<=idle+1,"Audit feedback loop");
  const fresh={...decision,sourceHead:next,head:target,version:changed.version};
  const approvedAgain=await inBranch(up,"main",q=>store.reviewAction(q,fresh,{user,identity,guest:false}));
  const merged=await inBranch(up,"main",q=>store.approveReview(q,{...fresh,version:approvedAgain.version}));
  store.recordMerge(merged,user,"");
  assert.equal(psql("SELECT price FROM item WHERE id=1"),"109");
  assert.equal(store.tracking().length,0);
  psql("UPDATE item SET price=210 WHERE id=2");
  local("INSERT INTO item VALUES (2, 205)");
  const sync = await action(fork,{op:"sync-preview"});
  assert.equal(sync.conflicts.length,1);
  assert.equal(await main(fork),sync.head);
  assert.equal(await main(up),sync.main);
  await action(fork,{op:"sync-apply",head:sync.head,main:sync.main,choices:{}},409);
  await action(fork,{op:"sync-apply",head:sync.head,main:sync.main,choices:{[sync.conflicts[0].key]:"SOURCE"}});
  assert.equal(local("SELECT price FROM item WHERE id=2"),"210");
  assert.equal(await main(up),sync.main);
  assert.equal((await action(fork,{op:"sync-preview"})).current,true);
  psql("CREATE DATABASE schema_origin ENGINE pollytree",user,admin,"postgres");
  const schemaUp=await find("schema_origin");
  const schemaSQL=sql=>psql(sql,user,admin,"schema_origin");
  schemaSQL("CREATE TABLE item (id INTEGER PRIMARY KEY, price INTEGER)");
  schemaSQL("INSERT INTO item VALUES (1,100),(2,200)");
  await action(schemaUp,{op:"create",head:await main(schemaUp),name:"schema_copy"});
  const schemaFork=await find("schema_copy");
  const schemaLocal=sql=>psql(sql,user,admin,"schema_copy");
  const {commitSchema}=await import("../../pollydb-studio/schema-history.mjs");
  const {ddl}=await import("../../pollydb-studio/schema.mjs");
  const addColumn=(database,name,type)=>inBranch(database,"main",(q,h)=>{
    const spec={action:"addColumn",schema:"public",name:"item",columns:[{name,type,length:30}]};
    return commitSchema(q,database.oid,h,spec,ddl(spec));
  });
  await addColumn(schemaUp,"sku","VARCHAR");
  await addColumn(schemaFork,"sku","INTEGER");
  const schema = await action(schemaFork,{op:"sync-preview"});
  const sku = schema.mixed.schema.find(change=>change.conflict);
  assert.equal(sku.field.toLowerCase(),"sku");
  assert.match(sku.local,/INTEGER/);
  assert.match(sku.upstream,/VARCHAR/);
  const skuChoices={[sku.key]:"TARGET"};
  const chosenSku=await action(schemaFork,{op:"sync-preview",schemaChoices:skuChoices});
  await action(schemaFork,{op:"sync-apply",head:chosenSku.head,main:chosenSku.main,
    schemaRevision:"outdated",schemaChoices:skuChoices,choices:{}},409);
  await action(schemaFork,{op:"sync-apply",head:chosenSku.head,main:chosenSku.main,
    schemaRevision:chosenSku.mixed.revision,schemaChoices:skuChoices,choices:{}});
  const skuType=()=>inBranch(schemaFork,"main",async q=>(await tables(q)).find(t=>t.name==="item").columns.find(c=>c.name==="sku").type,{readOnly:true});
  assert.equal(await skuType(),"integer");
  assert.equal((await action(schemaFork,{op:"sync-preview"})).current,true);
  await addColumn(schemaUp,"note","VARCHAR");
  const adopt = await action(schemaFork,{op:"sync-preview"});
  await action(schemaFork,{op:"sync-apply",head:adopt.head,main:adopt.main,
    schemaRevision:adopt.mixed.revision,schemaChoices:{},choices:{}});
  assert.equal(await skuType(),"integer");
  assert.equal(schemaLocal("SELECT COUNT(*) FROM item"),"2");
  await addColumn(schemaUp,"external_note","VARCHAR");
  await addColumn(schemaFork,"external_note","INTEGER");
  schemaSQL("CREATE TABLE upstream_extra (id INTEGER PRIMARY KEY)");
  schemaLocal("CREATE TABLE local_extra (id INTEGER PRIMARY KEY)");
  schemaSQL("INSERT INTO upstream_extra VALUES (9)");
  schemaLocal("INSERT INTO local_extra VALUES (8)");
  schemaSQL("UPDATE item SET price=110 WHERE id=1");
  schemaLocal("UPDATE item SET price=120, note='keep this', external_note=17 WHERE id=1");
  schemaLocal("UPDATE item SET price=220 WHERE id=2");
  const first = await action(schemaFork,{op:"sync-preview"});
  assert.ok(first.mixed,JSON.stringify(first));
  const conflict=first.mixed.schema.find(change=>change.conflict);
  assert.ok(conflict?.table.toLowerCase().includes("item"),JSON.stringify(first.mixed));
  const schemaChoices={[conflict.key]:"SOURCE"};
  const mixed = await action(schemaFork,{op:"sync-preview",schemaChoices});
  assert.equal(mixed.mixed.blocked,"");
  assert.equal(mixed.mixed.rows.length,2,JSON.stringify(mixed.mixed));
  const priceConflict=mixed.mixed.rows.find(c=>c.field.toLowerCase()==="price");
  const typeConflict=mixed.mixed.rows.find(c=>c.field.toLowerCase()==="external_note");
  assert.ok(priceConflict);
  assert.deepEqual(typeConflict.allowed,["SOURCE"]);
  assert.equal(await main(schemaFork),mixed.head);
  await action(schemaFork,{op:"sync-apply",head:mixed.head,main:mixed.main,
    schemaRevision:mixed.mixed.revision,schemaChoices,choices:{}},409);
  const choices={[priceConflict.key]:"SOURCE",[typeConflict.key]:"SOURCE"};
  await action(schemaFork,{op:"sync-apply",head:mixed.head,main:mixed.main,
    schemaRevision:mixed.mixed.revision,schemaChoices,choices});
  assert.equal(schemaLocal("SELECT price FROM item WHERE id=2"),"220");
  assert.equal(schemaLocal("SELECT price FROM item WHERE id=1"),"110");
  assert.equal(schemaLocal("SELECT note FROM item WHERE id=1"),"keep this");
  assert.equal(schemaLocal("SELECT id FROM upstream_extra"),"9");
  assert.equal(schemaLocal("SELECT id FROM local_extra"),"8");
  assert.equal(schemaSQL("SELECT price FROM item WHERE id=1"),"110");
  const commonCatalogHead=await main(schemaUp);
  // Remove the Workbench snapshot to exercise recovery for older Forks.
  const {dataDirectory,hash}=await import("../../pollydb-studio/access.mjs");
  rmSync(join(dataDirectory("fork-base-catalogs"),hash([schemaUp.oid,schemaFork.oid,commonCatalogHead].join(":"))+".json"),{force:true});
  await addColumn(schemaUp,"upstream_only","VARCHAR");
  await addColumn(schemaFork,"local_only","VARCHAR");
  schemaSQL("UPDATE item SET price=130, upstream_only='up' WHERE id=1");
  schemaLocal("UPDATE item SET price=230, local_only='fork' WHERE id=2");
  for(const item of readdirSync(dir,{recursive:true})){
    if(item.endsWith("/catalog_history/"+commonCatalogHead))
      rmSync(join(dir,item),{recursive:true,force:true});
  }
  const columns=await action(schemaFork,{op:"sync-preview"});
  assert.equal(columns.mixed.blocked,"",JSON.stringify(columns));
  assert.equal(columns.mixed.base,commonCatalogHead);
  assert.equal(columns.mixed.schema.filter(change=>change.conflict).length,0);
  assert.equal(columns.mixed.schema.filter(change=>change.field.toLowerCase().endsWith("_only")).length,2);
  await action(schemaFork,{op:"sync-apply",head:columns.head,main:columns.main,
    schemaRevision:columns.mixed.revision,schemaChoices:{},choices:{}});
  assert.equal(schemaLocal("SELECT upstream_only FROM item WHERE id=1"),"up");
  assert.equal(schemaLocal("SELECT local_only FROM item WHERE id=2"),"fork");
  assert.equal(schemaLocal("SELECT upstream_only,local_only FROM item AS OF COMMIT '"+columns.head+"' WHERE id=2"),"fork");
  assert.equal(schemaLocal("SELECT upstream_only,local_only FROM item AS OF COMMIT '"+columns.main+"' WHERE id=1"),"up");
  console.log("Column-level conflicts, disjoint additions and values, stale confirmations, older Fork recovery, and historical projection OK");
  psql("CREATE DATABASE migration_origin ENGINE pollytree",user,admin,"postgres");
  const migrationUp=await find("migration_origin");
  const upstreamSQL=stmt=>psql(stmt,user,admin,"migration_origin");
  upstreamSQL("CREATE TABLE item (id INTEGER PRIMARY KEY, label VARCHAR(30), price INTEGER)");
  upstreamSQL("INSERT INTO item VALUES (1,'one',100),(2,'two',200)");
  upstreamSQL("CREATE TABLE rebuild (id INTEGER PRIMARY KEY, code INTEGER NOT NULL, amount INTEGER)");
  upstreamSQL("INSERT INTO rebuild VALUES (1,101,5),(2,102,6)");
  await action(migrationUp,{op:"create",name:"migration_copy",head:await main(migrationUp)});
  const migrationFork=await find("migration_copy");
  const forkSQL=stmt=>psql(stmt,user,admin,"migration_copy");
  const rename={action:"renameColumn",schema:"public",name:"item",column:"label",next:"caption"};
  await inBranch(migrationUp,"main",(q,h)=>commitSchema(q,migrationUp.oid,h,rename,ddl(rename)));
  upstreamSQL('DROP TABLE "public"."rebuild"');
  upstreamSQL("CREATE TABLE rebuild (id INTEGER NOT NULL, code INTEGER PRIMARY KEY, amount INTEGER)");
  upstreamSQL("INSERT INTO rebuild VALUES (1,101,50),(2,102,6)");
  await addColumn(migrationFork,"fork_note","VARCHAR");
  forkSQL("UPDATE item SET label='fork label',fork_note='fork note' WHERE id=2");
  forkSQL("UPDATE rebuild SET amount=60 WHERE id=2");
  const migrated=await action(migrationFork,{op:"sync-preview"});
  assert.equal(migrated.mixed.blocked,"",JSON.stringify(migrated));
  const structural=Object.fromEntries(migrated.mixed.schema.filter(row=>row.conflict).map(row=>[row.key,"SOURCE"]));
  const structuralPreview=await action(migrationFork,{op:"sync-preview",schemaChoices:structural});
  assert.equal(structuralPreview.mixed.blocked,"",JSON.stringify(structuralPreview));
  await action(migrationFork,{op:"sync-apply",head:structuralPreview.head,main:structuralPreview.main,
    schemaRevision:structuralPreview.mixed.revision,schemaChoices:structural,choices:{}});
  assert.equal(forkSQL("SELECT caption,fork_note FROM item WHERE id=2"),"fork label\tfork note");
  assert.equal(forkSQL("SELECT amount FROM rebuild WHERE code=101"),"50");
  assert.equal(forkSQL("SELECT amount FROM rebuild WHERE code=102"),"60");
  const {forkFor}=await import("../../pollydb-studio/access.mjs");
  const legacy=forkFor(identity);
  psql('CREATE BRANCH "'+legacy+'" FROM main');
  await inBranch(up,legacy,q=>q("UPDATE item SET price=118 WHERE id=1"));
  const oldTip=await inBranch(up,legacy,async(q,h)=>h,{readOnly:true});
  const {previewMerge}=await import("../../pollydb-studio/repository.mjs");
  const legacyReview=await inBranch(up,"main",async q=>store.submitReview(user,identity,legacy,oldTip,
    {head:oldTip,title:"Migrate existing review",comment:"Keep the PR number"},await previewMerge(q,"main",legacy)),{readOnly:true});
  const legacyPreview=await migrationPreview(up);
  assert.equal(legacyPreview.head,oldTip);
  assert.ok(legacyPreview.reviews.includes(legacyReview.number));
  assert.ok(legacyPreview.tables.some(t=>t.name==="public.item"&&t.source.UPDATE===1));
  await migrationPreview(up,404,"999999");
  await action(up,{op:"migrate",head:"changed",legacyHead:oldTip},409);
  const oldMoved=await action(up,{op:"migrate",legacyHead:oldTip});
  assert.equal(oldMoved.branch,"legacy_personal");
  assert.equal(await inBranch(fork,"legacy_personal",async(q,h)=>h,{readOnly:true}),oldTip);
  assert.equal(await inBranch(up,legacy,async(q,h)=>h,{readOnly:true}),oldTip);
  assert.ok(store.tracking().some(r=>r.id===legacyReview.id&&r.number===legacyReview.number&&r.sourceDatabase.branch==="legacy_personal"));
  await migrationPreview(up,404);
  assert.equal((await action(up,{op:"migrate",legacyHead:oldTip})).path,oldMoved.path);
  await inBranch(fork,"legacy_personal",q=>q("UPDATE item SET price=119 WHERE id=1"));
  const movedHead=await inBranch(fork,"legacy_personal",async(q,h)=>h,{readOnly:true});
  assert.equal((await waitFor(r=>r?.head===movedHead)).id,legacyReview.id);

  psql("CREATE DATABASE legacy_only ENGINE pollytree",user,admin,"postgres");
  const legacyOnly=await find("legacy_only");
  const legacySQL=sql=>psql(sql,user,admin,"legacy_only");
  legacySQL("CREATE TABLE records (id INTEGER PRIMARY KEY, amount INTEGER)");
  legacySQL("INSERT INTO records VALUES (1,5)");
  legacySQL('CREATE BRANCH "'+legacy+'" FROM main');
  await migrationPreview(legacyOnly,404);
  await action(legacyOnly,{op:"migrate",name:"must_not_be_created",legacyHead:await main(legacyOnly)},404);
  assert.equal(await find("must_not_be_created"),undefined);
  await inBranch(legacyOnly,legacy,q=>q("UPDATE records SET amount=15 WHERE id=1"));
  const personalHead=await inBranch(legacyOnly,legacy,async(q,h)=>h,{readOnly:true});
  const created=await action(legacyOnly,{op:"migrate",name:"legacy_independent",legacyHead:personalHead});
  assert.equal(created.branch,"main");
  assert.equal(psql("SELECT amount FROM records",user,admin,"legacy_independent"),"15");
  assert.equal(legacySQL("SELECT amount FROM records"),"5");

  const {enrollment}=await import("../../pollydb-studio/publication.mjs");
  const dbSettings=await enrollment(legacyOnly,{op:"list"},user,tables,false,true);
  assert.equal(dbSettings.status,200);
  assert.deepEqual(dbSettings.data.requests,[]);
  assert.equal((await enrollment(legacyOnly,{op:"invite",user:"not_allowed"},user,tables,false,true)).status,403);
  const scoped=await enrollment(legacyOnly,{op:"settings",owner:dbSettings.data.profile.owner,
    version:dbSettings.data.profile.version,description:"Scoped settings",license:"",readme:"",tables:[],
    visibility:"public",registration:"open"},user,tables,false,true);
  assert.equal(scoped.status,200);
  assert.equal((await enrollment(legacyOnly,{op:"list"},user,tables,false,true)).data.profile.registration,"review");
  console.log("Rename preserves data, rebuilt PK remaps safely, legacy migration preserves review identity and retry");
  console.log("Push notifications, head updates, duplicate PR, invalidation and merge OK");
}finally{listener?.close();service?.kill();if(service&&service.exitCode===null)await once(service,"exit");rmSync(dir,{recursive:true,force:true})}
