import {studioEnv} from "./runtime-config.mjs";
import {hubStorage,hubDatabaseName} from "./hub-state.mjs";
import {validName,roleFor} from "./access.mjs";
import {metadata} from "./repository.mjs";
import {profileFor} from "./publication.mjs";
import {postgres} from "./pg-connection.mjs";

export async function databases(pool,target=null,adminSession=null){
  const result=adminSession
    ?await pool.query(`SELECT d.oid,d.datname FROM pg_catalog.pg_database d CROSS JOIN pg_catalog.pg_roles r
      WHERE d.datname=$1 AND r.rolname=$2 AND r.oid=CAST($3 AS BIGINT) AND r.rolcanlogin AND r.rolsuper`,
      [target,adminSession.user,adminSession.identity])
    :target===null?await pool.query("SELECT oid,datname FROM pg_catalog.pg_database"):
      await pool.query("SELECT oid,datname FROM pg_catalog.pg_database WHERE datname=$1",[target]);
  if(!result.ok)throw Error("Catalog unavailable");
  const internal=hubStorage()?hubDatabaseName:null;
  return metadata(result.rows).filter(r=>r.DATNAME!==internal&&validName(r.DATNAME)&&!["postgres","template0","template1"].includes(r.DATNAME)&&/^\d+$/.test(r.OID))
    .map(({DATNAME:name,OID:oid})=>{
      // Older installations have an unscoped PR journal. Pin it to the
      // original OID so renames cannot transfer it to a different database.
      const primary=studioEnv.STUDIO_LEGACY_OID?String(oid)===studioEnv.STUDIO_LEGACY_OID:name===studioEnv.STUDIO_AUTH_DATABASE;
      const connection=studioEnv.STUDIO_POOL_DATABASE===name?pool:postgres(name,String(oid));
      return {name,oid:String(oid),primary,direct:connection!==pool,scope:primary?"":String(oid),
        query:(...args)=>connection.query(...args),transaction:(...args)=>connection.transaction(...args)};
    }).sort((a,b)=>Number(b.primary)-Number(a.primary)||a.name.localeCompare(b.name));
}

export async function accessibleDatabases(pool,user,systemAdmin,collaboration=false,only=null,adminSession=null){
  const items=[];
  if(!validName(user))return items;
  for(const db of await databases(pool,only,adminSession)){
    let role="admin";
    if(!systemAdmin){
      const result=await pool.query("SELECT * FROM POLLY_GRANTS('"+db.name+"')");
      if(!result.ok)throw Error("Permissions unavailable");
      role=roleFor(result.rows,user);
      if(!role&&collaboration){
        const profile=profileFor(db.name,db.oid);
        if(profile.visibility==="public"&&profile.registration==="open")role="reader";
      }
    }
    if(role)items.push({...db,role});
  }
  return items;
}
