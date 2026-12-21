import {validName,roleFor} from "./access.mjs";
import {metadata} from "./repository.mjs";
import {profileFor} from "./publication.mjs";
import {postgres} from "./pg-connection.mjs";

export async function databases(pool){
  const result=await pool.query("SELECT oid,datname FROM pg_catalog.pg_database");
  if(!result.ok)throw Error("Catalog unavailable");
  return metadata(result.rows).filter(r=>validName(r.DATNAME)&&!["postgres","template0","template1"].includes(r.DATNAME)&&/^\d+$/.test(r.OID))
    .map(({DATNAME:name,OID:oid})=>{
      // Older installations have an unscoped PR journal. Pin it to the
      // original OID so renames cannot transfer it to a different database.
      const primary=process.env.STUDIO_LEGACY_OID?String(oid)===process.env.STUDIO_LEGACY_OID:name===process.env.STUDIO_AUTH_DATABASE;
      const connection=process.env.STUDIO_POOL_DATABASE===name?pool:postgres(name,String(oid));
      return {name,oid:String(oid),primary,direct:connection!==pool,scope:primary?"":String(oid),
        query:(...args)=>connection.query(...args),transaction:(...args)=>connection.transaction(...args)};
    }).sort((a,b)=>Number(b.primary)-Number(a.primary)||a.name.localeCompare(b.name));
}

export async function accessibleDatabases(pool,user,systemAdmin,collaboration=false,only=null){
  const items=[];
  if(!validName(user))return items;
  for(const db of await databases(pool)){
    if(only!==null&&db.name!==only)continue;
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
