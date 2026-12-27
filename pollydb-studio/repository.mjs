export function identifier(name) {
  const actual = name;
  return '"' + actual.replace(/"/g, '""') + '"';
}

function branchName(name) {
  if (typeof name !== "string" || !/^[A-Za-z0-9_][A-Za-z0-9_./-]{0,99}$/.test(name))
    throw Error("分支名须为字母、数字、下划线、点、斜杠或短横线");
  return '"'+name+'"';
}

export function metadata(rows) {
  return rows.map(row=>Object.fromEntries(Object.entries(row).map(([k,v])=>[k.toUpperCase(),v])));
}

export async function inBranch(db, branch, callback, {readOnly=false,headOnly=false,loadHead=true,trace,gateway}={}) {
  const target = branchName(branch);
  // Keep the same dbx session throughout. SWITCH must run outside a SQL
  // transaction, so replace the driver's initial empty transaction.
  return db.transaction(async tx => {
    const query = async (sql,params=[]) => {
      const started=Date.now();
      const result = await tx.query(sql,params);
      trace?.add("sql_roundtrip",started);
      if (!result.ok) throw Error(result.error || "查询失败");
      return result;
    };
    query.setCommitMessage=async message=>{
      if(tx.setCommitMessage){tx.setCommitMessage(message);return}
      await query("COMMIT MESSAGE $1",[message]);
      await query("BEGIN");
    };
    if(!tx.preparedBranch){
      if(!tx.fresh)await query("ROLLBACK");
      await query("SWITCH BRANCH "+target);
      await query("BEGIN");
      if(readOnly)await query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY");
    }
    // The native transaction already switched branches and checked the database OID.
    if(!loadHead&&readOnly&&tx.preparedBranch)return callback(query);
    const branches = metadata((await (headOnly
      ?query("SELECT branch_name, head_commit, is_current, current_database() AS db_name FROM POLLY_BRANCHES() WHERE is_current AND branch_name=$1",[branch])
      :query("SELECT * FROM POLLY_BRANCHES()"))).rows);
    const current = branches.find(b=>b.BRANCH_NAME===branch && ["t","true","1"].includes(b.IS_CURRENT));
    if (!current) throw Error("当前分支不匹配，请刷新");
    if(headOnly&&current.DB_NAME!==db.name)throw Error("数据源与登录数据库不一致");
    return callback(query, current.HEAD_COMMIT, branches);
  },{timeoutMs:12000,trace,gateway,...(db.direct?{branchSetup:true,branch,readOnly}:{})});
}

export async function createBranch(query,name,source) {
  await query("CREATE BRANCH "+branchName(name)+" FROM "+branchName(source));
}

// Return the null bitmap separately because dbx serializes SQL NULL as "".
export async function readRows(query, table, suffix, params=[]) {
  const fields=table.columns.map(c=>identifier(c.name));
  const projection=fields.flatMap((field,i)=>[
    ...(table.columns[i].type==="blob"?["OCTET_LENGTH("+field+") AS v"+i,"POLLY_BLOB_SHA256("+field+") AS h"+i]:[field+" AS v"+i]),
    "CASE WHEN "+field+" IS NULL THEN 1 ELSE 0 END AS n"+i]);
  const result=await query("SELECT "+projection.join(",")+" FROM "+table.sqlName+suffix,params);
  const columns=table.columns.map(c=>c.name);
  const rows=metadata(result.rows).map(row=>Object.fromEntries(columns.map((name,i)=>
    [name,row["N"+i]==="1"?null:table.columns[i].type==="blob"?{bytes:Number(row["V"+i]),sha256:row["H"+i]}:row["V"+i]])));
  return {columns,rows};
}

async function applyRow(query,table,body,guest) {
  const {action,values,key}=body;
  if(!table?.keys.length || !["insert","update","delete"].includes(action)) throw Error("需要主键和有效操作");
  const params=[];
  function bind(value) {
    if(value===null) return "NULL";
    if(typeof value!=="string" || value.includes("\0")) throw Error("字段值格式错误");
    params.push(value);
    return "$"+params.length;
  }
  function fieldValue(k){
    const value=values[k];
    if(value!==null && table.columns.find(c=>c.name===k)?.type==="blob"){
      if(typeof value?.ticket==="string"&&/^[a-f0-9]{96}$/.test(value.ticket))
        return "POLLY_BLOB_UPLOAD(CAST("+bind(value.ticket)+" AS VARCHAR(96)))";
      if(typeof value?.hex!=="string"||value.hex.length>(guest?98304:2097152)||value.hex.length%2||/[^a-f0-9]/i.test(value.hex))
        throw Error("无效 BLOB 或超出上传限制");
      return bind("\\x"+value.hex);
    }
    return bind(value);
  }
  const columns=table.columns.map(c=>c.name);
  if(action!=="delete" && (!values || !Object.keys(values).length ||
    Object.keys(values).some(k=>!columns.includes(k) || (action==="update" && table.keys.includes(k)))))
    throw Error("请修改非主键字段");
  let sql;
  if(action==="insert"){
    const names=Object.keys(values);
    sql="INSERT INTO "+table.sqlName+" ("+names.map(identifier).join(",")+") VALUES ("+names.map(k=>fieldValue(k)).join(",")+")";
  }else{
    const where=table.keys.map(k=>{
      if(typeof key?.[k]!=="string")throw Error("缺少主键");
      return identifier(k)+"="+bind(key[k]);
    }).join(" AND ");
    const match=await query("SELECT 1 AS found FROM "+table.sqlName+" WHERE "+where,params.slice());
    if(match.rows.length!==1)throw Error("目标行已不存在，请刷新");
    sql=action==="delete"?"DELETE FROM "+table.sqlName:
      "UPDATE "+table.sqlName+" SET "+Object.keys(values).map(k=>identifier(k)+"="+fieldValue(k)).join(",");
    sql+=" WHERE "+where;
  }
  await query(sql,params);
}

export async function changeRows(query,tables,body,guest=false) {
  const {message}=body;
  if(typeof message!=="string" || !message.trim() || message.length>300 || message.includes("\0")) throw Error("请输入 1–300 字提交说明");
  const changes=body.changes===undefined?[body]:body.changes;
  if(!Array.isArray(changes)||!changes.length||changes.length>50)throw Error("一次可提交 1–50 行");
  for(const [i,change] of changes.entries()){
    const table=tables.find(t=>t.sqlName===change.table);
    try{
      if(change.signature && JSON.stringify([table.columns,table.keys])!==change.signature)
        throw Error("表结构已变化，请重新暂存");
      await applyRow(query,table,change,guest);
    }catch(e){throw Error("第 "+(i+1)+" 项失败 · "+e.message)}
  }
  await query.setCommitMessage(message.trim());
}

export async function diff(query,table,from,to) {
  if(!table?.keys.length || ![from,to].every(id=>/^[a-f0-9]{64}$/.test(id)))throw Error("请选择要对比的两个提交");
  const snapshot=async id=>{
    const {rows}=await readRows(query,table," AS OF COMMIT '"+id+"' LIMIT 2001");
    if(rows.length>2000)throw Error("当前表超过 2000 行，暂不支持整表字段对比");
    return new Map(rows.map(row=>[JSON.stringify(table.keys.map(k=>row[k])),row]));
  };
  const left=await snapshot(from),right=await snapshot(to);
  const changes=[];
  for(const key of new Set([...left.keys(),...right.keys()])){
    const before=left.get(key),after=right.get(key);
    const fields=table.columns.map(c=>c.name).filter(k=>JSON.stringify(before?.[k])!==JSON.stringify(after?.[k]));
    if(fields.length)changes.push({key,action:!before?"新增":!after?"删除":"修改",before,after,fields});
  }
  return changes;
}

function commitId(id) {
  if(typeof id!=="string" || !/^[a-f0-9]{64}$/.test(id))throw Error("无效的提交 ID");
  return "'"+id+"'";
}

export async function previewMerge(query,target,source) {
  branchName(target);
  branchName(source);
  if(target===source)throw Error("请选择不同的分支");
  const args="('"+target+"','"+source+"')";
  const [plan]=metadata((await query("SELECT * FROM POLLY_MERGE_PREVIEW"+args)).rows);
  if(!plan)throw Error("无法读取合并预览");
  const conflicts=Number(plan.CONFLICT_COUNT)
    ? metadata((await query("SELECT * FROM POLLY_MERGE_CONFLICTS"+args)).rows):[];
  return {...plan, conflicts,source,target};
}

export async function merge(query,target,body) {
  const plan=await previewMerge(query,target,body.source);
  if(plan.SOURCE_COMMIT!==body.sourceHead || plan.TARGET_COMMIT!==body.head)
    throw Error("分支已变化，请重新预览");
  if(plan.SOURCE_COMMIT===plan.BASE_COMMIT || plan.SOURCE_COMMIT===plan.TARGET_COMMIT)
    throw Error("来源分支已包含在目标版本中");
  let resolution="";
  const params=[body.sourceHead,body.head];
  if(body.choices&&Number(plan.CONFLICT_COUNT)){
    if(plan.conflicts.length!==Number(plan.CONFLICT_COUNT)||plan.conflicts.length!==Object.keys(body.choices).length)
      throw Error("请逐行解决全部冲突");
    params.push(plan.conflicts.map(({ROW_KEY_HEX:key})=>{
      const side=body.choices[key];
      if(!/^[a-f0-9]+$/.test(key)||!["SOURCE","TARGET"].includes(side))throw Error("请逐行解决全部冲突");
      return key+":"+side;
    }).join(","));
    resolution=" ON CONFLICT USE PER_KEY $3";
  }else if(Number(plan.CONFLICT_COUNT)){
    if(!["SOURCE","TARGET"].includes(body.resolution))throw Error("请先选择冲突解决方式");
    resolution=" ON CONFLICT USE "+body.resolution;
  }
  await query("MERGE BRANCH "+branchName(body.source)+" INTO "+branchName(target)+
    " EXPECT SOURCE $1 TARGET $2"+resolution,params);
}

async function details(query,ids) {
  const sql=ids.map(id=>"SELECT * FROM POLLY_COMMIT("+commitId(id)+")").join(" UNION ALL ");
  return metadata((await query(sql)).rows).map(c=>({...c,parents:JSON.parse(c.PARENT_CIDS)}));
}

export async function historyForUI(query,commits) {
  const parents=new Map();
  for(let i=0;i<commits.length;i+=8){
    const batch=await details(query,commits.slice(i,i+8).map(c=>c.COMMIT_CID));
    for(const item of batch)parents.set(item.COMMIT_CID,item.parents);
  }
  return commits.map(c=>({...c,parents:parents.get(c.COMMIT_CID)}));
}

export async function revert(query,branch,body) {
  branchName(branch);
  commitId(body.commit);
  const history=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 100)")).rows);
  if(!history.some(c=>c.COMMIT_CID===body.commit))throw Error("提交不在当前分支最近的历史中");
  const [item]=await details(query,[body.commit]);
  if(item.parents.length!==1)throw Error("仅支持撤销单父提交");
  await query("REVERT COMMIT $1 EXPECT $2",[body.commit,body.head]);
}

