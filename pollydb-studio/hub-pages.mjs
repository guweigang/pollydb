export async function hubPages({$,main,path,signedIn,personal,api,btn,link,field,input,node,div,notice,status,secretLink,databasePanel,bindings,isEnglish}){
  const dbParam=new URLSearchParams(location.search).get("db");
  const suffix=dbParam?"?db="+encodeURIComponent(dbParam):"";
  let ticket=0;
  const access=["公开数据库","Public databases"];
  const login=link(["登录","Sign in"],"/login"),signup=link(["申请账号","Sign up"],"/signup","primary");
  $("nav").append(link(["探索","Explore"],"/explore"));
  if(personal)$("nav").append(link(["浏览数据","Browse data"],"/?view=data"),btn(["退出","Sign out"],async()=>{
    await api("/api/logout",{});location.replace("/");
  }));
  else if(signedIn)$("nav").append(link(["个人工作台","Dashboard"],"/","primary"));
  else $("nav").append(login,signup);
  function grid(columns,rows){
    const box=node("div","","grid"),t=node("table"),head=t.createTHead().insertRow();
    for(const c of columns)head.append(node("th",c));
    const body=t.createTBody();
    for(const row of rows){
      const line=body.insertRow();
      for(const value of row){
        const cell=line.insertCell();
        if(value instanceof Node)cell.append(value);
        else cell.textContent=value??"NULL";
      }
    }
    box.append(t);
    if(!rows.length)box.append(node("p",["暂无记录","No records"],"empty"));
    return box;
  }
  async function home(){
    const {items,registration}=await api("/api/explore");
    if(registration==="open"){bindings.set(signup,["注册账号","Sign up"]);signup.textContent=bindings.get(signup)[+isEnglish()]}
    const search=input();search.type="search";search.placeholder=isEnglish()?"Search databases":"搜索数据库";
    const list=node("section");
    main.append(div(node("h1",access),node("code",String(items.length),"pill"),search),
      node("p",["免登录浏览公开数据。登录后可在自己的分支提交修改，发起合并申请。","Browse public data without signing in. Sign in to contribute from your own fork."]),list);
    function draw(){
      const q=search.value.trim().toLowerCase();list.replaceChildren();
      for(const p of items){
        const slug=p.owner+"/"+p.database;
        if(!(slug+" "+p.description).toLowerCase().includes(q))continue;
        const a=link("","/"+slug,"project");
        a.append(div(node("strong",slug),node("small",["公开","Public"],"pill"),node("code","⑂ main","push")),
          node("p",p.description||["浏览表数据与结构","Browse data and schema"]),node("small",p.license||["未声明许可证","License not specified"]));
        list.append(a);
      }
      if(!list.children.length)list.append(node("p",items.length?["没有匹配的数据库","No matches"]:["目前没有公开的数据库","No databases have been published yet"],"empty"));
    }
    search.oninput=draw;draw();
    main.append(div(link(signedIn?["进入个人工作台 →","Open dashboard →"]:["登录并参与协作 →","Sign in to contribute →"],signedIn?"/":"/login"),link("PollyDB Studio ↗","/admin","push")));
  }
  async function project(){
    const endpoint="/api/explore?repo="+encodeURIComponent(path.slice(1)),p=await api(endpoint);
    const tabs=div(),body=node("section"),select=node("select");
    select.setAttribute("aria-label","数据表 / Table");
    for(const t of p.tables)select.add(new Option(t.name,t.id));
    main.append(div(node("h1",p.owner+" / "+p.database),node("small",["公开","Public"],"pill"),node("code","⑂ main","push")),
      node("p",p.description),tabs,body);
    let mode=p.tables.length?"data":"about";
    const actions={};
    async function show(next,page=1){
      mode=next;const seq=++ticket;
      for(const [k,b] of Object.entries(actions))b.classList.toggle("on",k===mode);
      select.hidden=!["data","schema"].includes(mode);
      body.replaceChildren();
      if(mode==="about"){
        body.append(node("small",p.license||["未声明许可证","License not specified"]),node("pre",p.readme||p.description));return;
      }
      const t=p.tables[select.selectedIndex];
      if(mode==="schema"){
        body.append(grid([["字段","Column"],["类型","Type"],["主键","Primary key"],["非空","Required"]],
          t.columns.map(c=>[c.name,c.type,t.keys.includes(c.name)?"✓":"",c.required?"✓":""])));return;
      }
      const data=await api(endpoint+"&section="+mode+(mode==="data"?"&table="+select.value+"&page="+page:""));
      if(seq!==ticket)return;
      if(mode==="data"){
        const pager=div(node("code",["每页 25 行","25 rows per page"]));
        if(page>1)pager.append(btn(["上一页","Previous"],()=>show(mode,page-1)));
        pager.append(node("code",String(page)));
        if(data.more)pager.append(btn(["下一页","Next"],()=>show(mode,page+1)));
        body.append(grid(t.columns.map(c=>c.name),data.rows),pager);
      }else body.append(grid(mode==="history"?["Commit",["提交说明","Message"],["作者","Author"],["时间","Time"]]:
        [["合并申请","Pull request"],["作者","Author"],["状态","Status"],["时间","Time"]],
        data.items.map(([a,b,c,d])=>[a,b,c,new Date(Number(d)*(mode==="history"?1000:1)).toLocaleString()])));
    }
    for(const [key,label,visible] of [["data",["数据","Data"],p.tables.length],["schema",["结构","Schema"],p.tables.length],
      ["history",["提交历史","History"],p.history],["reviews",["合并申请","Pull requests"],p.reviews],["about","README",true]]){
      if(visible)tabs.append(actions[key]=btn(label,()=>show(key)));
    }
    select.className="push";tabs.append(select);
    select.onchange=()=>show(mode).catch(e=>notice(e.message,true));
    await show(mode);
    main.append(link(signedIn?["进入个人工作台 →","Open dashboard →"]:["登录并参与协作 →","Sign in to contribute →"],signedIn?"/":"/login"));
  }
  const send=data=>api("/api/signup",data);
  const userLabel=["用户名","Username"];
  async function registration(){
    const box=node("section","","narrow");main.replaceChildren(box);
    const token=location.hash.slice(1);
    if(token){
      const r=await send({op:"status",token});
      box.append(div(node("h2",r.user),node("small",status[r.status],"pill")));
      if(r.status==="pending"){
        secretLink(box,token);
        box.append(node("p",["管理员批准后，重新打开此链接设置密码。","After approval, open this link again to set a password."]),btn(["刷新进度","Check status"],registration));
      }else if(["approved","invited"].includes(r.status)){
        const pwd=input("","password"),repeat=input("","password");pwd.autocomplete=repeat.autocomplete="new-password";
        box.append(field(["设置密码 · 12–1024 字节","Password · 12–1024 bytes"],pwd),field(["确认密码","Confirm password"],repeat),
          btn(["激活账号","Activate account"],async()=>{
            if(pwd.value!==repeat.value)return notice(["两次密码不一致","Passwords differ"],true);
            await send({op:"activate",token,password:pwd.value});history.replaceState(null,"","/signup");
            location.replace("/login"+suffix);
          },"primary"));
      }else box.append(link(["返回登录","Sign in"],"/login"));
      return;
    }
    const {registration:mode}=await api("/api/explore");
    box.append(node("h1",mode==="open"?["注册账号","Sign up"]:["申请账号","Request an account"]));
    if(mode==="invite"){box.append(node("p",["仅限邀请，请使用管理员提供的专属链接。","Invitation only. Use the private link from your administrator."]));return}
    const name=input(),reason=node("textarea");name.autocomplete="username";reason.maxLength=500;
    box.append(field(userLabel,name),node("small",["仅限字母、数字、下划线和短横线","Use letters, digits, underscores or hyphens."]));
    const pwd=input("","password"),repeat=input("","password");
    pwd.autocomplete=repeat.autocomplete="new-password";
    box.append(field(["密码 · 12–1024 字节","Password · 12–1024 bytes"],pwd),field(["确认密码","Confirm password"],repeat));
    if(mode==="open")box.append(node("p",["注册后自动登录，可读取整个数据库和已有文件，在自己的 Fork 中编辑、上传并提交 PR。新建独立数据库需审批。","Sign up to read the full database and files, edit and upload to your fork, and submit PRs. Creating a separate database requires approval."]));
    if(mode==="review")box.append(field(["申请说明","Application note"],reason),
      node("small",["审核通过后，使用此用户名和密码直接登录。","Once approved, sign in with this username and password."]));
    name.name="user";pwd.name="password";repeat.name="confirmation";
    name.required=pwd.required=repeat.required=true;
    const form=node("form"),submit=node("button",mode==="open"?["注册","Sign up"]:["提交申请","Apply"],"primary");
    form.append(...box.childNodes,submit);box.append(form);
    async function apply(){
      if(pwd.value!==repeat.value)return notice(["两次密码不一致","Passwords differ"],true);
      const r=await send({op:"apply",user:name.value.trim(),password:pwd.value,reason:reason.value});
      if(r.status==="active"){
        try{await api("/api/login",{user:r.user,password:pwd.value});location.replace("/"+suffix)}
        catch{location.replace("/login"+suffix)}
        finally{pwd.value=repeat.value=""}
        return;
      }
      pwd.value=repeat.value="";
      box.replaceChildren(node("h1",["申请已提交","Application submitted"]),div(node("strong",r.user),node("small",status.pending,"pill")),
        node("p",["你可以关闭此页面。管理员批准后，请在 7 天内使用申请时的密码首次登录。","You can close this page. Sign in with your chosen password within 7 days of approval."]),
        link(["前往登录","Sign in"],"/login","primary"));
    }
    form.onsubmit=async event=>{
      event.preventDefault();
      if(submit.disabled)return;
      submit.disabled=true;notice("");
      try{await apply()}catch(error){notice(error.message,true)}finally{submit.disabled=false}
    };
  }
  async function dashboard(){
    document.title="PollyHub · Dashboard";
    const info=await api("/api/dashboard");
    const {user,role,database,owner,main:upstream,fork,requests,comparison,commits}=info;
    const mine="/?fork=mine",review=mine+"#review";
    const phases={pending:["待审核","Pending"],approved:["已批准","Approved"],changes:["需修改","Changes requested"],
      merged:["已合并","Merged"],rejected:["已驳回","Rejected"],withdrawn:["已撤回","Withdrawn"],outdated:["版本已更新","Outdated"]};
    const roles={sysadmin:["系统管理员","System admin"],admin:["数据库管理员","Database admin"],reader:["只读用户","Reader"],writer:["读写用户","Writer"]};
    const date=ms=>ms>0?new Date(ms).toLocaleString():"—";
    const hash=id=>node("code",id?.slice(0,10)||"—");
    const pending=requests.filter(r=>["pending","changes","approved"].includes(r.status));
    const current=fork&&pending.find(r=>r.head===fork.head);
    const prURL=r=>mine+"&pr="+r.id+"#review";
    const project=owner+" / "+database;
    const header=div(node("h1",["个人工作台","Dashboard"]),node("strong",user,"push"),node("small",roles[role],"pill"),
      btn(["刷新","Refresh"],dashboard));
    if(["sysadmin","admin"].includes(role)){
      header.append(Object.assign(link("PollyDB Studio ↗","/admin"),{target:"_blank",rel:"noopener"}));
    }
    const card=node("section","","forkCard");
    card.append(div(node("h2",user+" / "+database),node("small",fork?"Fork": ["尚未创建 Fork","No fork yet"],"pill")));
    const upstreamLine=div(node("small",["上游","Upstream"]),link(project,"/?view=data"),node("code","main"),hash(upstream),
      node("small",info.visibility==="public"?["公开","Public"]:["私有","Private"]));
    card.append(upstreamLine);
    if(!fork){
      card.append(node("p",info.allowFork?
        ["从 main 创建个人分支。在 Fork 中编辑和提交，再通过合并申请交给管理员审核。","Fork main to edit and commit on your own branch, then submit a pull request for review."]:
        ["管理员已关闭新 Fork。你仍可浏览上游数据。","New forks are disabled. You can still browse upstream."]));
      const controls=div(link(["浏览 main","Browse main"],"/?view=data"));
      if(info.allowFork)controls.append(btn(["创建 Fork","Create fork"],async()=>{
        await api("/api/branch",{head:upstream,branch:"main"});
        await dashboard();
      },"primary"));
      card.append(controls);
    }else{
      const delta=comparison?comparison.ahead===0&&comparison.behind===0?["与 main 同步","Up to date with main"]:
        ["领先 "+comparison.ahead+" · 落后 "+comparison.behind,"Ahead "+comparison.ahead+" · Behind "+comparison.behind]:
        ["历史不完整，无法统计","Incomplete history · counts unavailable"];
      const actions=div(link(["打开我的 Fork","Open my fork"],mine,"primary"),link(["分支图谱","Graph"],mine+"&view=graph"),
        link(["提交历史","History"],mine+"&view=history"));
      if(current)actions.append(link(["查看当前申请","View current PR"],prURL(current),"push"));
      else if(info.allowPR&&comparison?.ahead!==0)actions.append(link(["提交合并申请","New pull request"],review,"push"));
      card.append(div(node("small",["当前版本","Current version"]),hash(fork.head),node("strong",delta)),actions);
      if(!info.allowPR)card.append(node("small",["管理员已暂停接收新申请。","New pull requests are disabled."]));
    }
    const reviews=node("section"),history=node("section");
    const all=node("select"),body=node("div");
    all.className="push";all.setAttribute("aria-label","PR status");
    for(const [id,label] of [["all",["全部","All"]],["open",["进行中","Open"]],["closed",["已结束","Closed"]]]){
      const option=node("option",label);option.value=id;all.add(option);
    }
    function render(){
      body.replaceChildren();
      for(const r of requests){
        if(all.value!=="all"&&(all.value==="open")!==pending.includes(r))continue;
        const item=node("article");
        item.append(div(fork?link(r.title,prURL(r)):node("strong",r.title),node("small",phases[r.status]||r.status,"pill push")),
          div(hash(r.head),node("small",date(r.updated)),node("small",r.unresolved?
            [r.unresolved+" 条未解决讨论",r.unresolved+" unresolved threads"]:"")));
        if(r.note)item.append(node("p",r.note));
        body.append(item);
      }
      if(!body.children.length)body.append(node("p",["暂无合并申请","No pull requests"],"empty"));
    }
    all.onchange=render;render();
    reviews.append(div(node("h2",["我的合并申请","My pull requests"]),node("code",pending.length+" / "+requests.length,"pill"),all),body);
    history.append(div(node("h2",["Fork 最近提交","Recent fork commits"])));
    for(const c of commits){
      const item=node("article"),row=div(hash(c.id),node("small",c.author),node("small",date(c.at),"push"));
      if(c.unique)row.append(node("small",["仅 Fork","Fork only"],"pill"));
      item.append(row,node("p",c.message));history.append(item);
    }
    if(!commits.length)history.append(node("p",["暂无提交","No commits yet"],"empty"));
    const cols=div(reviews,history);cols.className="cols";
    const picker=node("select");
    picker.id="hubDatabase";
    for(const d of info.databases){
      const option=node("option",d.name);
      option.value=d.name;
      picker.add(option);
    }
    picker.value=database;
    picker.onchange=()=>location.assign("/?db="+encodeURIComponent(picker.value));
    header.insertBefore(picker,header.children[1]);
    main.replaceChildren(header,card,cols);
    await databasePanel(main,false);
  }
  return (personal?dashboard:path==="/signup"?registration:["/","/explore"].includes(path)?home:project)();
}
