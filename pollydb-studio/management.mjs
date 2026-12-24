import {execFile} from "node:child_process";
import {validName} from "./access.mjs";
import {studioEnv,pgHost} from "./runtime-config.mjs";

// Workbench binds one database resource to the listener. Keep that resource
// on the business catalog. Only the fixed account commands in users.mjs use
// this short-lived, authenticated management connection.
export function writeAccount(sql,params=[]){
  const user=studioEnv.STUDIO_DB_USER,port=studioEnv.STUDIO_AUTH_PGPORT;
  const passfile=studioEnv.STUDIO_MANAGEMENT_PASSFILE;
  if(!validName(user)||!/^\d{1,5}$/.test(port??"")||+port<1||+port>65535||!passfile?.startsWith("/"))
    throw Error("Missing management connection");
  const args=["-X","-w","-qAt","-v","ON_ERROR_STOP=1","-h",pgHost(),"-p",port,"-d","postgres","-U",user];
  const env={PATH:studioEnv.PATH||"/usr/bin:/bin",PGCONNECT_TIMEOUT:"4",PGPASSFILE:passfile};
  if(params.length){
    // psql 16+ sends a protocol parameter. Never interpolate the password
    // into SQL, command-line arguments, error messages or the server logs.
    env.STUDIO_NEW_PASSWORD=params[0];
    args.push("-c","\\getenv studio_value STUDIO_NEW_PASSWORD","-c","\\bind :studio_value");
  }
  args.push("-c",sql);
  return new Promise((resolve,reject)=>{
    execFile(studioEnv.STUDIO_PSQL||"psql",args,{encoding:"utf8",env,timeout:10000,maxBuffer:65536},
      (error,stdout,stderr)=>{
        if(!error)return resolve();
        if(/user already exists/i.test(stderr||""))return reject(Error("Username already exists"));
        reject(Error("Management command failed"));
      });
  });
}
