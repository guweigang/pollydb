export async function publishingPage({$,main,api,btn,link,field,check,input,node,div,notice,status,secretLink,databasePanel,isEnglish}){
  const title=["公开与注册","Publishing & signup"];
  const studio=location.pathname.startsWith("/admin/");
  $("nav").append(link("PollyHub ↗","/"));
  async function settings(){
    const url=studio?"/admin/api/community":"/api/project-settings",send=data=>api(url,data);
    const {profile:p,tables,requests,namespaces=[],instanceAdmin=studio}=await api(url);
    if(instanceAdmin&&!$("nav").querySelector('a[data-admin-link]')){
      const admin=link(["管理控制台","Console"],"/admin","primary");admin.dataset.adminLink="";$("nav").prepend(admin);
    }
    const left=node("section","","managementStack"),right=node("section","","managementStack"),cols=div(left,right);cols.className="cols";
    main.replaceChildren(div(link(p.owner+" / "+p.database,"/"+p.owner+"/"+p.database),node("h1",title)),cols);
    const owner=choices(p.owner,Object.fromEntries([...new Set([p.owner,...namespaces])].map(n=>[n,n]))),description=input(p.description),license=input(p.license);
    function choices(current,values){
      const select=node("select");
      for(const [key,text] of Object.entries(values)){const opt=node("option",text);opt.value=key;select.add(opt)}
      select.value=current;return select;
    }
    const visibility=choices(p.visibility,{private:["私有","Private"],public:["公开","Public"]});
    const mode=choices(p.registration,{review:["申请审核","Approval required"],invite:["仅限邀请","Invite only"],open:["开放注册（仅公开库）","Open signup (public only)"]});
    left.append(field(["可见性","Visibility"],visibility),div(node("strong",["当前归属","Current owner"]),link("@"+p.owner,"/"+p.owner+"/"),link(["管理主页","Manage profile"],"/"+p.owner+"/#members")),
      ...(instanceAdmin?[btn(["新建组织","New organization"],async()=>{
        const name=prompt(isEnglish()?"Organization handle":"组织名称（URL 路径）");
        if(!name)return;
        const result=await api("/admin/api/groups",{name:name.trim()});
        owner.add(new Option(result.name,result.name));owner.value=result.name;preview();
        notice(["组织已创建，库归属未更改。","Organization created. Database ownership is unchanged."]);
      })]:[]),
      field(["简介","Description"],description),field(["许可证","License"],license),link(["编辑 README.md ↗","Edit README.md ↗"],"/"+p.owner+"/"+p.database+"?edit=1"),
      node("h3",["匿名浏览范围 · main","Anonymous browsing · main"]));
    const scope=choices(p.allTables?"all":"selected",{all:["全部业务表（包含新增表）","All user tables, including future tables"],selected:["指定表","Selected tables"]});
    const list=node("div","","managementStack");
    const selected=tables.map(t=>{const [l,c]=check(t.name,p.tables.includes(t.id));list.append(l);return [t.id,c]});
    scope.onchange=()=>{list.hidden=scope.value==="all"};scope.onchange();
    left.append(scope,list);
    const flags={};
    for(const [key,label] of Object.entries({forkList:["公开 Fork 用户、时间及领先落后统计","Publish fork users, times and divergence"],history:["公开提交说明与作者","Publish commit messages and authors"],reviews:["公开 PR 标题、作者及状态","Publish PR titles, authors and status"],
      allowFork:["允许创建独立 Fork","Allow new forks"],allowPR:["接受新合并申请","Accept new pull requests"]})){
      const [l,c]=check(label,p[key]);left.append(l);flags[key]=c;
    }
    if(instanceAdmin)left.append(field(["账号注册","Registration"],mode),node("p",["开放注册会让已登录用户读取整库和文件。","Open signup lets signed-in users read the database and files."]));
    left.append(btn(["保存设置","Save settings"],async()=>{
        if((visibility.value==="public"||mode.value==="open")&&!confirm(isEnglish()?"Publish the selected scope on main and apply this signup policy?":"确认公开 main 所选范围并应用注册策略？"))return;
        await send({op:"settings",version:p.version,visibility:visibility.value,owner:p.owner,description:description.value,license:license.value,readme:p.readme,
          registration:mode.value,allTables:scope.value==="all",tables:selected.filter(x=>x[1].checked).map(x=>x[0]),...Object.fromEntries(Object.entries(flags).map(([k,c])=>[k,c.checked]))});
        await settings();notice(["已保存","Saved"]);
      },"primary"));
    const rulesURL="/api/review-rules?db="+encodeURIComponent(p.database);
    const rules=await api(rulesURL);
    const minimum=input(String(rules.minimum),"number");minimum.min=1;minimum.max=10;
    const [assigned,assignedInput]=check(["必须指定 Reviewer，且全部批准","Require all assigned reviewers to approve"],rules.requireAssigned);
    const [self,selfInput]=check(["禁止 PR 作者批准自己的申请","Prevent authors from approving their own pull requests"],rules.preventSelf);
    const [threads,threadsInput]=check(["合并前解决所有有效讨论","Require active conversations to be resolved"],rules.resolveThreads);
    left.append(node("h2",["PR 审批规则","Pull request approval rules"]),
      field(["最少审批人数","Minimum approvals"],minimum),assigned,self,threads,
      btn(["保存审批规则","Save approval rules"],async()=>{
        await api(rulesURL,{version:rules.version,minimum:Number(minimum.value),requireAssigned:assignedInput.checked,
          preventSelf:selfInput.checked,resolveThreads:threadsInput.checked});
        await settings();
        notice(["审批规则已保存","Approval rules saved"]);
      },"primary"));
    if(!instanceAdmin){right.remove();return}
    const dest=node("code"),confirmName=input(),slug=p.owner+"/"+p.database;
    function preview(){dest.textContent="/"+slug+" → /"+owner.value+"/"+p.database}
    owner.onchange=preview;preview();
    right.append(node("h2",["转移数据库所有权","Transfer database ownership"]),field(["目标用户或组织","Destination account or organization"],owner),dest,
      node("p",["仅变更 PollyHub 归属。旧链接自动跳转，SQL 授权、公开范围和数据保持不变。请先保存其他修改。","Changes PollyHub ownership. Old links redirect. SQL grants, visibility and data stay unchanged. Save other edits first."]),
      field(["输入 "+slug+" 确认","Type "+slug+" to confirm"],confirmName),
      btn(["转移所有权","Transfer ownership"],async()=>{
        if(confirmName.value!==slug||owner.value===p.owner)return notice(["请选择新归属并输入完整库名","Choose a new owner and enter the full name"],true);
        if(!confirm((isEnglish()?"Transfer ownership? ":"确认转移所有权？ ")+dest.textContent))return;
        await api("/api/namespace",{op:"transfer",name:p.owner,to:owner.value,oid:p.oid,database:p.database,version:p.version,confirm:confirmName.value});
        await settings();notice(["已转移所有权","Ownership transferred"]);
      }));
    for(const t of (p.transfers||[]).slice(-5).reverse())right.append(div(node("code",t.from+" → "+t.to),node("small",new Date(t.at).toLocaleString())));
    await databasePanel(right,true);

    const applications=node("div","","managementStack");
    const user=input(),invite=node("div"),requestsList=node("div","","managementStack accountApplications");
    user.placeholder=isEnglish()?"Username":"用户名";
    const inviteToolbar=div(user,btn(["生成邀请链接","Create invite"],async()=>{
      const r=await send({op:"invite",user:user.value.trim()});await settings();secretLink($("invite"),r.token);
    }));
    inviteToolbar.classList.add("managementActions");
    invite.id="invite";
    applications.append(node("h2",["邀请与审核","Invitations & applications"]),inviteToolbar,invite,requestsList);
    right.append(applications);
    if(!requests.length)requestsList.append(node("p",["暂无申请","No applications"],"empty"));
    for(const r of requests){
      const item=node("article","","managementStack"),bar=div(node("strong",r.user),node("small",status[r.status],"pill"));
      bar.classList.add("managementActions");
      item.append(bar);
      if(r.reason)item.append(node("p",r.reason));
      item.append(node("small",new Date(r.at).toLocaleString()));
      const decide=op=>async()=>{await send({op,id:r.id});await settings()};
      if(r.status==="pending")bar.append(btn(["批准","Approve"],decide("approve"),"push"));
      if(["approved","invited","pending"].includes(r.status))bar.append(btn(r.status==="pending"?["拒绝","Reject"]:["撤销","Revoke"],decide("reject")));
      requestsList.append(item);
    }
  }
  return settings();
}
