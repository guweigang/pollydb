export function fileBrowser({$,el,button,request,notice,markdown,editDocument,context,refresh,setHead}){
  let folder="",cursor="",trail=[],version="",generation=0,job=0,busy=false;
  const size=n=>n>=1024**3?(n/1024**3).toFixed(2)+" GiB":n>=1024**2?(n/1024**2).toFixed(2)+" MiB":n<1024?n+" B":(n/1024).toFixed(1)+" KiB";
  const name=key=>key.split("/").pop();
  const urls=[];
  const modal=$("fileBox"),content=$("fileContent"),tools=$("fileActions");
  function clean(){for(const url of urls.splice(0))URL.revokeObjectURL(url)}
  modal.onclose=()=>{if(!modal.open){job++;clean()}};
  function api(op,key,params={},cid="",onProgress){
    return request("files"+(cid?"?snapshot="+cid:""),{op,key,branch:context().branch,...params},onProgress);
  }
  function folderAt(path){
    folder=path;cursor="";trail=[];refresh();
  }
  function writable(){
    if(context().snapshot)throw Error("快照只读");
    if(context().pending)throw Error("请先提交或清空暂存区，文件操作会产生独立提交。");
  }
  async function change(op,key,params){
    if(busy)return;
    writable();busy=true;
    const ticket=generation;
    try{
      $("fileStatus").textContent="正在提交…";
      const result=await api(op,key,{...params,head:context().head});
      if(ticket!==generation)return;
      if(modal.open)modal.close();
      cursor="";trail=[];await refresh();
      if(result.commit)notice("文件已提交 · "+result.commit.slice(0,10));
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
    $("fileTitle").textContent=title;$("fileStatus").textContent="";
    if(!modal.open)modal.showModal();
    return ++job;
  }
  function blob(file){
    const raw=atob(file.data);
    return new Blob([Uint8Array.from(raw,c=>c.charCodeAt(0))],{type:file.type||"application/octet-stream"});
  }
  function download(file,source=blob(file)){
    const a=el("a","");a.download=name(file.key);
    a.href=URL.createObjectURL(source);document.body.append(a);a.click();a.remove();
    setTimeout(()=>URL.revokeObjectURL(a.href),30000);
  }
  function text(file){
    if(file.size>262144)return null;
    try{
      const raw=atob(file.data);
      if(raw.includes("\0"))return null;
      return new TextDecoder("utf-8",{fatal:true}).decode(Uint8Array.from(raw,c=>c.charCodeAt(0)));
    }catch{return null}
  }
  function preview(file){
    const panel=el("section","");panel.className="filePreview";
    if(/^image\/(png|jpeg|webp|gif|avif)$/i.test(file.type)){
      const image=el("img","");image.alt=name(file.key);
      image.src=URL.createObjectURL(blob(file));urls.push(image.src);panel.append(image);
      return panel;
    }
    const value=text(file);
    if(value===null)panel.append(el("small","二进制文件或文本超过 256 KiB，请下载查看。"));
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
  async function saveFile(f,cid){
    if(f.size<=MiB)return download(await api("read",f.key,{},cid));
    let writer;
    if(window.showSaveFilePicker){
      try{
        const handle=await window.showSaveFilePicker({suggestedName:name(f.key)});
        writer=await handle.createWritable();
      }catch(e){if(e.name==="AbortError")return;throw e}
    }else if(f.size>128*MiB)throw Error("超过 128 MiB 请使用支持保存文件选择器的浏览器下载");
    const chunks=[],ticket=show("下载 · "+name(f.key));
    const progress=el("progress","");progress.max=f.size;progress.value=0;content.append(progress);
    try{
      for(let start=0;start<f.size;start+=MiB){
        const end=Math.min(start+MiB,f.size)-1;
        const part=await api("range",f.key,{start,end},cid);
        if(job!==ticket){if(writer)await writer.abort();return}
        const data=Uint8Array.from(atob(part.data),c=>c.charCodeAt(0));
        if(writer)await writer.write(data);else chunks.push(data);
        progress.value=end+1;
      }
      if(writer)await writer.close();
      else download(f,new Blob(chunks));
      modal.close();
    }catch(e){if(writer)await writer.abort().catch(()=>{});throw e}
  }
  async function inspect(key,cid,other="",info=null){
    if(info?.size>MiB){
      show(key);content.append(el("small",size(info.size)+" · 在线预览限 1 MiB，请下载查看。"),button("下载文件",attempt(()=>saveFile(info,cid))));
      return;
    }
    const ticket=show(key);
    $("fileStatus").textContent="读取中…";
    const file=await api("read",key,{},cid);
    if(job!==ticket)return;
    const current=other?await api("read",key,{},other):null;
    if(job!==ticket)return;
    $("fileStatus").textContent="";
    tools.append(el("small",cid.slice(0,10)+" · "+size(file.size)),button("下载",()=>download(file)));
    if(!context().snapshot&&cid!==context().head){
      tools.append(button("恢复此版本",attempt(async()=>{
        writable();
        let etag="";
        try{etag=(await api("read",key,{},context().head)).etag}
        catch(e){if(e.status!==404)throw e}
        if(job===ticket&&confirm("将 "+key+" 恢复到 "+cid.slice(0,10)+" 并创建新提交？"))
          await change("put",key,{etag,data:file.data,type:file.type});
      })));
    }
    if(!current){
      content.append(preview(file));
      if(!context().snapshot&&cid===context().head&&/\.(md|markdown|json)$/i.test(key)){
        const value=text(file);
        if(value!==null)tools.append(button("编辑文件",attempt(()=>{
          writable();
          editDocument(value,/\.json$/i.test(key)?"json":"markdown",async next=>{
            if(next===value.replace(/\r\n?/g,"\n"))throw Error("文件内容未变化");
            if(job!==ticket||cid!==context().head)throw Error("文件版本已变化，请重新打开");
            if(value.includes("\r\n"))next=next.replace(/\r?\n/g,"\r\n");
            const data=await encodeFile(new Blob([next]));
            await change("put",key,{data,type:file.type,etag:file.etag});
          },"",name(key));
        })));
      }
      return;
    }
    tools.append(el("small","→ "+other.slice(0,10)+" · "+size(current.size)),button("下载对比版本",()=>download(current)));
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
    const ticket=show(key+" · 文件历史");
    const load=button("继续读取",attempt(more));
    let start=0,latest="";
    async function more(){
      load.disabled=true;$("fileStatus").textContent="检查历史快照…";
      const result=await api("history",key,{start},version);
      if(ticket!==job)return;
      load.remove();$("fileStatus").textContent="";
      for(const v of result.changes){
        const row=el("div","");row.className="row fileVersion";
        row.append(el("code",v.cid.slice(0,10)),el("span",v.message));
        if(v.file){
          const newer=latest;
          row.append(el("small",size(v.file.size)),button("查看",attempt(()=>inspect(key,v.cid,"",v.file))));
          if(newer&&v.file.size<=MiB&&newer.size<=MiB)row.append(button("对比最新",attempt(()=>inspect(key,v.cid,newer.cid))));
          if(!latest)latest={cid:v.cid,size:v.file.size};
        }else row.append(el("small","已删除"));
        content.append(row);
      }
      start+=8;
      if(result.more){load.disabled=false;content.append(load)}
      else content.append(el("small","已检查当前视图可用的历史，最多 100 次提交。"));
    }
    await more();
  }
  const MiB=1024*1024,chunk=5*MiB;
  function encodeFile(blob){
    return new Promise((resolve,reject)=>{
      const reader=new FileReader();
      reader.onload=()=>resolve(reader.result.split(",")[1]);
      reader.onerror=()=>reject(Error("无法读取本地文件，请重新选择"));
      reader.readAsDataURL(blob);
    });
  }
  async function digest(piece){
    const bytes=await crypto.subtle.digest("SHA-256",await piece.arrayBuffer());
    return Array.from(new Uint8Array(bytes),n=>n.toString(16).padStart(2,"0")).join("");
  }
  function checkpoint(blob=false){
    const {session,branch}=context();
    const storage=session?sessionStorage:localStorage;
    const key=(blob?"studio-blob-uploads:":"studio-uploads:")+JSON.stringify([$("database").textContent,branch,session]);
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
    const box=$("uploadTasks");
    box.replaceChildren();box.hidden=!!context().snapshot;
    if(box.hidden)return;
    for(const t of checkpoint().read()){
      const row=el("div","");row.className="row uploadTask";
      const label=el("span",t.key);label.title=t.key;
      const progress=el("progress","");progress.max=t.total||1;progress.value=t.ready?progress.max:confirmed(t);
      row.append(label,progress,el("small",Math.floor(100*progress.value/progress.max)+"% · "+size(t.total)),
        t.ready?button("Commit 提交",attempt(()=>publish(t))):button("继续上传",attempt(()=>upload(null,t))),button("取消任务",attempt(()=>discard(t))));
      box.append(row);
    }
  }
  async function publish(task){
    if(busy)return;
    writable();
    const store=checkpoint(),current=generation;
    busy=true;
    try{
      notice("正在提交 "+task.key+"…");
      const result=await api("complete",task.key,{...params(task),parts:task.tags});
      if(!result.commit)throw Error("缺少提交回执，请重试");
      store.save(task,true);
      if(current!==generation)return;
      setHead(result.commit);cursor="";trail=[];
      await refresh();notice("文件已提交 · "+result.commit.slice(0,10));
    }finally{busy=false}
  }
  async function discard(task){
    if(busy||!confirm("取消 "+task.key+" 的上传并移除断点？"))return;
    const store=checkpoint();
    try{await api("abort",task.key,params(task))}
    catch(e){if(e.status!==410)throw e}
    store.save(task,true);tasks();
    if(modal.open)modal.close();
    notice("已移除上传任务");
  }
  async function upload(existing,saved=null,blob=null){
    const check=()=>{
      if(!blob)return writable();
      if(context().snapshot)throw Error("快照只读");
    };
    check();
    const transfer=(op,key,args,...rest)=>api(op,key,blob?{...args,blob:true}:args,...rest);
    const ticket=show(blob?"上传 BLOB · "+blob.column:saved?"继续上传":existing?"替换文件":"上传文件");
    const store=checkpoint(!!blob),destination=blob?.key||existing?.key||saved?.key;
    const target=el("div","");target.id="uploadDashboard";
    const label=el("label","对象路径"),path=el("input","");
    path.id="fileKey";path.value=destination||folder;path.disabled=!!destination;
    path.placeholder="当前目录";label.htmlFor=path.id;
    const location=el("div","");location.className="row uploadPath";location.append(label,path);
    const summary=el("small",saved?"重新选择 "+saved.name+" · 已确认 "+size(confirmed(saved))+" / "+size(saved.total)+" · 将校验原文件":
      blob?"自动分片 · 可暂停续传 · 上传完成后返回编辑行，提交时才写入字段。":
      "最大 5 GiB · 自动分片，暂停后可续传。上传完成后返回文件库，点击 Commit 提交。");
    const status=el("div","");status.id="uploadInfo";status.setAttribute("role","status");
    const close=modal.querySelector("[data-close]");
    if(!blob)content.append(location);
    content.append(summary,target,status);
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
      label.textContent=many?"目标目录":"对象路径";
      if(!many||path.value&&!path.value.endsWith("/"))path.value=folder+(many?"":files[0]?.name||"");
    }
    function prepare(files){
      try{
        check();
        const prefix=path.value,keys=new Set(),prior=store.read();
        if(files.length>1&&prefix&&!prefix.endsWith("/"))throw Error("多文件目标目录应以 / 结尾");
        for(const file of files){
          const key=files.length===1?prefix:prefix+(file.meta.relativePath||file.name).replace(/^\//,"");
          if(!key||key.split("/").some(s=>!s||s==="."||s===".."))throw Error("请检查目标路径");
          if(keys.has(key))throw Error("重复的目标路径 · "+key);
          keys.add(key);
          if(!saved&&prior.some(t=>t.key===key))throw Error(key+" 已有断点，请从文件库继续或取消任务");
          if(saved&&file.size!==saved.total)throw Error("所选文件大小与断点不符");
          batch.set(file.id,{key,task:saved});
        }
        if(existing&&!confirm("用 "+files[0].name+" 替换 "+existing.key+"？"))return false;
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
        meter.max=file.size||1;meter.value=0;meter.setAttribute("aria-label",file.name+" 上传进度");
        line.append(name,el("span",""),meter,el("code",""));
        lines.set(file.id,line);status.append(line);
      }
      const [,label,meter,amount]=lines.get(file.id).children;
      const done=message.startsWith("已提交")||message.startsWith("已上传");
      label.textContent=message;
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
          report(ratio===1?"等待服务端确认":"正在上传"+speed,base+Math.floor(n*ratio));
        };
      };
      const count=Math.max(1,Math.ceil(total/chunk)),piece=i=>file.slice(i*chunk,(i+1)*chunk);
      const hashes=[];
      for(let i=0;i<count;i++){
        const hash=await step(()=>{
          report("校验 "+(i+1)+" / "+count);
          return digest(piece(i));
        });
        if(task&&task.hashes[i]!==hash)throw Error("所选文件内容与原文件不一致，断点已保留");
        hashes.push(hash);
      }
      if(!task){
        await step(async()=>{
          if(store.read().some(t=>t.key===key))throw Error("此路径已有上传任务");
          const created=await transfer("begin",key,{total,head:context().head,etag,type});
          task={id:created.id,proof:created.proof,key,total,etag,name:file.name,hashes,tags:Array(count).fill(null)};
          try{store.save(task);entry.task=task}catch{
            await transfer("abort",key,params(task));
            throw Error("浏览器无法保存断点，请检查可用空间");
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
      report("已确认 "+size(sent),sent);
      for(let i=0;i<count;i++){
        if(task.tags[i])continue;
        await step(async()=>{
          const part=piece(i);
          report("上传分片 "+(i+1)+" / "+count,sent);
          const data=await encodeFile(part);
          const receipt=await transfer("part",key,{...params(task),number:i+1,sha256:hashes[i],data},"",progress(sent,part.size));
          task.tags[i]=receipt.etag;store.save(task);
          sent+=part.size;report("已确认 "+size(sent),sent);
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
          report("服务端校验 · "+Math.floor((Date.now()-started)/1000)+" 秒",total);
          return transfer("complete",key,{...params(task),parts:task.tags});
        },true);
        if(!result.verifying){
          blob.accept({...result,name:file.name},file);
          store.save(task,true);
          return result;
        }
        await new Promise(resolve=>setTimeout(resolve,2000));
      }
    }
    const dispose=StudioUploads.mount({target,blob:!!blob,initial:blob?.file,single:!!destination,send,prepare,report,selection,
      lock:locked=>{busy=locked;close.disabled=locked;close.title=locked?"请先暂停队列，等待当前分片确认":""},
      done:()=>{if(!busy)modal.close()}});
    modal.addEventListener("close",()=>{
      disposed=true;dispose();busy=false;close.disabled=false;close.title="";
      if(blob){blob.refresh();return}
      tasks();
    },{once:true});
  }
  modal.oncancel=e=>{if(busy)e.preventDefault()};
  $("findFileHistory").onclick=()=>{
    show("查询文件历史");
    const path=el("input","");path.placeholder="完整路径，例如 orders/101.json";path.value=folder;
    const search=button("查询历史",attempt(async()=>{
      if(!path.value||path.value.endsWith("/"))throw Error("请输入完整的文件路径");
      await history(path.value);
    }));
    search.className="primary";
    content.append(el("small","已删除的文件也可以按原路径查询，找到旧版本后可查看或恢复。"),path,search);
    path.onkeydown=e=>{if(e.key==="Enter"&&!e.isComposing)search.click()};
    path.focus();
  };
  $("uploadFile").onclick=attempt(()=>upload());
  $("filePrev").onclick=()=>{cursor=trail.pop()||"";refresh()};
  $("fileVersion").onchange=()=>{context().travelFiles($("fileVersion").value)};
  let unmount;
  function component(src,global,label){
    let pending;
    return ()=>pending??=new Promise((resolve,reject)=>{
      const script=el("script","");script.src="/assets/studio-"+src+".js";
      script.onload=()=>{if(window[global])resolve();else script.onerror()};
      script.onerror=()=>{pending=null;script.remove();reject(Error(label+"加载失败，请刷新重试"))};
      document.head.append(script);
    });
  }
  const loadManager=component("files","StudioFiles","文件管理器");
  const loadUploads=component("uploads","StudioUploads","上传组件");
  async function open(){
    const ticket=++generation;
    const {snapshot}=context();
    $("fileTools").hidden=false;$("fileList").hidden=true;
    $("uploadFile").hidden=!!snapshot;
    $("filePrev").hidden=$("fileNext").hidden=true;
    $("fileVersion").disabled=true;
    $("fileCount").textContent="";
    notice("读取文件…");
    try{
      const r=await api("list",folder,{cursor},snapshot);
      if(ticket!==generation)return;
      version=r.cid;setHead(r.head);tasks();
      $("filePrev").hidden=!trail.length;$("fileNext").hidden=!r.next;
      $("fileNext").onclick=()=>{trail.push(cursor);cursor=r.next;refresh()};
      await loadManager();
      if(ticket!==generation)return;
      const actions=$("fileSelection");
      function choose(file){
        actions.replaceChildren();
        if(!file){actions.append(el("small","双击打开文件，选中后可查看历史或下载。"));return}
        actions.append(el("strong",name(file.key)),el("small",size(file.size)),
          button("预览",attempt(()=>inspect(file.key,r.cid,"",file))),
          button("历史",attempt(()=>history(file.key))),
          button("下载",attempt(()=>saveFile(file,r.cid))));
        if(!snapshot){
          const del=button("删除",attempt(async()=>{
            writable();
            if(confirm("删除 "+file.key+" 并创建提交？旧版本仍保留。"))await change("delete",file.key,{etag:file.etag});
          }));del.className="danger";
          actions.append(button("替换",attempt(()=>upload(file))),del);
        }
      }
      choose(null);
      $("fileList").hidden=false;
      unmount=StudioFiles.mount($("fileRows"),{folder,folders:r.folders,files:r.files,
        navigate:path=>{if(ticket===generation)folderAt(path)},
        refresh:()=>{if(ticket===generation)refresh()},open:f=>attempt(()=>inspect(f.key,r.cid,"",f))(),
        download:f=>attempt(()=>saveFile(f,r.cid))(),select:choose});
      $("fileCount").textContent="本页 "+r.folders.length+" 个目录 · "+r.files.length+" 个文件";notice("");
      const log=await request("history");
      if(ticket!==generation)return;
      $("fileVersion").replaceChildren(new Option("最新版本",""),...log.commits.map(c=>new Option(c.COMMIT_CID.slice(0,8)+" · "+c.MESSAGE,c.COMMIT_CID)));
      $("fileVersion").value=snapshot;$("fileVersion").disabled=false;
    }catch(e){if(ticket===generation)notice(e.message,true)}
  }
  const blobTask=key=>checkpoint(true).read().find(t=>t.key===key);
  async function discardBlob(task){
    const store=checkpoint(true);
    try{await api("abort",task.key,{...params(task),blob:true})}
    catch(e){if(e.status!==410)throw e}
    store.save(task,true);
  }
  return {blobTask,discardBlob,blobUpload:blob=>upload(null,blobTask(blob.key),blob),open,clear(){generation++;unmount?.();unmount=null;$("uploadTasks").hidden=true;$("fileList").hidden=$("fileTools").hidden=true},reset(){folder="";cursor="";trail=[]}};
}
