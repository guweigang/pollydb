import {createBranch,inBranch,metadata,identifier,readRows} from "./repository.mjs";

const lifetime=4*3600*1000;
const visitor=/^g_(\d{13})_([a-f0-9]{48})$/;

export function privateBranch(ctx) {
  const token=ctx.header("x-playground-session");
  const match=visitor.exec(token);
  return match && Number(match[1])>Date.now()?token:null;
}

// Branch names are bearer credentials. Never accept a target from the body.
export async function resetVisitor(db,token){
  if(!visitor.test(token))throw Error("无效访客分支");
  await inBranch(db,"main",async(q,head,branches)=>{
    if((await q("SELECT current_database() AS db")).rows[0].db!=="playground")throw Error("访客数据源配置错误");
    if(branches.some(b=>b.BRANCH_NAME===token))await q('DROP BRANCH "'+token+'"');
  });
}

export async function openVisitor(db,random) {
  if(typeof random!=="string" || !/^[0-9a-f]{48}$/.test(random))throw Error("需要随机访客凭据");
  const token="g_"+(Date.now()+lifetime)+"_"+random;
  // Remove only expired sandbox refs. Repository objects are not garbage collected here.
  const expired=await inBranch(db,"main",async(q,head,branches)=>{
    const name=(await q("SELECT current_database() AS db")).rows[0].db;
    if(name!=="playground")throw Error("访客数据源配置错误");
    return branches.map(b=>b.BRANCH_NAME).filter(n=>visitor.test(n)&&Number(n.split("_")[1])<=Date.now()).slice(0,2);
  });
  for(const ref of expired){
    await resetVisitor(db,ref);
  }
  await inBranch(db,"main",async(q,head,branches)=>{
    if(branches.length>64)throw Error("访客库已满");
    await createBranch(q,token,"main");
  });
  return token;
}

export async function accessible(query,branch,ids) {
  if(!ids.every(id=>typeof id==="string" && /^[a-f0-9]{64}$/.test(id)))return false;
  const log=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 101)")).rows);
  return ids.every(id=>log.some(c=>c.COMMIT_CID===id || c.PARENT_CID===id));
}

export async function textSearch(query,table,raw,asOf,native) {
  if(typeof raw!=="string" || !raw.trim() || raw.length>160 || raw.includes("\0"))throw Error("请输入 1–160 个字符");
  const terms=raw.trim().split(/\s+/);
  if(terms.length>8)throw Error("最多 8 个关键词");
  const columns=table.columns.filter(c=>["text","varchar","char"].includes(c.type)).map(c=>c.name);
  if(!columns.length)throw Error("当前表没有文本字段");
  if(native && !asOf && table.schema==="public" && table.name==="docs"){
    // Fetch original text instead of a byte-truncated FTS snippet.
    const phrase=terms.join(" ").replace(/'/g,"''");
    const sql="SELECT d.id,d.title,d.body,f.score FROM POLLY_FTS('docs','body_fts','"+
      phrase+"',50) AS f JOIN docs d ON d.id=f.key_id ORDER BY f.score DESC";
    const hits=metadata((await query(sql)).rows);
    return {engine:"POLLY_FTS · body_fts",rows:hits.map(h=>({id:h.ID,title:h.TITLE,body:h.BODY})),scores:hits.map(h=>h.SCORE)};
  }
  const conditions=terms.map((_,i)=>"("+columns.map(k=>"POSITION($"+(i+1)+" IN LOWER("+identifier(k)+")) > 0").join(" OR ")+")");
  const data=await readRows(query,table,asOf+" WHERE "+conditions.join(" AND ")+" LIMIT 50",terms.map(t=>t.toLowerCase()));
  return {engine:"文本扫描",rows:data.rows};
}
