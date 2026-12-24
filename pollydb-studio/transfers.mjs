// Run in a dedicated same-origin worker. Flush each verified range before
// reporting progress. On reload the file length is the durable checkpoint.
export function downloadWorker(){
  let writer,controller,stopped=false,renew;
  self.onmessage=async({data})=>{
    if(data.pause){stopped=true;controller?.abort();renew?.(null);return}
    if(data.links){renew?.(data.links);return}
    const {id,total,etag,cid}=data;
    let link=data.link;
    try{
      const root=await navigator.storage.getDirectory();
      const file=await root.getFileHandle("studio-"+id,{create:true});
      if(!file.createSyncAccessHandle){postMessage({unsupported:true});return}
      writer=await file.createSyncAccessHandle();
      let pos=writer.getSize();
      if(pos>total)throw Error("断点长度异常，请移除后重新下载");
      postMessage({pos});
      let retries=0;
      while(pos<total&&!stopped){
        if(Date.now()>link.until){
          postMessage({renew:true});
          link=await new Promise(resolve=>renew=resolve);
          if(!link||stopped)break;
        }
        const end=Math.min(pos+4*1024*1024,total)-1;
        controller=new AbortController();
        const timeout=setTimeout(()=>controller.abort(),90000);
        let bytes;
        try{
          const r=await fetch(link.get,{headers:{Range:"bytes="+pos+"-"+end,"If-Range":etag},
            signal:controller.signal,redirect:"error",cache:"no-store"});
          if(r.status===403&&retries++===0){link.until=0;continue}
          if(r.status!==206||r.headers.get("etag")!==etag||r.headers.get("x-polly-commit")!==cid||
             r.headers.get("content-range")!=="bytes "+pos+"-"+end+"/"+total){
            await r.body?.cancel();
            throw Error("下载版本或范围不符（HTTP "+r.status+"），已保留断点");
          }
          bytes=new Uint8Array(await r.arrayBuffer());
          if(bytes.length!==end-pos+1)throw Error("分片不完整");
        }finally{clearTimeout(timeout)}
        if(stopped)break;
        retries=0;
        if(writer.write(bytes,{at:pos})!==bytes.length){
          writer.truncate(pos);throw Error("磁盘写入不完整");
        }
        writer.flush();pos+=bytes.length;
        postMessage({pos});
      }
      writer.close();writer=null;
      postMessage(stopped?{paused:true}:{done:true});
    }catch(e){
      writer?.close();
      postMessage(stopped?{paused:true}:{error:e.name==="QuotaExceededError"?"浏览器存储空间不足，可改用浏览器下载":e.message});
    }
  };
}

