// Run with the Studio environment while its HTTP and events processes are stopped.
import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {hubDatabaseName,hubStateMarker,hubStorage,namespaceDirectory,stateBucket} from "../pollydb-studio/hub-state.mjs";
import {postgres} from "../pollydb-studio/pg-connection.mjs";
import {writeAccount} from "../pollydb-studio/management.mjs";

const field=(row,key)=>row[key]??row[key.toUpperCase()];
async function query(conn,sql,params=[]){
  const result=await conn.query(sql,params);
  if(!result.ok)throw Error(result.error||"Database command failed");
  return result.rows;
}

function collect(dir,bucket){
  if(!fs.existsSync(dir))return [];
  return fs.readdirSync(dir).filter(name=>/^[a-f0-9]{64}\.json$/.test(name)).sort().map(name=>{
    const tag=bucket+"/"+name;
    let payload;
    try{payload=JSON.stringify(JSON.parse(fs.readFileSync(path.join(dir,name),"utf8")))}
    catch{throw Error("Invalid source record in "+tag)}
    return [bucket,name.slice(0,-5),payload];
  });
}
const recordOrder=(a,b)=>(a[0]+"/"+a[1]).localeCompare(b[0]+"/"+b[1]);

export async function migrateHubState(){
  const state=process.env.STUDIO_STATE_DIR,publications=process.env.STUDIO_PUBLICATION_DIR;
  if(!path.isAbsolute(state||"")||!path.isAbsolute(publications||"")||process.env.STUDIO_DB_USER!=="studio_admin")
    throw Error("Configure the Studio directories and studio_admin management connection");
  if(hubStorage())throw Error("Hub storage is already active");
  const expected=[
    ...fs.readdirSync(state,{withFileTypes:true}).filter(entry=>entry.isDirectory()&&stateBucket(entry.name))
      .flatMap(entry=>collect(path.join(state,entry.name),entry.name)),
    ...collect(publications,"publications"),
    ...collect(namespaceDirectory(path.resolve(publications)),"namespaces")
  ].sort(recordOrder);

  const maintenance=postgres("postgres");
  const catalog=()=>query(maintenance,"SELECT oid,datdba FROM pg_catalog.pg_database WHERE datname=$1",[hubDatabaseName]);
  let [database]=await catalog();
  if(!database){
    await writeAccount("CREATE DATABASE "+hubDatabaseName+" ENGINE pollytree");
    [database]=await catalog();
  }
  if(!database)throw Error("Hub database was not found in Meta");
  const oid=String(field(database,"oid"));
  const [owner]=await query(maintenance,"SELECT rolname FROM pg_catalog.pg_roles WHERE oid=$1",[String(field(database,"datdba"))]);
  if(!owner||field(owner,"rolname")!=="studio_admin")throw Error("Hub database owner must be studio_admin");
  const grants=await query(maintenance,"SELECT * FROM POLLY_GRANTS('"+hubDatabaseName+"')");
  if(grants.some(row=>field(row,"user_name")!=="studio_admin"))
    throw Error("Hub database must be private");
  const db=postgres(hubDatabaseName,oid);
  const tables=await query(db,"SELECT relname FROM pg_catalog.pg_class");
  const existing=new Set(tables.map(row=>String(field(row,"relname")).toLowerCase()));
  if(!existing.has("hub_records"))
    await query(db,"CREATE TABLE hub_records (bucket VARCHAR(128) NOT NULL, record_key VARCHAR(64) NOT NULL, payload VARCHAR(16777216) NOT NULL, PRIMARY KEY (bucket,record_key))");
  if(!existing.has("hub_state_clock"))
    await query(db,"CREATE TABLE hub_state_clock (id INTEGER PRIMARY KEY, generation BIGINT NOT NULL)");
  const initial=await query(db,"SELECT generation FROM hub_state_clock WHERE id=1");
  if(initial.length&&String(field(initial[0],"generation"))!=="1")throw Error("Hub database already contains live changes");

  const before=await query(db,"SELECT bucket,record_key FROM hub_records");
  const imported=new Set(before.map(row=>field(row,"bucket")+"/"+field(row,"record_key")));
  const missing=expected.filter(row=>!imported.has(row[0]+"/"+row[1]));
  for(let offset=0;offset<missing.length;offset+=30){
    const rows=missing.slice(offset,offset+30);
    const placeholders=rows.map((_,index)=>"($"+(index*3+1)+",$"+(index*3+2)+",$"+(index*3+3)+")");
    await query(db,"INSERT INTO hub_records (bucket,record_key,payload) VALUES "+placeholders.join(","),rows.flat());
  }
  const actual=(await query(db,"SELECT bucket,record_key,payload FROM hub_records"))
    .map(row=>["bucket","record_key","payload"].map(key=>field(row,key))).sort(recordOrder);
  if(JSON.stringify(expected)!==JSON.stringify(actual))throw Error("Hub migration verification failed");
  if(!initial.length)await query(db,"INSERT INTO hub_state_clock VALUES (1,1)");
  const temp=path.join(state,hubStateMarker+".new");
  fs.writeFileSync(temp,JSON.stringify({version:1,database:hubDatabaseName,oid})+"\n",{mode:0o600,flag:"wx"});
  fs.renameSync(temp,path.join(state,hubStateMarker));
  const counts={};
  for(const [bucket] of actual)counts[bucket]=(counts[bucket]||0)+1;
  return {database:hubDatabaseName,oid,owner:"studio_admin",records:actual.length,counts};
}

if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
  try{console.log(JSON.stringify(await migrateHubState()))}
  catch(error){console.error(error.message);process.exitCode=1}
}
