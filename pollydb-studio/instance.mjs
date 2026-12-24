import {studioEnv} from "./runtime-config.mjs";
import crypto from "node:crypto";
import {valid} from "./database-requests.mjs";
import {roleFor,hash,validName,fetchRecord,saveRecord,dataDirectory} from "./access.mjs";
import {metadata} from "./repository.mjs";

export function instanceJob(ctx,session){
  const {user,identity,post,get}=session;
  if(!session.systemAdmin)return ctx.json({error:"Access denied"},403);
  if(get){
    const id=ctx.queryParam("id","");
    if(!/^[a-f0-9]{64}$/.test(id))return ctx.json({error:"Invalid job"},400);
    const result=fetchRecord(dataDirectory("instance-out"),id);
    return result?ctx.json(result,result.ok?200:409):ctx.json({pending:true},202);
  }
  const body=post&&ctx.bodyText("").length<4096?ctx.jsonBody(null):null;
  const action=body?.action;
  if(!["adopt","attach","detach","create-local","overview","backup","import","clone","rename","archive","delete","restore","policy"].includes(action))
    return ctx.json({error:"Invalid operation"},400);
  if(!["overview","create-local","adopt"].includes(action)&&(!validName(body.database)||!/^\d+$/.test(body.oid)||body.confirm!==body.database))
    return ctx.json({error:"Confirmation required"},422);
  if(["clone","rename","import","create-local","adopt"].includes(action)&&!valid(body.destination))return ctx.json({error:"Invalid database request"},422);
  if(action==="import"&&!/^[a-f0-9]{64}$/.test(body.backup))return ctx.json({error:"Invalid backup"},422);
  const policy=body.policy;
  if(action==="policy"&&(!policy||typeof policy.automatic!=="boolean"||
    ![policy.cache_bytes,policy.quarantine,policy.interval].every(Number.isSafeInteger)))return ctx.json({error:"Invalid policy"},422);
  const id=hash(crypto.randomUUID());
  saveRecord(dataDirectory("instance-in"),id,{action,user,identity,expires:Math.floor(Date.now()/1000)+300,
    database:body.database||"",oid:String(body.oid||""),destination:body.destination||"",backup:body.backup||"",policy:policy||{}});
  return ctx.json({id},202);
}

export async function matrix(pool,session){
  const query=async sql=>{
    const result=await pool.query(sql);
    if(!result.ok)throw Error("Catalog unavailable");
    return metadata(result.rows);
  };
  const roles=await query("SELECT rolname,rolsuper,rolcanlogin FROM pg_catalog.pg_roles");
  const elevated=v=>["true","t","1"].includes(String(v));
  const users=roles.filter(r=>r.ROLNAME!=="polly.system").map(r=>({
    user:r.ROLNAME,enabled:elevated(r.ROLCANLOGIN),system:elevated(r.ROLSUPER),
    protected:elevated(r.ROLSUPER)||[session.user,studioEnv.STUDIO_DB_USER].includes(r.ROLNAME),roles:[]
  }));
  const names=session.databases.map(d=>d.name);
  for(const name of names){
    const grants=await query("SELECT * FROM POLLY_GRANTS('"+name+"')");
    for(const u of users)u.roles.push(u.system?"sysadmin":roleFor(grants,u.user)||"none");
  }
  return {names,users};
}

