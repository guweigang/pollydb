import {english} from "./locale.mjs";
import {downloadWorker} from "./transfers.mjs";
import {inspectBlob} from "./blobs.mjs";
import {uploadsJS} from "./uploads-vendor.mjs";
import {sqlJS,documentJS} from "./sql-vendor.mjs";
import {filesJS} from "./files-vendor.mjs";
import {storageAction,storageStatus,fileResponse} from "./objects.mjs";
import {nodePlan,queryNodes} from "./nodes.mjs";
import {home,homeEnglish} from "./demo.mjs";
import {privateBranch,resetVisitor,openVisitor,accessible,textSearch} from "./experience.mjs";
import {ddl} from "./schema.mjs";
import {historyForUI,previewMerge,merge,revert,commitGraph,metadata,identifier,inBranch,createBranch,changeRows,indexColumns,whereClause,readRows,diff} from "./repository.mjs";
import { page,guestPage,pageEnglish,guestEnglish } from "./page.mjs";

const catalog = `SELECT n.nspname, c.relname, a.attname, a.atttypid, a.attnotnull
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
  WHERE c.relkind='r' ORDER BY n.nspname,c.relname,a.attnum`;
const types = {16:"boolean",17:"blob",20:"bigint",21:"smallint",23:"integer",25:"text",
  700:"real",701:"double",1042:"char",1043:"varchar",1082:"date",1114:"timestamp",1700:"numeric"};

