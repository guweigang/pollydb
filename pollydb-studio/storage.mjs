export const storageCSS=`
#storage{width:100%;border:0;justify-content:start;background:transparent;gap:10px;padding:7px;margin-bottom:12px}
#storage:hover,.inStorage #storage{background:var(--mint);color:var(--green);font-weight:600}
.inStorage nav,.inStorage #basketBtn,.inStorage #timeBar{display:none!important}
#storagePanel{display:flex;flex-direction:column;gap:var(--workspace-gap);overflow:auto;min-height:0;flex:1;padding-bottom:var(--workspace-gap);font-variant-numeric:tabular-nums}
#storagePanel>*{flex:none}
#storagePanel .row{gap:10px;flex-wrap:wrap}
#storagePanel .stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,190px),1fr));border:1px solid var(--line);border-radius:6px;overflow:hidden;gap:1px;background:var(--line)}
#storagePanel article{background:white;padding:15px;display:grid;grid-template-rows:auto auto 5px auto;gap:10px;min-width:0}
#storagePanel .stats button{justify-self:start;font-size:12px;min-height:30px}
#storagePanel .stats button:disabled{opacity:.52}
#storagePanel .storageFeedback{font-size:13px}
#storagePanel strong{font:600 19px var(--mono);color:#073f60;overflow-wrap:anywhere}
#storagePanel small{font-size:12px;color:var(--sub)}
#storagePanel .meter{height:5px;border-radius:2px;background:#e8eff4}
#storagePanel .meter div{height:100%;background:#008b83;border-radius:2px}
#storagePanel .panel{max-height:55vh}
#storagePanel .panel p{padding:28px 12px;text-align:center;color:var(--sub)}
#storagePanel code{font:12px var(--mono);user-select:all}
#storagePanel td{max-width:none}
#storagePanel [aria-pressed=true]{background:var(--mint);border-color:#79bcb8;color:#006876}
#storagePanel .bad{color:#ad3939}
#storagePanel .scope{color:var(--green);font-weight:600}
`;

