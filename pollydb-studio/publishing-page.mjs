export async function publishingPage({$,main,api,btn,link,field,check,input,node,div,notice,status,secretLink,databasePanel,isEnglish}){
  const title=["公开与注册","Publishing & signup"];
  $("nav").append(link(["管理控制台","Console"],"/admin","primary"),link("PollyHub ↗","/"));
  async function settings(){
    const url="/admin/api/community",send=data=>api(url,data);
    const {profile:p,tables,requests}=await api(url);
    const left=node("section"),right=node("section"),cols=div(left,right);cols.className="cols";
    main.replaceChildren(div(node("h1",title),node("code",p.database,"pill")),cols);
    const owner=input(p.owner),description=input(p.description),license=input(p.license),readme=node("textarea");
    readme.value=p.readme;
    function choices(current,values){
      const select=node("select");
      for(const [key,text] of Object.entries(values)){const opt=node("option",text);opt.value=key;select.add(opt)}
      select.value=current;return select;
    }
    const visibility=choices(p.visibility,{private:["私有","Private"],public:["公开","Public"]});
    const mode=choices(p.registration,{review:["申请审核","Approval required"],invite:["仅限邀请","Invite only"],open:["开放注册（仅公开库）","Open signup (public only)"]});
    left.append(field(["可见性","Visibility"],visibility),field(["项目路径前缀","Project namespace"],owner),
      field(["简介","Description"],description),field(["许可证","License"],license),field("README",readme),
      node("h3",["匿名浏览范围 · main","Anonymous browsing · main"]));
    const scope=choices(p.allTables?"all":"selected",{all:["全部业务表（包含新增表）","All user tables, including future tables"],selected:["指定表","Selected tables"]});
    const list=node("div");
    const selected=tables.map(t=>{const [l,c]=check(t.name,p.tables.includes(t.id));list.append(l);return [t.id,c]});
    scope.onchange=()=>{list.hidden=scope.value==="all"};scope.onchange();
    left.append(scope,list);
    const flags={};
    for(const [key,label] of Object.entries({history:["公开提交说明与作者","Publish commit messages and authors"],reviews:["公开 PR 标题、作者及状态","Publish PR titles, authors and status"],
      allowFork:["允许创建个人分支","Allow new forks"],allowPR:["接受新合并申请","Accept new pull requests"]})){
      const [l,c]=check(label,p[key]);left.append(l);flags[key]=c;
    }
    left.append(field(["账号注册","Registration"],mode),node("p",["开放注册会让所有已登录用户读取整库和已有文件。允许 Fork 后可创建个人分支。","Open signup allows all signed-in users to read the whole database and its files. Enable forks to allow personal branches."]),
      btn(["保存设置","Save settings"],async()=>{
        if((visibility.value==="public"||mode.value==="open")&&!confirm(isEnglish()?"Publish the selected scope on main and apply this signup policy?":"确认公开 main 所选范围并应用注册策略？"))return;
        await send({op:"settings",version:p.version,visibility:visibility.value,owner:owner.value.trim(),description:description.value,license:license.value,readme:readme.value,
          registration:mode.value,allTables:scope.value==="all",tables:selected.filter(x=>x[1].checked).map(x=>x[0]),...Object.fromEntries(Object.entries(flags).map(([k,c])=>[k,c.checked]))});
        await settings();notice(["已保存","Saved"]);
      },"primary"));
    await databasePanel(right,true);

    right.append(node("h2",["邀请与审核","Invitations & applications"]));
    const user=input(),invite=node("div");user.placeholder=isEnglish()?"Username":"用户名";
    right.append(div(user,btn(["生成邀请链接","Create invite"],async()=>{
      const r=await send({op:"invite",user:user.value.trim()});await settings();secretLink($("invite"),r.token);
    })),invite);
    invite.id="invite";
    if(!requests.length)right.append(node("p",["暂无申请","No applications"],"empty"));
    for(const r of requests){
      const item=node("article"),bar=div(node("strong",r.user),node("small",status[r.status],"pill"));
      item.append(bar,node("p",r.reason),node("small",new Date(r.at).toLocaleString()));
      const decide=op=>async()=>{await send({op,id:r.id});await settings()};
      if(r.status==="pending")bar.append(btn(["批准","Approve"],decide("approve"),"push"));
      if(["approved","invited","pending"].includes(r.status))bar.append(btn(r.status==="pending"?["拒绝","Reject"]:["撤销","Revoke"],decide("reject")));
      right.append(item);
    }
  }
  return settings();
}