// Traverse both parents. The graph is bounded independently of branch length.
export async function commitGraph(query,branches,head,limit=48) {
  const pending=new Set([head,...branches.map(b=>b.HEAD_COMMIT)].filter(Boolean));
  const seen=new Set(),nodes=[];
  while(pending.size && nodes.length<limit){
    const batch=[...pending].slice(0,Math.min(8,limit-nodes.length));
    for(const id of batch){pending.delete(id);seen.add(id)}
    for(const c of await details(query,batch)){
      nodes.push(c);
      for(const p of c.parents)if(!seen.has(p))pending.add(p);
    }
  }
  return {nodes,truncated:pending.size>0};
}

export function whereClause(table,filter={}) {
  const {rules=[],mode="AND"}=filter;
  if(!["AND","OR"].includes(mode)||!Array.isArray(rules)||rules.length>10)
    throw Error("最多支持 10 个筛选条件");
  const params=[];
  const parts=rules.map(({column,op,value})=>{
    const field=table.columns.find(c=>c.name===column);
    if(!field)throw Error("未知筛选字段");
    const name=identifier(column);
    if(op==="null" || op==="present")return name+(op==="null"?" IS NULL":" IS NOT NULL");
    if(field.type==="blob")throw Error("BLOB 仅支持空值筛选");
    if(typeof value!=="string" || value.length>1000 || value.includes("\0"))throw Error("无效筛选值");
    const slot="$"+params.push(value);
    if(["contains","prefix"].includes(op) && ["text","varchar","char"].includes(field.type))
      return "POSITION("+slot+" IN "+name+")"+(op==="prefix"?"=1":">0");
    if(!["=","<>","<",">","<=",">="].includes(op))throw Error("不支持的比较方式");
    return name+" "+op+" "+slot;
  });
  return {sql:parts.length?" WHERE "+parts.join(" "+mode+" "):"",params};
}
