export const workflowCSS=`
#reviewPhase{padding:4px 8px;background:#e6f2fa;color:#12658a;border-radius:4px;font-size:12px}
#reviewPhase[data-phase=approved],#reviewPhase[data-phase=merged]{background:#def5ea;color:#146847}
#reviewPhase[data-phase=changes],#reviewPhase[data-phase=rejected]{background:#ffefde;color:#914d14}
#reviewGrid.discuss{grid-template-columns:minmax(175px,19%) minmax(0,1fr) minmax(255px,25%)}
#reviewActivity{min-width:0;border-left:1px solid var(--line);display:flex;flex-direction:column;gap:var(--workspace-gap);background:#f8fbfd}
#reviewActivity>.row{padding:8px 11px;border-bottom:1px solid var(--line)}
#reviewLog{flex:1;min-height:0;overflow:auto;padding:0 10px 10px}
#reviewLog article{padding:9px 0;border-bottom:1px solid var(--line);overflow-wrap:anywhere;font-size:13px}
#reviewLog article:first-child{padding-top:0}
#reviewLog p{margin:6px 0;white-space:pre-wrap;line-height:1.45}
#reviewLog small{display:block;margin-top:4px;font-size:11px}
#reviewLog code,#reviewAnchor{font:12px var(--mono);overflow-wrap:anywhere;color:var(--green)}
#reviewLog button,#reviewRows .threadBtn{font-size:12px;padding:3px 6px;border:1px solid var(--line);margin:3px;background:white;color:#006e7a}
#reviewRows .threadBtn{float:right}
#reviewCompose{padding:9px;display:grid;gap:6px;border-top:1px solid var(--line)}
#reviewCompose textarea,#reviewNote{padding:8px;min-width:0;border:1px solid var(--line);border-radius:5px;font:13px system-ui}
#reviewCompose textarea{min-height:70px;resize:vertical;width:100%}
#reviewNote{flex:1;min-width:160px}
#reviewControls{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
#reviewControls button[data-action="rejected"]{color:#a32e29}
#reviewRows .picked{box-shadow:inset 3px 0 #008479;background:#e3f8f0}
#reviewRows select{width:100%;margin:4px 0}
#reviewRows code{display:block;white-space:normal;overflow-wrap:anywhere;font-size:11px;color:var(--sub)}
@media(max-width:880px){#reviewGrid.discuss{display:flex;flex-direction:column;overflow:auto;min-height:530px}#reviewGrid.discuss #reviewTables{display:flex;flex:none;max-height:76px}#reviewGrid.discuss #reviewArea{min-height:220px;flex:1}#reviewActivity{min-height:210px;max-height:40vh;border-top:1px solid var(--line)}}
`;
export const activityHTML=`
<div id="reviewActivity" hidden>
  <div class="row"><strong>讨论与记录</strong><button id="reviewHide" class="push">关闭</button></div>
  <div id="reviewLog"></div>
  <form id="reviewCompose" hidden>
    <div id="reviewAnchor"></div>
    <textarea id="reviewMessage" required maxlength="2000" aria-label="评论内容" placeholder="编写评论…"></textarea>
    <div class="row"><button id="reviewCancel" type="button">取消</button><button class="primary push">发送评论</button></div>
  </form>
</div>`;

