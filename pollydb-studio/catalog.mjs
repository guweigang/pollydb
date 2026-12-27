import {identifier} from "./repository.mjs";

const catalog = `SELECT n.nspname, c.relname, c.oid, c.relkind, a.attname, a.atttypid, a.atttypmod, a.attnotnull, i.indrelid, i.indisprimary, i.indisunique
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
  LEFT JOIN pg_catalog.pg_index i ON i.indexrelid=c.oid`;
const catalogOrder=" ORDER BY n.nspname,c.relname,a.attnum";
const oneTableCatalog=catalog+`
  JOIN pg_catalog.pg_class target ON target.relnamespace=n.oid AND target.relkind='r' AND target.relname=$2
  WHERE n.nspname=$1 AND (c.oid=target.oid OR i.indrelid=target.oid)`+catalogOrder;
const types = {16:"boolean",17:"blob",20:"bigint",21:"smallint",23:"integer",25:"text",
  700:"real",701:"double",1042:"char",1043:"varchar",1082:"date",1114:"timestamp",1700:"numeric"};

// SQL Console only checks names of base tables in its pinned transaction.
export async function consoleTables(query) {
  const result=await query(`SELECT n.nspname AS schema_name,c.relname AS table_name
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
    WHERE c.relkind='r'`);
  return result.rows.map(row=>({
    schema:row.schema_name??row.SCHEMA_NAME, name:row.table_name??row.TABLE_NAME
  }));
}

export async function tables(query,withModifiers=false,target=null) {
  const groups = new Map(), indexes=[];
  const result=target?await query(oneTableCatalog,[target.schema,target.name]):
    await query(catalog+" WHERE c.relkind='r' OR c.relkind='i'"+catalogOrder);
  for (const raw of result.rows) {
    const row = Object.fromEntries(Object.entries(raw).map(([k,v]) => [k.toLowerCase(),v]));
    const {nspname:schema, relname:name, attname:column} = row;
    if(row.relkind==="i"){indexes.push(row);continue}
    const key = row.oid;
    if (!groups.has(key)) groups.set(key, {
      schema, name, sqlName: identifier(schema)+"."+identifier(name), columns:[]
    });
    groups.get(key).columns.push({name:column,...(withModifiers?{modifier:Number(row.atttypmod??-1)}:{}), type:types[row.atttypid] || "oid "+row.atttypid,
      required:["t","true","1"].includes(row.attnotnull)});
  }
  for(const t of groups.values()){t.indexes=[];t.keys=[]}
  for(const row of indexes){
    const t=groups.get(row.indrelid);
    if(!t)continue;
    let index=t.indexes.find(i=>i.name===row.relname);
    if(!index){
      index={name:row.relname,primary:["t","true"].includes(row.indisprimary),
        unique:["t","true"].includes(row.indisunique),columns:[]};
      t.indexes.push(index);
    }
    index.columns.push(row.attname);
    if(index.primary)t.keys.push(row.attname);
  }
  return [...groups.values()];
}
