// This same builder runs in the preview and on the server. Never execute client SQL.
export function ddl(spec) {
  function id(value) {
    if(typeof value!=="string" || !/^[a-z_][a-z0-9_]{0,62}$/.test(value))
      throw Error("名称限 1–63 个小写字母、数字或下划线，不能以数字开头");
    return '"'+value+'"';
  }
  const {action,schema,name,column,next,columns}=spec;
  const ns=id(schema);
  if(schema.startsWith("pg_") || schema==="information_schema")throw Error("系统 Schema 不可更改");
  if(action==="createSchema")return "CREATE SCHEMA "+ns;
  if(action==="dropSchema" && schema!=="public")return "DROP SCHEMA "+ns+" RESTRICT";
  const table=ns+"."+id(name);
  if(action==="createIndex"){
    const fields=spec.fields;
    if(!Array.isArray(fields)||!fields.length||new Set(fields).size!==fields.length)throw Error("请按顺序选择不重复的字段");
    return "CREATE INDEX "+id(spec.index)+" ON "+table+" ("+fields.map(id).join(", ")+")";
  }
  if(action==="dropIndex")return "DROP INDEX "+ns+"."+id(spec.index);
  const alter="ALTER TABLE "+table+" ";
  if(action==="renameTable")return alter+"RENAME TO "+id(next);
  if(action==="dropTable")return "DROP TABLE "+table;
  if(action==="dropColumn")return alter+"DROP COLUMN "+id(column);
  if(action==="renameColumn")return alter+"RENAME COLUMN "+id(column)+" TO "+id(next);
  if(!Array.isArray(columns)||!columns.length||columns.length>32)throw Error("请配置 1–32 个字段");
  if(new Set(columns.map(c=>c.name)).size!==columns.length)throw Error("字段名重复");
  const definitions=columns.map(c=>{
    let type=c.type;
    if(!["BIGINT","INTEGER","BLOB","VARCHAR","BOOLEAN","DATE","TIMESTAMP","DECIMAL(12,2)"].includes(type))
      throw Error("不支持的字段类型");
    if(type==="BLOB"&&c.key)throw Error("BLOB 不能作为主键");
    if(type==="VARCHAR"){
      if(!Number.isInteger(c.length)||c.length<1||c.length>65535)throw Error("文本长度须为 1–65535");
      type+="("+c.length+")";
    }
    return id(c.name)+" "+type+(c.required||c.key?" NOT NULL":"");
  });
  if(action==="addColumn" && columns.length===1 && !columns[0].key)return alter+"ADD COLUMN "+definitions[0];
  if(action!=="createTable")throw Error("不支持的结构变更");
  const keys=columns.filter(c=>c.key).map(c=>id(c.name));
  if(!keys.length)throw Error("请至少选择一个主键字段");
  definitions.push("PRIMARY KEY ("+keys.join(", ")+")");
  return "CREATE TABLE "+table+" (\n  "+definitions.join(",\n  ")+"\n)";
}
