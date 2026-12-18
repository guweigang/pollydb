// Injected with client.toString(). Keep all dependencies in this closure.
export function blobBrowser({ui,center,$,el,button,request,uploads,rowKey,context}){
  const localFiles=new WeakMap();
  const size=n=>n>=1024**3?(n/1024**3).toFixed(2)+" GiB":n<1024?n+" B":n<1048576?(n/1024).toFixed(1)+" KiB":(n/1048576).toFixed(2)+" MiB";
  const label=v=>v===undefined?"无此行":v===null?"NULL":v.ticket?
    v.name+" · "+size(v.bytes)+" · 待提交":size(v.bytes)+" · "+v.sha256.slice(0,10);
  const action=(title,fn)=>{const b=button(title,fn);b.type="button";return b};
  const digits=Array.from({length:256},(_,b)=>b.toString(16).padStart(2,"0"));
  const hex=bytes=>bytes.toHex?bytes.toHex():Array.from(bytes,b=>digits[b]).join("");
  function format(bytes){
    const h=hex(bytes.subarray(0,16));
    for(const [prefix,ext,type] of [["89504e470d0a1a0a","png","image/png"],["ffd8ff","jpg","image/jpeg"],
      ["47494638","gif","image/gif"],["504b0304","zip","application/zip"],["25504446","pdf","application/pdf"],
      ["494433","mp3","audio/mpeg"]])if(h.startsWith(prefix))return [ext,type];
    if(h.startsWith("52494646")&&h.slice(16,24)==="57454250")return ["webp","image/webp"];
    if(h.slice(8,16)==="66747970")return ["mp4","video/mp4"];
    if(h.startsWith("52494646")&&h.slice(16,24)==="57415645")return ["wav","audio/wav"];
    return ["bin","application/octet-stream"];
  }
  function field(c,row,initial,updating,deleting){
    const wrap=el("div","");wrap.className="blobField";
    const caption=el("div",c.name);caption.append(el("small"," BLOB"));
    const panel=el("div","");panel.className="blobPicker";
    const value={value:initial},nullable=el("input","");nullable.type="checkbox";
    nullable.checked=initial===null||(!updating&&!c.required);
    const {table}=context();
    const key="blob/"+encodeURIComponent(JSON.stringify([table.schema,table.name,updating?rowKey(table,row):null,c.name]));
    const info=el("strong",""),controls=el("div","");controls.className="row";
    const pick=action(tr=>tr("上传文件"),()=>select());
    pick.dataset.blobColumn=c.name;
    const discard=action(tr=>tr("取消任务"),async()=>{
      const task=uploads().blobTask(key);
      if(!task||!confirm(ui.t("取消 ")+task.name+ui.t(" 的上传并移除断点？")))return;
      try{await uploads().discardBlob(task);refresh()}catch(e){status.textContent=e.message}
    });
    const inspect=action(tr=>tr("预览"),()=>open(row,c,value.value));
    const undo=action(tr=>tr("还原"),()=>{value.value=initial;nullable.checked=initial==null&&!c.required;refresh()});
    const status=el("small","");
    function refresh(){
      const v=value.value;
      ui.set(info,tr=>nullable.checked?"NULL":v==null?tr("尚未选择文件"):label(v));
      const task=uploads().blobTask(key);
      ui.set(pick,tr=>task?tr("继续上传"):v==null?tr("上传文件"):tr("替换文件"));
      discard.hidden=!task;
      inspect.hidden=nullable.checked||v==null;
      undo.hidden=initial===v;
      ui.set(status,tr=>deleting?"":task?task.name+tr(" · 已确认 ")+task.tags.filter(Boolean).length+" / "+task.tags.length+tr(" 片"):
        v?.ticket?tr("已上传，随行提交 · SHA-256 ")+v.sha256.slice(0,12):tr("拖入文件或点击上传 · 可断点续传 · 最大 5 GiB"));
    }
    async function select(file){
      if(deleting)return;
      try{
        await uploads().blobUpload({key,column:c.name,file,refresh,accept(receipt,source){
          localFiles.set(receipt,source);value.value=receipt;nullable.checked=false;refresh();
        }});
      }catch(e){status.textContent=e.message}
    }
    panel.ondragover=e=>{e.preventDefault();if(!deleting)panel.classList.add("drag")};
    panel.ondragleave=()=>panel.classList.remove("drag");
    panel.ondrop=e=>{e.preventDefault();panel.ondragleave();select(e.dataTransfer.files[0])};
    nullable.onchange=refresh;
    if(!deleting)controls.append(pick,discard);
    controls.append(inspect);
    if(!deleting){
      controls.append(undo);
      if(!c.required){const option=el("span","");option.append(nullable," NULL");controls.append(option)}
    }
    panel.append(info,controls,status);wrap.append(caption,panel);refresh();
    return {wrap,input:[c.name,value,nullable,{}]};
  }

  function open(row,c,initial){
    const {table,id}=context(),key=rowKey(table,row);
    const dialog=$("blobBox"),preview=$("blobView"),list=$("blobList"),meta=$("blobMeta");
    const path="blob?"+new URLSearchParams({schema:table.schema,table:table.name});
    const ask=(op,commit,offset)=>request(path+"&snapshot="+commit,{op,key,column:c.name,offset});
    const draft=!!initial?.ticket;
    const saved=table.keys.length&&table.keys.every(k=>typeof key[k]==="string");
    const download=$("blobDownload");
    let ticket=0,url="",closed=false;
    function release(){
      if(url)URL.revokeObjectURL(url);
      url="";download.onclick=null;download.hidden=true;download.removeAttribute("href");preview.replaceChildren();
    }
    dialog.onclose=()=>{closed=true;ticket++;release();list.replaceChildren()};
    $("blobTitle").textContent=table.name+" / "+c.name;
    ui.set($("blobKey"),tr=>saved?table.keys.map(k=>k+" = "+key[k]).join(" · "):tr("新增行"));
    dialog.showModal();
    async function show(v,commit,btn){
      const current=++ticket;
      release();
      for(const item of list.querySelectorAll("button"))item.classList.toggle("active",item===btn);
      const local=!!v?.ticket;
      ui.set(meta,tr=>(local?tr("未提交"):commit.slice(0,10))+" · "+label(v));
      if(v==null){ui.set(preview,tr=>v===null?tr("此版本为 NULL"):tr("此版本尚无该行"));return}
      if(local&&!localFiles.has(v)){ui.set(preview,tr=>tr("已上传。提交后可以预览和下载。"));return}
      const length=v.bytes;
      const src={kind:"blob",schema:table.schema,table:table.name,key,column:c.name};
      const base=[table.name,...Object.values(key),c.name,commit.slice(0,10)].join("-").replace(/[\\/:*?"<>|]/g,"_");
      if(!local){
        download.hidden=false;download.href="#";download.download=base+".bin";
        download.onclick=e=>{e.preventDefault();center.download(src,commit,download.download,length)};
      }
      try{
        if(local&&length>33554432){ui.set(preview,tr=>tr("大文件请提交后下载。"));return}
        const link=local?null:await center.preview(src,commit,length);
        if(closed||ticket!==current)return;
        const large=length>33554432;
        const response=local?null:await fetch(link.get,{headers:large?{Range:"bytes=0-511"}:{},redirect:"error"});
        if(response&&response.status!==(large?206:200))throw Error(ui.t("原件读取失败"));
        const bytes=new Uint8Array(await (local?localFiles.get(v):response).arrayBuffer());
        if(closed||ticket!==current)return;
        if(large){
          const [ext,mime]=format(bytes);
          download.download=base+"."+ext;
          ui.set(preview,tr=>tr("超过 32 MiB，点击下载原件可在传输中心续传。"));
          if(/^(audio|video)\//.test(mime)){
            const media=el(mime.split("/")[0],"");media.controls=true;media.preload="metadata";preview.replaceChildren(media);center.media(media,src,commit,length,()=>!closed&&ticket===current,link);
          }
          return;
        }
        const digest=hex(new Uint8Array(await crypto.subtle.digest("SHA-256",bytes)));
        if(closed||ticket!==current)return;
        if(digest!==v.sha256)throw Error(ui.t("SHA-256 校验失败，请刷新"));
        const [ext,type]=format(bytes);
        ui.set(meta,tr=>(local?tr("未提交"):commit.slice(0,10))+" · "+length.toLocaleString()+" B · "+type+"\nSHA-256  "+digest);
        url=URL.createObjectURL(new Blob([bytes],{type}));
        const filename=local?v.name:[table.name,...Object.values(key),c.name,commit.slice(0,10)].join("-")+"."+ext;
        download.href=url;download.download=filename.replace(/[\\/:*?"<>|]/g,"_");download.hidden=false;
        preview.replaceChildren();
        if(!length){ui.set(preview,tr=>tr("空文件 · 0 字节"));return}
        const kind=type.split("/")[0];
        if(["image","audio","video"].includes(kind)){
          const media=el(kind==="image"?"img":kind,"");media.controls=true;media.alt=filename;
          media.onerror=()=>{if(current===ticket)ui.set(preview,tr=>tr("浏览器无法预览，请下载后查看"))};
          media.src=url;preview.append(media);
        }else{
          let text="";
          if(ext==="bin")try{
            const decoded=new TextDecoder("utf-8",{fatal:true}).decode(bytes.subarray(0,16384),{stream:length>16384});
            if(!/[\x00-\x08\x0b\x0c\x0e-\x1f]/.test(decoded))text=decoded+(length>16384?"\n… 仅预览前 16 KiB":"");
          }catch{}
          if(!text){
            text="十六进制 · 前 "+Math.min(512,length)+" 字节\n";
            for(let i=0;i<Math.min(512,length);i+=16)text+="\n"+i.toString(16).padStart(6,"0")+"   "+hex(bytes.subarray(i,i+16)).match(/../g).join(" ");
          }
          preview.append(el("pre",text));
        }
      }catch(e){if(current===ticket)preview.textContent=e.message}
    }
    function entry(v,commit,title,subtitle){
      const b=action("",()=>show(v,commit,b));
      b.append(el("strong",title),el("small",subtitle));list.append(b);return b;
    }
    list.replaceChildren();
    const first=entry(initial,id,draft?"待提交文件":"当前快照 · "+id.slice(0,10),label(initial));
    show(initial,id,first);
    if(!saved)return;
    let offset=0,last,previous;
    const more=action(tr=>tr("查看历史版本"),async()=>{
      more.disabled=true;ui.set(more,tr=>tr("读取历史…"));
      try{
        const result=await ask("history",id,offset);
        if(closed)return;
        for(const item of result.items){
          const fingerprint=item.value?.sha256??(item.value===null?"NULL":"missing");
          // Walk backwards to the first commit of each contiguous version.
          if(fingerprint===last)previous.remove();
          const subtitle=new Date(item.time*1000).toLocaleString()+" · "+item.id.slice(0,10)+" · "+label(item.value);
          previous=entry(item.value,item.id,item.message||"未命名提交",subtitle);
          last=fingerprint;offset++;
        }
        more.hidden=!result.more;ui.set(more,tr=>tr("更早的提交"));
        list.append(more);
        if(!result.more)list.append(el("small",tr=>tr("已检查 ")+offset+tr(" 次提交 · 连续相同内容已合并")));
      }catch(e){ui.set(more,tr=>e.message+tr(" · 重试"))}
      finally{more.disabled=false}
    });
    list.append(more);
  }
  return {field,open,label};
}
