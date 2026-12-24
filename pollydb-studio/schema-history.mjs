import {tables} from "./catalog.mjs";
import {metadata} from "./repository.mjs";
import {dataDirectory,hash,saveRecord,fetchRecord} from "./access.mjs";

const marker=/ \[studio-schema:([a-f0-9]{64})\]$/;
const directory=oid=>dataDirectory("schema-"+hash(String(oid)));
export function labelCommit(commit){
  if(!marker.test(commit.MESSAGE))return commit;
  return {...commit,structure:true,MESSAGE:commit.MESSAGE.replace(marker,"")};
}

export async function schemaSnapshot(query){
  const schemas=metadata((await query("SELECT nspname FROM pg_catalog.pg_namespace ORDER BY nspname")).rows)
    .map(r=>r.NSPNAME).filter(n=>!n.startsWith("pg_")&&n!=="information_schema");
  return {schemas,tables:await tables(query,true)};
}

// The live catalog is repository-wide. Capture both views inside the DDL
// transaction. Only a committed message can make a stored record visible.
export async function commitSchema(query,oid,head,spec,sql){
  const before=await schemaSnapshot(query);
  await query(sql);
  const after=await schemaSnapshot(query);
  const {action,schema,name,column,next}=spec;
  const record={parent:head||"",action,schema,name,column,next,before,after};
  const id=hash(JSON.stringify(record));
  saveRecord(directory(oid),id,record);
  await query.setCommitMessage(sql.replace(/\s+/g," ")+" [studio-schema:"+id+"]");
}

function type(c){
  const m=c.modifier-4;
  const size=m>=0&&["varchar","char"].includes(c.type)?"("+m+")":
    m>=0&&c.type==="numeric"?"("+(m>>>16)+","+(m&65535)+")":"";
  return c.type.toUpperCase()+size+(c.required?" NOT NULL":" NULL");
}
function objects(catalog,rename){
  const map=new Map();
  function put(kind,path,definition){
    map.set(JSON.stringify([kind,...path]),{kind,path:path.join("."),definition});
  }
  for(const name of catalog.schemas)put("Schema",[name],"SCHEMA "+name);
  for(const t of catalog.tables){
    const match=t.schema===rename?.schema&&t.name===rename.name;
    const base=[t.schema,match&&rename.action==="renameTable"?rename.next:t.name];
    put("表",base,t.schema+"."+t.name);
    const field=name=>match&&rename.action==="renameColumn"&&name===rename.column?rename.next:name;
    for(const c of t.columns)put("字段",[...base,field(c.name)],c.name+" "+type(c));
    for(const i of t.indexes){
      const kind=i.primary?"主键":"索引";
      put(kind,[...base,i.primary?"PRIMARY KEY":i.name],
        (i.primary?"PRIMARY KEY":(i.unique?"UNIQUE ":"")+"INDEX "+i.name)+" ("+i.columns.join(", ")+")");
    }
  }
  return map;
}
export function structureChanges(before,after,rename){
  const left=objects(before,rename),right=objects(after),changes=[];
  for(const key of new Set([...left.keys(),...right.keys()])){
    const a=left.get(key),b=right.get(key);
    if(a?.definition===b?.definition)continue;
    changes.push({kind:(b||a).kind,path:(b||a).path,action:!a?"新增":!b?"删除":"修改",
      before:a?.definition,after:b?.definition});
  }
  return changes;
}

export async function schemaDiff(query,oid,branch,from,to){
  // Follow first parents only. Never infer a historical catalog from today's tables.
  const commits=metadata((await query("SELECT * FROM POLLY_LOG('"+branch.replaceAll("'","''")+"', 100)")).rows);
  const byId=new Map(commits.map(c=>[c.COMMIT_CID,c]));
  // A selected branch tip can be outside the active branch's log.
  for(const id of [from,to]){
    if(!id||byId.has(id))continue;
    if(!/^[a-f0-9]{64}$/.test(id))return null;
    const [c]=metadata((await query("SELECT * FROM POLLY_COMMIT('"+id+"')")).rows);
    if(c)byId.set(id,{...c,PARENT_CID:JSON.parse(c.PARENT_CIDS)[0]||""});
  }
  function record(c){
    const id=c?.MESSAGE.match(marker)?.[1];
    if(!id)return null;
    const value=fetchRecord(directory(oid),id);
    if(!value||value.parent!==(c.PARENT_CID||"")||hash(JSON.stringify(value))!==id)return null;
    return value;
  }
  function range(start,end){
    let first,last;
    for(let n=0;n<byId.size;n++){
      const c=byId.get(end);
      if(!c)return null;
      if(marker.test(c.MESSAGE)){
        first=c;
        last??=c;
      }
      end=c.PARENT_CID||"";
      if(end===start){
        if(!first)return null;
        const a=record(first),b=first===last?a:record(last);
        return a&&b?structureChanges(a.before,b.after,first===last?a:null):null;
      }
    }
    return null;
  }
  const forward=range(from,to);
  if(forward)return forward;
  const reverse=range(to,from);
  if(reverse)return reverse.map(c=>({...c,before:c.after,after:c.before,action:!c.before?"删除":!c.after?"新增":"修改"}));
  const a=record(byId.get(from)),b=record(byId.get(to));
  return a&&b?structureChanges(a.after,b.after):null;
}