export function transferCenter({ui,$,button,el,request,scope,uploads,resumeBlob}){
  const box=$("transfers"),list=$("transferList"),running=new Map();
  const database=document.documentElement.dataset.database;
  const {owner:actor,oid}=document.documentElement.dataset;
  const downloadKey=actor?"studio-downloads:"+JSON.stringify([actor,oid,database]):"studio-downloads";
  const peers=new Map(),tabID=crypto.randomUUID();
  const channel=actor&&typeof BroadcastChannel!=="undefined"?new BroadcastChannel("polly-transfers:"+actor):null;
  function announce(){
    if(!channel||!$("database").textContent||$("database").textContent!==database)return;
    const jobs=uploads().jobs().map(j=>({name:j.name,pos:j.pos,total:j.total,status:j.status,upload:true}));
    for(const t of visible())jobs.push({name:t.name,pos:t.pos,total:t.total,status:running.get(t.id)?.status||(t.done?"已完成":"已暂停")});
    channel.postMessage({tabID,database,branch:scope().branchLabel||scope().branch,jobs});
  }
  if(channel){
    channel.onmessage=({data})=>{
      if(data.ask){announce();return}
      if(data.jobs?.length)peers.set(data.tabID,{...data,at:Date.now()});else peers.delete(data.tabID);
      if(box.open)render();
    };
    setInterval(()=>{announce();for(const [id,t] of peers)if(Date.now()-t.at>15000)peers.delete(id)},3000);
    addEventListener("pagehide",()=>channel.postMessage({tabID,jobs:[]}));
  }
  const tasks=JSON.parse(sessionStorage.getItem(downloadKey)||"[]");
  const receipts=[];
  function completed(name,detail,total,status){
    const {branch,session}=scope();
    receipts.unshift({name,detail,total,status,branch,session});
    receipts.length=Math.min(receipts.length,20);
    render();
  }
  const size=n=>n>=2**30?(n/2**30).toFixed(2)+" GiB":n>=2**20?(n/2**20).toFixed(1)+" MiB":n>=1024?(n/1024).toFixed(1)+" KiB":n+" B";
  const visible=()=>tasks.filter(t=>t.owner===scope().session&&t.branch===scope().branch);
  const save=()=>sessionStorage.setItem(downloadKey,JSON.stringify(tasks));
  const validID=id=>/^[a-f0-9-]{36}$/.test(id);
  // Session storage disappears on tab close, OPFS does not. Sweep old
  // temporary files owned by Studio, leaving this tab's checkpoints alone.
  async function sweep(){
    if(!navigator.storage?.getDirectory)return;
    const root=await navigator.storage.getDirectory();
    for await(const [name,entry] of root.entries()){
      if(entry.kind!=="file"||!name.startsWith("studio-")||!validID(name.slice(7))||
         tasks.some(t=>"studio-"+t.id===name))continue;
      const file=await entry.getFile();
      if(Date.now()-file.lastModified>86400000)await root.removeEntry(name).catch(()=>{});
    }
  }
  sweep().catch(()=>{});
  async function removeFile(t){
    if(validID(t.id)&&navigator.storage?.getDirectory){
      const dir=await navigator.storage.getDirectory();
      await dir.removeEntry("studio-"+t.id).catch(e=>{if(e.name!=="NotFoundError")throw e});
    }
  }
  async function links(t){
    if(t.owner!==scope().session||t.branch!==scope().branch)throw Error(ui.t("请切回原分支继续"));
    const spec=t.source;
    const path=spec.kind==="file"?"files?":"blob?"+new URLSearchParams({schema:spec.schema,table:spec.table})+"&";
    const result=await request(path+"snapshot="+t.cid,{op:"download",key:spec.key,column:spec.column,branch:t.branch});
    if(result.commit!==t.cid||result.bytes!==t.total)throw Error(ui.t("下载目标与原版本不符"));
    for(const path of [result.get,result.head]){
      if(!/^\/(studio|playground)\/_download\?/.test(path))throw Error(ui.t("下载地址无效"));
    }
    return {...result,until:Date.now()+240000};
  }
  async function head(t){
    const link=await links(t);
    const r=await fetch(link.head,{method:"HEAD",redirect:"error",cache:"no-store"});
    const etag=r.headers.get("etag");
    if(!r.ok||!etag||r.headers.get("content-length")!==String(t.total)||r.headers.get("accept-ranges")!=="bytes"||
       r.headers.get("x-polly-commit")!==t.cid||t.etag&&etag!==t.etag)
      throw Error(ui.t("无法确认下载版本，请重试"));
    t.etag=etag;
    return link;
  }
  function anchor(t,url){
    const a=el("a","");a.href=url;a.download=t.name;a.rel="noreferrer";
    document.body.append(a);a.click();a.remove();
  }
  async function exportFile(t){
    const dir=await navigator.storage.getDirectory();
    const f=await (await dir.getFileHandle("studio-"+t.id)).getFile();
    if(f.size!==t.total)throw Error(ui.t("本地缓存不完整，请重新下载"));
    const url=URL.createObjectURL(new Blob([f],{type:"application/octet-stream"}));
    anchor(t,url);setTimeout(()=>URL.revokeObjectURL(url),60000);
  }
  async function start(t){
    if(running.has(t.id))return;
    const state={status:"连接中",speed:0};
    running.set(t.id,state);t.error="";render();
    const finish=error=>{
      state.worker?.terminate();running.delete(t.id);
      if(error)t.error=error;
      save();render();
    };
    try{
      const link=await head(t);
      if(state.stopping)return finish();
      if(!navigator.storage?.getDirectory||typeof Worker==="undefined"){
        anchor(t,link.get);t.native=true;return finish();
      }
      save();
      const worker=state.worker=new Worker((document.documentElement.dataset.app==="studio"?"/admin":"")+"/assets/transfer-worker.js");
      let time=performance.now(),base;
      worker.onerror=e=>finish(e.message||"浏览器无法启动下载任务");
      worker.onmessage=async({data})=>{
        if(running.get(t.id)!==state)return;
        try{
          if(data.renew){worker.postMessage({links:await head(t)});return}
          if(data.unsupported){anchor(t,link.get);t.native=true;return finish()}
          if(data.error)return finish(data.error);
          if(data.paused)return finish();
          if(data.done){
            t.done=true;finish();await exportFile(t);return;
          }
          t.pos=data.pos;base??=t.pos;
          state.status="下载中";
          state.speed=(t.pos-base)*1000/Math.max(1,performance.now()-time);
          save();render();
        }catch(e){finish(e.message)}
      };
      worker.postMessage({id:t.id,link,total:t.total,etag:t.etag,cid:t.cid});
    }catch(e){finish(e.message)}
  }
  function show(){
    $("transferError").textContent="";
    channel?.postMessage({ask:true});
    if(!box.open)box.showModal();
    render();
  }
  function action(text,fn){
    return button(text,async e=>{
      $("transferError").textContent="";
      try{e.currentTarget.disabled=true;await fn()}catch(err){$("transferError").textContent=err.message}
      finally{render()}
    });
  }
  function row(direction,name,detail,pos,total,status,controls,done=false){
    const line=el("section",""),title=el("strong",name),bar=el("progress","");
    title.title=name;bar.max=total||1;bar.value=done?bar.max:pos;
    const tools=el("div","");tools.className="row";tools.append(...controls);
    const pct=done?100:Math.min(99,Math.floor(100*pos/(total||1)));
    line.append(el("b",tr=>tr(direction)),title,el("small",detail),bar,el("code",pct+"% · "+size(pos)+" / "+size(total)),el("span",typeof status==="function"?status:tr=>tr(status)),tools);
    list.append(line);
  }
  function render(){
    const up=uploads().jobs(),down=visible();
    const total=up.length+down.filter(t=>!t.done&&!t.native).length;
    ui.set($("transferBtn"),tr=>tr("传输中心")+(total?" · "+total:""));
    if(!box.open)return;
    ui.set($("transferScope"),tr=>(database?database+" / ":"")+(scope().branchLabel||scope().branch)+tr(" · 上传 ")+up.length+tr(" / 下载 ")+down.length);
    list.replaceChildren();
    for(const t of down){
      const s=running.get(t.id),controls=[];
      let label=s?.status||t.error||(t.done?"已完成":t.native?"已交给浏览器":"已暂停");
      if(s){
        if(s.speed)label=tr=>tr(s.status)+" · "+size(s.speed)+tr("/s · 剩余 ")+Math.ceil((t.total-t.pos)/s.speed)+tr(" 秒");
        if(!s.stopping)controls.push(action(tr=>tr("暂停"),()=>{s.stopping=true;s.status="正在暂停";s.worker?.postMessage({pause:true})}));
      }else{
        if(t.done)controls.push(action(tr=>tr("另存为"),()=>exportFile(t)));
        else controls.push(action(tr=>t.error?tr("重试"):tr("继续下载"),()=>start(t)));
        if(!t.done)controls.push(action(tr=>tr("浏览器下载"),async()=>{anchor(t,(await head(t)).get);t.native=true;save()}));
        controls.push(action(tr=>tr("移除"),async()=>{
          if(t.pos&&!t.done&&!confirm(ui.t("移除任务并丢弃已下载的分片？")))return;
          await removeFile(t);tasks.splice(tasks.indexOf(t),1);save();
        }));
      }
      row("↓ 下载",t.name,tr=>(t.source.kind==="file"?tr("文件库"):"BLOB")+" · "+t.cid.slice(0,10),t.pos,t.total,label,controls,t.done);
    }
    for(const j of up){
      const controls=[];
      if(j.live)controls.push(action(tr=>tr("查看上传"),()=>box.close()));
      else if(!scope().snapshot){
        controls.push(action(tr=>j.ready?tr("Commit 提交"):tr("继续上传"),async()=>{
          box.close();
          try{if(j.blob)await resumeBlob(j);else await j.resume()}
          catch(e){show();throw e}
        }),action(tr=>tr("取消任务"),j.discard));
      }
      row("↑ 上传",j.name,j.detail,j.pos,j.total,j.status,controls,j.ready);
    }
    for(const t of receipts.filter(t=>t.branch===scope().branch&&t.session===scope().session)){
      row("↑ 上传",t.name,t.detail,t.total,t.total,t.status,[action(tr=>tr("移除记录"),()=>receipts.splice(receipts.indexOf(t),1))],true);
    }
    if(peers.size)list.append(el("b",tr=>tr("其他工作区")));
    for(const peer of peers.values())for(const task of peer.jobs)
      row(task.upload?"↑ 上传":"↓ 下载",task.name,peer.database+" / "+peer.branch,task.pos,task.total,task.status,[],task.pos===task.total);
    if(!list.children.length)list.append(el("p",tr=>tr("暂无传输任务。可从文件库或 BLOB 字段上传、下载。")));
  }
  $("transferBtn").onclick=show;
  function download(source,cid,name,total){
    const {session:owner,branch}=scope();
    const old=visible().find(t=>t.cid===cid&&JSON.stringify(t.source)===JSON.stringify(source));
    const t=old||{source,cid,name,total,owner,branch,id:crypto.randomUUID(),pos:0};
    if(!old)tasks.unshift(t);
    show();
    if(!t.done)start(t);
  }
  function reset(){
    for(const t of tasks){
      running.get(t.id)?.worker?.terminate();running.delete(t.id);
      removeFile(t).catch(()=>{});
    }
    sessionStorage.removeItem(downloadKey);
  }
  async function media(element,source,cid,total,alive,initial){
    const task={owner:scope().session,branch:scope().branch,source,cid,total};
    let link=initial;
    async function refresh(){
      try{
        link=await head(task);
        if(!alive())return;
        const pos=element.currentTime,playing=!element.paused;
        element.src=link.get;
        element.currentTime=pos;
        if(playing)element.play().catch(()=>{});
      }catch{if(alive())element.replaceWith(el("small",tr=>tr("媒体加载失败，可下载后查看。")))}
    }
    element.onerror=()=>{if(alive()&&link&&Date.now()>=link.until)refresh()};
    if(link)element.src=link.get;else await refresh();
  }
  return {busy:()=>running.size>0||uploads().busy(),download,show,render,reset,media,completed,preview:async(source,cid,total)=>head({owner:scope().session,branch:scope().branch,source,cid,total})};
}
