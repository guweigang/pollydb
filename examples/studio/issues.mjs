import assert from "node:assert/strict";
import {mkdirSync,mkdtempSync,rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {hubRoutes} from "../../pollydb-studio/hub-routes.mjs";
import {hash,newSession,saveRecord} from "../../pollydb-studio/access.mjs";
import {pollyHub} from "../../pollydb-studio/pollyhub.mjs";
import {namespaceName} from "../../pollydb-studio/namespaces.mjs";
import {readIssues,writeIssue,watchState,setWatch,notificationItems,notifications} from "../../pollydb-studio/issues.mjs";

const root=mkdtempSync(join(tmpdir(),"polly-issues-"));
const previous=process.env.STUDIO_STATE_DIR,previousPublication=process.env.STUDIO_PUBLICATION_DIR,now=Date.now;
process.env.STUDIO_PUBLICATION_DIR=join(root,"publications");mkdirSync(process.env.STUDIO_PUBLICATION_DIR);
process.env.STUDIO_STATE_DIR=root;
let clock=1000;Date.now=()=>++clock;
const db={oid:"42",name:"orders"}, profile={owner:"team",visibility:"public",reviews:false};
const alice={identity:"11",user:"alice"},bob={identity:"12",user:"bob"},carol={identity:"13",user:"carol"};
const project=(role=null,reviews=[])=>[{db,profile,role,reviews}];
const actions=(actor,projects=project())=>notificationItems(projects,actor).map(item=>item.action).sort();
const issue=(actor,admin,input)=>writeIssue(db,actor,admin,input);
try{
  assert.equal(hubRoutes().parse("/team/orders/issues/42").id,"42");
  assert.equal(hubRoutes().parse("/team/orders/issues/0"),null);
  assert.equal(namespaceName("notifications"),false);
  assert.throws(()=>issue(null,false,{op:"create"}),{status:401});
  assert.throws(()=>issue(alice,false,{op:"create",title:" ",description:""}),{status:422});

  const first=issue(alice,false,{op:"create",title:"Missing values",description:"<script>untrusted text</script>"});
  assert.equal(first.number,1);
  assert.equal(readIssues(db,null,false,{number:1}).canManage,false);
  assert.equal(readIssues(db,alice,false,{number:1}).canManage,true);
  assert.equal(readIssues(db,bob,true,{number:1}).canManage,true);
  assert.equal(watchState(db,bob.identity),false);
  setWatch(db,bob,true);
  assert.deepEqual(actions(bob),[]);

  issue(carol,false,{op:"comment",number:1,body:"Confirmed"});
  assert.deepEqual(actions(alice),["comment"]);
  assert.deepEqual(actions(bob),["comment"]);
  assert.deepEqual(actions(carol),[]);
  assert.throws(()=>issue(bob,false,{op:"close",number:1,version:2}),{status:403});
  assert.throws(()=>issue(alice,false,{op:"close",number:1,version:1}),{status:409});
  issue(bob,true,{op:"close",number:1,version:2});
  assert.equal(readIssues(db,null,false,{state:"open"}).items.length,0);
  assert.equal(readIssues(db,null,false,{state:"closed",search:"missing"}).items.length,1);
  issue(alice,false,{op:"reopen",number:1,version:3});
  assert.deepEqual(actions(bob),["comment","reopen"]);
  setWatch(db,bob,false);
  assert.equal(watchState(db,bob.identity),false);
  assert.deepEqual(actions(bob),["comment","reopen"]);
  issue(alice,false,{op:"comment",number:1,body:"After unsubscribe"});
  assert.deepEqual(actions(bob),["comment","reopen"]);
  assert.deepEqual(actions(carol),["close","comment","reopen"]);

  const inbox=()=>notifications(project(),bob,{});
  const id=inbox().items[0].id;
  assert.equal(inbox().unread,2);
  notifications(project(),bob,{}, {op:"read",id});
  assert.equal(inbox().unread,1);
  notifications(project(),bob,{}, {op:"unread",id});
  assert.equal(inbox().unread,2);
  notifications(project(),bob,{}, {op:"read-all"});
  assert.equal(inbox().unread,0);
  assert.equal(notifications([],bob,{}).items.length,0);
  assert.throws(()=>notifications([],bob,{}, {op:"read",id}),{status:404});

  setWatch(db,bob,true);
  const reviews=[{number:1,title:"Review",identity:alice.identity,user:alice.user,
    events:[{at:Date.now(),action:"comment",user:"owner"},{at:Date.now(),action:"merged",user:"owner"}]}];
  assert.equal(notificationItems(project(null,reviews),bob).filter(item=>item.type==="pull").length,0);
  assert.equal(notificationItems(project("admin",reviews),bob).filter(item=>item.type==="pull").length,2);
  assert.equal(notificationItems(project(null,reviews),alice).filter(item=>item.type==="pull").length,2);
  profile.reviews=true;
  const publicPull=notificationItems(project("reader",reviews),bob).filter(item=>item.type==="pull");
  assert.deepEqual(publicPull.map(({action,user})=>[action,user]),[["merged","PollyHub"]]);
  assert.equal(issue(alice,false,{op:"create",title:"Second issue",description:""}).number,2);
  const apiDb={oid:"99",database:"test_db",owner:"team",visibility:"private"};
  const publicationKey=hash(apiDb.oid+":"+apiDb.database);
  const publish=()=>saveRecord(process.env.STUDIO_PUBLICATION_DIR,publicationKey,apiDb);
  publish();
  let grant=true;
  const pool={query:async (sql,[user]=[])=>{
    if(sql.includes("pg_catalog.pg_roles"))return {ok:true,rows:[{oid:user==="alice"?"11":"12",rolcanlogin:"true"}]};
    if(sql.includes("pg_catalog.pg_database"))return {ok:true,rows:[{oid:"99",datname:"test_db"}]};
    if(sql.includes("POLLY_GRANTS"))return {ok:true,rows:[{user_name:"alice",role:"admin"},...(grant?[{user_name:"bob",role:"reader"}]:[])]};
    throw Error(sql);
  }};
  const cookie=actor=>{
    let token="";
    newSession({header:(_,value)=>{token=value.split(";")[0]}},actor.user,actor.identity);
    return token;
  };
  const a=cookie(alice),b=cookie(bob);
  const endpoint="?db=test_db&repo=team%2Ftest_db";
  const request=async (url,token="",input=null)=>{
    const [path,raw]=url.split("?"),query=new URLSearchParams(raw);
    return pollyHub({path,method:input===null?"GET":"POST",runtime:{db:pool},
      header:name=>name==="cookie"?token:"",queryParam:(key,fallback)=>query.get(key)??fallback,
      bodyText:()=>input===null?"":JSON.stringify(input),jsonBody:()=>input,
      json:(body,status)=>({body,status})});
  };
  assert.equal((await request("/api/issues"+endpoint)).status,404);
  assert.equal((await request("/api/watch"+endpoint,b,{watching:true})).status,200);
  assert.equal((await request("/api/issues"+endpoint,a,{op:"create",title:"Private subject",description:""})).status,201);
  assert.equal((await request("/api/notifications",b)).body.items[0].title,"Private subject");
  grant=false;
  assert.equal((await request("/api/issues"+endpoint,b)).status,404);
  assert.equal((await request("/api/notifications",b)).body.items.length,0);
  apiDb.visibility="public";publish();
  assert.equal((await request("/api/issues"+endpoint)).status,200);
  assert.equal((await request("/api/issues"+endpoint,b,{op:"close",number:1,version:1})).status,403);
  console.log("Issues, participants, watch intervals, review visibility, inbox read state and routes OK");
}finally{
  Date.now=now;
  if(previous===undefined)delete process.env.STUDIO_STATE_DIR;else process.env.STUDIO_STATE_DIR=previous;
  if(previousPublication===undefined)delete process.env.STUDIO_PUBLICATION_DIR;else process.env.STUDIO_PUBLICATION_DIR=previousPublication;
  rmSync(root,{recursive:true,force:true});
}
