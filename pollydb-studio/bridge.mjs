import {spawn} from "node:child_process";

// The bridge returns one base64-encoded JSON frame for each request.
export async function bridge(client,args,env,fn,onConnectFailure,{eager=false,onSpawn,onReady}={}){
  const proc=spawn(client,args,{stdio:"pipe",env});
  onSpawn?.();
  let buffer="",pending,closed=false,handshake=false,finishReady;
  const ready=new Promise(resolve=>{finishReady=resolve});
  const fail=()=>{
    closed=true;
    finishReady(false);
    pending?.reject(Error("Database connection failed"));
    pending=null;
  };
  proc.on("error",fail);proc.on("close",fail);
  proc.stdin.on?.("error",fail);
  proc.stdout.on("data",chunk=>{
    buffer+=chunk.toString();
    let end;
    while(!closed&&(end=buffer.indexOf("\n"))!==-1){
      const line=buffer.slice(0,end);
      buffer=buffer.slice(end+1);
      if(!handshake){
        if(line!=="ready"){fail();return}
        handshake=true;
        onReady?.();
        finishReady(true);
        continue;
      }
      if(!pending){fail();return}
      try{pending.resolve(JSON.parse(Buffer.from(line,"base64").toString("utf8")))}
      catch{fail();return}
      pending=null;
    }
  });
  const send=payload=>new Promise((resolve,reject)=>{
    if(pending||closed)return reject(Error("Database connection unavailable"));
    pending={resolve,reject};
    proc.stdin.write(JSON.stringify(payload)+"\n");
  });
  const timer=setTimeout(()=>{fail();proc.kill()},16000);
  try{
    // Retry only the handshake. Never replay a command or a commit.
    if((!eager||onConnectFailure)&&!(await ready)){
      if(onConnectFailure)return onConnectFailure();
      throw Error("Database connection failed");
    }
    return await fn(send);
  }
  finally{clearTimeout(timer);if(!closed){proc.stdin.end();proc.kill()}}
}
