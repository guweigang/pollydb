import {studioEnv} from "./runtime-config.mjs";
import {afterHubCommit} from "./hub-state.mjs";
import {dataDirectory,hash,saveRecord,fetchRecord} from "./access.mjs";

// Coalescing mailbox. Store only opaque revisions, never review contents.
export function signal(scope,topic,value){
  if(!studioEnv.STUDIO_STATE_DIR)return;
  if(afterHubCommit(()=>signal(scope,topic,value)))return;
  try{
    const dir=dataDirectory("live"),key=hash("live:"+scope+":"+topic);
    const revision=hash(String(value));
    if(fetchRecord(dir,key)?.revision!==revision)saveRecord(dir,key,{revision});
  }catch{console.warn("Studio notification unavailable")}
}
