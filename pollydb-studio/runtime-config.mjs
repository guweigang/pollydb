import {readFileSync} from "node:fs";

let settings={};
let initialized=false;
export const studioEnv=new Proxy({},{
  get(_target,key){return settings[key]??process.env[key]}
});

export function configureStudio(runtime={}){
  if(initialized)return;
  const path=runtime.getVar?.("STUDIO_SETTINGS_FILE");
  if(path){
    if(!path.startsWith("/"))throw Error("Studio settings require an absolute path");
    const values=JSON.parse(readFileSync(path,"utf8"));
    if(!values||Array.isArray(values)||typeof values!=="object"||
        Object.entries(values).some(([key,value])=>!/^STUDIO_[A-Z0-9_]+$/.test(key)||typeof value!=="string"))
      throw Error("Invalid Studio settings file");
    settings=values;
  }
  const transfer=runtime.credentials?.("transfer");
  if(transfer){
    settings.STUDIO_S3_ACCESS_KEY_ID=transfer.accessKeyId;
    settings.STUDIO_S3_STUDIO_KEY=transfer.secretAccessKey;
  }
  initialized=true;
}

export const pgHost=()=>studioEnv.STUDIO_AUTH_PGHOST||"127.0.0.1";

export function publicOrigin(){
  const value=studioEnv.STUDIO_PUBLIC_ORIGIN;
  if(!value)return null;
  const url=new URL(value);
  if(url.protocol!=="https:"||value.replace(/\/$/,"")!==url.origin)
    throw Error("STUDIO_PUBLIC_ORIGIN must be an HTTPS origin");
  return url;
}

export function localHost(host){
  return /^(127\.0\.0\.1|localhost)(:\d+)?$/.test(host||"");
}

export function requestOrigin(host){
  const site=publicOrigin();
  if(site&&host===site.host)return site.origin;
  return localHost(host)?"http://"+host:null;
}

export function transferEndpoint(demo){
  const value=demo?studioEnv.STUDIO_DEMO_S3_ORIGIN:studioEnv.STUDIO_S3_ORIGIN;
  const url=new URL(value||(demo?"http://127.0.0.1:19276":"http://127.0.0.1:19274"));
  if(!["http:","https:"].includes(url.protocol)||url.username||url.password||url.pathname!=="/"||url.search||url.hash)
    throw Error("Invalid Studio S3 origin");
  return url;
}
