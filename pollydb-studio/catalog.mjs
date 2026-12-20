import {identifier,indexColumns} from "./repository.mjs";

const catalog = `SELECT n.nspname, c.relname, a.attname, a.atttypid, a.attnotnull
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
  WHERE c.relkind='r' ORDER BY n.nspname,c.relname,a.attnum`;
const types = {16:"boolean",17:"blob",20:"bigint",21:"smallint",23:"integer",25:"text",
  700:"real",701:"double",1042:"char",1043:"varchar",1082:"date",1114:"timestamp",1700:"numeric"};

export async function tables(query) {
  const groups = new Map();
  for (const raw of (await query(catalog)).rows) {
    const row = Object.fromEntries(Object.entries(raw).map(([k,v]) => [k.toLowerCase(),v]));
    const {nspname:schema, relname:name, attname:column} = row;
    const key = JSON.stringify([schema,name]);
    if (!groups.has(key)) groups.set(key, {
      schema, name, sqlName: identifier(schema)+"."+identifier(name), columns:[]
    });
    groups.get(key).columns.push({name:column, type:types[row.atttypid] || "oid "+row.atttypid,
      required:["t","true","1"].includes(row.attnotnull)});
  }
  for(const t of groups.values()){t.indexes=[];t.keys=[]}
  for(const row of await indexColumns(query)){
    const t=groups.get(JSON.stringify([row.NSPNAME,row.RELNAME]));
    if(!t)continue;
    let index=t.indexes.find(i=>i.name===row.IDX);
    if(!index){
      index={name:row.IDX,primary:["t","true"].includes(row.INDISPRIMARY),
        unique:["t","true"].includes(row.INDISUNIQUE),columns:[]};
      t.indexes.push(index);
    }
    index.columns.push(row.ATTNAME);
    if(index.primary)t.keys.push(row.ATTNAME);
  }
  return [...groups.values()];
}
