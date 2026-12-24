import assert from "node:assert/strict";
import {mkdtempSync,rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {randomBytes} from "node:crypto";
import {dataDirectory,saveRecord,forkFor} from "../../pollydb-studio/access.mjs";
import {mentionNames,reviewPolicy,saveReviewPolicy,approvalsFor} from "../../pollydb-studio/review-policy.mjs";
import {reviewStore} from "../../pollydb-studio/reviews.mjs";
import {pullRequest} from "../../pollydb-studio/pulls.mjs";
import {notificationItems} from "../../pollydb-studio/issues.mjs";

const state=mkdtempSync(join(tmpdir(),"polly-review-policy-"));
const env={...process.env};
Object.assign(process.env,{STUDIO_STATE_DIR:state,STUDIO_POOL_DATABASE:"studio",STUDIO_AUTH_DATABASE:"studio"});
delete process.env.STUDIO_LEGACY_OID;
const src="a".repeat(64),base="b".repeat(64),target="c".repeat(64);
const author={id:"11",user:"alice",role:"writer"},reviewer={id:"12",user:"bob",role:"reader"},
  admin={id:"13",user:"manager",role:"admin"},stranger={id:"14",user:"carol",role:"reader"};
const accounts=[author,reviewer,admin,stranger],branch=forkFor(author.id);
let current=target,revoked=false;
const plan=()=>({SOURCE_COMMIT:src,TARGET_COMMIT:current,BASE_COMMIT:base,CONFLICT_COUNT:"0",source:branch,conflicts:[]});
const applied=[];
const ok=rows=>({ok:true,rows});
const pool={
  transaction:fn=>fn({query:async(sql,params)=>{
    if(sql.includes("POLLY_BRANCHES"))return ok([
      {BRANCH_NAME:"main",HEAD_COMMIT:current,IS_CURRENT:"t"},{BRANCH_NAME:branch,HEAD_COMMIT:src,IS_CURRENT:"f"}
    ]);
    if(sql.includes("POLLY_MERGE_PREVIEW"))return ok([plan()]);
    if(sql.startsWith("MERGE BRANCH")){applied.push(params);return ok([])}
    if(sql==="SELECT current_database() AS db_name")return ok([{db_name:"studio"}]);
    if(sql.startsWith("SWITCH BRANCH")||["BEGIN","ROLLBACK"].includes(sql))return ok([]);
    throw Error(sql);
  }}),
  query:async(sql,[user]=[])=>{
    if(sql.includes("pg_catalog.pg_database"))return ok([{oid:"42",datname:"studio"}]);
    if(sql.includes("POLLY_GRANTS"))return ok(accounts.filter(p=>!revoked||p!==reviewer).map(p=>({user_name:p.user,role:p.role})));
    if(sql.includes("pg_catalog.pg_roles"))return ok(accounts.filter(p=>!user||p.user===user).map(p=>({oid:p.id,rolname:p.user,rolcanlogin:"t",rolsuper:"f"})));
    throw Error(sql);
  }
};
const store=reviewStore();
const api=async(action,actor,id="",body={})=>{
  const token=randomBytes(32).toString("hex");
  saveRecord(dataDirectory("pr-tickets"),token,{action,database:"studio",oid:"42",user:actor.user,
    identity:actor.id,id,body:JSON.stringify(body),expires:Date.now()/1000+60});
  return pullRequest(pool,token,()=>[]);
};
try{
  assert.deepEqual(mentionNames("Thanks @bob, @bob. mail carol@sample.test and @alice!"),["bob","alice"]);
  assert.equal(reviewPolicy().minimum,1);
  saveReviewPolicy("",{version:0,minimum:2,requireAssigned:true,preventSelf:true,resolveThreads:true});
  assert.throws(()=>saveReviewPolicy("",{version:0,minimum:1}),/刷新/);
  const pr=store.submitReview(author.user,author.id,branch,src,{head:src,title:"Change",comment:"@bob"},plan(),null,null,[reviewer.id]);
  const update=(actor,event,version,extra={})=>api("pr_write_reviews",actor,pr.id,
    {event,sha:src,base_sha:current,version,...extra});
  assert.equal((await api("pr_show",reviewer,pr.id)).status,404);
  assert.equal((await update(author,"assign-reviewers",pr.version,{reviewers:["alice"]})).status,409);
  const assigned=await update(author,"assign-reviewers",pr.version,{reviewers:["bob"]});
  assert.equal(assigned.status,200);
  assert.equal((await api("pr_show",reviewer,pr.id)).status,200);
  assert.equal((await api("pr_show",stranger,pr.id)).status,404);
  const inbox=()=>notificationItems([{db:{name:"studio",oid:"42"},profile:{owner:"team",visibility:"private"},
    role:"reader",reviews:store.activity()}],{identity:reviewer.id,user:reviewer.user});
  assert.deepEqual(inbox().map(item=>item.reason).sort(),["assignment","mention"]);
  assert.equal((await update(author,"approve",assigned.data.version,{choices:{}})).status,403);
  const first=await update(reviewer,"approve",assigned.data.version,{choices:{}});
  assert.equal(first.status,200);
  assert.equal(first.data.status,"pending");
  const merge=version=>api("pr_merge",admin,pr.id,{sha:src,base_sha:current,version});
  assert.equal((await merge(first.data.version)).status,409);
  const second=await update(admin,"approve",first.data.version,{choices:{}});
  assert.equal(second.data.status,"approved");
  const request=(await store.reviewPlan(async()=>ok([plan()]),pr.id)).request;
  assert.equal(approvalsFor({...request,threads:[{resolved:false}]},plan(),reviewPolicy(),accounts).ready,false);
  revoked=true;
  assert.equal((await merge(second.data.version)).status,409);
  assert.notEqual((await api("pr_show",reviewer,pr.id)).status,200);
  revoked=false;
  current="d".repeat(64);
  assert.equal((await merge(second.data.version)).status,409);
  current=target;
  assert.equal(applied.length,0);
  assert.equal((await merge(second.data.version)).status,200);
  assert.equal(applied.length,1);
  console.log("Reviewer-scoped REST/CLI bridge, two approvals, self review, unresolved threads, revocation, stale heads and notification reasons OK");
}finally{
  for(const key of ["STUDIO_STATE_DIR","STUDIO_POOL_DATABASE","STUDIO_AUTH_DATABASE","STUDIO_LEGACY_OID"]){
    if(env[key]===undefined)delete process.env[key];else process.env[key]=env[key];
  }
  rmSync(state,{recursive:true,force:true});
}
