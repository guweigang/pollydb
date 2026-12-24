import {activityHTML} from "./review-workflow.mjs";
export const reviewCSS=`
.reviewing body>aside,.reviewing body>main,.reviewing header :is(#branch,#create,#review,.branchLabel,#menu){display:none!important}
.reviewing:not([data-project-view=reviews]) #language{margin-left:auto}
#reviewPage{grid-column:1/-1;min-height:0;min-width:0;display:flex;flex-direction:column;gap:var(--workspace-gap);padding:16px 22px;overflow:auto;background:#fff}
[data-project-view=reviews] #reviewPage{grid-row:3}
#reviewUpdate{background:#fff7dc;padding:8px 12px;border-radius:5px;color:#734400}
#reviewPrevious{width:100%;padding:8px;max-height:86px;background:#f5f8fb}
#reviewPage .row{gap:9px;flex-wrap:wrap}
#reviewPage h1{font:600 18px system-ui}
#reviewPage :is(select,button){font-size:13px;max-width:100%}
#reviewChoice{max-width:min(46vw,500px)!important}
#reviewMeta{display:flex;align-items:center;flex-wrap:wrap;gap:10px;font:13px var(--mono);color:var(--sub)}
#reviewMeta code{background:#edf4f8;color:#07576e;padding:4px 7px;border-radius:4px;overflow-wrap:anywhere}
#reviewText{margin:0;white-space:pre-wrap;overflow-wrap:anywhere;max-height:15vh;overflow:auto}
#reviewGrid{flex:1;min-height:235px;display:grid;grid-template-columns:minmax(210px,23%) minmax(0,1fr);border:1px solid var(--line);border-radius:7px;overflow:hidden}
#reviewTables{background:#f6f9fc;overflow:auto;border-right:1px solid var(--line);padding:7px}
#reviewTables button{width:100%;text-align:left;display:flex;justify-content:space-between;gap:6px;background:none;border:0;border-radius:4px;padding:9px 8px;font:13px var(--mono)}
#reviewTables button span{overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
#reviewTables button:hover,#reviewTables button[aria-pressed=true]{background:#dceef3;color:#005675}
#reviewTables small{white-space:nowrap;font:12px var(--mono)}
#reviewArea{display:flex;flex-direction:column;gap:var(--workspace-gap);min-width:0;min-height:0}
#reviewArea>.row{padding:9px;border-bottom:1px solid var(--line)}
#reviewArea button[aria-pressed=true]{background:#e0f3f4;border-color:#56a8b4;color:#005d69}
#reviewRows{overflow:auto;flex:1}
#reviewRows td,#reviewRows th{padding:8px 12px;white-space:pre-wrap;overflow-wrap:anywhere;vertical-align:top;max-width:none;font:13px/1.55 var(--mono);height:auto}
#reviewRows table{min-width:525px;table-layout:fixed}
#reviewRows th{font-weight:600}
#reviewRows .minus{background:#fff1ee;color:#872d24}
#reviewRows .plus{background:#e8f8ef;color:#155c40}
#reviewRows>p{margin:0 16px 16px;color:var(--sub)}
#reviewPage .warn{color:#a34712}
#reviewStatus:empty,#reviewText:empty{display:none}
#reviewForm{display:grid;grid-template-columns:minmax(0,1fr) auto;align-items:center;gap:10px}
#reviewFields{display:grid;gap:7px}
#reviewFields>*{width:100%;min-width:0;border:1px solid var(--line);border-radius:5px;padding:8px;font:14px system-ui}
#reviewFields textarea{resize:vertical;min-height:48px;max-height:24vh}
#reviewActions{display:flex;gap:8px;align-items:center;flex-wrap:wrap;justify-content:flex-end}
@media(max-width:760px){#reviewPage{padding:10px}#reviewGrid{grid-template-columns:100%;grid-template-rows:auto 1fr;min-height:345px}#reviewTables{display:flex;max-height:100px;border-bottom:1px solid var(--line)}#reviewTables button{width:auto;flex:none}#reviewForm{grid-template-columns:1fr}}
`;
export const reviewHTML=`
<section id="reviewPage" aria-labelledby="reviewHeading" hidden>
  <div class="row"><button id="reviewBack">← 返回工作台</button><h1 id="reviewHeading">合并申请</h1>
  <span id="reviewPhase" hidden></span><button id="reviewDiscuss" hidden>讨论与记录</button>
  <select class="push" id="reviewChoice" aria-label="选择申请或比较分支"></select>
  <button id="reviewRefresh">刷新</button></div>
  <div class="row" id="reviewUpdate" role="status" hidden><strong id="reviewUpdateText"></strong><button id="reviewLatest" class="push">查看最新版本</button></div>
  <textarea id="reviewPrevious" readonly hidden aria-label="上一版本草稿"></textarea>
  <div id="reviewMeta"></div><div id="reviewText"></div>
  <div id="reviewGrid" hidden>
    <div id="reviewTables"></div>
    <div id="reviewArea">
      <div class="row"><button id="reviewSource">申请分支</button><button id="reviewTarget">主分支</button>
        <button id="reviewConflicts">冲突</button><small class="push" id="reviewCounts"></small></div>
      <div id="reviewRows"></div>
      <div id="reviewPager" class="row" hidden><button id="reviewPrev">上一页</button><small id="reviewNumber"></small><button id="reviewNext">下一页</button></div>
    </div>
    ${activityHTML}
  </div>
  <div id="reviewControls" hidden><input id="reviewNote" maxlength="2000" placeholder="审核意见或补充说明" aria-label="审核意见或补充说明"></div>
  <div id="reviewStatus" role="status"></div>
  <form id="reviewForm" hidden>
    <div id="reviewFields">
      <input id="reviewTitle" required maxlength="120" aria-label="合并申请标题" placeholder="概括本次修改">
      <textarea id="reviewComment" maxlength="4000" rows="2" aria-label="申请说明" placeholder="说明修改原因、影响范围和需要留意的地方"></textarea>
    </div>
    <div id="reviewActions"><button class="primary" id="reviewSend"></button></div>
  </form>
</section>`;