export async function instancePage({$,main,api,link,div,node,btn,notice,isEnglish,input,field}){
  $("nav").append(link(["返回控制台","Console"],"/admin"),link("PollyHub","/"));
  const {names,users}=await api("/admin/api/matrix");
  const search=input();search.type="search";search.placeholder=isEnglish()?"Filter users":"筛选用户";
  search.className="instanceSearch";
  const wrap=node("section","","instanceSection"),table=node("table"),area=node("div","","grid");
  const roles={none:["无权限","None"],reader:["只读","Reader"],writer:["读写","Writer"],admin:["库管理员","Admin"],sysadmin:["系统管理员","System admin"]};
  const header=table.createTHead().insertRow();
  header.append(node("th",["账号","Account"]));
  for(const name of names){
    const cell=node("th");cell.append(link(name,"/admin?db="+encodeURIComponent(name)));header.append(cell);
  }
  const body=table.createTBody();
  for(const u of users){
    const row=body.insertRow();
    row.append(node("th",u.user+(u.enabled?"":" ⏸")));
    u.roles.forEach((role,i)=>{
      const cell=row.insertCell(),database=names[i];
      if(u.protected){cell.append(node("small",roles[role]));return}
      const select=node("select");
      select.setAttribute("aria-label",u.user+" / "+database);
      for(const value of ["none","reader","writer","admin"]){
        const option=node("option",roles[value]);option.value=value;select.add(option);
      }
      select.value=role;
      select.onchange=async()=>{
        const next=select.value,previous=u.roles[i];
        if(!confirm(u.user+" · "+database+"\n"+previous+" → "+next+"?")){select.value=previous;return}
        select.disabled=true;
        try{
          await api("/admin/api/users?db="+encodeURIComponent(database),{op:"grant",user:u.user,role:next,previous});
          u.roles[i]=next;notice([u.user+" 权限已更新",u.user+" permissions updated"]);
        }catch(e){select.value=previous;notice(e.message,true)}
        finally{select.disabled=false}
      };
      cell.append(select);
    });
  }
  search.oninput=()=>users.forEach((u,i)=>body.rows[i].hidden=!u.user.toLowerCase().includes(search.value.trim().toLowerCase()));
  area.append(table);
  const grantsHeading=node("div");
  grantsHeading.append(node("h2",["数据库授权","Database grants"]),node("p",
    ["这里显示显式授权。公开协作权限由各库的公开与注册设置决定。","Explicit grants are shown here. Public collaboration is controlled by each database’s publishing settings."]));
  const grantsToolbar=div(grantsHeading,search);
  grantsToolbar.classList.add("instanceToolbar");
  wrap.append(grantsToolbar,area);
  main.append(div(node("h1",["实例管理","Instance administration"]),node("code",names.length+" DB","pill")),wrap);
  const t=(zh,en)=>isEnglish()?en:zh;
  const run=async body=>{
    const {id}=await api("/admin/api/instance",body);
    for(let i=0;i<600;i++){
      await new Promise(r=>setTimeout(r,i<12?300:1500));
      const result=await api("/admin/api/instance?id="+id);
      if(!result.pending)return result;
    }
    throw Error(t("任务仍在运行，请刷新核对结果","Job still running. Refresh to check progress."));
  };
  const summary=node("section","","instanceSection");
  main.insertBefore(summary,wrap);
  const create=input();create.className="instanceName";create.placeholder=t("新数据库名","New database name");
  const backend=node("select");
  for(const [value,title] of [["default",["实例默认存储","Instance default"]],["local",["仅本地存储","Local only"]]]){
    const opt=node("option",title);opt.value=value;backend.add(opt);
  }
  summary.append(div(node("h2",["数据库","Databases"]),create,backend,btn(["新建","Create"],async()=>{
    if(backend.value==="local")await run({action:"create-local",destination:create.value.trim()});
    else await api("/admin/api/databases",{name:create.value.trim()});
    location.reload()
  },"primary")));
  const attach=btn(["挂载已有库","Attach existing"],async()=>{
    const name=prompt(t("请输入 Meta/attachments 下已有本地库的目录名","Enter an existing local directory name under Meta/attachments"))?.trim();
    if(!name)return;
    if(!confirm(t("挂载本地数据库并保留原文件","Attach local database and keep existing files")+" · "+name+"?"))return;
    await run({action:"adopt",destination:name});
    location.reload();
  });
  summary.firstChild.classList.add("instanceToolbar");
  summary.firstChild.append(attach);
  const inventory=await run({action:"overview"});
  const grid=node("div","","grid"),dbs=node("table");
  grid.append(dbs);summary.append(grid);
  const heads=dbs.createTHead().insertRow();
  for(const text of [["数据库","Database"],["状态","State"],["表","Tables"],["分支","Branches"],["提交","Commits"],["本地占用","Local size"],["操作","Actions"]])heads.append(node("th",text));
  const states={detached:["已卸载","Detached"],open:["在线","Online"],archived:["已归档","Archived"],deleted:["回收站","Recycle bin"]};
  const refresh=()=>location.replace("/admin/instance");
  const rows=dbs.createTBody();
  const actions={attach:["重新挂载","Reattach"],detach:["卸载","Detach"],backup:["备份","Back up"],clone:["克隆","Clone"],rename:["重命名","Rename"],archive:["归档","Archive"],delete:["移入回收站","Recycle"],restore:["恢复","Restore"],policy:["存储策略","Storage policy"],import:["导入为新库","Import as new"]};
  function command(d,action,backup){
    return btn(actions[action],async()=>{
      const label=actions[action][+isEnglish()];
      const body={database:d.name,oid:d.oid,action,confirm:d.name,backup};
      if(["clone","rename","import"].includes(action)){
        body.destination=prompt(label+" · "+t("新数据库名","New database name"))?.trim();
        if(!body.destination)return;
      }
      if(["archive","delete","rename","detach"].includes(action)){
        if(prompt(label+" · "+t("输入当前库名确认","Type the current name to confirm")+"\n"+d.name)!==d.name)return;
      }
      if(action==="policy"){
        const p=d.policy;
        const cache=prompt(d.name+" · "+t("缓存上限 MiB","Cache limit MiB"),p.cache_bytes/1048576);
        if(cache===null)return;
        const interval=prompt(t("自动 GC 间隔（秒，至少 60，0 关闭）","Automatic GC interval in seconds, minimum 60, 0 disables"),p.automatic?p.interval:0);
        if(interval===null)return;
        const quarantine=prompt(t("隔离期（秒，至少 3600）","Quarantine in seconds, minimum 3600"),p.quarantine);
        if(quarantine===null)return;
        if(!confirm(d.name+" · "+cache+" MiB · GC "+interval+"s · "+quarantine+"s?"))return;
        body.policy={cache_bytes:Number(cache)*1048576,automatic:Number(interval)!==0,interval:Number(interval)||p.interval,quarantine:Number(quarantine)};
      }
      notice([label+"…",label+"…"]);
      const result=await run(body);
      if(action==="backup"){showBackup(result.name,d);notice(["备份已完成","Backup completed"])}
      else refresh();
    });
  }
  for(const d of inventory.items){
    const row=rows.insertRow(),live=d.state==="open";
    row.insertCell().append(live?link(d.name,"/admin?db="+encodeURIComponent(d.name)):node("strong",d.name));
    row.insertCell().append(node("small",states[d.state]||d.state,"pill"));
    const m=d.metrics;
    const count=row.insertCell();count.textContent="—";
    if(live)api("/admin/api/catalog?db="+encodeURIComponent(d.name)).then(c=>count.textContent=c.tables.length).catch(()=>{});
    for(const value of [m.branches,m.commits,(m.local_bytes/1048576).toFixed(2)+" MiB"])row.insertCell().textContent=String(value);
    const controls=div();row.insertCell().append(controls);
    if(live){
      controls.append(command(d,"backup"),command(d,"clone"));
      if(d.policy.cache_bytes)controls.append(command(d,"policy"));
      if(d.managed)controls.append(command(d,"rename"),command(d,"archive"),command(d,"detach"));
    }else if(d.managed&&d.state==="detached"){
      controls.append(command(d,"attach"));
    }else if(d.managed){
      controls.append(command(d,"restore"));
      if(d.state==="archived")controls.append(command(d,"delete"));
    }
  }
  summary.append(node("p",["卸载会停止数据库访问，保留原文件和权限，可随时重新挂载。归档和回收均保留数据。克隆及导入创建独立私有库，不复制账号和授权。","Detaching stops database access and preserves files and grants for reattachment. Archiving and recycling retain data. Clones and imports are private, with no copied accounts or grants."]));
  const backups=node("details");
  backups.append(node("summary",["备份与导入","Backups and import"]),node("p",["服务器目录为 STUDIO_STATE_DIR/database-backups。导入受信任的完整备份目录，目录名须为 64 位小写十六进制。","The server uses STUDIO_STATE_DIR/database-backups. Import trusted complete directories named with 64 lowercase hex characters."]));
  summary.append(backups);
  function showBackup(key,d){
    const item=div(node("code",key));
    if(d)item.append(command(d,"import",key));
    backups.append(item);backups.open=true;
  }
  for(const key of inventory.backups)showBackup(key,inventory.items.find(d=>d.state==="open"));
}