export function storageView({$,el,request}){
  const panel=$("storagePanel");
  let seq=0,timer,report,updated,error,history=false,offset=0,records=0;
  const t=(zh,en)=>document.documentElement.lang==="en"?en:zh;
  const bytes=n=>{
    if(n==null)return "—";
    let i=0;
    while(n>=1024&&i<5){n/=1024;i++}
    return n.toFixed(i?2:0)+" "+["B","KiB","MiB","GiB","TiB","PiB"][i];
  };
  const date=n=>n?new Date(n*1000).toLocaleString(document.documentElement.lang,{hour12:false}):"—";
  function node(tag,text="",cls=""){
    const n=el(tag,text);n.className=cls;return n;
  }
  const action=(label,fn,disabled=false)=>{
    const n=node("button",label);n.onclick=fn;n.disabled=disabled;return n;
  };
  let busy="",feedback="";
  const fast=d=>d?.gc_running||d?.migration==="running"||d?.migration==="pruning";
  async function execute(command){
    if(busy||error||panel.hidden)return;
    const warning={
      "clear-cache":t("清空此存储前缀下所有库共用的本地读缓存？不会删除原件或 S3 对象。后续读取可能产生下载费用。",
        "Clear the local read cache shared by this prefix? Originals and S3 objects are preserved. Future reads may incur download charges."),
      gc:t("对整个存储前缀执行一轮 GC？已过隔离期且仍无引用的对象可能被永久删除。新发现的对象只会进入隔离清单。",
        "Run one GC pass across the entire prefix? Unreferenced objects past quarantine may be permanently deleted. Newly identified objects will only be quarantined.")
    }[command];
    if(warning&&!window.confirm($("database").textContent+" · "+warning))return;
    const id=++seq;
    clearTimeout(timer);
    busy=command;feedback="";render();
    try{
      await request("storage",{action:command,...(warning?{confirm:command}:{})});
      feedback=command;
    }catch(e){
      feedback=e.status===409?"conflict":e.status===403?"denied":"failed";
    }finally{
      busy="";
      if(!panel.hidden){if(id!==seq)feedback="";await refresh()}
    }
  }
  function controls(stats,d){
    const add=(index,name,label,disabled)=>{
      const button=action(label,()=>execute(name),Boolean(busy||error||disabled));
      button.dataset.storageAction=name;
      stats.children[index].append(button);
    };
    const paused=d.migration==="paused",running=["running","pruning"].includes(d.migration);
    const mode=paused?"resume":running?"pause":"start";
    add(1,mode,paused?t("恢复迁移","Resume migration"):running?t("暂停迁移","Pause migration"):t("启动迁移","Start migration"),
      d.mode!=="hybrid"||mode==="start"&&(d.migration_active||!d.local_files||d.verified_at));
    add(2,"clear-cache",t("清理缓存","Clear cache"),!d.cache_limit||!d.cache_files);
    add(3,"gc",d.gc_running?t("GC 执行中…","GC running…"):t("手动触发 GC","Run GC"),!d.gc_available||d.gc_running);
    const messages={
      start:t("已提交迁移任务。","Migration queued."),
      pause:t("已请求暂停，当前批次会先完成。","Pause requested. The current batch will finish first."),
      resume:t("已恢复迁移。","Migration resumed."),
      "clear-cache":t("读缓存已清理。","Read cache cleared."),
      gc:t("已提交本轮 GC。","GC pass requested."),
      conflict:t("任务状态已变化或操作不可用，请检查最新状态。","State changed or operation unavailable. Check the refreshed status."),
      denied:t("没有执行此操作的权限。","Insufficient permissions."),
      failed:t("无法确认操作结果，请检查最新状态和服务日志。","Could not confirm the outcome. Check status and server logs.")
    };
    const line=node("div","","row storageFeedback");
    line.setAttribute("role","status");
    const note=busy?t("正在提交…","Submitting…"):messages[feedback];
    if(note)line.append(node("span",note,["failed","denied","conflict"].includes(feedback)?"bad":"scope"));
    if(d.migration_retrying&&!paused)line.append(node("span",t("迁移遇到错误，正在重试。","Migration failed and will retry."),"bad"));
    if(d.mode==="hybrid"&&!d.gc_available)line.append(node("small",t("手动 GC 需要非空前缀和 exclusive_prefix=true。","Manual GC requires a non-empty prefix and exclusive_prefix=true.")));
    if(d.gc_finished&&!d.gc_running){
      const failed=d.gc_result==="failed";
      line.append(node("small",(failed?t("上轮 GC 失败 · ","Last GC failed · "):t("上轮 GC 完成 · ","Last GC completed · "))+date(d.gc_finished),failed?"bad":"push"));
    }
    if(line.childNodes.length)panel.append(line);
  }
  function render(){
    if(panel.hidden)return;
    const old=panel.querySelector(".panel");
    const y=panel.scrollTop,x=old?.scrollLeft||0,top=old?.scrollTop||0;
    const focused=panel.contains(document.activeElement)?document.activeElement.dataset.key:null;
    const d=report,bar=node("div","","row");
    panel.replaceChildren(bar);
    if(error){
      const msg=node("span",error===403?t("需要管理员权限","Administrator access required"):t("无法获取存储状态，请检查 pollyd 和 S3 接口。","Storage unavailable. Check pollyd and the S3 API."),"bad");
      msg.setAttribute("role","alert");
      bar.append(msg,action(t("重试","Retry"),refresh));
    }
    if(!d){
      if(!error)bar.append(node("small",t("正在读取存储状态…","Loading storage status…")));
      return;
    }
    const hybrid=d.mode==="hybrid",off=t("未启用","Disabled");
    bar.append(node("code",$("database").textContent),node("span",hybrid?t("本地数据库 + S3","Local database + S3"):t("本地存储","Local storage"),"scope"),
      node("small",hybrid?t("迁移按库统计，缓存和 GC 按存储前缀统计。","Migration is per database. Cache and GC cover the storage prefix."):
        t("此库未启用 S3 Blob Store。","S3 Blob Store is not enabled for this database.")),
      node("small",(error?t("上次成功更新 ","Last successful update "):fast(d)?t("每 3 秒刷新 · ","Every 3 s · "):t("每 15 秒刷新 · ","Every 15 s · "))+updated.toLocaleTimeString(),"push"));
    const stats=node("div","","stats");panel.append(stats);
    function metric(name,value,detail,ratio){
      const card=node("article"),track=node("div"),fill=node("div");
      if(ratio!=null){
        track.className="meter";fill.style.width=Math.min(100,ratio*100)+"%";track.append(fill);
      }
      card.append(node("small",name),node("strong",value),track,node("small",detail));stats.append(card);
    }
    const chunks=t(" 个内容块"," blocks");
    metric(t("本地原件","Local originals"),bytes(d.local_bytes),d.local_files+chunks);
    const state={disabled:hybrid?(d.local_files?t("待启动","Ready"):t("无需迁移","No pending blocks")):off,empty:t("无需迁移","No pending blocks"),paused:t("已暂停","Paused"),
      running:t("迁移中","Running"),verified:t("已验证","Verified"),pruned:t("原件已清理","Pruned"),
      pruning:t("等待或正在清理","Pruning scheduled or active")}[d.migration]||"—";
    const ratio=d.total_files?d.verified_files/d.total_files:null;
    metric(t("迁移进度","Migration"),ratio==null?state:(ratio*100).toFixed(1)+"% · "+state,
      hybrid?d.verified_files+" / "+d.total_files+chunks+" · "+bytes(d.verified_bytes)+" / "+bytes(d.total_bytes):"—",ratio);
    const usage=d.cache_limit?d.cache_bytes/d.cache_limit:null;
    metric(t("读缓存","Read cache"),usage==null?off:bytes(d.cache_bytes),usage==null?"—":
      (usage*100).toFixed(1)+"% · "+bytes(d.cache_limit)+" · "+d.cache_files+chunks,usage);
    metric(t("自动回收","Automatic GC"),d.gc_enabled?t("已启用","Enabled"):off,
      hybrid?t("隔离期 ","Quarantine ")+d.quarantine_seconds+" s":"—");
    controls(stats,d);
    const tabs=node("div","","row storageTabs");
    for(const h of [false,true]){
      const label=h?t("回收记录","Collection history"):t("GC 隔离清单","GC quarantine");
      const tab=action(label+" · "+(h?d.history_count:d.quarantine_count),()=>{history=h;render();panel.querySelector(".panel").scrollTo(0,0)});
      tab.setAttribute("aria-pressed",String(history===h));tabs.append(tab);
    }
    const total=history?d.history_count:d.quarantine_count,start=history?records:offset;
    const rows=history?d.history:d.quarantine;
    const move=n=>{box.scrollTo(0,0);if(history)records=n;else offset=n;refresh()};
    if(total>25)tabs.append(node("small",(start+1)+"–"+(start+rows.length)+" / "+total,"push"),
      action(t("上一页","Previous"),()=>move(start-25),start===0),
      action(t("下一页","Next"),()=>move(start+25),start+25>=total));
    const box=node("div","","panel");panel.append(tabs,box);
    if(!rows.length)box.append(node("p",history?t("暂无回收记录","No collection records"):t("暂无隔离对象","No quarantined objects")));
    else {
      const table=node("table"),head=table.createTHead().insertRow(),body=table.createTBody();
      const cols=history?[t("时间","Time"),t("结果","Result"),t("来源","Source")]:
        [t("进入隔离","Quarantined"),t("最早可回收","Eligible after")];
      for(const col of [...cols,t("大小","Size"),"SHA-256"])head.append(node("th",col));
      for(const r of rows){
        const row=body.insertRow();
        row.insertCell().textContent=date(history?r.at:r.since);
        if(history){
          const result=row.insertCell();
          result.textContent={deleted:t("已删除","Deleted"),failed:t("删除失败","Failed"),
            missing:t("已不存在","Already absent"),unknown:t("未确认","Unconfirmed")}[r.result]||"—";
          if(["failed","unknown"].includes(r.result))result.className="bad";
          row.insertCell().textContent=r.source==="auto"?t("自动","Automatic"):t("手动","Manual");
        }else row.insertCell().textContent=d.gc_available?date(r.since+d.quarantine_seconds):"—";
        row.insertCell().textContent=bytes(r.bytes);
        row.insertCell().append(node("code",r.digest));
      }
      box.append(table);
    }
    if(hybrid)panel.append(node("small",history?t("仅保留最近 200 次删除尝试。","Showing up to 200 recent deletion attempts."):
      t("隔离期间对象仍在 S3。到期后须再次确认无引用。","Objects remain in S3 until a later scan confirms no references.")));
    panel.querySelectorAll("button").forEach((b,i)=>b.dataset.key=String(i));
    if(focused)panel.querySelector('[data-key="'+focused+'"]')?.focus({preventScroll:true});
    panel.scrollTop=y;box.scrollLeft=x;box.scrollTop=top;
  }
  async function refresh(){
    const id=++seq;clearTimeout(timer);
    try{
      const d=await request("storage?offset="+offset+"&history="+records);
      if(seq!==id)return;
      if((offset&&offset>=d.quarantine_count)||(records&&records>=d.history_count)){
        offset=records=0;return refresh();
      }
      report=d;updated=new Date();error=null;
    }catch(e){if(seq!==id)return;error=e.status||503;if(error===403)report=null}
    render();timer=setTimeout(refresh,fast(report)?3000:15000);
  }
  addEventListener("studio-language-change",render);
  return {
    open(){panel.hidden=false;render();return refresh()},
    close(){feedback="";seq++;clearTimeout(timer);panel.hidden=true;report=error=null;panel.replaceChildren()}
  };
}