export function reviewPage(workflowFactory,{$,ui,el,button,request:sendRequest,guest,state,load,notice}){
  const root=$("reviewPage"),choice=$("reviewChoice"),list=$("reviewTables"),rows=$("reviewRows"),
    form=$("reviewForm"),send=$("reviewSend"),title=$("reviewTitle"),
    comment=$("reviewComment"),status=$("reviewStatus"),grid=$("reviewGrid"),pager=$("reviewPager");
  const txt=(node,key)=>ui.set(node,t=>t(key));
  const msg=(key,warn=false)=>{status.classList.toggle("warn",warn);txt(status,key)};
  const short=id=>id.slice(0,10);
  let version=0,detail=0,current,item,side,page=0,query={},busy=false,stale=false,project;
  const request=(path,body)=>sendRequest(path,body,project?"main":undefined);
  const workflow=workflowFactory({state,$,ui,el,button,guest,request,refresh:open,report:msg,
    reload:async()=>{if(project){await open();return}close();await load();notice(t=>t("已合并到 main"))},
    go:async thread=>{
      const next=current.summary.find(t=>t.table===thread.table);
      if(!next)return;
      item=next;
      for(const b of list.children)b.setAttribute("aria-pressed",String(b.dataset.table===next.table));
      await show(thread.side,thread.page);
      const cell=[...rows.querySelectorAll(".threadBtn")].find(b=>b.title.endsWith(thread.table+" · "+thread.key+(thread.field?" · "+thread.field:"")));
      cell?.focus();
    }});
  let unsubscribe,pending;
  const banner=$("reviewUpdate"),previousDraft=$("reviewPrevious");
  function resetUpdate(){
    banner.hidden=true;pending=null;
    $("reviewControls").inert=false;$("reviewCompose").inert=false;
  }
  function deferUpdate(result){
    pending=result;stale=true;canSend();
    $("reviewControls").inert=true;$("reviewCompose").inert=true;
    for(const b of $("reviewControls").querySelectorAll("button"))b.disabled=true;
    banner.hidden=false;
    txt($("reviewUpdateText"),result.plan.SOURCE_COMMIT!==current.plan.SOURCE_COMMIT?"来源分支有新提交，草稿已保留":"评审已更新，草稿已保留");
  }
  async function liveReview(){
    if(root.hidden)return;
    if(busy||workflow.saving())throw Error("Review update in progress");
    const token=version,selected=choice.value;
    if(!project){
      const {requests}=await request("reviews");
      if(root.hidden||token!==version)return;
      if(busy||workflow.saving())throw Error("Review update in progress");
      for(const r of requests){
        const value="id:"+r.id,old=[...choice.options].find(o=>o.value===value);
        if(old)ui.set(old,t=>workflow.label(r,t));
        else choice.add(ui.option(t=>workflow.label(r,t),value));
      }
      choice.hidden=guest&&!requests.length;
    }
    if(!current?.request){
      if(!selected&&requests.length)await inspect();
      return;
    }
    const result=await request("review?"+new URLSearchParams({id:current.request.id}));
    if(root.hidden||token!==version||selected!==choice.value)return;
    if(busy||workflow.saving())throw Error("Review update in progress");
    const r=result.request,old=current.request;
    if(!r||r.id!==old.id||r.version<old.version)return;
    const same=current.plan.SOURCE_COMMIT===result.plan.SOURCE_COMMIT&&current.plan.TARGET_COMMIT===result.plan.TARGET_COMMIT;
    const sameControls=JSON.stringify(result.approvalProgress)===JSON.stringify(current.approvalProgress)&&
      JSON.stringify(r.reviewers)===JSON.stringify(old.reviewers);
    if(same&&r.status===old.status&&sameControls&&!pending){
      if(r.version!==old.version){current=result;workflow.discussion(result)}
      return;
    }
    if(workflow.editing()||pending||title.value||comment.value)return deferUpdate(result);
    await inspect(result);
  }
  $("reviewLatest").onclick=async()=>{
    if(!pending)return;
    const draft=workflow.draft();
    if(draft){
      previousDraft.value=draft;previousDraft.hidden=false;
    }
    await inspect(pending);
  };
  const value=v=>v===undefined?"—":v===null?"NULL":v===""?'""':typeof v==="object"?JSON.stringify(v):String(v);
  function matrix(headers,data){
    const table=el("table",""),top=table.createTHead().insertRow(),body=table.createTBody();
    for(const key of headers)top.append(el("th",t=>t(key)));
    for(const cells of data){
      const tr=body.insertRow();let finishCell;
      for(const [text,cls,decorate] of cells){
        const td=el("td",text);
        if(cls)td.className=cls;
        tr.append(td);
        if(decorate)finishCell=()=>decorate(td);
      }
      finishCell?.();
    }
    rows.replaceChildren(table);
  }
  function canSend(){
    send.disabled=busy||stale||!title.value.trim()||state().staged;
  }
  async function show(next,number=0){
    const ticket=++detail;
    page=number;side=next;
    for(const [id,key] of [["Source","source"],["Target","target"],["Conflicts","conflicts"]])
      $("review"+id).setAttribute("aria-pressed",String(side===key));
    pager.hidden=true;
    rows.replaceChildren();$("reviewCounts").textContent="";
    const {plan}=current;
    if(side==="conflicts"){
      matrix(["表 / 索引","共同版本","主分支","申请分支"],plan.conflicts.map(c=>[
        [c.TABLE_NAME||c.INDEX_NAME||"—","",td=>workflow.conflict(td,c)],[c.BASE_ROW||"—"],[c.TARGET_ROW||"—","minus"],[c.SOURCE_ROW||"—","plus"]
      ]));
      return;
    }
    if(!item||item.unavailable){rows.append(el("p",t=>t("该表无法比较，请检查结构或版本")));return}
    const counts=item[side];
    ui.set($("reviewCounts"),t=>t("新增")+" "+counts.INSERT+" · "+t("修改")+" "+counts.UPDATE+" · "+t("删除")+" "+counts.DELETE);
    if(!counts.total){rows.append(el("p",t=>t("此表没有变化")));return}
    rows.append(el("p",t=>t("正在读取差异…")));
    try{
      const args=new URLSearchParams({...query,from:plan.SOURCE_COMMIT,to:plan.TARGET_COMMIT,table:item.table,side,page});
      const result=await request("review?"+args);
      if(ticket!==detail)return;
      if(result.keyOnly){
        matrix(["操作","行键"],result.changes.map(c=>[[t=>t(c.action)],[c.key,"",td=>workflow.row(td,c,"",item.table,side,page)]]));
        rows.prepend(el("p",t=>t("大表或无主键表仅列出行键和操作")));
      }else{
        const data=[];
        for(const c of result.changes){
          const key=JSON.parse(c.key).map((v,i)=>result.keys[i]+"="+value(v)).join(", ");
          for(const [i,field] of c.fields.entries())data.push([
            [i===0?t=>t(c.action)+" · "+key:""],[field,"",td=>workflow.row(td,c,field,item.table,side,page)],
            [value(c.before?.[field]),c.before?"minus":""],[value(c.after?.[field]),c.after?"plus":""]
          ]);
        }
        matrix(["操作 / 主键","字段","共同版本",side==="target"?"主分支":"申请分支"],data);
      }
      pager.hidden=!page&&!result.more;
      $("reviewPrev").disabled=!page;$("reviewNext").disabled=!result.more;
      $("reviewNumber").textContent=String(page+1);
      rows.scrollTop=0;
    }catch(error){
      if(ticket!==detail)return;
      rows.textContent=error.message;
      if(error.status===409){stale=true;canSend();msg("分支已变化，请重新预览",true)}
    }
  }
  function select(next){
    item=next;
    for(const b of list.children)b.setAttribute("aria-pressed",String(b.dataset.table===next.table));
    show(!next.source?.total&&next.target?.total?"target":"source");
  }
  function clear(){
    ++detail;current=item=null;
    grid.hidden=form.hidden=pager.hidden=true;
    list.replaceChildren();rows.replaceChildren();
    $("reviewMeta").replaceChildren();$("reviewText").replaceChildren();
    workflow.render(null);msg("正在读取差异…");
  }
  async function inspect(live=null){
    const keep=live&&item?{table:item.table,side,page,x:rows.scrollLeft,y:rows.scrollTop,top:list.scrollTop,discuss:!$("reviewActivity").hidden}:null;
    if(!live)previousDraft.hidden=true;
    resetUpdate();
    const ticket=++version;
    clear();
    query=choice.value.startsWith("id:")?{id:choice.value.slice(3)}:guest?{}:{source:choice.value.slice(7)};
    try{
      const result=live||await request("review?"+new URLSearchParams(query));
      if(ticket!==version)return;
      current=result;workflow.render(result);
      const {plan,summary,request:proposal,merged}=result;
      const changes=summary.filter(x=>x.source?.total);
      const unavailable=summary.filter(x=>x.unavailable).length;
      const count=changes.reduce((n,x)=>n+x.source.total,0);
      const meta=$("reviewMeta");
      meta.append(el("code",t=>(proposal?.sourceDatabase?proposal.sourceDatabase.owner+"/"+proposal.sourceDatabase.database+" · main":state().labelFor(plan.source))+" @ "+short(plan.SOURCE_COMMIT)),
        el("span","→"),el("code","main @ "+short(plan.TARGET_COMMIT)),
        el("small",t=>t("共同版本")+" "+short(plan.BASE_COMMIT)),
        el("strong",t=>changes.length+" "+t("张变更表")+" · "+count+" "+t("行变更")));
      if(unavailable)meta.append(el("span",t=>unavailable+" "+t("张表未能比较")));
      if(proposal)$("reviewText").textContent=proposal.title+" · "+proposal.user+" · "+new Date(proposal.at).toLocaleString()+
        (proposal.comment?"\n"+proposal.comment:"");
      grid.hidden=false;
      const conflicts=Number(plan.CONFLICT_COUNT);
      $("reviewConflicts").hidden=!conflicts;
      ui.set($("reviewConflicts"),t=>t("冲突")+" "+conflicts);
      const score=x=>x.source?.total?3:x.target?.total?2:x.unavailable?1:0;
      summary.sort((a,b)=>score(b)-score(a)||a.name.localeCompare(b.name));
      for(const entry of summary){
        const b=button("",()=>select(entry));
        b.dataset.table=entry.table;b.title=entry.name;
        const c=entry.source;
        b.append(el("span",entry.name),el("small",entry.unavailable?"?":c.total?"+"+c.INSERT+" ~"+c.UPDATE+" −"+c.DELETE:entry.target.total?"main · "+entry.target.total:"—"));
        list.append(b);
      }
      const retained=keep&&summary.find(x=>x.table===keep.table);
      if(retained){
        item=retained;
        for(const b of list.children)b.setAttribute("aria-pressed",String(b.dataset.table===item.table));
        const tab=keep.side==="conflicts"&&!conflicts?"source":keep.side;
        await show(tab,Math.min(keep.page,Math.max(0,Math.ceil((item[tab]?.total||0)/40)-1)));
        if(ticket!==version)return;
        rows.scrollLeft=keep.x;rows.scrollTop=keep.y;list.scrollTop=keep.top;
        workflow.panel(keep.discuss);
      }else if(summary.length)select(summary[0]);
      else rows.append(el("p",t=>t("没有可比较的数据表")));
      stale=false;
      form.hidden=!!(merged||proposal||!guest||!state().allowPR);
      txt(send,"提交合并申请");
      msg(proposal?(proposal.status==="changes"?"请根据审核意见修改后重新提交":
        proposal.status==="outdated"?"来源分支已有新提交，此处保留原版本":conflicts&&proposal.status==="pending"?(guest?"管理员将逐行处理冲突":"请在冲突页逐行选择保留的版本"):""):
        merged?"分支没有可提交的变更":guest&&state().staged?"请先提交暂存区中的修改":
        !guest?"仅比较分支，未提交合并申请":conflicts?"存在冲突，管理员将逐行审核":"",!!conflicts&&!result.archived);
      canSend();
    }catch(error){if(ticket===version)msg(error.message,true)}
  }
  async function open(preferred=""){
    root.hidden=false;
    document.documentElement.classList.add("reviewing");
    const ticket=++version,previous=preferred?"id:"+preferred:choice.value;
    txt($("reviewBack"),project?"← 返回合并申请列表":"← 返回工作台");
    clear();choice.replaceChildren();
    try{
      if(project){
        choice.hidden=true;
        const query=new URLSearchParams({repo:project.repo,section:"reviews",pull:project.number});
        const {items}=await request("project?"+query);
        if(ticket!==version)return;
        const item=items[0];
        if(!item){msg("找不到合并申请",true);return}
        const [title,author,status,at,number,id]=item;
        if(!id){
          $("reviewMeta").append(el("strong","#"+number+" "+title),el("small",author),el("small",at?new Date(Number(at)).toLocaleString():""));
          const phase=$("reviewPhase");
          phase.hidden=false;phase.dataset.phase=status;
          ui.set(phase,t=>workflow.statusLabel(status,t));
          msg("");
          return;
        }
        choice.add(ui.option(t=>workflow.label({status,title,user:author},t),"id:"+id));
        unsubscribe??=window.pollyLive?.(document.documentElement.dataset.database,liveReview);
        await inspect();
        return;
      }
      const {requests}=await request("reviews");
      if(ticket!==version)return;
      unsubscribe??=window.pollyLive?.(document.documentElement.dataset.database,liveReview);
      choice.hidden=guest&&!requests.length;
      if(guest)choice.add(ui.option(t=>t("当前分支"),"current"));
      for(const r of requests)choice.add(ui.option(t=>workflow.label(r,t),"id:"+r.id));
      if(!guest)for(const name of state().branches.filter(b=>b!=="main"))
        choice.add(ui.option(t=>t("比较分支")+" · "+state().labelFor(name),"source:"+name));
      if(preferred&&![...choice.options].some(o=>o.value===previous)){msg("找不到合并申请",true);return}
      if(!choice.options.length){msg("暂无待审核申请");return}
      if([...choice.options].some(o=>o.value===previous))choice.value=previous;
      await inspect();
    }catch(error){if(ticket===version)msg(error.message,true)}
  }
  function close(){
    const wasProject=!!project;
    unsubscribe?.();unsubscribe=null;resetUpdate();previousDraft.hidden=true;
    version++;detail++;root.hidden=true;project=null;
    document.documentElement.classList.remove("reviewing");
    if(!wasProject&&location.hash==="#review"){
      const url=new URL(location.href);url.hash="";url.searchParams.delete("pr");
      history.replaceState(history.state,"",url);
    }
  }
  $("review").onclick=()=>{if(location.hash!=="#review")history.pushState(history.state,"","#review");open()};
  $("reviewBack").onclick=()=>project?project.back():close();
  const route=()=>{if(project)return;if(location.hash==="#review"&&!$("review").disabled)open(new URLSearchParams(location.search).get("pr")||"");else close()};
  addEventListener("hashchange",route);
  $("reviewRefresh").onclick=()=>current?.request?liveReview().catch(e=>msg(e.message,true)):open();
  txt($("reviewLatest"),"查看最新版本");
  choice.onchange=()=>{
    const url=new URL(location.href);
    if(choice.value.startsWith("id:"))url.searchParams.set("pr",choice.value.slice(3));else url.searchParams.delete("pr");
    history.replaceState(history.state,"",url);inspect();
  };
  $("reviewSource").onclick=()=>show("source");
  $("reviewTarget").onclick=()=>show("target");
  $("reviewConflicts").onclick=()=>show("conflicts");
  $("reviewPrev").onclick=()=>show(side,page-1);
  $("reviewNext").onclick=()=>show(side,page+1);
  title.oninput=canSend;
  form.onsubmit=async event=>{
    event.preventDefault();
    if(!current||send.disabled||form.hidden)return;
    const {plan}=current;
    busy=true;canSend();choice.disabled=$("reviewRefresh").disabled=$("reviewBack").disabled=true;
    try{
      const result=await request("reviews",{branch:state().branch,head:plan.SOURCE_COMMIT,targetHead:plan.TARGET_COMMIT,
        version:current.previousVersion,title:title.value,comment:comment.value});
      title.value=comment.value="";
      await open(result.request.id);
    }catch(error){msg(error.message,true);if(error.status===409)stale=true}
    finally{busy=false;choice.disabled=$("reviewRefresh").disabled=$("reviewBack").disabled=false;canSend()}
  };
  return {
    route,close,saving:()=>busy||workflow.saving(),
    openProject(repo,number,back){project={repo,number,back};return open()}
  };
}
