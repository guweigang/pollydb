export function fileBrowser({ui,center,$,el,button,request,notice,markdown,editDocument,context,refresh,setHead}){
  let folder="",cursor="",trail=[],version="",generation=0,job=0,busy=false;
  let key,position={},mounted;
  const main=document.querySelector("main");
  function remember(){
    if(mounted?.folder===folder&&mounted.cursor===cursor)
      position={...mounted.position(),mainTop:main.scrollTop,mainLeft:main.scrollLeft};
    if(key)try{sessionStorage.setItem(key,JSON.stringify({folder,cursor,trail,version,position}))}catch{}
  }
  function restoreScope(scope){
    if(scope===key)return;
    key=scope;
    let saved;
    try{saved=JSON.parse(sessionStorage.getItem(key))}catch{}
    folder=typeof saved?.folder==="string"?saved.folder:"";
    cursor=typeof saved?.cursor==="string"?saved.cursor:"";
    trail=Array.isArray(saved?.trail)?saved.trail:[];
    version=typeof saved?.version==="string"?saved.version:"";
    position=saved?.position||{};
  }
  addEventListener("pagehide",remember);
  const size=n=>n>=1024**3?(n/1024**3).toFixed(2)+" GiB":n>=1024**2?(n/1024**2).toFixed(2)+" MiB":n<1024?n+" B":(n/1024).toFixed(1)+" KiB";
  const name=key=>key.split("/").pop();
  const urls=[];
  const modal=$("fileBox"),content=$("fileContent"),tools=$("fileActions");
  function clean(){for(const url of urls.splice(0))URL.revokeObjectURL(url)}
  modal.onclose=()=>{if(!modal.open){job++;clean()}};
  function api(op,key,params={},cid=""){
    return request("files"+(cid?"?snapshot="+cid:""),{op,key,branch:context().branch,...params});
  }
  function browse(nextFolder,nextCursor,nextTrail){
    remember();
    const search=nextFolder===folder?position.search:"";
    folder=nextFolder;cursor=nextCursor;trail=nextTrail;
    position={search};
    mounted?.destroy();mounted=null;
    return refresh();
  }
  function writable(){
    if(context().snapshot)throw Error(ui.t("快照只读"));
    if(!context().writable)throw Error(ui.t("当前分支不可写"));
    if(context().pending)throw Error(ui.t("请先提交或清空暂存区，文件操作会产生独立提交。"));
  }
  async function change(op,key,params){
    if(busy)return;
    writable();busy=true;
    const ticket=generation;
    try{
      ui.set($("fileStatus"),tr=>tr("正在提交…"));
      const result=op==="put"?await replaceFile(key,params):await api(op,key,{...params,head:context().head});
      if(ticket!==generation)return;
      if(modal.open)modal.close();
      await browse(folder,"",[]);
      if(result.commit)notice(tr=>tr("文件已提交 · ")+result.commit.slice(0,10));
    }finally{busy=false;$("fileStatus").textContent=""}
  }
  function attempt(fn){
    return async()=>{
      try{await fn()}catch(e){
        if(modal.open)$("fileStatus").textContent=e.message;
        else notice(e.message,true);
      }
    };
  }
  function show(title){
    clean();tools.replaceChildren();content.replaceChildren();
    ui.set($("fileTitle"),title);$("fileStatus").textContent="";
    if(!modal.open)modal.showModal();
    return ++job;
  }
  async function previewBytes(key,cid){
    const link=await api("download",key,{preview:true},cid);
    if(link.bytes>MiB)throw Error(ui.t("预览文件过大"));
    const r=await fetch(link.get,{redirect:"error"});
    if(!r.ok||r.headers.get("etag")!==link.etag)throw Error(ui.t("读取原件失败"));
    const data=new Uint8Array(await r.arrayBuffer());
    if(data.length!==link.bytes)throw Error(ui.t("文件长度不符"));
    return {key,data,size:data.length,type:link.type,etag:link.etag};
  }
  function blob(file){
    return new Blob([file.data],{type:file.type||"application/octet-stream"});
  }
  function text(file){
    if(file.size>262144||file.data.includes(0))return null;
    try{return new TextDecoder("utf-8",{fatal:true}).decode(file.data)}catch{return null}
  }
  function preview(file){
    const panel=el("section","");panel.className="filePreview";
    if(/^image\/(png|jpeg|webp|gif|avif)$/i.test(file.type)){
      const image=el("img","");image.alt=name(file.key);
      image.src=URL.createObjectURL(blob(file));urls.push(image.src);panel.append(image);
      return panel;
    }
    const value=text(file);
    if(value===null)panel.append(el("small",tr=>tr("二进制文件或文本超过 256 KiB，请下载查看。")));
    else if(/\.(md|markdown)$/i.test(file.key)){panel.classList.add("prose");markdown(value,panel)}
    else if(/\.json$/i.test(file.key)){
      try{panel.classList.add("jsonTree");StudioEditors.showJSON(value,panel)}
      catch{panel.append(el("pre",value))}
    }else panel.append(el("pre",value));
    return panel;
  }
  function lineDiff(a,b){
    const x=a.split("\n"),y=b.split("\n");
    if(x.length+y.length>1800)return null;
    const d=Array.from({length:x.length+1},()=>new Uint16Array(y.length+1));
    for(let i=x.length-1;i>=0;i--)for(let j=y.length-1;j>=0;j--)
      d[i][j]=x[i]===y[j]?d[i+1][j+1]+1:Math.max(d[i+1][j],d[i][j+1]);
    const panel=el("pre","");panel.className="fileLines";
    let i=0,j=0;
    while(i<x.length||j<y.length){
      if(i<x.length&&j<y.length&&x[i]===y[j]){panel.append(el("span","  "+x[i++]));j++}
      else if(j>=y.length||(i<x.length&&d[i+1][j]>=d[i][j+1]))panel.append(el("del","− "+x[i++]));
      else panel.append(el("ins","+ "+y[j++]));
    }
    return panel;
  }
  function saveFile(f,cid){
    center.download({kind:"file",key:f.key},cid,name(f.key),f.size);
  }
  async function inspect(key,cid,other="",info=null){
    if(info?.size>MiB){
      const mediaJob=show(key);
      if(/\.(mp4|webm|mp3|m4a|ogg|wav)$/i.test(key)){
        const media=el(/\.(mp4|webm)$/i.test(key)?"video":"audio","");
        media.controls=true;media.preload="metadata";media.style.maxWidth="100%";
        content.append(media);
        center.media(media,{kind:"file",key},cid,info.size,()=>modal.open&&job===mediaJob);
      }
      content.append(el("small",tr=>size(info.size)+tr(" · 可分段下载。")),button(tr=>tr("下载文件"),attempt(()=>saveFile(info,cid))));
      return;
    }
    const ticket=show(key);
    ui.set($("fileStatus"),tr=>tr("读取中…"));
    const file=await previewBytes(key,cid);
    if(job!==ticket)return;
    const current=other?await previewBytes(key,other):null;
    if(job!==ticket)return;
    $("fileStatus").textContent="";
    tools.append(el("small",cid.slice(0,10)+" · "+size(file.size)),button(tr=>tr("下载"),()=>saveFile(file,cid)));
    if(context().writable&&!context().snapshot&&cid!==context().head){
      tools.append(button(tr=>tr("恢复此版本"),attempt(async()=>{
        writable();
        let etag="";
        try{etag=(await api("download",key,{},context().head)).etag}
        catch(e){if(e.status!==404)throw e}
        if(job===ticket&&confirm(ui.t("将 ")+key+ui.t(" 恢复到 ")+cid.slice(0,10)+ui.t(" 并创建新提交？")))
          await change("put",key,{etag,bytes:blob(file),type:file.type});
      })));
    }
    if(!current){
      content.append(preview(file));
      if(context().writable&&!context().snapshot&&cid===context().head&&/\.(md|markdown|json)$/i.test(key)){
        const value=text(file);
        if(value!==null)tools.append(button(tr=>tr("编辑文件"),attempt(()=>{
          writable();
          editDocument(value,/\.json$/i.test(key)?"json":"markdown",async next=>{
            if(next===value.replace(/\r\n?/g,"\n"))throw Error(ui.t("文件内容未变化"));
            if(job!==ticket||cid!==context().head)throw Error(ui.t("文件版本已变化，请重新打开"));
            if(value.includes("\r\n"))next=next.replace(/\r?\n/g,"\r\n");
            const bytes=new Blob([next]);
            await change("put",key,{bytes,type:file.type,etag:file.etag});
          },"",name(key));
        })));
      }
      return;
    }
    tools.append(el("small","→ "+other.slice(0,10)+" · "+size(current.size)),button(tr=>tr("下载对比版本"),()=>saveFile(current,other)));
    const left=text(file),right=text(current);
    const diff=left!==null&&right!==null?lineDiff(left,right):null;
    if(diff){content.append(diff);return}
    const pair=el("div","");pair.className="filePair";
    for(const item of [file,current]){
      const section=el("section","");section.append(el("small",item.etag),preview(item));pair.append(section);
    }
    content.append(pair);
  }
  async function history(key){
    const ticket=show(tr=>key+tr(" · 文件历史"));
    const load=button(tr=>tr("继续读取"),attempt(more));
    let start=0,latest="";
    async function more(){
      load.disabled=true;ui.set($("fileStatus"),tr=>tr("检查历史快照…"));
      const result=await api("history",key,{start},version);
      if(ticket!==job)return;
      load.remove();$("fileStatus").textContent="";
      for(const v of result.changes){
        const row=el("div","");row.className="row fileVersion";
        row.append(el("code",v.cid.slice(0,10)),el("span",v.message));
        if(v.file){
          const newer=latest;
          row.append(el("small",size(v.file.size)),button(tr=>tr("查看"),attempt(()=>inspect(key,v.cid,"",v.file))));
          if(newer&&v.file.size<=MiB&&newer.size<=MiB)row.append(button(tr=>tr("对比最新"),attempt(()=>inspect(key,v.cid,newer.cid))));
          if(!latest)latest={cid:v.cid,size:v.file.size};
        }else row.append(el("small",tr=>tr("已删除")));
        content.append(row);
      }
      start+=8;
      if(result.more){load.disabled=false;content.append(load)}
      else content.append(el("small",tr=>tr("已检查当前视图可用的历史，最多 100 次提交。")));
    }
    await more();
  }
  const MiB=1024*1024,chunk=5*MiB;
  // Only the signed binary PUT goes to the native proxy. Never attach
  // the Studio visitor credential or persist these per-part headers.
  async function putPart(control,key,task,number,part,sha256,onProgress){
    const {url,headers}=await control("signPart",key,{...params(task),number,sha256});
    if(!/^\/(studio|playground)\/_parts\?/.test(url))throw Error(ui.t("无效的分片地址"));
    return new Promise((resolve,reject)=>{
      const xhr=new XMLHttpRequest();
      xhr.open("PUT",url);
      for(const [name,value] of Object.entries(headers))xhr.setRequestHeader(name,value);
      xhr.timeout=180000;
      xhr.upload.onprogress=e=>{if(onProgress&&e.lengthComputable)onProgress(e.loaded/e.total)};
      xhr.onerror=xhr.onabort=xhr.ontimeout=()=>reject(Error(ui.t("网络中断或请求超时，请重试")));
      xhr.onload=()=>{
        const tag=xhr.getResponseHeader("etag");
        if(xhr.status===200&&/^"[a-f0-9]{32}"$/.test(tag))return resolve(tag);
        reject(Error(xhr.status===404?ui.t("上传任务已失效，请重新上传"):xhr.status===403?
          ui.t("分片授权或校验失败，请重试"):ui.t("分片上传失败 (")+xhr.status+")"));
      };
      xhr.send(part);
    });
  }
  // Inline edits and restores are explicit single-file commits.
  async function replaceFile(key,{bytes,type,etag}){
    if(bytes.size>MiB)throw Error(ui.t("在线编辑限 1 MiB"));
    const meta={total:bytes.size,type,etag,head:context().head};
    const task={...meta,...await api("begin",key,meta)};
    let tag;
    try{tag=await putPart(api,key,task,1,bytes,await digest(bytes))}
    catch(e){await api("abort",key,params(task)).catch(()=>{});throw e}
    return api("complete",key,{...params(task),parts:[tag]});
  }
  async function digest(piece){
    const bytes=await crypto.subtle.digest("SHA-256",await piece.arrayBuffer());
    return Array.from(new Uint8Array(bytes),n=>n.toString(16).padStart(2,"0")).join("");
  }
  function checkpoint(blob=false){
    const {session,branch}=context();
    const storage=session?sessionStorage:localStorage;
    const key=(blob?"studio-blob-uploads:":"studio-uploads:")+JSON.stringify([$("database").textContent,branch,session,...(document.documentElement.dataset.owner?[document.documentElement.dataset.owner,document.documentElement.dataset.oid]:[])]);
    const read=()=>JSON.parse(storage.getItem(key)||"[]");
    return {read,save(task,remove=false){
      const tasks=read().filter(t=>t.id!==task.id);
      if(!remove)tasks.push(task);
      if(tasks.length)storage.setItem(key,JSON.stringify(tasks));else storage.removeItem(key);
      if(!blob)window.history.replaceState(tasks.length?{uploadBranch:branch}:null,"");
    }};
  }
  function params(task){
    const {id,proof,total,etag}=task;
    return {id,proof,total,etag};
  }
  function confirmed(task){
    return task.tags.reduce((sum,tag,i)=>sum+(tag?Math.min(chunk,task.total-i*chunk):0),0);
  }
  function tasks(){
    center.render();
    const box=$("uploadTasks");
    box.replaceChildren();box.hidden=!context().writable||!!context().snapshot;
    if(box.hidden)return;
    for(const t of checkpoint().read()){
      const row=el("div","");row.className="row uploadTask";
      const label=el("span",t.key);label.title=t.key;
      const progress=el("progress","");progress.max=t.total||1;progress.value=t.ready?progress.max:confirmed(t);
      row.append(label,progress,el("small",Math.floor(100*progress.value/progress.max)+"% · "+size(t.total)),
        t.ready?button(tr=>tr("Commit 提交"),attempt(()=>publish(t))):button(tr=>tr("继续上传"),attempt(()=>upload(null,t))),button(tr=>tr("取消任务"),attempt(()=>discard(t))));
      box.append(row);
    }
  }
  async function publish(task){
    if(busy)return;
    writable();
    const store=checkpoint(),current=generation;
    busy=true;
    try{
      notice(tr=>tr("正在提交 ")+task.key+"…");
      const result=await api("complete",task.key,{...params(task),parts:task.tags});
      if(!result.commit)throw Error(ui.t("缺少提交回执，请重试"));
      store.save(task,true);
      if(current!==generation)return;
      center.completed(task.name,task.key,task.total,"已提交 · "+result.commit.slice(0,10));
      setHead(result.commit);
      await browse(folder,"",[]);notice(tr=>tr("文件已提交 · ")+result.commit.slice(0,10));
    }finally{busy=false}
  }
  async function discard(task){
    if(busy||!confirm(ui.t("取消 ")+task.key+ui.t(" 的上传并移除断点？")))return;
    const store=checkpoint();
    try{await api("abort",task.key,params(task))}
    catch(e){if(e.status!==410)throw e}
    store.save(task,true);tasks();
    if(modal.open)modal.close();
    notice(tr=>tr("已移除上传任务"));
  }
  async function upload(existing,saved=null,blob=null){
    const check=()=>{
      if(!blob)return writable();
      if(context().snapshot)throw Error(ui.t("快照只读"));
      if(!context().writable)throw Error(ui.t("当前分支不可写"));
    };
    check();
    const transfer=(op,key,args,...rest)=>api(op,key,blob?{...args,blob:true}:args,...rest);
    const ticket=show(tr=>blob?tr("上传 BLOB · ")+blob.column:tr(saved?"继续上传":existing?"替换文件":"上传文件"));
    const store=checkpoint(!!blob),destination=blob?.key||existing?.key||saved?.key;
    const target=el("div","");target.id="uploadDashboard";
    const label=el("label",tr=>tr("对象路径")),path=el("input","");
    path.id="fileKey";path.value=destination||folder;path.disabled=!!destination;
    ui.set(path,tr=>tr("当前目录"),"placeholder");label.htmlFor=path.id;
    const location=el("div","");location.className="row uploadPath";location.append(label,path);
    const summary=el("small",tr=>saved?tr("重新选择 ")+saved.name+tr(" · 已确认 ")+size(confirmed(saved))+" / "+size(saved.total)+tr(" · 将校验原文件"):
      blob?tr("自动分片 · 可暂停续传 · 上传完成后返回编辑行，提交时才写入字段。"):
      tr("最大 5 GiB · 自动分片，暂停后可续传。上传完成后返回文件库，点击 Commit 提交。"));
    const status=el("div","");status.id="uploadInfo";status.setAttribute("role","status");
    const close=modal.querySelector("[data-close]");
    if(!blob)content.append(location);
    const monitor=button(tr=>tr("传输中心"),center.show);monitor.type="button";
    content.append(summary,target,status,monitor);
    await loadUploads();
    if(ticket!==job||!modal.open)return;
    const batch=new Map(),lines=new Map();
    let disposed=false;
    function selection(files,removed){
      if(disposed)return;
      if(removed){lines.get(removed.id)?.remove();lines.delete(removed.id)}
      if(!files.length){batch.clear();path.disabled=!!destination}
      if(destination||path.disabled)return;
      const many=files.length>1;
      ui.set(label,tr=>many?tr("目标目录"):tr("对象路径"));
      if(!many||path.value&&!path.value.endsWith("/"))path.value=folder+(many?"":files[0]?.name||"");
    }
    function prepare(files){
      try{
        check();
        const prefix=path.value,keys=new Set(),prior=store.read();
        if(files.length>1&&prefix&&!prefix.endsWith("/"))throw Error(ui.t("多文件目标目录应以 / 结尾"));
        for(const file of files){
          const key=files.length===1?prefix:prefix+(file.meta.relativePath||file.name).replace(/^\//,"");
          if(!key||key.split("/").some(s=>!s||s==="."||s===".."))throw Error(ui.t("请检查目标路径"));
          if(keys.has(key))throw Error(ui.t("重复的目标路径 · ")+key);
          keys.add(key);
          if(!saved&&prior.some(t=>t.key===key))throw Error(key+ui.t(" 已有断点，请从文件库继续或取消任务"));
          if(saved&&file.size!==saved.total)throw Error(ui.t("所选文件大小与断点不符"));
          batch.set(file.id,{key,task:saved});
        }
        if(existing&&!confirm(ui.t("用 ")+files[0].name+ui.t(" 替换 ")+existing.key+"？"))return false;
        $("fileStatus").textContent="";
        path.disabled=true;
        return true;
      }catch(e){$("fileStatus").textContent=e.message;return false}
    }
    function report(file,message,bytes){
      if(disposed)return;
      if(!lines.has(file.id)){
        const line=el("div",""),name=el("strong",file.name);
        name.title=file.name;
        const meter=el("progress","");
        meter.max=file.size||1;meter.value=0;ui.set(meter,tr=>file.name+tr(" 上传进度"),"aria-label");
        line.append(name,el("span",""),meter,el("code",""));
        lines.set(file.id,line);status.append(line);
      }
      const [,label,meter,amount]=lines.get(file.id).children;
      const done=/^(已提交|已上传|Committed|Uploaded)/.test(message);
      label.textContent=message;
      const task=batch.get(file.id)?.task;
      if(task){
        active.set(task.id,{message,pos:bytes??meter.value});
        center.render();
      }
      if(bytes!=null)meter.value=done?meter.max:bytes;
      const pct=done?100:Math.min(99,Math.floor(100*meter.value/meter.max));
      amount.textContent=pct+"% · "+size(Math.min(file.size,meter.value))+" / "+size(file.size);
    }
    // Serialize session creation and sealing separately from part transfers.
    // Part transfers and local hashing use a separate three-slot queue.
    async function send(item,step,report){
      check();
      const file=item.data,total=file.size,type=file.type,etag=existing?.etag||"";
      const entry=batch.get(item.id),key=entry.key;
      let task=entry.task;
      const progress=(base,n)=>{
        const start=performance.now();
        return ratio=>{
          const elapsed=performance.now()-start;
          const speed=elapsed>250?" · "+size(n*ratio*1000/elapsed)+"/s":"";
          report(ratio===1?ui.t("等待服务端确认"):ui.t("正在上传")+speed,base+Math.floor(n*ratio));
        };
      };
      const count=Math.max(1,Math.ceil(total/chunk)),piece=i=>file.slice(i*chunk,(i+1)*chunk);
      const hashes=[];
      for(let i=0;i<count;i++){
        const hash=await step(()=>{
          report(ui.t("校验 ")+(i+1)+" / "+count);
          return digest(piece(i));
        });
        if(task&&task.hashes[i]!==hash)throw Error(ui.t("所选文件内容与原文件不一致，断点已保留"));
        hashes.push(hash);
      }
      if(!task){
        await step(async()=>{
          if(store.read().some(t=>t.key===key))throw Error(ui.t("此路径已有上传任务"));
          const created=await transfer("begin",key,{total,head:context().head,etag,type});
          task={id:created.id,proof:created.proof,key,total,etag,name:file.name,hashes,tags:Array(count).fill(null)};
          try{store.save(task);entry.task=task}catch{
            await transfer("abort",key,params(task));
            throw Error(ui.t("浏览器无法保存断点，请检查可用空间"));
          }
        },true);
      }else if(!task.finishing){
        const {parts}=await step(()=>transfer("parts",key,params(task)));
        const remote=new Map(parts.map(p=>[p.number,p]));
        task.tags=task.tags.map((tag,i)=>{
          const p=remote.get(i+1);
          return tag&&p?.etag===tag&&p.size===piece(i).size?tag:null;
        });
        store.save(task);
      }
      let sent=confirmed(task);
      report(ui.t("已确认 ")+size(sent),sent);
      for(let i=0;i<count;i++){
        if(task.tags[i])continue;
        await step(async()=>{
          const part=piece(i);
          report(ui.t("上传分片 ")+(i+1)+" / "+count,sent);
          task.tags[i]=await putPart(transfer,key,task,i+1,part,hashes[i],progress(sent,part.size));
          store.save(task);
          sent+=part.size;report(ui.t("已确认 ")+size(sent),sent);
        });
      }
      if(!blob){
        task.ready=true;store.save(task);
        return {ready:true};
      }
      task.finishing=true;store.save(task);
      const started=Date.now();
      for(;;){
        const result=await step(async()=>{
          report(ui.t("服务端校验 · ")+Math.floor((Date.now()-started)/1000)+ui.t(" 秒"),total);
          return transfer("complete",key,{...params(task),parts:task.tags});
        },true);
        if(!result.verifying){
          blob.accept({...result,name:file.name},file);
          store.save(task,true);
          center.completed(file.name,"BLOB · "+blob.column,total,"上传完成 · 提交状态见行记录");
          return result;
        }
        await new Promise(resolve=>setTimeout(resolve,2000));
      }
    }
    const dispose=StudioUploads.mount({target,blob:!!blob,initial:blob?.file,single:!!destination,send,prepare,report,selection,
      lock:locked=>{busy=locked;close.disabled=locked;ui.set(close,tr=>locked?tr("请先暂停队列，等待当前分片确认"):"","title")},
      done:()=>{if(!busy)modal.close()}});
    modal.addEventListener("close",()=>{
      disposed=true;dispose();active.clear();center.render();busy=false;close.disabled=false;close.title="";
      if(blob){blob.refresh();return}
      tasks();
    },{once:true});
  }
  modal.oncancel=e=>{if(busy)e.preventDefault()};
  $("findFileHistory").onclick=()=>{
    show(tr=>tr("查询文件历史"));
    const path=el("input","");ui.set(path,tr=>tr("完整路径，例如 orders/101.json"),"placeholder");path.value=folder;
    const search=button(tr=>tr("查询历史"),attempt(async()=>{
      if(!path.value||path.value.endsWith("/"))throw Error(ui.t("请输入完整的文件路径"));
      await history(path.value);
    }));
    search.className="primary";
    content.append(el("small",tr=>tr("已删除的文件也可以按原路径查询，找到旧版本后可查看或恢复。")),path,search);
    path.onkeydown=e=>{if(e.key==="Enter"&&!e.isComposing)search.click()};
    path.focus();
  };
  $("uploadFile").onclick=attempt(()=>upload());
  $("filePrev").onclick=()=>browse(folder,trail.at(-1)||"",trail.slice(0,-1));
  $("fileVersion").onchange=()=>{context().travelFiles($("fileVersion").value)};
  function component(src,global,label){
    let pending;
    return ()=>pending??=new Promise((resolve,reject)=>{
      const script=el("script","");script.src=(document.documentElement.dataset.app==="studio"?"/admin":"")+"/assets/studio-"+src+".js";
      script.onload=()=>{if(window[global])resolve();else script.onerror()};
      script.onerror=()=>{pending=null;script.remove();reject(Error(label+ui.t("加载失败，请刷新重试")))};
      document.head.append(script);
    });
  }
  const loadManager=component("files","StudioFiles","文件管理器");
  const loadUploads=component("uploads","StudioUploads","上传组件");
  async function open(){
    const ticket=++generation;
    const {snapshot,head,branch,session}=context();
    const {app,owner,oid}=document.documentElement.dataset;
    restoreScope("pollydb-file-list:"+JSON.stringify([app,owner,oid||$("database").textContent,branch,snapshot,session]));
    if(cursor&&version&&version!==(snapshot||head)){
      cursor="";trail=[];
      position={search:position.search};
    }
    $("fileTools").hidden=false;$("fileList").hidden=true;
    $("uploadFile").hidden=!context().writable||!!snapshot;
    $("filePrev").hidden=$("fileNext").hidden=true;
    $("fileVersion").disabled=true;
    $("fileCount").textContent="";
    notice(tr=>tr("读取文件…"));
    try{
      const r=await api("list",folder,{cursor},snapshot);
      if(ticket!==generation)return;
      version=r.cid;setHead(r.head);tasks();
      $("filePrev").hidden=!trail.length;$("fileNext").hidden=!r.next;
      $("fileNext").onclick=()=>browse(folder,r.next,[...trail,cursor]);
      await loadManager();
      if(ticket!==generation)return;
      const actions=$("fileSelection");
      function choose(file){
        actions.replaceChildren();
        if(!file){actions.append(el("small",tr=>tr("双击打开文件，选中后可查看历史或下载。")));return}
        actions.append(el("strong",name(file.key)),el("small",size(file.size)),
          button(tr=>tr("预览"),attempt(()=>inspect(file.key,r.cid,"",file))),
          button(tr=>tr("历史"),attempt(()=>history(file.key))),
          button(tr=>tr("下载"),attempt(()=>saveFile(file,r.cid))));
        if(context().writable&&!snapshot){
          const del=button(tr=>tr("删除"),attempt(async()=>{
            writable();
            if(confirm(ui.t("删除 ")+file.key+ui.t(" 并创建提交？旧版本仍保留。")))await change("delete",file.key,{etag:file.etag});
          }));del.className="danger";
          actions.append(button(tr=>tr("替换"),attempt(()=>upload(file))),del);
        }
      }
      choose(null);
      $("fileList").hidden=false;
      mounted={folder,cursor,...StudioFiles.mount($("fileRows"),{folder,folders:r.folders,files:r.files,position,
        navigate:path=>{if(ticket===generation)browse(path,"",[])},
        refresh:()=>{if(ticket===generation)refresh()},open:f=>attempt(()=>inspect(f.key,r.cid,"",f))(),
        download:f=>attempt(()=>saveFile(f,r.cid))(),select:choose,
        ready:()=>{
          if(ticket===generation){main.scrollTop=position.mainTop||0;main.scrollLeft=position.mainLeft||0}
        }})};
      ui.set($("fileCount"),tr=>tr("本页 ")+r.folders.length+tr(" 个目录 · ")+r.files.length+tr(" 个文件"));notice("");
      const log=await request("history");
      if(ticket!==generation)return;
      $("fileVersion").replaceChildren(ui.option(tr=>tr("最新版本"),""),...log.commits.map(c=>new Option(c.COMMIT_CID.slice(0,8)+" · "+c.MESSAGE,c.COMMIT_CID)));
      $("fileVersion").value=snapshot;$("fileVersion").disabled=false;
    }catch(e){if(ticket===generation)notice(e.message,true)}
  }
  const blobTask=key=>checkpoint(true).read().find(t=>t.key===key);
  async function discardBlob(task){
    const store=checkpoint(true);
    try{await api("abort",task.key,{...params(task),blob:true})}
    catch(e){if(e.status!==410)throw e}
    store.save(task,true);center.render();
  }
  const active=new Map();
  function jobs(){
    return [false,true].flatMap(blob=>checkpoint(blob).read().map(t=>{
      const target=blob?JSON.parse(decodeURIComponent(t.key.slice(5))):null;
      const live=active.get(t.id);
      return {name:t.name,blob,target,live,detail:blob?target[1]+"."+target[3]+" · BLOB":t.key,
        pos:live?.pos??confirmed(t),total:t.total,ready:t.ready,status:live?.message||(t.ready?"待提交":"已暂停"),
        resume:()=>t.ready?publish(t):upload(null,t),
        discard:async()=>{
          if(blob){if(confirm(ui.t("取消 ")+t.name+ui.t(" 的上传？")))await discardBlob(t)}
          else await discard(t);
        }};
    }));
  }
  return {busy:()=>active.size>0,jobs,blobTask,discardBlob,blobUpload:blob=>upload(null,blobTask(blob.key),blob),open,clear(){remember();generation++;mounted?.destroy();mounted=null;$("uploadTasks").hidden=true;$("fileList").hidden=$("fileTools").hidden=true}};
}
