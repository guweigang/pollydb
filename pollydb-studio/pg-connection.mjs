import {bridge} from "./bridge.mjs";
import {scopedBranchTransaction} from "./native-resources.mjs";
import {studioEnv,pgHost} from "./runtime-config.mjs";

// Branch transactions can use a pinned lease from the native Workbench gateway.
export function postgres(database,oid=""){
  if(!/^[a-zA-Z0-9_.-]{1,63}$/.test(database))throw Error("Invalid database");
  function connection(fn,retry=true){
    const {STUDIO_PG_CLIENT,STUDIO_AUTH_PGPORT,STUDIO_DB_USER,STUDIO_MANAGEMENT_PASSFILE}=studioEnv;
    if(!STUDIO_PG_CLIENT?.startsWith("/"))throw Error("Missing PostgreSQL client");
    const env={STUDIO_AUTH_PGHOST:pgHost(),STUDIO_AUTH_PGPORT,STUDIO_DB_USER,PGPASSFILE:STUDIO_MANAGEMENT_PASSFILE,PGCONNECT_TIMEOUT:"4"};
    return bridge(STUDIO_PG_CLIENT,[database],env,
      send=>fn({query:(sql,params=[])=>send({sql,params})}),
      retry?()=>connection(fn,false):null);
  }
  return {
    query:(sql,params)=>connection(c=>c.query(sql,params)),
    transaction:(fn,options)=>{
      const readOnly=options?.readOnly!==false;
      const socket=readOnly?studioEnv.STUDIO_SCOPED_READ_SOCKET:studioEnv.STUDIO_SCOPED_WRITE_SOCKET;
      if(options?.branchSetup&&/^\d+$/.test(oid)&&socket)
        return scopedBranchTransaction(socket,database,String(oid),options.branch,readOnly,fn,options.trace,options.gateway);
      return connection(async tx=>{
        if(!(await tx.query("BEGIN")).ok)throw Error("BEGIN failed");
        let message="";
        try{
          const result=await fn({...tx,setCommitMessage(value){message=value}});
          const commit=message?await tx.query("COMMIT MESSAGE $1",[message]):await tx.query("COMMIT");
          if(!commit.ok)throw Error(commit.error);
          return result;
        }catch(error){await tx.query("ROLLBACK").catch(()=>{});throw error}
      });
    }
  };
}