export function reviewWorkflow({state,$,ui,el,button,guest,request,refresh,reload,go,report}){
  const labels={synchronized:"来源分支已更新",base_updated:"目标分支已更新",pending:"待审核",changes:"已要求修改",approved:"已批准",rejected:"已拒绝",withdrawn:"已撤回",
    merged:"已合并",outdated:"分支已更新",resubmit:"重新提交",reviewers:"更新 Reviewer",comment:"行评论",reply:"回复",resolve:"标记已解决",reopen:"重新打开"};
  const actions={withdrawn:"撤回申请",resubmit:"重新提交",approved:"批准申请",changes:"要求修改",rejected:"拒绝申请",merge:"合并到 main"};
  const activity=$("reviewActivity"),log=$("reviewLog"),compose=$("reviewCompose"),message=$("reviewMessage"),
    phase=$("reviewPhase"),controls=$("reviewControls"),note=$("reviewNote"),toggle=$("reviewDiscuss");
  let data,choices={},anchor,saving=false,approve,stamp,reviewerText="";
  const reviewerInput=el("input","");
  reviewerInput.type="text";
  ui.set(reviewerInput,t=>t("用逗号分隔 Reviewer 用户名"),"placeholder");
  ui.set(reviewerInput,t=>t("Reviewer 用户名"),"aria-label");
  ui.set(message,t=>t("编写评论，可用 @用户名 提及"),"placeholder");
  const active=()=>data?.request&&!data.archived&&!data.merged;
  const canChoose=()=>active()&&(data.viewer?.canApprove??!guest)&&["pending","approved"].includes(data.request.status);
  const statusLabel=(status,t)=>t(labels[status]||status);
  const label=(r,t)=>statusLabel(r.status,t)+" · "+r.title+" · "+r.user;
  const threadName=x=>x.table+" · "+x.key+(x.field?" · "+x.field:"");
  function panel(on){
    activity.hidden=!on;
    $("reviewGrid").classList.toggle("discuss",on);
    toggle.setAttribute("aria-pressed",String(on));
  }
  toggle.onclick=()=>panel(activity.hidden);
  $("reviewHide").onclick=()=>panel(false);
  $("reviewCancel").onclick=()=>{compose.hidden=true;message.value="";anchor=null};
  function edit(item,reply=false){
    anchor=reply?{action:"reply",thread:item.id}:{action:"comment",...item};
    $("reviewAnchor").textContent=threadName(item);
    message.value="";compose.hidden=false;panel(true);message.focus();
  }
  compose.onsubmit=e=>{e.preventDefault();if(anchor&&message.value.trim())post(anchor.action,{...anchor,text:message.value})};
  function updateApproval(){
    if(!approve)return;
    const missing=data.plan.conflicts.filter(c=>!choices[c.ROW_KEY_HEX]).length;
    approve.disabled=missing>0;
    ui.set(approve,t=>missing?t("待解决冲突")+" · "+missing:t("批准申请"));
  }
  function drawLog(){
    const r=data.request;
    log.replaceChildren();
    const timestamp=at=>new Date(at).toLocaleString();
    const byId=new Map(r.threads.map(x=>[x.id,x]));
    for(const e of r.events){
      const article=el("article","");
      const thread=byId.get(e.thread);
      article.append(el("strong",t=>e.user+" · "+t(labels[e.action]||e.action)),el("small",timestamp(e.at)));
      if(e.after)article.append(el("code",e.action==="base_updated"?e.previousTarget.slice(0,10)+" → "+e.target.slice(0,10):e.before.slice(0,10)+" → "+e.after.slice(0,10)));
      if(e.title)article.append(el("p",e.title));
      if(e.text)article.append(el("p",e.text));
      if(e.action==="reviewers"&&e.reviewers?.length)
        article.append(el("p",e.reviewers.map(person=>"@"+person.user).join(", ")));
      if(thread&&e.action==="comment"){
        const jump=button(threadName(thread),()=>go(thread));
        jump.disabled=!!thread.outdated||thread.commit!==(thread.side==="source"?data.plan.SOURCE_COMMIT:data.plan.TARGET_COMMIT);
        article.append(jump,el("small",t=>thread.commit.slice(0,10)+" · "+t(thread.outdated?"评论已过期":thread.resolved?"已解决":"未解决")));
        for(const m of thread.messages)article.append(el("p",m.user+" · "+timestamp(m.at)+"\n"+m.text));
        if(active()){
          const op=thread.resolved?"reopen":"resolve";
          article.append(button(t=>t("回复"),()=>edit(thread,true)),button(t=>t(labels[op]),()=>post(op,{thread:thread.id})));
        }
      }else if(thread)article.append(el("code",threadName(thread)));
      if(e.approval){
        article.append(el("code",r.head.slice(0,10)+" → "+e.approval.target.slice(0,10)));
        for(const [key,value] of Object.entries(e.approval.choices))
          article.append(el("small",t=>key+" → "+t(value==="SOURCE"?"申请分支":"主分支")));
      }
      log.append(article);
    }
    log.scrollTop=log.scrollHeight;
  }
  function render(result){
    data=result;
    const r=result?.request;
    phase.hidden=toggle.hidden=!r;controls.hidden=true;approve=null;
    const next=r?r.id+":"+result.plan.SOURCE_COMMIT+":"+result.plan.TARGET_COMMIT+":"+r.status:"";
    if(next!==stamp){
      stamp=next;choices={...r?.approval?.choices};note.value="";$("reviewCancel").click();panel(false);
    }
    if(!r)return;
    ui.set(phase,t=>t(labels[r.status]));phase.dataset.phase=r.status;
    ui.set(toggle,t=>t("讨论与记录")+" · "+r.threads.filter(x=>!x.resolved).length);
    drawLog();
    if(!active())return;
    controls.hidden=false;
    controls.replaceChildren(note);
    const viewer=result.viewer||{author:guest,canApprove:!guest,canMerge:!guest,canReject:!guest};
    const people=(r.reviewers||[]).map(person=>person.user);
    reviewerText=people.join(", ");
    reviewerInput.value=reviewerText;
    if(people.length)controls.append(el("small","Reviewers · "+people.map(name=>"@"+name).join(", ")));
    if(viewer.canAssign)controls.append(reviewerInput,button(t=>t("保存 Reviewer"),()=>post("reviewers",{
      reviewers:reviewerInput.value.split(/[\s,，]+/).map(name=>name.replace(/^@/,"")).filter(Boolean)
    })));
    const progress=result.approvalProgress;
    if(progress){
      controls.append(el("small",t=>t("审批")+" "+progress.count+"/"+progress.minimum));
      if(progress.needReviewer)controls.append(el("small",t=>t("请先指定 Reviewer")));
      if(progress.missingAssigned.length)controls.append(el("small",t=>t("等待 Reviewer")+" · "+progress.missingAssigned.join(", ")));
      if(progress.unresolved)controls.append(el("small",t=>t("未解决讨论")+" · "+progress.unresolved));
    }
    const ops=[];
    if(viewer.author&&guest)ops.push("withdrawn");
    if(viewer.author&&guest&&r.status==="changes"&&(viewer.canResubmit??state().allowPR))ops.push("resubmit");
    if(viewer.canReject)ops.push("rejected");
    if(viewer.canApprove&&r.status!=="changes"){
      ops.push("changes");
      const identity=document.documentElement.dataset.owner;
      if(!(r.approvals||[]).some(person=>person.identity&&person.identity===identity))ops.push("approved");
    }
    if(viewer.canMerge&&r.status==="approved"&&(progress?.ready??true))ops.push("merge");
    for(const action of ops){
      const b=button(t=>t(actions[action]),()=>post(action,{text:note.value}));
      b.dataset.action=action;
      if(["approved","merge","resubmit"].includes(action))b.className="primary";
      if(action==="approved")approve=b;
      controls.append(b);
    }
    updateApproval();
  }
  async function post(action,extra){
    if(saving||!active())return;
    if(["changes","rejected"].includes(action)&&!extra.text?.trim()){report("请填写审核意见",true);note.focus();return}
    if(["rejected","withdrawn","merge"].includes(action)&&!confirm(ui.t(actions[action])+" · "+data.request.title+"?"))return;
    const {plan,request:r}=data;
    const payload={...extra,action,id:r.id,version:r.version,head:plan.TARGET_COMMIT,sourceHead:plan.SOURCE_COMMIT};
    if(action==="approved")payload.choices=choices;
    saving=true;
    for(const id of ["reviewGrid","reviewControls","reviewChoice","reviewRefresh","reviewBack"])$(id).inert=true;
    try{
      const res=await request(action==="merge"?"approve":"review-action",payload);
      if(action==="merge"){await reload();return}
      if(data?.request?.id!==r.id)return;
      if(["reply","resolve","reopen","comment"].includes(action)){
        $("reviewCancel").click();
        data.request=res.request;
        if(res.approvalProgress)data.approvalProgress=res.approvalProgress;
        render(data);panel(true);report("已保存");
      }else await refresh(r.id);
    }catch(error){report(error.message,true)}
    finally{
      saving=false;
      for(const id of ["reviewGrid","reviewControls","reviewChoice","reviewRefresh","reviewBack"])$(id).inert=false;
    }
  }
  function row(cell,change,field,table,side,page){
    if(!active())return;
    const item={table,side,page,key:change.key,field};
    const b=button("+",()=>edit(item));
    b.className="threadBtn";
    for(const attr of ["title","aria-label"])ui.set(b,t=>t("添加行评论")+" · "+threadName(item),attr);
    cell.append(b);
  }
  function conflict(cell,c){
    const key=c.ROW_KEY_HEX;
    const picker=el("select","");
    picker.add(ui.option(t=>t("请选择"),""));
    picker.add(ui.option(t=>t("保留主分支"),"TARGET"));
    picker.add(ui.option(t=>t("采用申请分支"),"SOURCE"));
    picker.value=choices[key]||"";
    picker.disabled=!canChoose();
    ui.set(picker,t=>t("冲突处理")+" · "+key,"aria-label");
    const paint=()=>{
      const tr=cell.parentElement;
      tr.cells[2].classList.toggle("picked",picker.value==="TARGET");
      tr.cells[3].classList.toggle("picked",picker.value==="SOURCE");
    };
    picker.onchange=()=>{
      if(picker.value)choices[key]=picker.value;else delete choices[key];
      paint();updateApproval();
    };
    cell.append(el("code",key));
    if(canChoose()||choices[key])cell.append(picker);
    paint();
  }
  function discussion(result){
    const nearBottom=log.scrollHeight-log.scrollTop-log.clientHeight<30,top=log.scrollTop;
    data=result;
    ui.set(toggle,t=>t("讨论与记录")+" · "+result.request.threads.filter(x=>!x.resolved).length);
    drawLog();
    if(!nearBottom)log.scrollTop=top;
  }
  function draft(){
    const selected=canChoose()?Object.entries(choices).map(([key,v])=>key+" → "+v):[];
    return [note.value,message.value&&$("reviewAnchor").textContent+" · "+message.value,
      reviewerInput.value!==reviewerText?reviewerInput.value:"",...selected].filter(Boolean).join("\n");
  }
  return {render,row,conflict,label,statusLabel,discussion,draft,editing:()=>!!anchor||!!draft(),saving:()=>saving,panel};
}
