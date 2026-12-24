import {spawn} from "node:child_process";

// The bridge returns one base64-encoded JSON frame for each request.
export async function bridge(client,args,env,fn,onConnectFailure){
  const proc=spawn(client,args,{stdio:"pipe",env});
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
  const send=payload=>new Promise((resolve,reject)=>{
    if(pending||closed)return reject(Error("Database connection unavailable"));
    pending={resolve,reject};
    proc.stdin.write(JSON.stringify(payload)+"\n");
  });
  const timer=setTimeout(()=>{fail();proc.kill()},16000);
  try{
    // Retry only the handshake. Never replay a command or a commit.
    await ready.catch(()=>{});
    if(closed){
      if(onConnectFailure)return onConnectFailure();
      throw Error("Database connection failed");
    }
    return await fn(send);
  }
  finally{clearTimeout(timer);if(!closed){proc.stdin.end();proc.kill()}}
}
