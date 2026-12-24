export function client(ddl,transfer,nodePlan,fileBrowser,dataGrid,graphHistory,compareGraph,blobBrowser,transferCenter,storageView,accountMenu,reviewPage,ui,restoreDiscussionLinks,projectRoutes,mountProjectPanel) {
  const $ = id => document.getElementById(id);
  const icons = {
    db:"M4 6a8 3 0 1 0 16 0 8 3 0 1 0-16 0v12a8 3 0 0 0 16 0V6M4 12a8 3 0 0 0 16 0",
    grid:"M3 4h18v16H3zM3 10h18M3 15h18M10 10v10",
    fields:"M4 4h16v16H4zM10 4v16M15 4v16",
    search:"M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0M15 15l6 6",
    sql:"M4 5l7 7-7 7M13 19h8",play:"M6 4l13 8-13 8z",
    refresh:"M20 10a8 8 0 1 0-1 7M20 4v6h-6",
    left:"M15 5l-7 7 7 7",right:"M9 5l7 7-7 7"
  };
  function icon(key) {
    return '<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="'+icons[key]+'"/></svg>';
  }
  document.querySelectorAll("[data-icon]").forEach(i=>i.innerHTML=icon(i.dataset.icon));
  const footer=document.querySelector("main>footer"),side=document.querySelector("aside"),main=document.querySelector("main");
  let tables=[], selected, tab="data", offset=0, size=10, sort=0, dir="asc", sequence=0, sample="",sqlEditor,executedSQL;
  let branch="main",head="",busy=false,writable=false;
  let forkLabels={},myFork="",allowPR=true,wantMine=false;
  const labelFor=name=>name?.startsWith("studio_fork_")?(forkLabels[name]||"Fork · "+name.slice(-8)):name;
  function rememberFork(){
    if(!guest)return;
    const url=new URL(location.href);
    if(document.documentElement.dataset.projectView){
      url.searchParams.delete("fork");
      url.searchParams.delete("ref");
      url.searchParams.set("branch",branch);
    }else if(branch==="main")url.searchParams.delete("fork");
    else url.searchParams.set("fork","mine");
    url.searchParams.delete("pr");url.searchParams.set("view","data");
    history.replaceState(history.state,"",url);
  }
  const {owner,oid,database:dbName}=document.documentElement.dataset;
  const personalKey=kind=>"polly:"+JSON.stringify([kind,owner,oid,location.pathname]);
  const readState=(storage,key,fallback)=>{
    try{return JSON.parse(storage.getItem(key)??"null")??fallback}catch{return fallback}
  };
  const writeState=(storage,key,value)=>{
    if(!owner)return;
    try{storage.setItem(key,JSON.stringify(value))}catch{notice(ui.t("标签页存储空间不足，请先提交已有暂存"),true)}
  };
  const shelf=readState(localStorage,personalKey("sql"),{stars:[],recent:[]});
  let documentKey="",restoring=false;
  function renderShelf(){
    const select=$("sqlShelf");
    select.replaceChildren(ui.option(t=>t("SQL 历史与收藏"),""));
    for(const [kind,title] of [["stars","收藏"],["recent","最近查询"]]){
      if(!shelf[kind].length)continue;
      const group=document.createElement("optgroup");ui.set(group,t=>t(title),"label");
      shelf[kind].forEach((q,i)=>{
        const opt=new Option(q.replace(/\s+/g," ").slice(0,100),kind+":"+i);opt.title=q;group.append(opt);
      });
      select.append(group);
    }
    if(shelf.recent.length)select.add(ui.option(t=>t("清空查询历史"),"clear"));
    $("sqlStar").textContent=shelf.stars.includes(sqlEditor?.value())?"★":"☆";
  }
  function saveSQL(){
    if(!sqlEditor||!documentKey||restoring)return;
    writeState(sessionStorage,documentKey,sqlEditor.value());
    $("sqlStar").textContent=shelf.stars.includes(sqlEditor.value())?"★":"☆";
  }
  function updateShelf(){
    writeState(localStorage,personalKey("sql"),shelf);
    renderShelf();
  }
  $("sqlStar").onclick=()=>{
    const q=sqlEditor.value();
    if(!q.trim())return;
    shelf.stars=shelf.stars.includes(q)?shelf.stars.filter(s=>s!==q):[q,...shelf.stars].slice(0,50);
    updateShelf();
  };
  $("sqlShelf").onchange=e=>{
    const [kind,i]=e.target.value.split(":");
    if(kind==="clear"){shelf.recent=[];updateShelf()}
    else if(kind){sqlEditor.replace(shelf[kind][i]);saveSQL()}
    e.target.value="";
  };
  const entry=document.documentElement.dataset.app==="studio"?"/admin":"";
  document.documentElement.dataset.readonly="";
  addEventListener("studio-language-change",()=>sqlEditor?.localize(tables,selected));
  const modes=["data","structure","indexes","nodes","sql","history","diff","graph","merge"];
  const display=v=>v===undefined?"—":v===null?"NULL":v===""?'""':typeof v==="object"?blobs.label(v):v;
  function button(label,fn){
    const b=el("button",label);b.onclick=fn;return b;
  }
  let schemas=[],draft={changes:[]},draftKey="",selectedRows=[],focusTable=null;
  const translateLabel=ui.api;
  const actionNames={insert:"新增",update:"修改",delete:"删除"};
  function signature(t){return JSON.stringify([t.columns,t.keys])}
  function rowKey(t,row){return Object.fromEntries(t.keys.map(k=>[k,row[k]]))}
  function identity(change){return JSON.stringify([change.table,change.key])}
  function indicator(){
    ui.set($("basketBtn"),tr=>tr("暂存区 · ")+draft.changes.length);
    ui.set($("basketBtn"),tr=>labelFor(branch)+tr(" · 暂存在此标签页"),"title");
    tree();
  }
  function persist(changes){
    const next={changes,head:draft.changes.length?draft.head:head};
    if(changes.length){
      const serialized=JSON.stringify(next);
      if(serialized.length>(guest?126000:2950000))throw Error(ui.t("暂存内容过大，请分批提交"));
      try{sessionStorage.setItem(draftKey,serialized)}catch{throw Error(ui.t("标签页存储空间不足，请先提交已有暂存"))}
    }
    else sessionStorage.removeItem(draftKey);
    draft=next;indicator();
  }
  function restore(database){
    const key="pollydb-stage:"+JSON.stringify(owner?[owner,oid,database,branch,guest]:[database,branch,session]);
    if(key!==draftKey)$("commitMsg").value="";
    draftKey=key;
    draft=JSON.parse(sessionStorage.getItem(draftKey)||'{"changes":[]}');
    indicator();
  }
  function stageChanges(changes){
    if(draft.changes.length && draft.head!==head)throw Error(ui.t("暂存区基于旧提交，请先检查暂存内容"));
    const all=new Map(draft.changes.map(c=>[identity(c),c]));
    for(const c of changes){
      const id=identity(c),previous=all.get(id);
      if(previous){
        if(c.action!=="update" || previous.action!=="update")throw Error(ui.t("该行已有暂存操作，请先移除"));
        c.values={...previous.values,...c.values};
        for(const k of Object.keys(c.values))if(c.values[k]===c.before[k])delete c.values[k];
        if(!Object.keys(c.values).length){all.delete(id);continue}
      }
      all.set(id,c);
    }
    if(all.size>50)throw Error(ui.t("暂存区最多容纳 50 行"));
    persist([...all.values()]);
  }
  function basket(){
    const stale=draft.changes.length>0 && draft.head!==head;
    ui.set($("stageInfo"),tr=>labelFor(branch)+" · "+(draft.head||head).slice(0,10)+" · "+draft.changes.length+tr(" / 50 行 · 仅保存在此标签页"));
    ui.set($("stageError"),tr=>stale?tr("当前分支已有新提交，请核对后移除旧变更并重新暂存。"):"");
    $("items").replaceChildren();
    if(!draft.changes.length)$("items").append(el("p",tr=>tr("暂无变更。勾选表格中的行进行批量编辑，或在编辑时选择加入暂存区。")));
    draft.changes.forEach((c,i)=>{
      const item=el("div","");item.className="item";
      const line=el("div","");line.className="row";
      const remove=button(tr=>tr("移除"),()=>{
        persist(draft.changes.filter((_,index)=>index!==i));basket();view(tab);
      });
      remove.type="button";remove.className="push";
      line.append(el("strong",tr=>tr(actionNames[c.action])+" · "+c.table),el("small",JSON.stringify(c.key)),remove);
      const props=c.action==="delete"?c.before:c.values;
      item.append(line,el("pre",Object.keys(props).map(k=>k+"   "+display(c.before?.[k])+" → "+display(c.values?.[k])).join("\n")));
      $("items").append(item);
    });
    $("publish").disabled=stale||!draft.changes.length;
    $("discard").disabled=!draft.changes.length;
    $("commitMsg").disabled=!draft.changes.length;
    if(!$("basket").open)$("basket").showModal();
  }
  $("basketBtn").onclick=basket;
  $("closeBasket").onclick=()=>$("basket").close();
  $("discard").onclick=()=>{
    if(confirm(ui.t("清空 ")+labelFor(branch)+ui.t(" 的全部暂存内容？"))){persist([]);$("basket").close();view(tab)}
  };
  $("basketForm").onsubmit=async event=>{
    event.preventDefault();
    if(busy)return;
    busy=true;
    const controls=[...$("basketForm").querySelectorAll("button")];
    controls.forEach(b=>b.disabled=true);
    $("stageError").textContent="";
    try{
      const changes=draft.changes.map(({before,...rest})=>rest);
      await request("commit",{changes,branch,head:draft.head,message:$("commitMsg").value});
      persist([]);$("commitMsg").value="";$("basket").close();tab="history";await load();
    }catch(e){$("stageError").textContent=e.message}
    finally{busy=false;controls.forEach(b=>b.disabled=false)}
  };
  $("basket").oncancel=$("designer").oncancel=e=>{if(busy)e.preventDefault()};
  function picks(){
    const inputs=[...$("sheet").querySelectorAll(".tabulator-row .pick input")];
    selectedRows=inputs.filter(i=>i.checked).map(i=>i.record);
    $("batchBar").hidden=!selectedRows.length;
    ui.set($("picked"),tr=>tr("已选 ")+selectedRows.length+tr(" 行"));
    const all=$("pickAll");
    if(all){
      all.checked=inputs.length>0 && selectedRows.length===inputs.length;
      all.indeterminate=selectedRows.length>0 && !all.checked;
    }
  }
  function pickAll(checked){
    for(const i of $("sheet").querySelectorAll(".tabulator-row .pick input"))i.checked=checked;
    picks();
  }
  $("unpick").onclick=()=>pickAll(false);
  $("bulkUpdate").onclick=()=>edit("update",{},selectedRows);
  $("bulkDelete").onclick=()=>edit("delete",{},selectedRows);
  function options(target,items,chosen){
    target.replaceChildren(...items.map(name=>new Option(name,name)));
    if(items.includes(chosen))target.value=chosen;
  }
  function columnInput(name="",type="VARCHAR",key=false){
    const div=el("div","");div.className="definition";
    const input=el("input","");input.value=name;ui.set(input,tr=>tr("字段名"),"placeholder");input.maxLength=63;
    const kind=el("select","");
    options(kind,["BIGINT","INTEGER","BLOB","VARCHAR","BOOLEAN","DATE","TIMESTAMP","DECIMAL(12,2)"],type);
    const length=el("input","");length.type="number";length.value="255";
    const pk=el("input",""),required=el("input","");
    pk.type=required.type="checkbox";pk.checked=key;pk.disabled=$("operation").value==="addColumn";
    const remove=button("×",()=>{div.remove();previewDDL()});
    remove.type="button";remove.disabled=pk.disabled;ui.set(remove,tr=>tr("移除字段"),"title");
    function sync(){
      length.disabled=kind.value!=="VARCHAR";length.style.visibility=length.disabled?"hidden":"visible";
      pk.disabled=$("operation").value==="addColumn"||kind.value==="BLOB";
      if(kind.value==="BLOB")pk.checked=false;
      required.disabled=pk.checked;
      if(pk.checked)required.checked=true;
    }
    sync();div.oninput=sync;
    div.read=()=>({name:input.value.trim(),type:kind.value,length:Number(length.value),key:pk.checked,required:required.checked});
    div.append(input,kind,length,pk,required,remove);$("definitions").append(div);
  }
  function designSpec(){
    const action=$("operation").value,value=$("newName").value.trim();
    const spec={action,schema:action==="createSchema"?value:$("namespace").value};
    if(!action.endsWith("Schema"))spec.name=action==="createTable"?value:$("relation").value;
    if(!spec.name && !action.endsWith("Schema"))throw Error(ui.t("请指定数据表"));
    if(["renameColumn","dropColumn"].includes(action))spec.column=$("attribute").value;
    if(action.startsWith("rename"))spec.next=value;
    if(["createTable","addColumn"].includes(action))spec.columns=[...$("definitions").children].map(div=>div.read());
    return spec;
  }
  function previewDDL(){
    $("ack").checked=false;$("applyDDL").disabled=true;
    $("designError").textContent="";
    try{
      const spec=designSpec();
      $("ddl").textContent=ddl(spec);
      ui.set($("confirmName"),tr=>tr("输入 ")+(spec.column||spec.name||spec.schema)+tr(" 确认删除"),"placeholder");
    }catch(e){$("ddl").textContent=e.message}
  }
  function refreshDesign(keepFields=false){
    const op=$("operation").value;
    const schema=$("namespace").value;
    const list=tables.filter(t=>t.schema===schema);
    options($("relation"),list.map(t=>t.name),$("relation").value||selected?.name);
    const t=list.find(t=>t.name===$("relation").value);
    options($("attribute"),(t?.columns||[]).map(c=>c.name),$("attribute").value);
    $("namespace").hidden=op==="createSchema";
    $("relation").hidden=op.endsWith("Schema")||op==="createTable";
    $("attribute").hidden=!["dropColumn","renameColumn"].includes(op);
    $("newName").hidden=!op.startsWith("create")&&!op.startsWith("rename");
    ui.set($("newName"),tr=>op==="createTable"?tr("表名，例如 inventory"):op==="createSchema"?tr("Schema 名称"):tr("新名称"),"placeholder");
    $("confirmName").hidden=!op.startsWith("drop");$("confirmName").value="";
    $("columnBox").hidden=!["createTable","addColumn"].includes(op);
    $("more").hidden=op!=="createTable";
    if(!keepFields){
      $("definitions").replaceChildren();$("newName").value="";
      if(op==="createTable"){columnInput("id","BIGINT",true);columnInput("name")}
      if(op==="addColumn")columnInput();
    }
    previewDDL();
  }
  function design(op,column){
    side.classList.remove("open");
    $("operation").value=op;
    options($("namespace"),schemas,op==="createTable"?$("nsFilter").value||selected?.schema:selected?.schema);
    $("relation").replaceChildren();
    refreshDesign();
    if(column){$("attribute").value=column;previewDDL()}
    $("designer").showModal();
  }
  $("nsFilter").onchange=tree;
  $("newTable").onclick=()=>design("createTable");
  $("manage").onclick=()=>design("createSchema");
  $("moreDDL").onclick=()=>design("renameColumn");
  $("rename").onclick=()=>design("renameTable");
  $("addField").onclick=()=>design("addColumn");
  $("operation").onchange=()=>refreshDesign();
  $("namespace").onchange=$("relation").onchange=()=>refreshDesign(true);
  $("more").onclick=()=>{columnInput();previewDDL()};
  $("closeDesign").onclick=()=>$("designer").close();
  $("designForm").oninput=e=>{
    if(e.target===$("ack")){$("applyDDL").disabled=!$("ack").checked;return}
    previewDDL();
  };
  $("designForm").onsubmit=async e=>{
    e.preventDefault();
    if(busy||!$("ack").checked)return;
    try{
      const spec=designSpec();
      if(draft.changes.length)throw Error(ui.t("请先提交或移除当前分支的暂存变更"));
      busy=true;$("applyDDL").disabled=$("closeDesign").disabled=true;
      await request("schema",{branch,head,spec,preview:$("ddl").textContent,databaseWide:true,confirm:$("confirmName").value});
      $("designer").close();$("search").value="";
      focusTable={schema:spec.schema,name:spec.action==="renameTable"?spec.next:spec.name};
      tab="structure";offset=sort=0;dir="asc";await load();
    }catch(error){$("designError").textContent=error.message}
    finally{busy=false;$("closeDesign").disabled=false;$("ack").checked=false;$("applyDDL").disabled=true}
  };

  function edit(action,row={},batch=null,guided=false){
    if(!writable && action!=="branch")return notice(t=>t("当前分支不可写"),true);
    const creating=action==="branch", deleting=action==="delete", updating=action==="update";
    const title={insert:"新增行",update:"编辑行",delete:"删除行",branch:"新建分支"}[action];
    const pending=updating&&!batch?draft.changes.find(c=>c.action==="update" &&
      identity(c)===identity({table:selected.sqlName,key:rowKey(selected,row)})):null;
    const initial=pending?{...row,...pending.values}:row;
    const dialog=$("dialog"),fields=$("fields");
    dialog.className=creating?"":"rowEdit";
    fields.replaceChildren();$("failure").textContent="";
    ui.set($("heading"),t=>t(title));
    $("target").textContent=labelFor(branch)+" · "+head.slice(0,10)+(creating?"": " / "+selected.name);
    $("msgLabel").hidden=creating;$("message").required=!creating;
    $("message").value=creating?"":ui.t(title)+" · "+selected.name;
    ui.set($("save"),tr=>creating?tr("创建并切换"):deleting?tr("删除并提交"):tr("Commit 提交"));
    $("save").className=deleting?"primary danger":"primary";
    $("stage").hidden=creating;
    ui.set($("stage"),tr=>tr("加入暂存区"));
    const stagedOnly=!!batch||(!creating && draft.changes.length>0);
    $("save").hidden=stagedOnly;
    $("stage").className=stagedOnly?"primary":"";
    if(stagedOnly){$("msgLabel").hidden=true;$("message").required=false}
    if(pending)ui.set($("stage"),tr=>tr("更新暂存"));
    if(batch){
      ui.set($("heading"),tr=>(deleting?tr("批量删除"):tr("批量编辑"))+" · "+batch.length+tr(" 行"));
      $("msgLabel").hidden=true;$("message").required=false;
      fields.append(el("small",tr=>deleting?tr("将暂存以下行的删除操作"):tr("勾选要统一修改的字段，其余字段保持原值")));
      if(deleting)fields.append(el("div",batch.map(r=>JSON.stringify(rowKey(selected,r))).join("\n")));
    }
    const inputs=[];
    if(creating){
      const name=el("input","");name.id="newBranch";name.required=true;ui.set(name,tr=>tr("例如 feature/pricing"),"placeholder");
      fields.append(name);
    }else for(const c of selected.columns){
      const key=selected.keys.includes(c.name);
      if(batch && (key||deleting))continue;
      const label=el("label",c.name+(key?" · PK":""));
      const enabled=el("input","");enabled.type="checkbox";
      if(batch){
        const caption=el("span","");caption.append(enabled," "+c.name);label.replaceChildren(caption);
      }
      if(c.type==="blob"){
        if(batch)continue;
        const field=blobs.field(c,row,initial[c.name],updating,deleting);
        fields.append(field.wrap);inputs.push(field.input);continue;
      }
      const textField=isText(c)||/[\r\n]/.test(initial[c.name]??"");
      const input=el(textField?"textarea":"input","");
      input.name=c.name;input.placeholder=c.type;input.setAttribute("aria-label",c.name);
      if(textField){
        input.rows=1;
        const value=initial[c.name]??"";
        const long=/[\r\n]/.test(value)||value.length>100||c.type==="text"||/^(body|content|description|notes|markdown)$/i.test(c.name);
        input.className=long?"longValue":"shortValue";
        if(!long)input.oninput=()=>{
          input.style.height="auto";
          input.style.height=Math.min(200,input.scrollHeight+2)+"px";
        };
      }
      input.value=initial[c.name]??"";
      input.disabled=deleting || (updating && key);
      label.append(input);
      const nullable=el("input","");nullable.type="checkbox";
      if(!c.required && !key && !deleting){
        nullable.checked=initial[c.name]===null;
        nullable.onchange=()=>input.disabled=nullable.checked;
        nullable.onchange();
        const option=el("small","");option.append(nullable," NULL");label.append(option);
      }
      if(deleting && row[c.name]===null)input.value="NULL";
      if(textField&&!deleting&&!(updating&&key)){
        const actions=el("span","");actions.className="fieldEditors";
        const jsonFirst=/^(payload|json|metadata|attributes|config|details)$/i.test(c.name)||/^\s*[\[{]/.test(input.value);
        for(const kind of jsonFirst?["json","markdown"]:["markdown","json"]){
          const b=button(kind==="json"?"JSON":"Markdown",()=>{
            if(!input.disabled)editDocument(input.value,kind,text=>{
              input.value=text;input.dispatchEvent(new Event("input",{bubbles:true}));
            },c.name);
          });
          b.type="button";actions.append(b);
        }
        label.append(actions);
      }
      fields.append(label);
      if(batch){
        const sync=()=>{input.disabled=!enabled.checked||nullable.checked;nullable.disabled=!enabled.checked};
        enabled.onchange=nullable.onchange=sync;sync();
      }
      inputs.push([c.name,input,nullable,enabled]);
    }
    const base={head,branch};
    const fingerprint=()=>JSON.stringify([$("message").value,inputs.map(([,i,n,e])=>[i.value,n.checked,e.checked])]);
    const original=fingerprint();
    dialog.oncancel=e=>{
      if(busy || (!creating&&!deleting&&original!==fingerprint()&&!confirm(ui.t("放弃未保存的修改？"))))e.preventDefault();
    };
    $("form").onsubmit=async event=>{
      event.preventDefault();
      if(busy)return;
      busy=true;$("stage").disabled=$("save").disabled=$("cancel").disabled=true;
      try{
        if(creating){
          const name=$("newBranch").value.trim();
          await request("branch",{...base,name});branch=name;offset=0;tab="data";
        }else{
          const values=Object.create(null);
          for(const [k,input,nullable,enabled] of inputs){
            if(batch && !enabled.checked)continue;
            if(input.loading)throw Error(ui.t("请等待文件读取完成"));
            const value=nullable.checked?null:input.value;
            if(!deleting&&!nullable.checked&&value==null)throw Error(k+ui.t(" 请选择文件或勾选 NULL"));
            if(!deleting && (!updating || initial[k]!==value))values[k]=value;
          }
          if(updating && !Object.keys(values).length)throw Error(ui.t("尚未修改字段"));
          const changes=(batch||[row]).map(original=>({
            action,table:selected.sqlName,signature:signature(selected),
            key:rowKey(selected,action==="insert"?values:original),before:original,values:deleting?{}:values
          }));
          if(batch || event.submitter===$("stage")){
            stageChanges(changes);dialog.close();await view("data");return;
          }
          if(draft.changes.length)throw Error(ui.t("暂存区已有变更，请选择加入暂存区一起提交"));
          await request("commit",{...base,changes:changes.map(({before,...change})=>change),message:$("message").value});
        }
        dialog.close();await load();
        if(guided && guide && head!==base.head){
          guide.before=base.head;guide.after=head;lesson(1);
        }
      }catch(e){$("failure").textContent=e.message}
      finally{busy=false;$("stage").disabled=$("save").disabled=$("cancel").disabled=false}
    };
    dialog.showModal();
  }
  $("form").onkeydown=e=>{
    if(!e.isComposing&&e.key==="Enter"&&e.target.tagName==="INPUT"&&$("dialog").classList.contains("rowEdit"))e.preventDefault();
  };
  $("cancel").onclick=()=>{
    const dialog=$("dialog");
    if(dialog.dispatchEvent(new Event("cancel",{cancelable:true})))dialog.close();
  };
  $("insert").onclick=()=>edit("insert");
  $("create").onclick=async()=>{
    if(!guest){edit("branch");return}
    if(branch!=="main" || busy)return;
    busy=true;
    try{
      branch=myFork||(await request("branch",{branch,head})).branch;
      rememberFork();
      offset=0;await load();
    }catch(error){notice(error.message,true)}
    finally{busy=false}
  };
  $("branch").onchange=()=>{branch=$("branch").value;rememberFork();offset=0;load()};
  function setHead(id){
    head=id;
    $("branch").title=labelFor(branch)+" · "+id;
    $("schema").textContent=(["graph","merge","files","history","diff"].includes(tab)?$("database").textContent:(selected?.schema||""))+" · "+(snapshot||id).slice(0,8);
  }
  function confirmVersion(title,description,endpoint,payload){
    if(draft.changes.length)return notice(tr=>tr("请先处理当前分支的暂存变更"),true);
    $("stage").hidden=true;$("save").hidden=false;
    const dialog=$("dialog");dialog.className="";dialog.oncancel=e=>{if(busy)e.preventDefault()};
    ui.set($("heading"),t=>t(title));
    ui.set($("target"),tr=>tr("数据库 ")+$("database").textContent+tr(" · 分支 ")+labelFor(branch)+" · "+head.slice(0,10));
    $("fields").replaceChildren(el("div",description));
    $("msgLabel").hidden=true;$("message").required=false;
    $("failure").textContent="";ui.set($("save"),tr=>tr("确认")+tr(title));
    $("save").className="primary";
    $("form").onsubmit=async event=>{
      event.preventDefault();
      if(busy)return;
      busy=true;$("save").disabled=$("cancel").disabled=true;
      try{
        await request(endpoint,payload);
        dialog.close();tab="history";await load();
      }catch(e){$("failure").textContent=e.message}
      finally{busy=false;$("save").disabled=$("cancel").disabled=false}
    };
    dialog.showModal();
  }
  function undo(c){
    confirmVersion("撤销提交",tr=>c.COMMIT_CID.slice(0,10)+" · "+c.MESSAGE+
      tr("\n\n将在 ")+labelFor(branch)+tr(" 上新增一次反向提交，影响该提交涉及的所有数据表。原提交将保留。"),
      "revert",{head,branch,commit:c.COMMIT_CID});
  }
  async function preview(){
    const ticket=++sequence;
    const source=$("source").value;
    $("previewDiff").hidden=$("resolve").hidden=$("applyMerge").hidden=$("panel").hidden=true;
    $("resolution").value="";
    if(!source)return notice(tr=>tr("请先创建另一个分支。"));
    notice(tr=>tr("正在检查两个分支的共同版本和冲突…"));
    try{
      const plan=await request("preview?source="+encodeURIComponent(source));
      if(ticket!==sequence)return;
      const {TARGET_COMMIT:targetHead,SOURCE_COMMIT:sourceHead,BASE_COMMIT:base,conflicts}=plan;
      setHead(targetHead);
      if(sourceHead===base || sourceHead===targetHead)return notice(tr=>tr("目标分支已包含来源分支的提交。"));
      if(selected && base){
        ui.set($("previewDiff"),tr=>tr("查看 ")+selected.name+tr(" 的来源变更"));
        $("previewDiff").hidden=false;
        $("previewDiff").onclick=()=>view("diff",[base,sourceHead]);
      }
      const summary=tr=>tr("共同版本 ")+base.slice(0,10)+tr(" · 非冲突变更键 ")+plan.CHANGED_KEYS+tr(" · 冲突 ")+plan.CONFLICT_COUNT;
      notice(summary);
      const hasConflict=Number(plan.CONFLICT_COUNT)>0;
      if(hasConflict){
        render(["表 / 索引","共同版本",labelFor(branch)+" · 目标",labelFor(source)+" · 来源"],conflicts.map(c=>({
          "表 / 索引":c.TABLE_NAME || c.INDEX_NAME || c.ROW_KEY_HEX,
          "共同版本":c.BASE_ROW||"—",[labelFor(branch)+" · 目标"]:c.TARGET_ROW||"—",[labelFor(source)+" · 来源"]:c.SOURCE_ROW||"—"
        })));
        for(const line of $("rows").children){
          for(const cell of line.cells)cell.className="wrap";
          line.cells[0].style.minWidth="110px";
          line.cells[2].classList.add("old");line.cells[3].classList.add("new");
        }
        $("resolve").hidden=false;
      }
      const apply=$("applyMerge");
      apply.hidden=false;apply.disabled=hasConflict;
      $("resolution").onchange=()=>apply.disabled=!$("resolution").value;
      apply.onclick=()=>{
        const resolution=$("resolution").value;
        const strategy=tr=>hasConflict?tr("\n全部冲突采用 ")+(resolution==="SOURCE"?source:branch)+tr(" 的数据。"):"";
        confirmVersion("合并分支",tr=>labelFor(source)+" @ "+sourceHead.slice(0,10)+" → "+labelFor(branch)+" @ "+targetHead.slice(0,10)+
          "\n"+summary(tr)+strategy(tr)+tr("\n\n将合并整个数据库，来源分支保持不变。"),
          "merge",{branch,head:targetHead,source,sourceHead,resolution});
      };
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  $("source").onchange=preview;
  async function showMerge(ticket){
    try{
      const info=await request("history");
      if(ticket!==sequence)return;
      const sources=info.branches.filter(b=>b.BRANCH_NAME!==branch);
      $("source").replaceChildren(...sources.map(b=>new Option(labelFor(b.BRANCH_NAME),b.BRANCH_NAME)));
      $("destination").textContent=labelFor(branch);
      $("mergeTools").hidden=false;
      await preview();
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  function branchComparison(history,branches,markers){
    const bar=$("branchCompare"),refs=new Map(branches.filter(b=>b.HEAD_COMMIT).map(b=>[b.BRANCH_NAME,b.HEAD_COMMIT]));
    if(refs.size<2)return;
    const picker=label=>{
      const select=el("select","");
      ui.set(select,t=>t(label),"aria-label");
      for(const key of refs.keys())select.add(new Option(labelFor(key),key));
      return select;
    };
    const base=picker("基准分支"),headRef=picker("对比分支"),summary=el("small","");
    base.value=refs.has("main")?"main":branch;
    headRef.value=branch!==base.value?branch:[...refs.keys()].find(key=>key!==base.value);
    const swap=button("⇄",()=>{[base.value,headRef.value]=[headRef.value,base.value];update()});
    ui.set(swap,t=>t("交换分支"),"aria-label");
    const diff=button(t=>t("差异"),()=>view("diff",[refs.get(base.value),refs.get(headRef.value)]));
    function update(){
      const left=refs.get(base.value),right=refs.get(headRef.value);
      const result=compareGraph(history,left,right);
      diff.disabled=!selected||left===right;
      ui.set(summary,t=>!result?t("历史不完整，无法统计"):left===right?t("版本相同"):
        t("领先")+" "+result.ahead.size+" · "+t("落后")+" "+result.behind.size);
      for(const [id,mark] of markers){
        const plus=result?.ahead.has(id),minus=result?.behind.has(id);
        mark.classList.toggle("minus",!!minus);
        mark.textContent=plus?"+":minus?"−":"";
        mark.title=plus?labelFor(headRef.value):minus?labelFor(base.value):"";
      }
    }
    base.onchange=headRef.onchange=update;
    bar.replaceChildren(el("small",t=>t("基准分支")),base,swap,el("small",t=>t("对比分支")),headRef,summary,diff);
    bar.hidden=false;update();
  }
  async function graph(ticket){
    notice(tr=>tr("读取提交关系…"));
    try{
      const {nodes,branches,truncated,head:id}=await request("graph");
      if(ticket!==sequence)return;
      setHead(id);
      const history=graphHistory(nodes,branches.map(b=>({...b,BRANCH_NAME:labelFor(b.BRANCH_NAME)})),id);
      const box=$("network");box.replaceChildren();box.hidden=false;
      notice(tr=>labelFor(branch)+" · "+branches.length+tr(" 个分支 · ")+nodes.length+tr(" 条提交")+(truncated?tr(" · 仅显示最近可达的 48 条"):""));
      if(!history.length)return;
      const chart=el("div",""),list=el("div","");
      chart.className="branchChart";chart.setAttribute("aria-hidden","true");
      list.className="commitList";box.append(chart,list);
      const {createGitgraph,templateExtend,TemplateName}=GitgraphJS;
      const spacing=46;
      box.style.setProperty("--commit-step",spacing+"px");
      const graph=createGitgraph(chart,{
        initCommitOffsetY:spacing/2-10-6,
        template:templateExtend(TemplateName.Metro,{
          colors:["#007582","#6555b9","#c76b17","#176cb6","#b74879"],
          branch:{spacing:23,lineWidth:2.5,label:{display:false}},
          commit:{spacing,dot:{size:6,strokeColor:"#fff",strokeWidth:1},
            message:{displayHash:false,displayAuthor:false}}
        })
      });
      // Gitgraph owns the diagram. Keep native controls alongside it so every
      // branch label is visible, including multiple refs on the same commit.
      graph.import(history.map(({commit})=>commit));
      const markers=new Map();
      for(const {node:n,labels} of history){
        const cid=n.COMMIT_CID;
        const line=el("div","");line.className="row commitLine";
        if(cid===id)line.classList.add("currentCommit");
        const mark=el("span","");mark.className="delta";markers.set(cid,mark);line.append(mark);
        const hash=el("code",cid.slice(0,9));hash.title=cid;line.append(hash);
        if(cid===id)line.append(el("strong","HEAD"));
        for(const label of labels)line.append(el("span",label));
        const msg=el("span",n.MESSAGE);msg.className="commitMsg";msg.title=n.MESSAGE;line.append(msg);
        line.append(el("small",n.AUTHOR));
        if(selected){
          line.append(button(tr=>tr("快照"),()=>travel(cid)));
          if(n.parents.length)line.append(button(tr=>tr("差异"),()=>view("diff",[n.parents[0],cid])));
        }
        list.append(line);
      }
      branchComparison(history,branches,markers);
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  async function versions(mode,ticket,pair){
    try{
      notice(tr=>tr("读取版本…"));
      const {commits,branches,head:id}=await request(mode==="history"?"history?parents=1":"history");
      if(ticket!==sequence)return;
      setHead(id);
      if(mode==="history"){
        notice(tr=>labelFor(branch)+tr(" · 最近 ")+commits.length+tr(commits.length===1?" 条提交记录":" 条提交"));
        render(["提交","说明","作者","提交时间",""],commits.map(c=>({
          "提交":c.COMMIT_CID.slice(0,10),"说明":c.MESSAGE,"作者":c.AUTHOR,
          "提交时间":new Date(Number(c.COMMITTED_AT)*1000).toLocaleString(),"":""
        })));
        commits.forEach((c,i)=>{
          const line=$("rows").children[i];line.cells[0].title=c.COMMIT_CID;
          line.cells[1].className="wrap";
          if(selected)line.cells[4].append(button(tr=>tr("快照"),()=>travel(c.COMMIT_CID)));
          if(writable&&!c.structure&&c.parents?.length===1)line.cells[4].append(button("Revert",()=>undo(c)));
          const parent=c.parents?.[0]||c.PARENT_CID||(c.structure&&!guest?"before":"");
          if(parent)line.cells[4].append(button(tr=>tr("差异"),()=>view("diff",[parent,c.COMMIT_CID])));
        });
        return;
      }
      const choices=commits.map(c=>[c.COMMIT_CID,c.COMMIT_CID.slice(0,8)+" · "+c.MESSAGE]);
      for(const b of branches)if(b.HEAD_COMMIT)choices.push([b.HEAD_COMMIT,labelFor(b.BRANCH_NAME)+" · "+b.HEAD_COMMIT.slice(0,8)]);
      if(!guest&&commits.some(c=>c.structure&&!c.PARENT_CID))choices.push(["before",ui.t("首次结构变更前")]);
      if(pair && !choices.some(([id])=>id===pair[0]))choices.push([pair[0],pair[0].slice(0,10)]);
      if(pair && !choices.some(([id])=>id===pair[1]))choices.push([pair[1],pair[1].slice(0,10)]);
      $("compare").hidden=false;
      for(const name of ["from","to"]){
        $(name).replaceChildren(...choices.map(([id,label])=>new Option(label,id)));
      }
      $("from").value=pair?.[0] || choices.find(([cid])=>cid!==id)?.[0] || id;
      $("to").value=pair?.[1] || id;
      await compare();
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  function resetDiff(){
    $("diffDetails").hidden=$("panel").hidden=true;
    $("diffDetails").replaceChildren();
    $("rows").replaceChildren();
    $("head").replaceChildren();
    return ++sequence;
  }
  async function compare(){
    const ticket=resetDiff();
    const from=$("from").value,to=$("to").value;
    if(!from||!to||from===to)return notice(tr=>tr("两个版本相同。请先提交修改，或选择其他版本。"));
    notice(tr=>tr("比较快照…"));
    try{
      const {summary,files,structure,structureOnly}=await request("diff?"+new URLSearchParams({scope:"summary",from,to}));
      if(ticket!==sequence)return;
      const changed=summary.filter(t=>t.source?.total);
      const unknown=summary.filter(t=>t.unavailable);
      const bar=$("diffDetails"),pick=el("select","");
      ui.set(pick,tr=>tr("变更内容"),"aria-label");
      if(structure?.length)pick.add(ui.option(tr=>tr("表结构")+" · "+structure.length+tr(" 项变化"),"structure"));
      for(const item of changed){
        const c=item.source;
        pick.add(ui.option(tr=>item.name+" · "+c.total+tr(" 行变化"),item.table));
      }
      if(files?.length)pick.add(ui.option(tr=>tr("文件库")+" · "+files.length+tr(" 个文件"),"files"));
      const warning=tr=>[unknown.length?unknown.length+" "+tr("张表未能比较")+" ("+unknown.map(t=>t.name).join(", ")+")":"",
        files===null?tr("文件未能比较，请检查文件服务或清单大小。"):""].filter(Boolean).join(" · ");
      if(!pick.options.length){
        return notice(tr=>[structureOnly?"":tr("未发现行或文件变化。"),tr(structure?"表结构无变化。":"没有对应的结构快照。仅能比较 Studio 已记录的结构变更。"),warning(tr)].filter(Boolean).join(" · "),!!unknown.length||files===null);
      }
      if(!structure?.length&&changed.some(t=>t.table===selected?.sqlName))pick.value=selected.sqlName;
      bar.hidden=false;
      const counts=el("small",""),pager=el("div","");
      pager.className="row";
      bar.replaceChildren(pick,counts,pager);
      if(unknown.length||files===null)bar.append(el("small",warning));
      async function show(page=0){
        const seq=++sequence;
        const item=changed.find(t=>t.table===pick.value);
        $("panel").hidden=true;
        $("rows").replaceChildren();pager.replaceChildren();
        const schema=pick.value==="structure";
        const list=schema?structure:files;
        const c=item?.source;
        ui.set(counts,c?tr=>tr("新增")+" "+c.INSERT+" · "+tr("修改")+" "+c.UPDATE+" · "+tr("删除")+" "+c.DELETE:"");
        notice(tr=>tr("正在读取差异…"));
        try{
          const {changes,keyOnly,more}=item?
            await request("diff?"+new URLSearchParams({scope:"rows",from,to,table:item.table,page})):
            {changes:list.slice(page*40,page*40+40),more:list.length>page*40+40};
          if(seq!==sequence)return;
          if(page)pager.append(button(tr=>tr("上一页"),()=>show(page-1)));
          if(page||more)pager.append(el("small",String(page+1)));
          if(more)pager.append(button(tr=>tr("下一页"),()=>show(page+1)));
          if(!changes.length)return notice(tr=>tr("该表无法比较，请检查结构或版本"),true);
          if(schema){
            render(["操作","类型","对象","之前","之后"],changes.map(c=>({
              "操作":c.action,"类型":c.kind,"对象":c.path,"之前":c.before,"之后":c.after
            })));
          }else if(!item){
            const desc=file=>file?file.size+" B · "+file.etag:"—";
            render(["操作","文件路径","之前","之后"],changes.map(f=>({
              "操作":f.action,"文件路径":f.key,"之前":desc(f.before),"之后":desc(f.after)
            })));
          }else if(keyOnly){
            render(["操作","行键"],changes.map(c=>({"操作":c.action,"行键":c.key})));
          }else{
            render(["操作","主键","字段","之前","之后"],changes.flatMap(c=>c.fields.map(k=>({
              "操作":c.action,"主键":JSON.parse(c.key).join(", "),"字段":k,"之前":display(c.before?.[k]),"之后":display(c.after?.[k])
            }))));
          }
          if(!keyOnly)for(const line of $("rows").children){
            line.cells[line.cells.length-2].className="old wrap";
            line.cells[line.cells.length-1].className="new wrap";
          }
          notice(tr=>schema?tr("全库表结构")+" · "+structure.length+tr(" 项变化"):keyOnly?tr("大表或无主键表仅列出行键和操作"):item?item.name+" · "+c.total+tr(" 行变化"):tr("文件库")+" · "+files.length+tr(" 个文件"));
        }catch(e){if(seq===sequence)notice(e.message,true)}
      }
      pick.onchange=()=>show();
      await show();
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  $("from").onchange=$("to").onchange=()=>{resetDiff();notice(tr=>tr("版本已更改，请点击对比。"))};
  $("compareGo").onclick=compare;
  const el=(tag,text)=>{const n=document.createElement(tag);ui.set(n,text);return n};
  const notice=(text,error=false)=>{ ui.set($("notice"),text); $("notice").className=error?"error":"" };
  async function request(path,sql,requestBranch=branch) {
    const headers=session?{"X-Playground-Session":session}:{};
    if(snapshot && /^(rows|search|nodes)[?]/.test(path))path+="&snapshot="+snapshot;
    const target=document.documentElement.dataset.database;
    const url=entry+"/api/"+path+(path.includes("?")?"&":"?")+(target?new URLSearchParams({db:target,owner,oid})+"&":"")+"branch="+encodeURIComponent(requestBranch);
    const response=await fetch(url,sql===undefined?{headers}:{
      method:"POST",headers:{...headers,"Content-Type":"application/json","X-Studio":"query"},body:JSON.stringify(typeof sql==="string"?{sql}:sql)
    });
    const result=await response.json();
    if(response.status===401)location.reload();
    if(!response.ok) throw Object.assign(Error(translateLabel(result.error) || ui.t("请求失败")),{status:response.status});
    return result;
  }
  const filters=new Map();
  let pageData=null,importRows=[],indexToDrop=null;
  const filterKey=()=>JSON.stringify([branch,selected.sqlName,signature(selected)]);
  const currentFilter=()=>filters.get(filterKey())||{mode:"AND",rules:[]};
  const labels={"=":"等于","<>":"不等于",">":"大于",">=":"大于等于","<":"小于","<=":"小于等于",contains:"包含",prefix:"开头是",null:"为 NULL",present:"非 NULL"};
  const targetText=()=>labelFor(branch)+" · "+selected.schema+"."+selected.name;
  for(const b of document.querySelectorAll("[data-close]"))b.onclick=()=>$(b.dataset.close).close();
  function addRule(rule={}){
    const line=el("div","");line.className="row";
    const field=el("select",""),op=el("select",""),input=el("input","");
    ui.set(field,tr=>tr("筛选字段"),"aria-label");ui.set(op,tr=>tr("比较方式"),"aria-label");
    ui.set(input,tr=>tr("比较值"),"aria-label");
    options(field,selected.columns.map(c=>c.name),rule.column);
    input.value=rule.value??"";ui.set(input,tr=>tr("比较值"),"placeholder");input.maxLength=1000;
    op.onchange=()=>input.disabled=["null","present"].includes(op.value);
    field.onchange=()=>{
      const type=selected.columns.find(c=>c.name===field.value).type;
      const ops=type==="blob"?["null","present"]:Object.keys(labels).filter(k=>!["contains","prefix"].includes(k)||["char","varchar","text"].includes(type));
      const prev=op.value||rule.op;
      op.replaceChildren(...ops.map(k=>ui.option(tr=>tr(labels[k]),k)));
      if(ops.includes(prev))op.value=prev;
      op.onchange();
    };
    field.onchange();
    const remove=button("×",()=>{line.remove();$("moreRule").disabled=false});
    remove.type="button";ui.set(remove,tr=>tr("移除条件"),"title");
    line.read=()=>({column:field.value,op:op.value,value:input.value});
    line.append(field,op,input,remove);$("rules").append(line);
    $("moreRule").disabled=$("rules").children.length>=10;
  }
  $("filterBtn").onclick=()=>{
    const filter=currentFilter();
    $("joinMode").value=filter.mode;$("rules").replaceChildren();
    (filter.rules.length?filter.rules:[{}]).forEach(addRule);
    $("filterBox").showModal();
  };
  $("moreRule").onclick=()=>addRule();
  $("filterForm").onsubmit=e=>{
    e.preventDefault();
    filters.set(filterKey(),{mode:$("joinMode").value,rules:[...$("rules").children].map(r=>r.read())});
    $("filterBox").close();offset=0;view("data");
  };
  $("clearFilters").onclick=$("resetRule").onclick=()=>{
    filters.delete(filterKey());$("filterBox").close();offset=0;view("data");
  };
  function readPage(start,count){
    const params=new URLSearchParams({schema:selected.schema,table:selected.name,size:count,offset:start,sort,dir});
    const filter=currentFilter();
    return request("rows?"+params,filter.rules.length?{filter}:undefined);
  }
  function tableTools(){
    const {rules,mode}=currentFilter();
    $("tableTools").hidden=false;
    $("filterBtn").classList.toggle("active",rules.length>0);
    ui.set($("filterBtn"),tr=>rules.length?tr("筛选 · ")+rules.length:tr("高级筛选"));
    $("clearFilters").hidden=!rules.length;
    const summary=tr=>rules.map(r=>r.column+" "+tr(labels[r.op])+
      (["null","present"].includes(r.op)?"":" "+r.value)).join(" "+mode+" ");
    ui.set($("summary"),summary);ui.set($("summary"),summary,"title");
    $("importBtn").disabled=!selected.keys.length || !pageData;
    $("fulltext").disabled=!selected.columns.some(isText);
    $("exportBtn").disabled=!pageData;
  }

  function indexSpec(){
    return {schema:selected.schema,name:selected.name,index:indexToDrop||$("indexName").value.trim(),
      action:indexToDrop?"dropIndex":"createIndex",fields:[...$("keyList").querySelectorAll("select")].map(f=>f.value)};
  }
  function indexPreview(){
    $("indexAck").checked=false;$("indexApply").disabled=true;$("indexError").textContent="";
    try{$("indexSQL").textContent=ddl(indexSpec())}
    catch(e){$("indexSQL").textContent=e.message}
  }
  function addKey(){
    const line=el("div","");line.className="row";
    const list=el("select",""),used=indexSpec().fields;
    ui.set(list,tr=>tr("索引字段"),"aria-label");
    const names=selected.columns.filter(c=>c.type!=="blob").map(c=>c.name);
    options(list,names,names.find(k=>!used.includes(k)));
    const remove=button("×",()=>{line.remove();$("moreKey").disabled=false;indexPreview()});
    remove.type="button";ui.set(remove,tr=>tr("移除字段"),"title");
    line.append(list,remove);$("keyList").append(line);
    $("moreKey").disabled=used.length+1>=names.length;indexPreview();
  }
  function indexDialog(name=null){
    indexToDrop=name;
    ui.set($("indexTitle"),tr=>(name?tr("删除索引"):tr("新建索引"))+" · "+selected.name);
    $("indexLabel").hidden=$("indexFields").hidden=!!name;
    $("indexConfirm").hidden=!name;$("indexConfirm").value="";
    ui.set($("indexConfirm"),tr=>tr("输入 ")+name+tr(" 确认删除"),"placeholder");
    $("indexName").value="idx_"+selected.name+"_"+selected.columns[0].name;
    $("keyList").replaceChildren();
    if(!name)addKey();
    indexPreview();$("indexBox").showModal();
  }
  $("addIndex").onclick=()=>indexDialog();
  $("moreKey").onclick=addKey;
  $("indexForm").oninput=e=>{
    if(e.target===$("indexAck"))$("indexApply").disabled=!$("indexAck").checked;
    else indexPreview();
  };
  $("indexForm").onsubmit=async e=>{
    e.preventDefault();
    if(busy||!$("indexAck").checked)return;
    const box=$("indexBox");
    try{
      if(draft.changes.length)throw Error(ui.t("请先处理当前分支的暂存变更"));
      const spec=indexSpec();
      busy=true;box.inert=true;
      await request("schema",{spec,branch,head,preview:ddl(spec),databaseWide:true,confirm:$("indexConfirm").value});
      box.close();await load();
    }catch(err){$("indexError").textContent=err.message}
    finally{busy=false;box.inert=false}
  };
  $("indexBox").oncancel=e=>{if(busy)e.preventDefault()};
  function showIndexes(){
    $("indexBar").hidden=false;
    render(["索引名称","类型","字段顺序",""],selected.indexes.map(i=>({
      "索引名称":i.name,"类型":i.primary?"主键":i.unique?"唯一":"普通","字段顺序":i.columns.join(" → "),"":""
    })));
    if(guest)return;
    selected.indexes.forEach((idx,i)=>{
      const td=$("rows").children[i].lastChild;
      if(idx.primary||idx.unique)td.append(el("small",tr=>tr("受保护")));
      else{const drop=button(tr=>tr("删除"),()=>indexDialog(idx.name));drop.className="danger";td.append(drop)}
    });
    if(!selected.indexes.length)notice(tr=>tr("暂无索引"));
  }

  function importSlice(){
    const start=Number($("firstRow").value)-1;
    if(!Number.isInteger(start)||start<0||start>=importRows.length)return [];
    return importRows.slice(start,start+50-draft.changes.length);
  }
  function previewImport(){
    const rows=importSlice(),panel=$("importPreview");
    panel.replaceChildren();panel.hidden=!rows.length;
    $("importApply").disabled=!rows.length;
    ui.set($("sliceInfo"),tr=>tr("共 ")+importRows.length+tr(" 行 · 本次加入 ")+rows.length+tr(" 行"));
    if(!rows.length)return;
    const keys=selected.columns.map(c=>c.name);
    const table=el("table",""),tr=table.createTHead().insertRow();
    for(const k of keys)tr.append(el("th",k));
    const body=table.createTBody();
    for(const row of rows){
      const line=body.insertRow();
      for(const k of keys)line.append(el("td",tr=>Object.hasOwn(row,k)?display(row[k]):tr("默认值")));
    }
    panel.append(table);
  }
  $("importBtn").onclick=()=>{
    ui.set($("importTarget"),tr=>targetText()+tr(" · 可暂存 ")+(50-draft.changes.length)+tr(" 行"));
    $("importFile").value="";$("importError").textContent="";
    $("slice").hidden=true;importRows=[];previewImport();$("importBox").showModal();
  };
  $("importFile").onchange=async e=>{
    const file=e.target.files[0];
    $("importError").textContent="";importRows=[];$("slice").hidden=true;previewImport();
    if(!file)return;
    try{
      if(file.size>2097152 || !/\.(csv|json)$/i.test(file.name))throw Error(ui.t("请选择 2 MiB 以内的 CSV 或 JSON"));
      if(draft.changes.length>=50)throw Error(ui.t("暂存区已满，请先提交或移除变更"));
      const text=new TextDecoder("utf-8",{fatal:true}).decode(await file.arrayBuffer());
      if(file!==$("importFile").files[0])return;
      importRows=transfer.parse(text,file.name.split(".").pop().toLowerCase(),selected);
      $("firstRow").value="1";$("firstRow").max=importRows.length;$("slice").hidden=false;
      previewImport();
    }catch(err){$("importError").textContent=err.message}
  };
  $("firstRow").oninput=previewImport;
  $("importForm").onsubmit=e=>{
    e.preventDefault();
    try{
      const changes=importSlice().map(values=>({action:"insert",table:selected.sqlName,signature:signature(selected),
        key:rowKey(selected,values),before:{},values}));
      if(!changes.length)return;
      stageChanges(changes);$("importBox").close();view("data");basket();
    }catch(err){$("importError").textContent=err.message}
  };
  let exportJob=0;
  $("exportBox").onclose=()=>{exportJob++;$("download").disabled=false};
  $("exportBtn").onclick=()=>{
    ui.set($("exportTarget"),tr=>targetText()+" · "+(snapshot||head).slice(0,10)+(selected.columns.some(c=>c.type==="blob")?tr(" · BLOB 仅导出大小和摘要，原件请从单元格下载"):""));
    $("progress").textContent="";
    $("scope").replaceChildren(ui.option(tr=>tr("全部匹配 · ")+pageData.total+tr(" 行"),"all"),
      ui.option(tr=>tr("当前页 · ")+pageData.rows.length+tr(" 行"),"page"));
    if(selectedRows.length)$("scope").add(ui.option(tr=>tr("已勾选 · ")+selectedRows.length+tr(" 行"),"picked"));
    $("exportBox").showModal();
  };
  $("exportForm").onsubmit=async e=>{
    e.preventDefault();
    if($("download").disabled)return;
    const scope=$("scope").value,format=$("format").value,ticket=sequence,job=++exportJob;
    const {columns,total}=pageData;
    const rows=scope==="picked"?selectedRows:scope==="page"?pageData.rows:[];
    $("download").disabled=true;
    try{
      if(scope==="all"){
        for(let pos=0;pos<total;pos+=50){
          ui.set($("progress"),tr=>tr("读取 ")+pos+" / "+total+tr(" 行…"));
          const part=await readPage(pos,50);
          if(!$("exportBox").open || ticket!==sequence || job!==exportJob)return;
          if((!snapshot&&part.head!==head) || part.total!==total || part.rows.length!==Math.min(50,total-pos) ||
            JSON.stringify(columns)!==JSON.stringify(part.columns))throw Error(ui.t("数据已变化，请刷新后重新导出"));
          rows.push(...part.rows);
        }
      }
      const output=rows.map(row=>Object.fromEntries(columns.map(k=>[k,typeof row[k]==="object"&&row[k]!==null?blobs.label(row[k]):row[k]])));
      const data=format==="csv"?transfer.csv(columns,output):JSON.stringify(output,null,2);
      const url=URL.createObjectURL(new Blob([data],{type:format==="csv"?"text/csv;charset=utf-8":"application/json"}));
      const anchor=el("a","");anchor.href=url;
      anchor.download=(selected.schema+"_"+selected.name+"_"+labelFor(branch)+(snapshot?"_"+snapshot.slice(0,10):"")).replace(/[/\\]/g,"_")+"."+format;
      document.body.append(anchor);anchor.click();anchor.remove();
      setTimeout(()=>URL.revokeObjectURL(url),30000);
      ui.set($("progress"),tr=>tr("已生成 ")+rows.length+tr(" 行 · ")+anchor.download);
    }catch(err){if(job===exportJob)$("progress").textContent=err.message}
    finally{if(job===exportJob)$("download").disabled=false}
  };

  function tree() {
    const list=$("tree");
    list.replaceChildren();
    const term=$("search").value.trim().toLowerCase();
    for(const t of tables){
      if($("nsFilter").value && t.schema!==$("nsFilter").value)continue;
      const label=(t.schema==="public"?"":t.schema+".")+t.name;
      if(!label.toLowerCase().includes(term)) continue;
      const button=el("button","");
      button.innerHTML=icon("grid");
      button.append(el("span",label));
      const pending=draft.changes.filter(c=>c.table===t.sqlName).length;
      if(pending){const badge=el("span",pending);badge.className="pending";button.append(badge)}
      const count=el("small",t.columns.length);
      ui.set(count,tr=>t.columns.length+tr(" 个字段"),"title");button.append(count);
      button.title=label;
      if(t===selected&&!["files","storage"].includes(tab))button.className="chosen";
      button.onclick=()=>{
        selected=t;offset=sort=0;dir="asc";
        side.classList.remove("open");tree();view(tab==="nodes"?"nodes":"data");
      };
      list.append(button);
      if(button.classList.contains("chosen")){
        const fields=el("div","");fields.className="columnTree";
        for(const column of t.columns){
          const field=el("div","");
          const key=t.keys.includes(column.name);
          field.title=column.name+" · "+column.type+(key?" · PK":"");
          field.append(el("b",key?"PK":"└"),el("span",column.name),el("small",column.type));
          if(key)field.className="key";
          fields.append(field);
        }
        list.append(fields);
      }
    }
    $("count").textContent=list.querySelectorAll("button").length;
    if(!list.childElementCount) list.append(el("small",tr=>tables.length?tr("没有匹配的表"):tr("当前数据库暂无表")));
  }
  let closeGrid;
  function showData(rows){
    const readOnly=!writable||!!snapshot||!selected.keys.length;
    ui.set($("gridHelp"),tr=>readOnly?tr("只读 · 拖选复制"):tr("双击编辑 · 拖选复制 / 粘贴 · 修改先暂存"));
    if(selected.keys.length&&selected.columns.some(c=>c.type==="blob"))
      ui.set($("gridHelp"),tr=>tr("点击 BLOB 查看原件和历史")+(readOnly?tr(" · 快照只读"):tr(" · 上传后可暂存")));
    const onBuilt=restoreGrid;
    restoreGrid=null;
    closeGrid=dataGrid({onBuilt,ui,$,el,button,blobs,table:selected,rows,offset,sort,dir,readOnly,notice,edit,markdown,picks,pickAll,
      checked:()=>selectedRows,
      order:i=>{dir=sort===i&&dir==="asc"?"desc":"asc";sort=i;offset=0;view("data")},
      changes:row=>!readOnly && draft.head===head && draft.changes.find(c=>identity(c)===identity({table:selected.sqlName,key:rowKey(selected,row)})),
      stage:edits=>stageChanges(edits.map(({before,values})=>({
        action:"update",table:selected.sqlName,signature:signature(selected),key:rowKey(selected,before),before,values
      })))
    });
  }
  function render(columns,rows,localized=true) {
    const tr=el("tr","");
    for(const name of columns)tr.append(el("th",localized?t=>t(name):name));
    $("head").replaceChildren(tr);
    $("rows").replaceChildren();
    for(const row of rows){
      const line=el("tr","");
      for(const name of columns){
        const value=name===""?"":display(row[name]);
        const label=localized&&(["操作","类型","允许为空"].includes(name)||(name==="主键"&&tab==="structure"));
        const td=el("td",label?tr=>tr(value):value);
        ui.set(td,label?tr=>tr(value):value,"title");
        line.append(td);
      }
      $("rows").append(line);
    }
    $("panel").hidden=false;$("panel").scrollTop=0;
  }
  function clear(){
    closeGrid?.();closeGrid=null;
    files.clear();storage?.close();
    $("nodeBox").hidden=true;
    $("rows").replaceChildren();
    pageData=null;$("tableTools").hidden=$("indexBar").hidden=true;
    selectedRows=[];$("structureBar").hidden=$("batchBar").hidden=true;
    $("diffDetails").hidden=true;$("diffDetails").replaceChildren();
    $("branchCompare").hidden=$("previewDiff").hidden=$("network").hidden=$("mergeTools").hidden=$("resolve").hidden=$("compare").hidden=$("insert").hidden=$("panel").hidden=footer.hidden=true;
    $("run").disabled=false;notice("");
    return ++sequence;
  }
  async function view(mode,pair) {
    if(mode!=="data")restoreGrid=null;
    if(snapshot&&!["nodes","files","storage"].includes(mode))mode="data";
    if(tab==="files"&&mode!=="files"&&history.state?.uploadBranch)history.replaceState(null,"");
    const redraw=["files","storage"].includes(tab)||["files","storage"].includes(mode);
    tab=mode;
    if(projectNav&&!main.hidden)paintProjectTab(tab==="files"?tab:tab==="structure"?"schema":"data",branch);
    const ticket=clear();
    document.body.classList.toggle("inStorage",mode==="storage");
    document.body.classList.toggle("inFiles",mode==="files");
    if(redraw)tree();
    $("title").textContent=selected?.name || "SQL Console";
    setHead(head);
    for(const id of modes){
      $(id).classList.toggle("on",id===mode);
      $(id).disabled=!selected && !["sql","history","diff"].includes(id);
    }
    $("editor").hidden=mode!=="sql";
    $("sqlStale").hidden=true;
    if(mode==="sql"){
      const next=selected?"SELECT *\nFROM "+selected.sqlName+"\nLIMIT 20;":"SELECT current_database() AS database_name;";
      const key=personalKey("draft:"+branch);
      const initial=readState(sessionStorage,key,next),switched=documentKey!==key;
      restoring=true;
      documentKey=key;
      if(!sqlEditor){
        sqlEditor=StudioEditors.mount({parent:$("query"),doc:initial,tables,selected,
          run:()=>$("run").click(),
          changed:()=>{saveSQL();$("sqlStale").hidden=$("panel").hidden||sqlEditor.value()===executedSQL},
          status:$("queryPosition"),error:msg=>notice(msg,true)});
      }else{
        sqlEditor.update(tables,selected);
        if(switched)sqlEditor.replace(initial);
        else if(sqlEditor.value()===sample)sqlEditor.replace(next);
      }
      restoring=false;
      sample=next;
      renderShelf();
    }
    if(mode==="storage"){
      ui.set($("title"),tr=>tr("存储管理"));
      $("schema").textContent=$("database").textContent;
      return storage.open();
    }
    if(mode==="files"){
      ui.set($("title"),tr=>tr("文件库"));return files.open();
    }
    if(mode==="sql")return;
    if(mode==="graph" || mode==="merge"){
      ui.set($("title"),tr=>mode==="graph"?tr("分支图谱"):tr("合并分支"));
      $("schema").textContent=$("database").textContent;
      return mode==="graph"?graph(ticket):showMerge(ticket);
    }
    if(mode==="history" || mode==="diff"){
      ui.set($("title"),tr=>tr(mode==="history"?"历史记录":"差异"));
      $("schema").textContent=$("database").textContent;
      return versions(mode,ticket,pair);
    }
    if(!selected)return notice(tr=>tr("当前数据库暂无表"));
    if(mode==="nodes")return openNodes(ticket);
    if(mode==="indexes")return showIndexes();
    if(mode==="structure"){
      $("structureBar").hidden=false;
      render(["字段","数据类型","主键","允许为空",""],selected.columns.map(c=>({"字段":c.name,"数据类型":c.type,"主键":selected.keys.includes(c.name)?"是":"—","允许为空":c.required?"否":"是","":""})));
      if(guest&&document.documentElement.dataset.independent!=="yes")return;
      selected.columns.forEach((c,i)=>{
        const cell=$("rows").children[i].lastChild;
        cell.append(button(tr=>tr("重命名"),()=>design("renameColumn",c.name)));
        if(!selected.keys.includes(c.name)){
          const del=button(tr=>tr("删除"),()=>design("dropColumn",c.name));del.className="danger";cell.append(del);
        }
      });
      return;
    }
    tableTools();notice(tr=>tr("读取数据…"));
    try{
      const start=performance.now();
      const data=await readPage(offset,size);
      const elapsed=Math.round(performance.now()-start);
      if(ticket!==sequence)return;
      if(offset && offset>=data.total){offset=0;return view("data")}
      notice(tr=>data.total?"":tr("暂无数据"));
      $("branch").disabled=$("create").disabled=false;
      setHead(data.head);pageData=data;tableTools();
      $("insert").hidden=!selected.keys.length;
      showData(data.rows);
      footer.hidden=false;
      ui.set($("metrics"),tr=>data.columns.length+tr(" 列 · ")+elapsed+" ms");
      ui.set($("range"),tr=>(data.total?offset+1:0)+" – "+(offset+data.rows.length)+tr(" / 共 ")+data.total+tr(" 行"));
      $("number").textContent=(offset/size+1)+" / "+Math.max(1,Math.ceil(data.total/size));
      $("prev").disabled=!offset;$("next").disabled=offset+size>=data.total;
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  async function load(){
    const ticket=clear();notice(tr=>tr("连接数据库…"));
    for(const id of ["branch","create","manage","newTable","basketBtn"])$(id).disabled=true;
    $("tree").replaceChildren();
    document.querySelector("main").inert=true;
    side.inert=true;
    try{
      let info;
      const mine=wantMine&&document.documentElement.dataset.fork;
      if(mine)branch=mine;
      try{info=await request("catalog")}
      catch(error){
        if(!mine||ticket!==sequence)throw error;
        // A new account may not have a fork yet. Only fall back if confirmed.
        branch="main";
        info=await request("catalog");
        if(info.branches.some(b=>b.BRANCH_NAME===mine)){branch=mine;throw error}
      }
      if(ticket!==sequence)return;
      $("branch").disabled=$("create").disabled=false;
      forkLabels=info.forkLabels||{};
      myFork=guest?info.branches.find(b=>b.BRANCH_NAME===document.documentElement.dataset.fork)?.BRANCH_NAME||"":"";
      allowPR=info.allowPR!==false;
      if(resumeState){
        const saved=resumeState;resumeState=null;
        if(info.branches.some(b=>b.BRANCH_NAME===saved.branch)){
          pendingView=saved;
          if(saved.branch!==branch){branch=saved.branch;return await load()}
        }
      }
      if(wantMine){
        wantMine=false;
        if(myFork&&branch!==myFork){branch=myFork;return await load()}
      }
      tables=info.tables;schemas=info.schemas;
      writable=info.writable===true;
      document.documentElement.toggleAttribute("data-readonly",!writable);
      $("create").hidden=guest&&(branch!=="main"||!myFork);
      if(guest)ui.set($("create"),t=>t("打开我的 Fork"));
      $("review").disabled=guest?branch==="main"&&!new URLSearchParams(location.search).has("pr"):branch!=="main";
      if(guest)ui.set($("review"),t=>t("提交合并申请"));
      for(const id of ["manage","newTable","basketBtn"])$(id).disabled=false;
      options($("nsFilter"),["",...schemas],focusTable?.schema??$("nsFilter").value);
      ui.set($("nsFilter").options[0],tr=>tr("全部 Schema"));
      restore(info.database);
      $("branch").replaceChildren(...info.branches.map(({BRANCH_NAME:name})=>{
        if(name==="main")return guest&&document.documentElement.dataset.independent!=="yes"?ui.option(t=>t("main · 只读"),name):new Option(name,name);
        return new Option(labelFor(name),name);
      }));
      $("branch").value=branch;setHead(info.head);
      $("database").textContent=info.database;
      if(info.databases){
        const picker=$("dbPicker"),create=$("createDb");
        picker.replaceChildren(...info.databases.map(d=>new Option(d.name,d.name)));
        picker.value=info.database;
        const mode=$("tabMode"),modeKey="polly:tabs:"+owner;
        mode.hidden=false;
        const paint=()=>{
          const open=localStorage.getItem(modeKey)!=="same";
          mode.textContent=open?"↗":"→";mode.setAttribute("aria-pressed",String(open));
          ui.set(mode,t=>t(open?"在新标签页打开":"在当前标签页打开"),"title");
        };
        paint();
        mode.onclick=()=>{localStorage.setItem(modeKey,localStorage.getItem(modeKey)==="same"?"new":"same");paint()};
        picker.onchange=()=>{
          const target=picker.value;
          picker.value=info.database;
          const url=(guest?"/?view=data&":"/admin?")+"restore=1&db="+encodeURIComponent(target);
          rememberWorkspace();
          if(localStorage.getItem(modeKey)==="same"&&!busy&&!center.busy())location.assign(url);
          else{
            if(center.busy())notice(ui.t("有传输正在运行，已在新标签页打开"));
            window.open(url,"_blank","noopener");
          }
        };
        create.hidden=guest||info.account.role!=="sysadmin";
        create.onclick=async()=>{
          const name=prompt(ui.t("输入新数据库名称"))?.trim();
          if(!name)return;
          create.disabled=true;
          try{
            await request("databases",{name});
            picker.add(new Option(name,name));
            notice(name+" ✓");
          }catch(error){notice(error.message,true)}
          finally{create.disabled=false}
        };
        if($("storage"))$("storage").hidden=guest||info.account.role!=="sysadmin";
      }else{
        $("database").hidden=false;
        $("dbPicker").hidden=true;
      }
      $("transferBtn").disabled=false;center.render();
      renderAccount(info.account);
      const current=tables.find(t=>t.schema===focusTable?.schema && t.name===focusTable?.name)||
        tables.find(t=>t.sqlName===selected?.sqlName);
      if(focusTable && !focusTable.name)$("nsFilter").value="";
      focusTable=null;
      if(!current){offset=sort=0;dir="asc"}
      selected=current || tables.find(t=>t.name===(guest?"docs":"products")) || tables[0];
      let positions;
      if(pendingView){
        const s=pendingView;pendingView=null;
        positions=s.positions;
        if(s.namespace&&schemas.includes(s.namespace))$("nsFilter").value=s.namespace;
        if(typeof s.search==="string")$("search").value=s.search;
        const table=tables.find(t=>t.sqlName===s.table);
        if(table){
          selected=table;
          offset=Number.isSafeInteger(s.offset)&&s.offset>=0?s.offset:0;
          size=[10,25,50].includes(s.size)?s.size:10;$("size").value=String(size);
          sort=s.sort;dir=s.dir==="desc"?"desc":"asc";
          if(s.filter&&s.signature===signature(table))filters.set(filterKey(),s.filter);
        }
        if([...modes,"files",...(guest?[]:["storage"])].includes(s.tab))tab=s.tab;
      }
      if(!selected?.columns[sort])sort=0;
      tree();
      restoreGrid=positions?()=>restoreScroll(positions):null;
      const render=view(selected||["files","storage","sql","history","diff"].includes(tab)?tab:"sql");
      if(positions){
        await render;
        restoreScroll(positions);
      }
    }catch(e){
      if(ticket!==sequence)return;
      $("branch").disabled=false;
      ui.set($("connection"),tr=>tr("连接失败"));notice(e.message,true);
    }finally{
      document.querySelector("main").inert=false;side.inert=false;
    }
  }
  $("run").onclick=async()=>{
    const ticket=clear(),query=sqlEditor.value();$("run").disabled=true;$("sqlStale").hidden=true;notice(tr=>tr("执行中…"));
    try{
      const result=await request("sql",query);
      if(ticket!==sequence)return;
      shelf.recent=[query,...shelf.recent.filter(q=>q!==query)].slice(0,30);updateShelf();
      executedSQL=query;$("sqlStale").hidden=sqlEditor.value()===executedSQL;
      render(result.columns,result.rows,false);
      notice(tr=>(result.truncated?tr("仅显示前 200 行"):result.rows.length+tr(" 行"))+" · "+result.ms+" ms");
    }catch(e){if(ticket===sequence)notice(e.message,true)}
    finally{if(ticket===sequence)$("run").disabled=false}
  };
  $("runKey").textContent=/Mac|iPhone|iPad/.test(navigator.platform)?"⌘ ↵":"Ctrl ↵";
  $("example").onclick=()=>{sqlEditor.replace(sample);view("sql")};
  $("formatSQL").onclick=()=>sqlEditor.format();
  $("completeSQL").onclick=()=>sqlEditor.complete();
  $("prev").onclick=()=>{offset-=size;view("data")};
  $("next").onclick=()=>{offset+=size;view("data")};
  $("size").onchange=()=>{size=Number($("size").value);offset=0;view("data")};
  $("menu").onclick=()=>side.classList.toggle("open");
  $("search").oninput=tree;$("refresh").onclick=load;
  for(const id of modes)$(id).onclick=()=>view(id);
  const guest=document.documentElement.dataset.guest==="yes";
  let session="",snapshot="";
  const center=transferCenter({ui,$,el,button,request,uploads:()=>files,scope:()=>({session,branch,branchLabel:labelFor(branch),snapshot}),resumeBlob:async job=>{
    const [schema,name,pk,column]=job.target;
    const table=tables.find(t=>t.schema===schema&&t.name===name);
    if(!table||snapshot)throw Error(ui.t("请回到原表的最新版本"));
    let row={};
    if(pk){
      const rules=table.keys.map(column=>({column,op:"=",value:pk[column]}));
      const result=await request("rows?"+new URLSearchParams({schema,table:name}),{filter:{rules}});
      if(result.head!==head||result.rows.length!==1)throw Error(ui.t("原始行已变化，请刷新后重试"));
      row=result.rows[0];
    }
    selected=table;sort=offset=0;tree();await view("data");
    edit(pk?"update":"insert",row);
    Array.from($("dialog").querySelectorAll("[data-blob-column]")).find(b=>b.dataset.blobColumn===column)?.click();
  }});
  const projectNav=document.querySelector(".projectNav"),overviewHost=$("projectOverview");
  const projectToolbar=document.querySelector(".workspaceToolbar"),discussionHost=$("projectDiscussions");
  const projectViewer=document.querySelector(".projectViewer")?.textContent.slice(1)||"";
  function paintProjectTab(current,ref){
    for(const anchor of projectNav.querySelectorAll("a")){
      const url=new URL(anchor.href);
      if(ref==="main")url.searchParams.delete("ref");
      else url.searchParams.set("ref",ref);
      anchor.href=url.href;
      if(anchor.dataset.projectTab===current)anchor.setAttribute("aria-current","page");
      else anchor.removeAttribute("aria-current");
    }
    restoreDiscussionLinks?.(projectNav,projectViewer);
  }
  document.querySelector(".projectChrome")?.addEventListener("click",event=>{
    if(event.defaultPrevented||event.button||event.metaKey||event.ctrlKey||event.shiftKey||event.altKey)return;
    const anchor=event.target.closest("a[href]");
    if(!anchor||!center.busy())return;
    event.preventDefault();
    notice(ui.t("有传输正在运行，已在新标签页打开"));
    window.open(anchor.href,"_blank","noopener");
  });
  const blobs=blobBrowser({ui,center,uploads:()=>files,$,el,button,request,guest,rowKey,context:()=>({table:selected,id:snapshot||head})});
  let guide=null,resetting=false;
  function forget(){
    center.reset();
    sessionStorage.removeItem("studio-blob-uploads:"+JSON.stringify(["playground","main",session]));
    sessionStorage.removeItem("studio-uploads:"+JSON.stringify(["playground","main",session]));
    sessionStorage.removeItem("pollydb-stage:"+JSON.stringify(["playground","main",session]));
    sessionStorage.removeItem("studio-guide");
    sessionStorage.removeItem("studio-visitor");
  }
  function expire(){
    if(resetting)return;
    resetting=true;
    fetch("/api/expire",{method:"POST",keepalive:true,headers:{"X-Studio":"query","X-Playground-Session":session,"Content-Type":"application/json"},body:"{}"}).catch(()=>{});
    forget();location.replace("/?expired");
  }
  function tick(){
    const left=Number(session.split("_")[1])-Date.now();
    if(left<=0)return expire();
    const mins=Math.ceil(left/60000);
    ui.set($("clock"),tr=>left<=60000?Math.ceil(left/1000)+tr(" 秒后重置"):mins+tr(" 分钟后重置"));
    $("clock").style.color=mins<=5?"#ac412b":"";
  }
  const files=fileBrowser({ui,center,$,el,button,request,notice,markdown:renderMarkdown,editDocument,setHead,
    context:()=>({head,branch,snapshot,session,writable,pending:draft.changes.length,travelFiles:id=>travel(id,"files")}),
    refresh:()=>view("files")});
  const storage=storageView?.({$,el,request});
  if(!guest){
    $("storage").hidden=false;
    $("storage").onclick=()=>{side.classList.remove("open");view("storage")};
  }
  $("files").onclick=()=>{side.classList.remove("open");view("files")};
  const selectors=[
    ["heading_text","全部标题"],...Array.from({length:6},(_,i)=>["heading_text:"+(i+1),"H"+(i+1)+" 标题"]),
    ["link_host","链接域名"],["image_host","图片域名"],["code_block_lang","代码语言"],
    ["headings","标题数"],["links","链接数"],["images","图片数"],["code_blocks","代码块数"],["code_spans","行内代码数"]
  ];
  let nodeJob=0;
  function nodeSpec(){
    return {column:$("nodeColumn").value,kind:$("nodeKind").value,path:$("nodePath").value.trim(),
      term:$("nodeTerm").value,compare:$("nodeCompare").value};
  }
  function planPreview(){
    const spec=nodeSpec();
    for(const b of $("nodeBranches").querySelectorAll("button"))b.classList.toggle("chosen",b.dataset.path===spec.path);
    const plan=nodePlan(selected,spec,snapshot);
    $("nodeSQL").textContent=(spec.compare?nodePlan(selected,spec,spec.compare).sql+";\n\n":"")+plan.sql+";"+
      (spec.term?"\n$1 = "+JSON.stringify(spec.term):"");
    ui.set($("nodeTerm"),tr=>plan.sql.includes("MARKDOWN_METRIC(")?tr("计数等于…"):tr("结果包含…"),"placeholder");
    return spec;
  }
  function invalidateNodes(){
    nodeJob++;$("panel").hidden=true;notice("");
    try{planPreview()}catch(e){$("nodeSQL").textContent=e.message}
  }
  function jsonPaths(rows){
    const paths=new Set([""]);
    function walk(node,prefix,depth){
      if(!node||typeof node!=="object"||depth>8||paths.size>=80)return;
      for(const key of Object.keys(node)){
        if(paths.size>=80)break;
        if(!/^[a-zA-Z0-9_\u4e00-\u9fff-]+$/.test(key))continue;
        const path=prefix?prefix+"."+key:key;
        paths.add(path);walk(node[key],path,depth+1);
      }
    }
    for(const row of rows.slice(0,5))if(row.value!=null)walk(JSON.parse(row.value),"",0);
    return [...paths].map(p=>[p,p||"全部 JSON"]);
  }
  function nodeChoices(items){
    const root=$("nodeBranches"),groups=new Map();
    root.replaceChildren();
    for(const [path,text] of items){
      const md=$("nodeKind").value==="markdown";
      const parts=md?[path.startsWith("heading_text")?"标题":path.includes("_host")||path.endsWith("_lang")?"链接与代码":"统计",text]:text.split(".");
      let parent=root;
      for(let i=0;i<parts.length-1;i++){
        const key=parts.slice(0,i+1).join(".");
        if(!groups.has(key)){
          const group=el("details","");group.open=true;group.append(el("summary",md?tr=>tr(parts[i]):parts[i]));
          parent.append(group);groups.set(key,group);
        }
        parent=groups.get(key);
      }
      const pick=button(md||!path?tr=>tr(parts.at(-1)):parts.at(-1),()=>{
        $("nodeList").value=path;$("nodeList").onchange();
      });
      pick.type="button";pick.dataset.path=path;pick.title=path;parent.append(pick);
    }
    $("nodeList").replaceChildren(...items.map(([path,text])=>ui.option($("nodeKind").value==="markdown"||!path?tr=>tr(text):text,path)));
    $("nodeList").value=$("nodePath").value;
    for(const b of root.querySelectorAll("button"))b.classList.toggle("chosen",b.dataset.path===$("nodePath").value);
  }
  function nodeKindChange(){
    const md=$("nodeKind").value==="markdown";
    $("nodePath").hidden=md;$("nodePath").value=md?"heading_text:2":"";
    $("nodeTerm").disabled=false;$("nodeTerm").value="";$("nodeCompare").value="";
    nodeChoices(md?selectors:[["","全部 JSON"]]);
    runNodes();
  }
  function nodeColumnChange(){
    $("nodeKind").value=/^(payload|json|metadata|attributes|config|details)$/i.test($("nodeColumn").value)?"json":"markdown";
    nodeKindChange();
  }
  async function openNodes(ticket){
    const names=selected.columns.filter(isText).map(c=>c.name);
    if(!names.length)return notice(tr=>tr("当前表没有可查询的文本字段。请选择包含 Markdown 或 JSON 的表。"));
    $("nodeBox").hidden=false;
    options($("nodeColumn"),names,names.find(n=>/^(body|payload|markdown|json|metadata|content)$/i.test(n)));
    $("nodeCompare").replaceChildren(ui.option(tr=>tr("不对比"),""));
    $("nodeCompare").disabled=true;
    nodeColumnChange();
    try{
      const {commits}=await request("history");
      if(ticket!==sequence||tab!=="nodes")return;
      for(const c of commits)if(c.COMMIT_CID!==(snapshot||head)){
        $("nodeCompare").add(new Option(c.COMMIT_CID.slice(0,8)+" · "+c.MESSAGE,c.COMMIT_CID));
      }
      $("nodeCompare").disabled=!selected.keys.length||$("nodeCompare").options.length<2;
    }catch(e){if(ticket===sequence)notice(e.message,true)}
  }
  async function runNodes(){
    const ticket=sequence,job=++nodeJob;
    $("panel").hidden=true;notice(tr=>tr("正在查询节点…"));
    try{
      const spec=planPreview();
      const result=await request("nodes?"+new URLSearchParams({table:selected.name,schema:selected.schema}),spec);
      if(ticket!==sequence||job!==nodeJob)return;
      if(!snapshot)setHead(result.head);
      const {rows}=result;
      if(spec.kind==="json"&&!spec.path&&!spec.compare&&!spec.term)nodeChoices(jsonPaths(rows));
      const label=spec.path||"JSON";
      const fmt=v=>{
        if(v===undefined)return "无此行";
        if(v===null)return "—";
        if(spec.kind==="json")return v;
        const values=JSON.parse(v);
        return Array.isArray(values)?values.join("\n")||"—":String(values);
      };
      const keyTitle=selected.keys.length?"主键 · "+selected.keys.join(", "):"序号";
      const cols=spec.compare?[keyTitle,"之前 · "+spec.compare.slice(0,8),"之后 · "+(snapshot||result.head).slice(0,8)]:[keyTitle,label];
      const summary=tr=>spec.compare?rows.length+tr(" 行差异"):(result.truncated?tr("前 "):"")+rows.length+tr(" 行");
      notice(tr=>summary(tr)+" · "+label+(spec.kind==="json"?tr(" · 路径列表取自前 5 行，可手动输入"):tr(" · 按文档提取，文本值去重")));
      render(cols,rows.map((r,i)=>Object.fromEntries(cols.map((c,j)=>[c,j===0?r.key.join(" / ")||String(i+1):
        fmt(spec.compare&&j===1?r.before:r.value)]))),false);
      const headers=$("head").querySelectorAll("th");
      ui.set(headers[0],tr=>selected.keys.length?tr("主键 · ")+selected.keys.join(", "):tr("序号"));
      if(spec.compare){
        ui.set(headers[1],tr=>tr("之前 · ")+spec.compare.slice(0,8));
        ui.set(headers[2],tr=>tr("之后 · ")+(snapshot||result.head).slice(0,8));
      }
      for(const tr of $("rows").children){
        tr.cells[1].className=spec.compare?"old wrap":"wrap";
        if(spec.compare)tr.cells[2].className="new wrap";
      }
    }catch(e){if(ticket===sequence&&job===nodeJob)notice(e.message,true)}
  }
  $("nodeKind").onchange=nodeKindChange;
  $("nodeColumn").onchange=nodeColumnChange;
  $("nodeList").onchange=()=>{$("nodePath").value=$("nodeList").value;runNodes()};
  $("nodeCompare").onchange=()=>{$("nodeTerm").value="";$("nodeTerm").disabled=!!$("nodeCompare").value;runNodes()};
  $("nodeTerm").oninput=invalidateNodes;
  $("nodePath").oninput=()=>{$("nodeList").value=$("nodePath").value;invalidateNodes()};
  $("nodeBox").onsubmit=e=>{e.preventDefault();runNodes()};

  let resumeState,pendingView,restoreGrid;
  const scrollBoxes=()=>[document.querySelector("main"),side,$("panel"),$("panel").querySelector(".tabulator-tableholder")];
  function restoreScroll(positions){
    if(!positions)return;
    for(const [i,box] of scrollBoxes().entries()){
      if(box&&positions[i]){box.scrollTop=positions[i][0];box.scrollLeft=positions[i][1]}
    }
  }
  function rememberWorkspace(){
    if(!owner||!head||snapshot)return;
    saveSQL();
    const state={branch,tab,table:selected?.sqlName,offset,size,sort,dir,
      namespace:$("nsFilter").value,search:$("search").value,
      positions:scrollBoxes().map(box=>box?[box.scrollTop,box.scrollLeft]:null),
      signature:selected?signature(selected):null,filter:selected?filters.get(filterKey()):null};
    writeState(localStorage,personalKey("view"),state);
    if(document.documentElement.dataset.projectView)
      history.replaceState({...history.state,workspaceView:{...state,url:location.pathname+location.search}},"");

  }
  addEventListener("pagehide",rememberWorkspace);
  async function start(){
    const params=new URLSearchParams(location.search);
    const saved=history.state?.workspaceView;
    if(owner&&saved?.url===location.pathname+location.search&&!params.has("pr")&&!location.hash)
      resumeState=saved;
    else if(owner&&params.has("restore")&&!params.has("pr")&&!params.has("fork")&&!location.hash)resumeState=readState(localStorage,personalKey("view"),null);
    wantMine=guest&&params.get("fork")==="mine"&&!history.state?.uploadBranch;
    const requestedBranch=params.get("branch")||params.get("ref");
    if(requestedBranch&&/^[a-zA-Z0-9_][a-zA-Z0-9_./-]{0,99}$/.test(requestedBranch))branch=requestedBranch;
    if(["history","graph","diff"].includes(params.get("view")))tab=params.get("view");
    if(params.has("files")||document.documentElement.dataset.projectView==="files")tab="files";
    if(params.get("view")==="structure"||document.documentElement.dataset.projectView==="schema")tab="structure";
    if(params.has("table")){
      const table=params.get("table");
      const separator=table.indexOf(".");
      focusTable={schema:separator<0?"public":table.slice(0,separator),name:table.slice(separator+1)};
    }
    if(params.has("sql"))tab="sql";
    if(params.has("blobs"))focusTable={schema:"public",name:"blob_assets"};
    if(history.state?.uploadBranch){
      tab="files";
      branch=history.state.uploadBranch;
    }
    await load();
    const pair=[params.get("from"),params.get("to")];
    if(params.get("view")==="diff"&&pair.every(id=>/^[a-f0-9]{64}$/.test(id)))await view("diff",pair);
    if(location.hash==="#review"){
      if(guest&&branch==="main"){
        const own=[...$("branch").options].find(b=>b.value!=="main");
        if(own){branch=own.value;await load()}
      }
      routeReview.route();
    }
  }
  const renderAccount=accountMenu($,ui,el,request);
  $("signout").onclick=async()=>{
    try{await request("logout",{});if(guest)location.replace("/");else location.reload()}
    catch(error){notice(error.message,true)}
  };

  const routeReview=reviewPage({$,ui,el,button,request,guest,load,notice,
    state:()=>({branch,head,labelFor,allowPR,staged:draft.changes.length>0,branches:[...$("branch").options].map(b=>b.value)})});
  const lessons=[
    ["编辑发布说明","已准备好示例修改。打开表单，核对正文和提交说明，再点击 Commit 提交。","打开编辑器"],
    ["查看提交记录","打开历史记录，找到刚才的提交。每次提交都有独立的版本号。","查看历史记录"],
    ["核对正文差异","对比刚才的提交和它的上一个版本，查看正文里多了哪一行。","查看差异"],
    ["回到提交之前","打开修改前的只读快照，在发布说明中点击「阅读」查看原文。","打开旧快照"],
    ["返回最新版本","快照不会覆盖最新数据。返回表格后，点击「阅读」就能看到新内容。","完成并返回"]
  ];
  function lesson(step){
    const [title,text,action]=lessons[step];
    guide.step=step;sessionStorage.setItem("studio-guide",JSON.stringify(guide));
    $("lesson").hidden=false;
    ui.set($("stepTitle"),t=>(step+1)+" / "+lessons.length+" · "+t(title));
    ui.set($("stepText"),t=>t(text));ui.set($("go"),t=>t(action));
  }
  function endGuide(){
    guide=null;sessionStorage.removeItem("studio-guide");$("lesson").hidden=true;
  }
  $("skip").onclick=endGuide;
  $("tour").onclick=()=>{guide=guide||{step:0};lesson(guide.step)};
  $("go").onclick=async()=>{
    const task=guide;
    $("go").disabled=$("skip").disabled=true;
    try{
      if(task.step===4){endGuide();travel("");return}
      const docs=tables.find(t=>t.name==="docs"&&t.schema==="public");
      if(!docs)throw Error(ui.t("示例表不可用，请重置体验"));
      selected=docs;offset=sort=0;dir="asc";filters.delete(filterKey());
      $("search").value="";$("nsFilter").value="";tree();
      snapshot="";document.body.classList.remove("past");
      if(task.step===0){
        if(draft.changes.length)throw Error(ui.t("请先处理暂存区的变更，再开始引导"));
        await view("data");
        if(guide!==task||selected!==docs)return;
        const row=pageData?.rows.find(r=>r.id==="2");
        if(!row)throw Error(ui.t("找不到发布说明，请重置体验后重试"));
        edit("update",row, null,true);
        const input=$("fields").querySelector('[name="body"]');
        input.value+="\n\n## 发布确认\n\n已通知运营团队。";
        input.dispatchEvent(new Event("input"));
        input.scrollTop=input.scrollHeight;
        ui.set($("heading"),tr=>tr("补充发布说明 · 核对后提交"));
        $("message").value="确认发布计划并通知运营团队";
        $("stage").hidden=true;
      }else if(task.step===1){
        await view("history");
        if(guide!==task||tab!=="history")return;
        const line=Array.from($("rows").children).find(r=>r.cells[0].title===task.after);
        if(!line)throw Error(ui.t("没有找到这次提交，请刷新后重试"));
        line.classList.add("marked");lesson(2);
      }else if(task.step===2){
        await view("diff",[task.before,task.after]);
        if(guide===task&&tab==="diff"&&$("rows").children.length)lesson(3);
      }else{
        await travel(task.before);
        if(guide===task&&snapshot===task.before&&pageData)lesson(4);
      }
    }catch(e){$("stepText").textContent=e.message}
    finally{$("go").disabled=$("skip").disabled=false}
  };
  function travel(id,destination="data"){
    snapshot=id;offset=sort=0;dir="asc";tab=destination;
    document.body.classList.toggle("past",!!id);
    ui.set($("version"),tr=>tr("只读快照 · ")+id.slice(0,10));
    return id?view(tab):load();
  }
  $("live").onclick=()=>travel("",tab==="files"?"files":"data");

  const isText=c=>["varchar","char","text"].includes(c.type);
  function editDocument(value,kind,apply,column="",filename=""){
    const modal=$("mdBox"),json=kind==="json",save=$("applyMD");
    $("docTitle").textContent=(json?"JSON":"Markdown")+" · "+(column||filename);
    save.hidden=false;save.disabled=false;ui.set(save,tr=>column?tr("应用到表单"):tr("提交文件"));
    const box=el("section","");box.className="writer";
    const bar=el("div",""),tools=el("div",""),modes=el("div",""),panes=el("div","");
    bar.className="writerBar";modes.className="writerModes";tools.className="writerTools";panes.className="writerPanes";
    const src=el("div",""),preview=el("article",""),count=el("small",""),error=el("div",""),plan=el("pre","");
    src.className="docSource";preview.className=json?"jsonTree":"prose";ui.set(preview,tr=>tr("实时预览"),"aria-label");
    error.className="docError";error.setAttribute("role","alert");plan.className="docPlan";
    bar.append(tools,count,modes);panes.append(src,preview);box.append(bar,panes,error,plan);
    $("mdPanes").replaceChildren(box);
    const narrow=matchMedia("(max-width: 760px)");
    let saving=false;
    const showPlan=column?path=>{
      try{
        if(path===null)throw Error(ui.t("该键名不支持点路径查询"));
        ui.set(plan,tr=>tr("查询已提交数据 · ")+(path||tr("根节点"))+"\n"+nodePlan(selected,{kind,column,path},snapshot).sql+";");
      }catch(e){plan.textContent=e.message}
    }:null;
    function update(){
      const text=doc.value();
      ui.set(count,tr=>text.length+tr(" 字符"));error.textContent=plan.textContent="";
      try{
        if(json){
          if(box.dataset.mode==="write")JSON.parse(text);
          else doc.tree(preview,showPlan);
        }else if(box.dataset.mode!=="write"){
          renderMarkdown(text,preview);
          if(showPlan)for(const h of preview.querySelectorAll("h1,h2,h3,h4,h5,h6")){
            ui.set(h,tr=>tr("查看此级标题的节点 SQL"),"title");h.tabIndex=0;
            h.onclick=()=>showPlan("heading_text:"+h.tagName[1]);
            h.onkeydown=e=>{if(e.key==="Enter")h.click()};
          }
        }
        save.disabled=saving;
      }catch(e){preview.replaceChildren();ui.set(error,tr=>tr("JSON 无效 · ")+e.message);save.disabled=true}
    }
    const doc=StudioEditors.documentView(src,value,kind,update);
    const localize=()=>{doc.localize();update()};
    window.addEventListener("studio-language-change",localize);
    function mode(value){
      box.dataset.mode=value;
      for(const b of modes.children)b.setAttribute("aria-pressed",String(b.dataset.mode===value));
      doc.view.requestMeasure();update();
    }
    for(const [value,text] of [["write","编辑"],["split","分栏"],["read",json?"树形":"预览"]]){
      const b=button(tr=>tr(text),()=>mode(value));b.dataset.mode=value;modes.append(b);
    }
    const resize=()=>mode(narrow.matches?"write":"split");
    narrow.addEventListener("change",resize);
    const close=modal.querySelector("[data-close]");
    modal.oncancel=e=>{if(saving)e.preventDefault()};
    modal.addEventListener("close",()=>{
      close.disabled=false;modal.oncancel=null;
      window.removeEventListener("studio-language-change",localize);
      narrow.removeEventListener("change",resize);doc.view.destroy();save.onclick=null;
    },{once:true});
    if(json){
      for(const compact of [false,true])tools.append(button(tr=>compact?tr("压缩"):tr("格式化"),()=>{
        try{doc.reformat(compact)}catch(e){error.textContent=e.message}
      }));
    }else{
      for(const [name,glyph,left,right] of [["二级标题","H2","## ",""],["粗体","B","**","**"],["斜体","I","*","*"],["列表","☷","- ",""],["引用","❞","> ",""],["行内代码","‹›","`","`"]]){
        const b=button(glyph,()=>doc.wrap(left,right,ui.t(name)));
        ui.set(b,tr=>tr(name),"title");ui.set(b,tr=>tr(name),"aria-label");tools.append(b);
      }
      src.addEventListener("keydown",e=>{
        if(e.isComposing||!(e.metaKey||e.ctrlKey)||e.altKey)return;
        const index=["b","i"].indexOf(e.key.toLowerCase());
        if(index>=0){e.preventDefault();tools.children[index+1].click()}
      },true);
      const scroll=doc.view.scrollDOM;
      scroll.onscroll=()=>{
        if(box.dataset.mode==="split")preview.scrollTop=scroll.scrollTop/Math.max(1,scroll.scrollHeight-scroll.clientHeight)*(preview.scrollHeight-preview.clientHeight);
      };
    }
    save.onclick=async()=>{
      if(saving||save.disabled)return;
      saving=true;close.disabled=save.disabled=true;
      try{await apply(doc.value());modal.close()}
      catch(e){error.textContent=e.message}
      finally{saving=false;close.disabled=save.disabled=false}
    };
    modal.showModal();resize();doc.view.focus();
  }
  function renderMarkdown(value,out){
    out.replaceChildren();
    let list=null,code=null;
    for(const line of value.split("\n")){
      if(line.startsWith("```")){
        list=null;
        if(code)code=null;else{code=el("pre","");out.append(code)}
        continue;
      }
      if(code){code.append(line+"\n");continue}
      const m=line.match(/^(#{1,6}|[-*]|\d+\.|>)\s+/);
      const prefix=m?.[1]||"",text=line.slice(m?.[0].length||0);
      const kind=/^\d/.test(prefix)?"ol":/^[-*]$/.test(prefix)?"ul":"";
      if(!kind)list=null;
      if(!line.trim())continue;
      if(kind && list?.localName!==kind){list=el(kind,"");out.append(list)}
      const node=el(kind?"li":prefix.startsWith("#")?"h"+prefix.length:prefix===">"?"blockquote":"p","");
      for(const s of text.split(/(\*\*[^*]+\*\*|`[^`]+`|\*[^*]+\*)/g)){
        if(/^\*\*[^*]+\*\*$/.test(s))node.append(el("strong",s.slice(2,-2)));
        else if(/^(`[^`]+`|\*[^*]+\*)$/.test(s))node.append(el(s[0]==="`"?"code":"em",s.slice(1,-1)));
        else node.append(s);
      }
      (list||out).append(node);
    }
  }
  function markdown(value){
    $("docTitle").textContent="Markdown";$("applyMD").hidden=true;
    const out=el("article","");out.className="prose";out.id="previewMD";
    renderMarkdown(value,out);$("mdPanes").replaceChildren(out);$("mdBox").showModal();
  }
  $("fulltext").onclick=()=>{
    $("hits").replaceChildren();$("terms").value="";$("scan").checked=false;
    const native=guest&&!snapshot&&selected.name==="docs"&&selected.schema==="public";
    $("scanChoice").hidden=!native;
    ui.set($("searchStatus"),tr=>selected.name+" · "+(native?tr("默认搜索正文索引"):tr("搜索全部文本字段"))+tr(" · 最多 50 条"));
    $("findBox").showModal();$("terms").focus();
  };
  let searchJob=0;
  $("findBox").onclose=()=>++searchJob;
  $("findForm").onsubmit=async e=>{
    e.preventDefault();
    const job=++searchJob,terms=$("terms").value.trim(),hits=$("hits");
    hits.replaceChildren();ui.set($("searchStatus"),tr=>tr("搜索中…"));
    try{
      const result=await request("search?"+new URLSearchParams({schema:selected.schema,table:selected.name}),{terms,scan:$("scan").checked});
      if(job!==searchJob)return;
      if(!snapshot&&result.head!==head)throw Error(ui.t("版本已更新，请刷新后再搜索"));
      ui.set($("searchStatus"),tr=>translateLabel(result.engine)+tr(" · 返回 ")+result.rows.length+tr(" 条"));
      result.rows.forEach((r,i)=>{
        const item=el("article",""),top=el("div","");top.className="row";
        top.append(el("strong",r.title||r.name||JSON.stringify(rowKey(selected,r))));
        if(result.scores)top.append(el("small",tr=>tr("评分 ")+Number(result.scores[i]).toFixed(3)));
        if(r.body!=null)top.append(button(tr=>tr("阅读"),()=>markdown(r.body)));
        if(!snapshot&&selected.keys.length)top.append(button(tr=>tr("编辑"),()=>{$("findBox").close();edit("update",r)}));
        const text=selected.columns.filter(isText).map(c=>r[c.name]).join(" · ");
        const start=text.toLowerCase().indexOf(terms.split(/\s+/)[0].toLowerCase());
        const p=el("p","");
        if(start<0)p.textContent=text.slice(0,180);
        else{
          const end=start+terms.split(/\s+/)[0].length;
          p.append((start>50?"…":"")+text.slice(Math.max(0,start-50),start),el("mark",text.slice(start,end)),text.slice(end,end+110));
        }
        item.append(top,p);hits.append(item);
      });
    }catch(err){if(job===searchJob)$("searchStatus").textContent=err.message}
  };
  if(!overviewHost){start();return}

  const projectBase=projectNav.querySelector(".projectPath").pathname;
  const projectSections=["overview","data","schema","files","workspace","issues","reviews"];
  let activeURL,overview,overviewBranch,overviewAbort,workspaceTask,discussions,activeReview;
  const positionsByView=new Map();

  async function showProject(url,push=false){
    const route=projectRoutes.parse(url.pathname);
    if(url.origin!==location.origin||route?.base!==projectBase||!projectSections.includes(route.tab))return;
    const params=url.searchParams,requestedRef=params.get("branch")||params.get("ref")||"main";
    const ref=/^[a-zA-Z0-9_][a-zA-Z0-9_./-]{0,99}$/.test(requestedRef)?requestedRef:"main";
    const workspaceWasHidden=main.hidden;
    const onOverview=route.tab==="overview";
    const onReview=route.tab==="reviews"&&route.id;
    const onDiscussion=!onReview&&(route.tab==="issues"||route.tab==="reviews");
    if(activeReview&&routeReview.saving()){
      if(!push)history.pushState(null,"",activeURL);
      return;
    }
    if(activeReview&&!onReview){routeReview.close();activeReview=null}
    if(onOverview&&overviewBranch&&overviewBranch!==ref&&overview?.canLeave&&!overview.canLeave()){
      if(!push&&activeURL)history.pushState(null,"",activeURL);
      return;
    }
    if(activeURL){
      if(!main.hidden){
        positionsByView.set(branch+":"+tab,scrollBoxes().map(box=>box?[box.scrollTop,box.scrollLeft]:null));
        if(push)rememberWorkspace();
      }
    }
    if(!onDiscussion&&!discussionHost.hidden)discussions?.hide();
    if(onReview&&params.has("review"))params.delete("review");
    if(url.href!==location.href){
      if(push)history.pushState(null,"",url);
      else history.replaceState(history.state,"",url);
    }
    activeURL=url;
    document.documentElement.dataset.projectView=route.tab;
    overviewHost.hidden=!onOverview;
    discussionHost.hidden=!onDiscussion;
    main.hidden=side.hidden=projectToolbar.hidden=!!(onOverview||onDiscussion||onReview);
    const navigate=target=>showProject(new URL(target,location.origin),true);
    if(onReview){
      paintProjectTab("reviews",ref);
      document.title="PR #"+route.id+" · "+projectBase.slice(1)+" · PollyHub";
      const list=new URL(url);
      list.pathname=projectBase+"/pulls";
      if(!list.search)list.search=new URL(projectNav.querySelector('[data-project-tab="reviews"]').href).search;
      activeReview=route.id;
      $("reviewPage").scrollTop=0;
      return routeReview.openProject(projectBase.slice(1),route.id,()=>navigate(list.href));
    }
    if(onDiscussion){
      paintProjectTab(route.tab,ref);
      if(!discussions)discussions=mountProjectPanel(discussionHost,ref,projectViewer,navigate,new AbortController().signal,"discussion").discussion;
      return discussions.draw(url);
    }
    document.title=projectBase.slice(1)+" · PollyHub";
    if(onOverview){
      paintProjectTab("overview",ref);
      if(overviewBranch!==ref){
        overviewAbort?.abort();
        overviewAbort=new AbortController();
        overviewBranch=ref;
        overview=mountProjectPanel(overviewHost,ref,projectViewer,navigate,overviewAbort.signal,"overview");
      }
      return;
    }
    const mode=route.tab==="files"||params.has("files")?"files":route.tab==="schema"||params.get("view")==="structure"?"structure":"data";
    paintProjectTab(mode==="structure"?"schema":mode,ref);
    if(!workspaceTask){
      workspaceTask=start();
      await workspaceTask;
      return;
    }
    await workspaceTask;
    if(activeURL!==url)return;
    const requested=params.get("table");
    if(requested&&requested!==selected?.sqlName){
      const separator=requested.indexOf(".");
      focusTable={schema:separator<0?"public":requested.slice(0,separator),name:requested.slice(separator+1)};
    }
    if(route.tab==="workspace"){
      tab="data";
      workspaceTask=start();
      await workspaceTask;
      return;
    }
    if(workspaceWasHidden&&mode==="files"&&tab===mode&&branch===ref&&!$("fileList").hidden)return;
    if(branch!==ref||focusTable||!head){
      branch=ref;tab=mode;
      workspaceTask=load();
      await workspaceTask;
    }else{
      const position=positionsByView.get(branch+":"+mode);
      if(position&&mode==="data")restoreGrid=()=>restoreScroll(position);
      await view(mode);
      if(activeURL===url)restoreScroll(position);
    }
  }
  document.querySelector(".projectChrome").addEventListener("click",event=>{
    if(event.defaultPrevented||event.button||event.metaKey||event.ctrlKey||event.shiftKey||event.altKey)return;
    const link=event.target.closest("a[data-project-tab],a.projectPath");
    if(!link)return;
    const target=new URL(link.href),route=projectRoutes.parse(target.pathname);
    if(!projectSections.includes(route?.tab))return;
    event.preventDefault();
    void showProject(target,true);
  },true);
  window.addEventListener("popstate",()=>void showProject(new URL(location.href)));
  history.scrollRestoration="manual";
  void showProject(new URL(location.href));
}
