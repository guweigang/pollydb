import test from "node:test";
import assert from "node:assert/strict";
import {bindHubGateway,hubReadPool,scopedBranchTransaction} from "../pollydb-studio/native-resources.mjs";

const socket="/test/hub.sock";
process.env.STUDIO_HUB_DB_SOCKET=socket;
delete process.env.STUDIO_PG_CLIENT;

test("Hub and scoped queries use the declared gateway without a helper",async t=>{
  const calls=[];
  bindHubGateway({async gateway(resource,req){
    assert.equal(resource,"db/pollyhub-internal");
    calls.push(req);
    if(req.op==="begin")return {ok:true,session_id:"pinned"};
    return {ok:true};
  }});
  t.after(()=>bindHubGateway(null));
  await hubReadPool()(async tx=>{
    await tx.query("SELECT 1");
    await scopedBranchTransaction(socket,"studio","42","main",true,
      client=>client.query("SELECT $1",[1]),undefined,tx);
  });
  await assert.rejects(scopedBranchTransaction(socket,"studio","42","fork",false,async client=>{
    await client.query("UPDATE test SET price=$1",[349]);
    throw Error("abort");
  }),/abort/);
  assert.deepEqual(calls.map(r=>r.op),["query","begin","query","commit","begin","query","rollback"]);
  for(const [i,r] of calls.entries()){
    if(!i){assert.equal(r.mode,"db");continue}
    assert.equal(r.database,"studio");
    assert.equal(r.database_oid,"42");
    assert.equal(r.branch,i<4?"main":"fork");
    assert.equal(r.mode,i<4?"db_scoped_read":"db_scoped_write");
    if(r.op!=="begin")assert.equal(r.session_id,"pinned");
  }
});

test("a lost commit response never retries the write",async t=>{
  const ops=[];
  bindHubGateway({async gateway(_,req){
    ops.push(req.op);
    if(req.op==="commit")throw Error("response lost");
    return {ok:true,session_id:"lease"};
  }});
  t.after(()=>bindHubGateway(null));
  await assert.rejects(scopedBranchTransaction(socket,"studio","42","fork",false,
    client=>client.query("DELETE FROM test")),/response lost/);
  assert.deepEqual(ops,["begin","query","commit","rollback"]);
  bindHubGateway(null);
  await assert.rejects(async()=>hubReadPool()(()=>{}),/Missing vhttpd resource/);
});
