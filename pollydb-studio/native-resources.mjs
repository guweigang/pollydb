import {studioEnv} from "./runtime-config.mjs";
import {bridge} from "./bridge.mjs";

// withHubRecords serializes access within a VJSX lane and clears this binding
// when the request completes. The host resolves the declared resource.
let hubGateway;
export function bindHubGateway(dbApi){
  hubGateway=dbApi?.gateway;
}

function native(socket,action,options){
  const gateway=hubGateway;
  if(gateway&&socket&&socket===studioEnv.STUDIO_HUB_DB_SOCKET){
    return action(request=>gateway("db/pollyhub-internal",request));
  }
  const client=studioEnv.STUDIO_PG_CLIENT;
  if(!socket?.startsWith("/")||!client?.startsWith("/"))throw Error("Missing vhttpd resource");
  return bridge(client,["--vhttpd-wire",socket],{},action,undefined,options);
}

export function hubReadPool(){
  const socket=studioEnv.STUDIO_HUB_DB_SOCKET;
  if(!socket)return null;
  return (action,trace)=>{
    const opened=Date.now();
    if(hubGateway)trace?.add("hub_native",opened);
    let ready=opened;
    return native(socket,send=>action({socket,send,opened,
      async query(sql,params=[]){
        const started=Date.now();
        const result=await send({version:1,mode:"db",op:"query",timeout_ms:4000,sql,params});
        trace?.add("hub_sql",Math.max(started,ready));
        return result;
      }
    }),{
      // This gateway accepts its first request on stdin as soon as it starts.
      // The startup acknowledgment and result can arrive in the same chunk.
      eager:true,
      onSpawn:()=>trace?.add("hub_spawn",opened),
      onReady:()=>{
        ready=Date.now();
        trace?.add("hub_bridge",opened);
      }
    });
  };
}

export function scopedBranchTransaction(socket,database,oid,branch,readOnly,action,trace,gateway){
  const opening=Date.now();
  // The bridge watchdog allows 14 seconds. Give slow requests a fresh relay
  // so their existing 12-second scoped transaction budget still fits.
  const reuse=readOnly&&gateway?.socket===socket&&(hubGateway||opening-gateway.opened<1000);
  const exchange=reuse?fn=>fn(gateway.send):fn=>native(socket,fn);
  return exchange(async send=>{
    trace?.add("bridge_open",opening);
    const mode=readOnly?"db_scoped_read":"db_scoped_write";
    const request=(op,fields={})=>send({
      version:1,mode,op,database,database_oid:oid,branch,...fields
    });
    const beginning=Date.now();
    const start=await request("begin",{timeout_ms:12000,timing:!!trace});
    trace?.add("pool_begin",beginning);
    trace?.addMicroseconds("pool_acquire",start.timings?.pool_acquire_us);
    trace?.addMicroseconds("branch_setup",start.timings?.branch_setup_us);
    if(!start.ok||!start.session_id)throw Error(start.error||"Native branch transaction unavailable");
    const session_id=start.session_id;
    let commit_message="";
    try{
      const output=await action({
        async query(sql,params=[]){
          const result=await request("query",{session_id,sql,params,timing:!!trace});
          trace?.addMicroseconds("pg_statement",result.timings?.statement_us);
          return result;
        },
        setCommitMessage(message){commit_message=message},
        preparedBranch:true
      });
      const finishing=Date.now();
      const commit=await request("commit",{session_id,commit_message});
      trace?.add("pool_return",finishing);
      if(!commit.ok)throw Error(commit.error||"Native transaction failed");
      return output;
    }catch(error){
      await request("rollback",{session_id}).catch(()=>{});
      throw error;
    }
  });
}

const overviewTTL=5*60*1000;
export function overviewCache(){
  const socket=studioEnv.STUDIO_OVERVIEW_CACHE_SOCKET;
  if(!socket)return null;
  const request=(op,key,extra)=>native(socket,send=>send({
    version:1,mode:"cache",namespace:"pollyhub-overview",op,key,...extra
  }));
  return {
    async get(key){
      const response=await request("get",key);
      return response.ok&&response.found?JSON.parse(response.value):null;
    },
    async set(key,value){
      await request("set",key,{value:JSON.stringify(value),ttl_ms:overviewTTL});
    }
  };
}
