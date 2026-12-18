// Shared between the SQL preview and the server. Only the server supplies
// table metadata, and it always rebuilds the statement before execution.
export function nodePlan(table,spec,snapshot=""){
  const {column,kind,path,term=""}=spec;
  if(!table.columns.some(c=>c.name===column&&["varchar","text","char"].includes(c.type)))
    throw Error("请选择文本字段");
  if(typeof path!=="string"||path.length>180||typeof term!=="string"||term.length>100||term.includes("\0"))
    throw Error("请检查路径和筛选值");
  if(snapshot&&!/^[a-f0-9]{64}$/.test(snapshot))throw Error("版本无效");
  const quote=name=>'"'+name.replace(/"/g,'""')+'"';
  let fn;
  if(kind==="json"&&(!path||/^[a-zA-Z0-9_\u4e00-\u9fff-]+(?:\.[a-zA-Z0-9_\u4e00-\u9fff-]+)*$/.test(path)))fn="POLLY_JSON_NODE";
  else if(kind==="markdown"&&/^(heading_text(:[1-6])?|link_host|image_host|code_block_lang)$/.test(path))fn="MARKDOWN_VALUES";
  else if(kind==="markdown"&&/^(headings|links|images|code_blocks|code_spans)$/.test(path))fn="MARKDOWN_METRIC";
  else throw Error("路径无效，嵌套字段和数组序号请用点分隔");
  const expr=fn+"("+quote(column)+", '"+path+"')";
  const keys=table.keys.map(quote);
  const projections=keys.map((key,i)=>key+" AS k"+i);
  projections.push(expr+" AS node_value");
  const filter=term?"\nWHERE "+(fn==="MARKDOWN_METRIC"?expr+" = CAST($1 AS BIGINT)":"POSITION($1 IN "+expr+") > 0"):"";
  if(term&&fn==="MARKDOWN_METRIC"&&!/^\d{1,12}$/.test(term))throw Error("计数筛选请输入非负整数");
  const limit=spec.compare?1000:100;
  if(spec.compare&&term)throw Error("对比时请清空筛选值");
  if(spec.compare&&!keys.length)throw Error("对比需要主键");
  const sql="SELECT "+projections.join(", ")+"\nFROM "+table.sqlName+
    (snapshot?" AS OF COMMIT '"+snapshot+"'":"")+filter+
    (keys.length?"\nORDER BY "+keys.join(", "):"")+"\nLIMIT "+(limit+1);
  return {sql,params:term?[term]:[],limit};
}

export async function queryNodes(query,table,spec,snapshot,head){
  async function read(id){
    const plan=nodePlan(table,spec,id);
    const result=await query(plan.sql,plan.params);
    const truncated=result.rows.length>plan.limit;
    const rows=result.rows.slice(0,plan.limit).map(raw=>{
      const r=Object.fromEntries(Object.entries(raw).map(([k,v])=>[k.toLowerCase(),v]));
      const key=table.keys.map((_,i)=>r["k"+i]);
      return {key,value:r.node_value===""?null:r.node_value};
    });
    return {rows,truncated};
  }
  const current=await read(snapshot);
  if(!spec.compare)return {...current,head};
  const prior=await read(spec.compare);
  if(prior.truncated||current.truncated)throw Error("对比限 1000 行，请缩小范围");
  const map=items=>new Map(items.rows.map(r=>[JSON.stringify(r.key),r]));
  const a=map(prior),b=map(current),rows=[];
  for(const k of new Set([...a.keys(),...b.keys()])){
    const old=a.get(k),now=b.get(k);
    if(old?.value!==now?.value)rows.push({key:(old||now).key,before:old?.value,value:now?.value});
  }
  return {rows,head};
}