async function tables(query) {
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

export default function handle(ctx){return serve(ctx,false)}

export async function serve(ctx,guest) {
  ctx.header("cache-control","no-store");
  ctx.header("content-security-policy","default-src 'none'; style-src 'unsafe-inline'; script-src 'self' 'unsafe-inline'; worker-src 'self'; connect-src 'self' blob:; img-src blob: data:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'");
  const host = ctx.header("host");
  if (!/^(127\.0\.0\.1|localhost)(:\d+)?$/.test(host)) return ctx.json({error:"Local only"},403);
  const en=/(?:^|;\s*)pollydb_locale=en(?:;|$)/.test(ctx.header("cookie")||"");
  const get = ctx.method === "GET";
  if(get && ["/assets/studio-files.js","/assets/studio-editors.js","/assets/studio-uploads.js"].includes(ctx.path)){
    ctx.header("content-type","application/javascript; charset=utf-8");
    if(ctx.path==="/assets/studio-uploads.js")return ctx.text(uploadsJS,200);
    return ctx.text(ctx.path==="/assets/studio-files.js"?filesJS:guest?documentJS:sqlJS,200);
  }
  if(get&&ctx.path==="/assets/transfer-worker.js"){
    ctx.header("content-type","application/javascript; charset=utf-8");
    const worker="("+downloadWorker.toString()+")()";
    return ctx.text(en?english(worker):worker,200);
  }
  if(get&&ctx.path==="/api/storage"){
    if(guest)return ctx.json({error:"Not found"},404);
    const offset=ctx.queryParam("offset","0"),history=ctx.queryParam("history","0");
    if(![offset,history].every(v=>/^[0-9]{1,9}$/.test(v)))return ctx.json({error:"Invalid offset"},400);
    try{return ctx.json(await storageStatus(offset,history),200)}
    catch(e){return ctx.json({error:"Storage unavailable"},e.status===403?403:503)}
  }
  const consoleRequest = ctx.method === "POST" && ctx.path === "/api/sql";
  const bad = error => ctx.json({error},400);
  if(get && guest && ctx.path==="/")return ctx.html(en?homeEnglish:home,200);
  if(get && ctx.path===(guest?"/studio":"/"))return ctx.html(guest?(en?guestEnglish:guestPage):(en?pageEnglish:page),200);
  const post=ctx.method==="POST";
  if(post && (ctx.header("x-studio")!=="query" || (ctx.header("origin") && ctx.header("origin")!=="http://"+host)))
    return ctx.json({error:"仅支持本地同源请求"},403);
  if(post&&ctx.path==="/api/storage"){
    if(guest)return ctx.json({error:"Not found"},404);
    if(ctx.bodyText("").length>256)return bad("Invalid request");
    const command=ctx.jsonBody(null);
    if(!command||!["start","pause","resume","clear-cache","gc"].includes(command.action))return bad("Invalid action");
    if(["clear-cache","gc"].includes(command.action)&&command.confirm!==command.action)return bad("Confirmation required");
    try{
      await storageAction(command.action);
      return ctx.json({ok:true},200);
    }catch(e){return ctx.json({error:"Storage action failed"},[400,403,409].includes(e.status)?e.status:503)}
  }
  const files=post&&ctx.path==="/api/files";
  if(files&&ctx.bodyText("").length>131072)return ctx.json({error:"文件控制请求限 128 KiB"},413);
  if(post && ctx.path==="/api/commit" && ctx.bodyText("").length>3000000)return bad("单次提交过大，请分批提交");
  if(guest && post && !files && ctx.bodyText("").length>131072)return bad("每次请求限 128 KiB");
  const body=post?ctx.jsonBody(null):null;
  if(files&&(!body||body.data!==undefined||!["delete","read","list","history","begin","parts","signPart","complete","abort","range","download"].includes(body.op)))return bad("文件操作无效");
  const writing=files&&["delete","begin","signPart","complete","abort"].includes(body.op);
  const label=ctx.queryParam("branch","main");
  if(guest && post && ctx.path==="/api/session"){
    try{return ctx.json({token:await openVisitor(ctx.runtime.db,body?.random)},200)}
    catch{return ctx.json({error:"无法初始化访客分支，请稍后再试"},503)}
  }
  const branch=guest?privateBranch(ctx):label;
  if(guest && !branch && post && ctx.path==="/api/expire"){
    // Only expired credentials may trigger cleanup. New sessions retry missed cleanup.
    try{await resetVisitor(ctx.runtime.db,ctx.header("x-playground-session"))}catch{}
  }
  if(guest && !branch)return ctx.json({error:"访客会话已过期，请重新体验"},401);
  if(guest && post && ctx.path==="/api/reset"){
    if(label!=="main" || body?.confirm!=="reset" || ctx.queryParam("snapshot",""))return bad("请确认重置");
    try{await resetVisitor(ctx.runtime.db,branch);return ctx.json({ok:true},200)}
    catch{return ctx.json({error:"重置未完成，请稍后重试"},503)}
  }
  if(guest && (label!=="main" || !(get?["/api/catalog","/api/history","/api/diff","/api/graph","/api/rows","/api/health"]:
      ["/api/blob","/api/files","/api/nodes","/api/rows","/api/search","/api/commit","/api/revert"]).includes(ctx.path)))
    return ctx.json({error:"访客环境不支持该操作"},403);
  if(post && ctx.queryParam("snapshot","") && (!files||writing) && !["/api/blob","/api/nodes","/api/rows","/api/search"].includes(ctx.path))
    return bad("历史快照只读");
  try {
    let fileTask;
    const response=await inBranch(ctx.runtime.db,branch,async(query,head,branches)=>{
    const database=metadata((await query("SELECT current_database() AS db_name")).rows)[0].DB_NAME;
    if(!database || guest!==(database==="playground"))throw Error("数据源配置错误");
    if(guest){
      branches=[{BRANCH_NAME:"main",HEAD_COMMIT:head,IS_CURRENT:"t"}];
      if(ctx.path==="/api/diff" && !await accessible(query,branch,[ctx.queryParam("from",""),ctx.queryParam("to","")]))
        return ctx.json({error:"不可访问该版本"},403);
      if((writing && !["signPart","abort"].includes(body.op)) || (post && ["/api/commit","/api/revert"].includes(ctx.path))){
        if(body?.branch!=="main")return ctx.json({error:"分支无效"},403);
        body.branch=branch;
        const log=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 51)")).rows);
        const baseline=metadata((await query("SELECT * FROM POLLY_LOG('main', 101)")).rows);
        if(log.length>50&&!log.slice(0,50).some(c=>baseline.some(b=>b.COMMIT_CID===c.COMMIT_CID)))return bad("体验已达 50 次提交，请重新体验");
      }
    }
    if(files){
      const id=ctx.queryParam("snapshot","")||head;
      if(id!==head&&(!/^[a-f0-9]{64}$/.test(id)||(guest&&!await accessible(query,branch,[id]))))
        return ctx.json({error:"不可访问该版本"},403);
      let log=[];
      if(body.op==="history"){
        log=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 100)")).rows);
        const start=log.findIndex(c=>c.COMMIT_CID===id);
        if(start<0)return bad("仅显示最近 100 次提交以内的历史");
        log=log.slice(start);
      }
      fileTask=()=>fileResponse(ctx,guest,branch,head,id,body,log);
      return null;
    }
    if(get && ctx.path==="/api/graph")
      return ctx.json({branches,head,...await commitGraph(query,branches,head)},200);
    if(get && ctx.path==="/api/preview")
      return ctx.json(await previewMerge(query,branch,ctx.queryParam("source","")),200);
    if(post && ["/api/merge","/api/revert"].includes(ctx.path)){
      if(!body || body.branch!==branch || head!==body.head)
        return ctx.json({error:"目标分支已变化，请刷新后重试"},409);
      if(ctx.path==="/api/merge"){
        if(!branches.some(b=>b.BRANCH_NAME===body.source && b.HEAD_COMMIT===body.sourceHead))
          return ctx.json({error:"来源分支已变化，请重新预览"},409);
        await merge(query,branch,body);
      }else await revert(query,branch,body);
      return ctx.json({ok:true},200);
    }
    if (get && ctx.path==="/api/history"){
      const commits=metadata((await query("SELECT * FROM POLLY_LOG('"+branch.replace(/'/g,"''")+"', 100)")).rows);
      const items=ctx.queryParam("parents","")==="1"?await historyForUI(query,commits):commits;
      return ctx.json({commits:items,branches,head},200);
    }
    if (get && ctx.path==="/api/diff"){
      const table=(await tables(query)).find(t=>t.sqlName===ctx.queryParam("table",""));
      return ctx.json({changes:await diff(query,table,ctx.queryParam("from",""),ctx.queryParam("to",""))},200);
    }
    if(post && ctx.path==="/api/schema"){
      if(!body || body.branch!==branch || body.head!==head)return ctx.json({error:"版本已更新，请刷新"},409);
      const sql=ddl(body.spec);
      if(body.preview!==sql || body.databaseWide!==true)return bad("请确认全库结构变更");
      if(["createIndex","dropIndex"].includes(body.spec.action)){
        const spec=body.spec;
        const table=(await tables(query)).find(t=>t.schema===spec.schema && t.name===spec.name);
        if(!table)return bad("目标表不存在");
        if(spec.action==="dropIndex" && !table.indexes.some(i=>i.name===spec.index && !i.primary && !i.unique))
          return bad("只能删除此表上的普通索引");
        if(spec.action==="createIndex" && !spec.fields.every(k=>table.columns.some(c=>c.name===k)))
          return bad("索引字段不存在");
      }
      if(body.spec.action.startsWith("drop") && body.confirm!==(body.spec.action==="dropIndex"?body.spec.index:body.spec.column||body.spec.name||body.spec.schema))
        return bad("删除前需输入完整名称");
      await query(sql);
      return ctx.json({ok:true},200);
    }
    if(post && ["/api/branch","/api/commit"].includes(ctx.path)){
      if(!body || body.branch!==branch || body.head!==head) return ctx.json({error:"分支已更新，请刷新后重试"},409);
      if(ctx.path==="/api/branch") await createBranch(query,body.name,branch);
      else {
        await changeRows(query,await tables(query),body,guest);
      }
      return ctx.json({ok:true},200);
    }
    if (get && ["/api/health","/api/catalog"].includes(ctx.path)) {
      const info = {ok:true,project:"pollydb-studio",database};
      if (ctx.path === "/api/catalog") {
        const schemas=metadata((await query("SELECT nspname FROM pg_catalog.pg_namespace ORDER BY nspname")).rows)
          .map(r=>r.NSPNAME).filter(n=>!n.startsWith("pg_") && n!=="information_schema");
        Object.assign(info,{tables:await tables(query),schemas,branches,head,branch:label,guest});
      }
      return ctx.json(info,200);
    }
    if (((get || post) && ctx.path === "/api/rows") || (post && ["/api/blob","/api/search","/api/nodes"].includes(ctx.path))) {
      const table = (await tables(query)).find(t=>t.schema===ctx.queryParam("schema","public") && t.name===ctx.queryParam("table",""));
      if (!table) return ctx.json({error:"找不到表"},404);
      const snapshot=ctx.queryParam("snapshot","");
      if(snapshot && (!/^[a-f0-9]{64}$/.test(snapshot) || (guest && !await accessible(query,branch,[snapshot]))))
        return ctx.json({error:"不可访问该版本"},403);
      const asOf=snapshot?" AS OF COMMIT '"+snapshot+"'":"";
      if(ctx.path==="/api/blob"){
        return ctx.json(await inspectBlob(query,table,branch,snapshot||head,body,guest),200);
      }
      if(ctx.path==="/api/nodes"){
        if(!body || typeof body.compare!=="string")return bad("查询参数不完整");
        if(body.compare && (!/^[a-f0-9]{64}$/.test(body.compare) || (guest&&!await accessible(query,branch,[body.compare]))))
          return ctx.json({error:"不可访问该版本"},403);
        try{nodePlan(table,body,snapshot)}catch(e){return bad(e.message)}
        return ctx.json(await queryNodes(query,table,body,snapshot,head),200);
      }
      if(ctx.path==="/api/search")return ctx.json({...await textSearch(query,table,body?.terms,asOf,guest && !body?.scan),head},200);
      const offset = Number(ctx.queryParam("offset","0"));
      const size = Number(ctx.queryParam("size","10"));
      const sort = Number(ctx.queryParam("sort","0"));
      if (!Number.isSafeInteger(offset) || offset<0 || ![10,25,50].includes(size) ||
          !Number.isInteger(sort) || !table.columns[sort]) return bad("分页或排序参数无效");
      const order = identifier(table.columns[sort].name) + (ctx.queryParam("dir","")==="desc" ? " DESC":" ASC");
      const tie = table.keys.filter(k=>k!==table.columns[sort].name).map(k=>", "+identifier(k)).join("");
      if(post && !body?.filter)return bad("缺少筛选条件");
      const {sql,params}=whereClause(table,body?.filter);
      const total = (await query("SELECT COUNT(*) AS total FROM "+table.sqlName+asOf+sql,params)).rows[0];
      const result = await readRows(query,table,asOf+sql+` ORDER BY ${order}${tie} LIMIT ${size} OFFSET ${offset}`,params);
      return ctx.json({...result,head,total:Number(total.TOTAL ?? total.total)},200);
    }
    if (consoleRequest) {
      if (typeof body?.sql !== "string" || body.sql.length>16000) return bad("请输入 16000 字符以内的 SQL");
      const sql = body.sql.trim().replace(/;$/, "").trim();
      if (!/^select\s/i.test(sql) || /[;\0]|--|\/\*|\b(into|nextval|setval|insert|update|delete|drop|alter|create|copy|call|execute)\b/i.test(sql))
        return bad("仅支持一条 SELECT 查询，请移除注释、写操作和多余分号。");
      const start = Date.now();
      const result = await query("SELECT * FROM ("+sql+") AS studio_result LIMIT 201");
      return ctx.json({columns:result.columns,rows:result.rows.slice(0,200),truncated:result.rows.length>200,ms:Date.now()-start},200);
    }
    return ctx.json({error:"not_found"},404);
    });
    return fileTask?await fileTask():response;
  } catch (err) {
    if(guest){
      try{
        const exists=await inBranch(ctx.runtime.db,"main",async(q,h,refs)=>refs.some(b=>b.BRANCH_NAME===branch));
        if(!exists)return ctx.json({error:"体验分支已重置"},401);
      }catch{}
    }
    const reason=guest?"访客请求失败，请检查字段值、主键或版本后重试":String(err.message).slice(0,400);
    return ctx.json({ok:false,error:reason},post || ctx.path==="/api/diff" ? 400:503);
  }
}
