import {spawn} from "node:child_process";

// The Workbench DB resource is a single fixed pool. Other catalogs need a
// fresh libpq session pinned to the selected database through COMMIT.
export function postgres(database,oid=""){
  if(!/^[a-zA-Z0-9_.-]{1,63}$/.test(database))throw Error("Invalid database");
  async function connection(fn,retry=true,branch=""){
    const {STUDIO_PG_SOCKET,STUDIO_PG_CLIENT,STUDIO_AUTH_PGPORT,STUDIO_DB_USER,STUDIO_MANAGEMENT_PASSFILE}=process.env;
    if(!STUDIO_PG_CLIENT?.startsWith("/"))throw Error("Missing PostgreSQL client");
    const pooled=!!branch&&/^\d+$/.test(oid)&&STUDIO_PG_SOCKET?.startsWith("/");
    const args=pooled?["--lease",database,oid,branch]:[database];
    const proc=spawn(STUDIO_PG_CLIENT,args,{stdio:"pipe",env:{
      ...(pooled?{STUDIO_PG_SOCKET}:{STUDIO_AUTH_PGPORT,STUDIO_DB_USER,STUDIO_MANAGEMENT_PASSFILE}),PGCONNECT_TIMEOUT:"4"
    }});
    let buffer="",pending,closed=false;
    const ready=new Promise((resolve,reject)=>{pending={resolve,reject}});
    const fail=()=>{
      closed=true;
      pending?.reject(Error("Database connection failed"));
      pending=null;
    };
    proc.on("error",fail);proc.on("close",fail);
    proc.stdout.on("data",chunk=>{
      buffer+=chunk.toString();
      if(!pending||!buffer.includes("\n"))return;
      const line=buffer.slice(0,buffer.indexOf("\n"));buffer=buffer.slice(line.length+1);
      if(line==="ready"){pending.resolve();pending=null;return}
      try{pending.resolve(JSON.parse(Buffer.from(line,"base64").toString("utf8")))}
      catch{fail()}
      pending=null;
    });
    const query=(sql,params=[])=>new Promise((resolve,reject)=>{
      if(pending||closed)return reject(Error("Database connection unavailable"));
      pending={resolve,reject};
      proc.stdin.write(JSON.stringify({sql,params})+"\n");
    });
    const timer=setTimeout(()=>{fail();proc.kill()},16000);
    try{
      // Retry only the handshake. Never replay a command or a commit.
      await ready.catch(()=>{});
      if(closed){
        if(retry)return connection(fn,false);
        throw Error("Database connection failed");
      }
      return await fn({query,preparedBranch:pooled});
    }
    finally{clearTimeout(timer);if(!closed){proc.stdin.end();proc.kill()}}
  }
  return {
    query:(sql,params)=>connection(c=>c.query(sql,params)),
    transaction:(fn,options)=>connection(async tx=>{
      // inBranch starts its own transaction after selecting the branch.
      if(options?.branchSetup)tx.fresh=true;
      else if(!(await tx.query("BEGIN")).ok)throw Error("BEGIN failed");
      try{
        const result=await fn(tx);
        const commit=await tx.query("COMMIT");
        if(!commit.ok)throw Error(commit.error);
        return result;
      }catch(error){await tx.query("ROLLBACK").catch(()=>{});throw error}
    },true,options?.branchSetup?options.branch:"")
  };
}
