export async function hubPages({$,main,root,embedded,path,route,routes,signedIn,viewer,personal,api,btn,link,field,input,node,div,notice,status,secretLink,databasePanel,bindings,isEnglish}){
  const dbParam=new URLSearchParams(location.search).get("db");
  const suffix=dbParam?"?db="+encodeURIComponent(dbParam):"";
  let ticket=0,stopLive,stopSavingPosition;
  const access=["公开数据库","Public databases"];
  const login=link(["登录","Sign in"],"/login"),signup=link(["申请账号","Sign up"],"/signup");
  if($("hubPrimary")){
    $("hubPrimary").append(link(["探索","Explore"],"/explore"));
    if(personal)$("nav").append(link(["浏览数据","Browse data"],"/?view=data"),btn(["退出","Sign out"],async()=>{
      await api("/api/logout",{});location.replace("/");
    }));
    else if(signedIn)$("nav").append(link(["个人工作台","Dashboard"],"/","primary"));
    else $("nav").append(login,signup);
    if(signedIn)$("nav").append(link(["通知","Notifications"],"/notifications"));
  }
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
  function modal(title){
    const box=node("dialog","","hubDialog"),content=node("div"),close=btn(["关闭","Close"],()=>box.close());
    close.className="push";
    box.append(div(node("h2",title),close),content);
    (embedded?root:document.body).append(box);
    box.onclose=()=>box.remove();
    box.showModal();
    return {box,content,close};
  }
  const signIn=()=>link(["登录参与讨论","Sign in to participate"],
    "/login?returnTo="+encodeURIComponent(location.pathname+location.search),"primary");
  const listStates=[["open",["开放","Open"]],["closed",["已关闭","Closed"]],["all",["全部","All"]]];
  function listToolbar(state,q,urlFor,searchLabel,navigate=url=>location.assign(url)){
    const filters=div();
    for(const [value,text] of listStates){
      const item=link(text,urlFor(value,q),value===state?"primary":"");
      if(value===state)item.setAttribute("aria-current","true");
      filters.append(item);
    }
    const search=input(q,"search");
    search.maxLength=120;
    search.setAttribute("aria-label",searchLabel[+isEnglish()]);
    const form=node("form","","listSearch");
    form.onsubmit=e=>{
      e.preventDefault();
      navigate(urlFor(state,search.value));
    };
    const submit=node("button",["搜索","Search"]);
    submit.type="submit";
    form.append(search,submit);
    const toolbar=div(filters,form);
    toolbar.classList.add("listToolbar");
    return toolbar;
  }
  const dateTime=at=>new Date(at).toLocaleString();
  const issueState=state=>state==="closed"?["已关闭","Closed"]:["开放","Open"];
  const eventNames={
    create:["创建了 Issue","opened an issue"],edit:["编辑了 Issue","edited an issue"],
    comment:["发表了评论","commented"],close:["关闭了 Issue","closed an issue"],reopen:["重新打开了 Issue","reopened an issue"],
    pending:["提交了 PR","opened a pull request"],reply:["回复了评论","replied"],
    approved:["批准了 PR","approved a pull request"],changes:["要求修改 PR","requested changes"],rejected:["拒绝了 PR","rejected a pull request"],
    withdrawn:["撤回了 PR","withdrew a pull request"],resubmit:["重新提交了 PR","resubmitted a pull request"],
    merged:["合并了 PR","merged a pull request"],migration:["迁移了 PR","migrated a pull request"],
    reviewers:["更新了 Reviewer","updated reviewers"],synchronized:["更新了 PR 的提交","updated pull request commits"],base_updated:["更新了 PR 的目标版本","updated the pull request base"]
  };
  function watchControl(database,slug){
    const query=new URLSearchParams({db:database,repo:slug});
    const endpoint="/api/watch?"+query;
    let watched=false;
    const button=btn("Watch",async()=>{
      const result=await api(endpoint,{watching:!watched});
      paint(result.watching);
    },"outline");
    button.disabled=true;
    function paint(value){
      watched=value===true;
      const label=watched?["已关注 · 取消","Watching · Unwatch"]:["关注","Watch"];
      bindings.set(button,label);
      button.textContent=label[+isEnglish()];
      button.setAttribute("aria-pressed",String(watched));
    }
    paint(false);
    api(endpoint).then(result=>{paint(result.watching);button.disabled=false},()=>{button.hidden=true});
    return button;
  }
  function issueEditor(record,save,onSaved){
    const {content,close,box}=modal(record?["编辑 Issue","Edit issue"]:["新建 Issue","New issue"]);
    const title=input(record?.title||""),description=node("textarea"),error=node("p","","error");
    title.maxLength=160;title.required=true;description.maxLength=12000;
    description.value=record?.description||"";
    const submit=btn(record?["保存","Save"]:["创建","Create"],async()=>{
      if(!title.value.trim()){error.textContent=isEnglish()?"A title is required.":"请填写标题。";return}
      close.disabled=true;
      try{
        const result=await save({title:title.value,description:description.value});
        box.close();
        await onSaved(result);
      }catch(e){error.textContent=e.message}
      finally{close.disabled=false}
    },"primary");
    content.append(field(["标题","Title"],title),field(["说明","Description"],description),error,submit);
    title.focus();
  }
  async function issuePage(panel,target,number,navigate,refresh,current,returnTo){
    const params=target.searchParams,base=path+"/issues";
    const slug=path.slice(1),database=route.db;
    const endpoint="/api/issues?"+new URLSearchParams({db:database,repo:slug});
    const urlFor=(state,page,q)=>{
      const args=new URLSearchParams({state});
      if(page>1)args.set("page",page);
      if(q)args.set("q",q);
      return base+"?"+args;
    };
    const options=new URLSearchParams({state:params.get("state")||"open",page:params.get("page")||"1"});
    if(number)options.set("number",number);
    if(params.has("q"))options.set("q",params.get("q"));
    const data=await api(endpoint+"&"+options);
    if(!current())return;
    const write=body=>api(endpoint,body);
    if(number){
      document.title="#"+number+" "+data.title+" · "+slug+" · PollyHub";
      panel.append(link(["返回 Issues 列表","Back to Issues"],returnTo),
        node("h1",data.title+" #"+number),div(node("small",issueState(data.state),"pill"),
        node("span",data.user),node("small",dateTime(data.created))));
      if(data.description)panel.append(node("p",data.description,"issueText"));
      if(data.canManage){
        const state=data.state==="open"?"close":"reopen";
        panel.append(div(btn(["编辑","Edit"],()=>issueEditor(data,value=>write({op:"edit",number,version:data.version,...value}),refresh)),
          btn(state==="close"?["关闭 Issue","Close issue"]:["重新打开","Reopen"],async()=>{
            await write({op:state,number,version:data.version});
            await refresh();
          })));
      }
      for(const event of data.events){
        const article=node("article");
        article.append(div(node("strong",event.user),node("span",eventNames[event.kind]||event.kind),node("small",dateTime(event.at),"push")));
        if(event.body)article.append(node("p",event.body,"issueText"));
        panel.append(article);
      }
      if(signedIn){
        const comment=node("textarea");
        comment.maxLength=6000;
        comment.placeholder=isEnglish()?"Use @username to mention someone":"使用 @用户名 提及他人";
        panel.append(field(["评论","Comment"],comment),btn(["发表评论","Comment"],async()=>{
          await write({op:"comment",number,body:comment.value});
          await refresh();
        },"primary"));
      }else panel.append(signIn());
      return;
    }
    document.title="Issues · "+slug+" · PollyHub";
    const filter=options.get("state"),q=params.get("q")||"";
    const title=div(node("h1","Issues"),node("small",["开放 "+data.open,data.open+" open"],"pill"));
    const actions=div();
    actions.classList.add("issueActions");
    if(signedIn){
      actions.append(watchControl(database,slug),
        btn(["新建 Issue","New issue"],()=>issueEditor(null,value=>write({op:"create",...value}),result=>current()&&navigate(base+"/"+result.number+target.search)),"primary"));
    }else actions.append(signIn());
    panel.append(div(title,actions));
    if(data.visibility==="public")
      panel.append(node("p",["此库的 Issue 和评论可公开浏览。","Issues and comments in this database are public."]));
    panel.append(listToolbar(filter,q,(state,term)=>urlFor(state,1,term),["搜索 Issue","Search Issues"],navigate));
    if(!data.items.length)panel.append(node("p",["没有符合条件的 Issue","No matching issues"],"empty"));
    for(const issue of data.items){
      const article=node("article");
      article.append(div(link("#"+issue.number+" "+issue.title,base+"/"+issue.number+target.search),node("small",issueState(issue.state),"pill")),
        div(node("span",issue.user),node("small",dateTime(issue.updated)),node("small",[issue.comments+" 条评论",issue.comments+" comments"])));
      panel.append(article);
    }
    if(data.page>1||data.more){
      const pager=div();
      if(data.page>1)pager.append(link(["上一页","Previous"],urlFor(filter,data.page-1,q)));
      if(data.more)pager.append(link(["下一页","Next"],urlFor(filter,data.page+1,q)));
      panel.append(pager);
    }
  }
  async function pullPage(panel,target,pull,navigate,current,returnTo){
    const params=target.searchParams,branch=params.get("ref")||"main";
    const state=listStates.some(([value])=>value===params.get("state"))?params.get("state"):"all";
    const search=(params.get("q")||"").trim().slice(0,120);
    const options={state:state==="all"?null:state,q:search};
    const href=(id="",filter=options)=>routes.url(path,branch,"reviews",id,filter);
    const query=new URLSearchParams({repo:path.slice(1),db:route.db,branch,section:"reviews"});
    if(pull)query.set("pull",pull);
    let data;
    if(signedIn){
      try{data=await api("/api/project?"+query)}
      catch(e){if(branch!=="main"||![401,403].includes(e.status))throw e}
    }
    data??=await api("/api/explore?"+query);
    if(!current())return;
    if(pull){
      panel.append(link(["返回合并申请列表","Back to pull requests"],returnTo));
      const item=data.items[0];
      if(!item){panel.append(node("p",["没有符合条件的合并申请","No matching pull requests"],"empty"));return}
      const [title,author,status,at,number]=item;
      panel.append(div(node("h1","#"+number+" "+title),node("small",status,"pill")),
        div(link(author,"/"+encodeURIComponent(author)+"/"),node("small",at?dateTime(Number(at)):"—")));
      return;
    }
    panel.append(listToolbar(state,search,(value,q)=>href("",{state:value==="all"?null:value,q}),["搜索合并申请","Search pull requests"],navigate));
    const term=search.toLowerCase();
    const items=data.items.filter(([title,author,status,,number])=>{
      const closed=["merged","rejected","withdrawn","outdated"].includes(status);
      return (state==="all"||closed===(state==="closed"))&&
        (!term||[title,author,"#"+number].some(value=>String(value).toLowerCase().includes(term)));
    });
    if(!items.length){
      panel.append(node("p",["没有符合条件的合并申请","No matching pull requests"],"empty"));return;
    }
    panel.append(grid([["合并申请","Pull request"],["作者","Author"],["状态","Status"],["时间","Time"]],
      items.map(([title,author,status,at,number,,src])=>[
        link("#"+number+" "+title+(src?" · "+src.owner+"/"+src.database+" → main":""),path+"/pulls/"+number+target.search),
        link(author,"/"+encodeURIComponent(author)+"/"),status,at?dateTime(Number(at)):"—"
      ])));
  }
  function discussionPanel(container,navigate,scrollHost){
    const tabs=document.querySelector(".projectTabs"),content=node("div");
    const issuesTab=tabs.querySelector('[data-project-tab="issues"]');
    const pullsTab=tabs.querySelector('[data-project-tab="reviews"]');
    container.replaceChildren(content);
    let revision=0,view,targetURL,stopReviews;
    const scroll=()=>scrollHost?[scrollHost.scrollLeft,scrollHost.scrollTop]:[scrollX,scrollY];
    const lists={issues:issuesTab.pathname+issuesTab.search,reviews:pullsTab.pathname+pullsTab.search};
    const storageKey="pollyhub-discussions:"+JSON.stringify([viewer||"",path]);
    const positions=new Map();
    function discussionRoute(url){
      if(url.origin!==location.origin)return null;
      const selected=routes.parse(url.pathname);
      return selected?.base===path&&["issues","reviews"].includes(selected.tab)?selected:null;
    }
    try{
      const saved=JSON.parse(sessionStorage.getItem(storageKey));
      for(const tab of ["issues","reviews"]){
        const url=new URL(saved?.lists?.[tab]||lists[tab],location.origin);
        const selected=discussionRoute(url);
        if(selected?.tab===tab&&!selected.id)lists[tab]=url.pathname+url.search;
      }
      for(const [url,position] of saved?.positions||[])positions.set(url,position);
    }catch{ /* Keep working when browser storage is unavailable. */ }
    function saveList(){
      if(view){
        const [x,y]=scroll(),{url,panel}=view,grid=panel.querySelector(".grid");
        positions.delete(url);
        positions.set(url,{x,y,top:grid?.scrollTop,left:grid?.scrollLeft,draft:panel.querySelector(".listSearch input")?.value});
      }
      if(positions.size>16)positions.delete(positions.keys().next().value);
      try{sessionStorage.setItem(storageKey,JSON.stringify({lists,positions:[...positions]}))}
      catch{ /* The in-page list memory still works. */ }
    }
    async function draw(target,refreshing=false){
      const selected=discussionRoute(target);
      if(!selected)return;
      const seq=++revision,current=()=>seq===revision;
      if(!refreshing){saveList();view=null}
      targetURL=target;
      const active=selected.tab;
      if(active==="reviews"){
        stopReviews??=window.pollyLive?.(route.db,()=>targetURL&&draw(targetURL,true));
      }else{
        stopReviews?.();
        stopReviews=null;
      }
      if(!selected.id)lists[active]=target.pathname+target.search;
      else if(["state","q","page","ref"].some(key=>target.searchParams.has(key))){
        const params=target.searchParams;
        lists[active]=routes.url(path,active==="reviews"?params.get("ref")||"main":"main",active,"",
          {state:params.get("state"),q:params.get("q"),page:active==="issues"?params.get("page"):null});
      }
      for(const [tab,item] of [["issues",issuesTab],["reviews",pullsTab]]){
        const remembered=new URL(lists[tab],location.origin);
        const ref=target.searchParams.get("ref");
        if(ref&&ref!=="main")remembered.searchParams.set("ref",ref);
        else remembered.searchParams.delete("ref");
        item.href=remembered.href;
      }
      document.title=(active==="issues"?"Issues":isEnglish()?"Pull requests":"合并申请")+" · "+path.slice(1)+" · PollyHub";
      const panel=node("section"),returnTo=lists[active];
      if(!refreshing)content.replaceChildren(node("section",["正在加载…","Loading…"]));
      const refresh=()=>current()&&draw(target,true);
      try{
        if(active==="issues")await issuePage(panel,target,selected.id?Number(selected.id):null,navigate,refresh,current,returnTo);
        else await pullPage(panel,target,selected.id,navigate,current,returnTo);
      }catch(error){
        if(!current())return;
        panel.replaceChildren(node("p",error.message),btn(["重试","Retry"],refresh));
      }
      if(!current())return;
      if(refreshing)saveList();
      const url=new URL(target);
      url.searchParams.sort();
      const key=url.pathname+url.search,search=panel.querySelector(".listSearch input");
      view=!selected.id&&search?{url:key,panel}:null;
      const position=view&&positions.get(key);
      const [x,y]=scroll(),pos=position||(refreshing?{x,y}:{x:0,y:0});
      content.replaceChildren(panel);
      if(position){
        if(typeof position.draft==="string")search.value=position.draft;
        const grid=panel.querySelector(".grid");
        if(grid){grid.scrollTop=position.top||0;grid.scrollLeft=position.left||0}
      }
      if(x!==pos.x||y!==pos.y){
        if(scrollHost)scrollHost.scrollTo(pos.x,pos.y);
        else window.scrollTo(pos.x,pos.y);
      }
      saveList();
    }
    function followDiscussion(event){
      if(event.defaultPrevented||event.button||event.metaKey||event.ctrlKey||event.shiftKey||event.altKey)return;
      const anchor=event.target.closest?.("a[href]");
      if(!anchor||anchor.target||anchor.hasAttribute("download")||!discussionRoute(new URL(anchor.href)))return;
      event.preventDefault();
      void navigate(anchor.href);
    }
    container.addEventListener("click",followDiscussion);
    window.addEventListener("pagehide",saveList);
    return {draw,hide(){
      if(!targetURL)return;
      saveList();
      stopReviews?.();stopReviews=null;
      targetURL=null;view=null;revision++;
    }};
  }
  async function inbox(){
    document.title="Notifications · PollyHub";
    let onlyUnread=new URLSearchParams(location.search).get("unread")==="1",page=1;
    const endpoint="/api/notifications";
    async function draw(){
      const data=await api(endpoint+"?"+new URLSearchParams({unread:onlyUnread?"1":"0",page}));
      const panel=node("section");
      const title=div(node("h1",["通知","Notifications"]),node("small",["未读 "+data.unread,data.unread+" unread"],"pill"));
      title.append(btn(["刷新","Refresh"],draw,"push"));
      const readAll=btn(["全部标为已读","Mark all as read"],async()=>{await api(endpoint,{op:"read-all"});page=1;await draw()});
      readAll.disabled=!data.unread;
      title.append(readAll);
      panel.append(title,div(
        btn(["全部","All"],async()=>{onlyUnread=false;page=1;await draw()},onlyUnread?"":"on"),
        btn(["未读","Unread"],async()=>{onlyUnread=true;page=1;await draw()},onlyUnread?"on":"")
      ));
      if(!data.items.length)panel.append(node("p",onlyUnread?["没有未读通知","No unread notifications"]:["暂无通知","No notifications"],"empty"));
      for(const item of data.items){
        const article=node("article"),name=link(item.project+" #"+item.number+" "+item.title,item.href);
        if(item.unread)name.onclick=async e=>{
          if(e.button||e.metaKey||e.ctrlKey||e.shiftKey||e.altKey)return;
          e.preventDefault();
          try{await api(endpoint,{op:"read",id:item.id})}catch{}
          location.assign(item.href);
        };
        const row=div(name,node("small",item.type==="issue"?"Issue":"PR","pill"));
        if(item.reason==="mention")row.append(node("small",["提及你","Mentioned you"],"pill"));
        if(item.reason==="assignment")row.append(node("small",["请你评审","Review requested"],"pill"));
        if(item.unread)row.append(node("small",["未读","Unread"],"pill"));
        row.append(btn(item.unread?["标为已读","Mark as read"]:["标为未读","Mark as unread"],async()=>{
          await api(endpoint,{op:item.unread?"read":"unread",id:item.id});
          await draw();
        },"push"));
        article.append(row,div(node("strong",item.user),node("span",eventNames[item.action]||item.action),node("small",dateTime(item.at))));
        panel.append(article);
      }
      const pager=div();
      if(page>1)pager.append(btn(["上一页","Previous"],async()=>{page--;await draw()}));
      if(data.more)pager.append(btn(["下一页","Next"],async()=>{page++;await draw()}));
      panel.append(pager);
      const subscriptions=node("section");
      subscriptions.append(node("h2",["关注的数据库","Watched databases"]));
      if(!data.watched?.length)subscriptions.append(node("p",["暂无关注的数据库","No watched databases"],"empty"));
      for(const item of data.watched||[]){
        const slug=item.owner+"/"+item.database,query=new URLSearchParams({db:item.database,repo:slug});
        subscriptions.append(div(link(slug,"/"+slug),btn(["取消关注","Unwatch"],async()=>{
          await api("/api/watch?"+query,{watching:false});
          await draw();
        },"push")));
      }
      main.replaceChildren(panel,subscriptions);
    }
    return draw();
  }

  function copyLine(label,value){
    const text=node("code",value);
    const copy=btn(["复制","Copy"],async()=>{
      try{await navigator.clipboard.writeText(value)}
      catch{
        const range=document.createRange();range.selectNodeContents(text);
        const selection=getSelection();selection.removeAllRanges();selection.addRange(range);
        if(!document.execCommand("copy")){
          bindings.set(copy,["请手动复制","Copy manually"]);copy.textContent=bindings.get(copy)[+isEnglish()];return;
        }
      }
      bindings.set(copy,["已复制","Copied"]);copy.textContent=bindings.get(copy)[+isEnglish()];
    });
    const line=node("div","","copyLine");line.append(node("small",label),div(text,copy));return line;
  }
  function connect(p){
    const {content}=modal(["连接数据库","Connect to database"]);
    if(!p.connection){
      content.append(node("p",["请使用有数据库权限的账号登录，查看 PostgreSQL 和 Polly CLI 连接方式。","Sign in with database access for PostgreSQL and Polly CLI instructions."]),link(["登录","Sign in"],"/login","primary"));
      return;
    }
    const {host,pg,repo,user}=p.connection;
    if(!pg&&!repo){
      content.append(node("p",["此站点未提供数据库直连地址。","This site has no direct database endpoints configured."]));
      return;
    }
    content.append(node("p",["直连数据库需要相应的授权。","Direct database access requires a database grant."]));
    if(pg){
      content.append(node("h3","PostgreSQL · psql"),
        copyLine(["连接命令，按提示输入密码","Connect and enter your password when prompted"],
          "psql -h "+host+" -p "+pg+" -U "+user+" -d "+p.database+" -W"),
        copyLine(["连接 URI（不含密码）","Connection URI without password"],"postgresql://"+user+"@"+host+":"+pg+"/"+p.database),
        copyLine(["连接后切换到当前分支","Select this branch after connecting"],'SWITCH BRANCH "' +p.branch.replaceAll('"','""')+'";'));
    }
    if(repo){
      content.append(node("h3","Polly CLI"),
        node("p",["使用个人访问令牌设置环境变量 POLLYHUB_TOKEN。请勿将令牌写入命令或分享链接。","Set POLLYHUB_TOKEN using your personal access token. Keep tokens out of commands and shared links."]),
        copyLine(["仓库地址","Repository URL"],repo),
        copyLine(["对比 main 和所选版本","Compare main to this revision"],"polly remote compare "+repo+" main..."+p.head));
    }
  }
  function mixedSyncReview({box,content,close,endpoint,plan,done}){
    const host=node("section");
    content.append(host);
    const schemaChoices=Object.create(null),choices=Object.create(null);
    let reviewed=plan.mixed,original=reviewed.revision,busy=false;
    const observed={head:plan.head,main:plan.main};
    const heading=[["对象","Object"],["共同版本","Common version"],["我的 Fork","My fork"],["上游","Upstream"],["选择","Resolution"]];
    function picker(values,key,changed,allowed){
      const select=node("select");
      for(const [value,label] of [["",["选择","Choose"]],["TARGET",["保留 Fork","Keep fork"]],["SOURCE",["采用上游","Use upstream"]]]){
        if(value&&allowed?.length&&!allowed.includes(value))continue;
        const option=node("option",value&&allowed?.length===1?
          ["按所选结构舍弃此值","Discard this value using the selected schema"]:label);
        option.value=value;select.add(option);
      }
      select.value=values[key]||"";
      select.onchange=()=>{values[key]=select.value;changed()};
      return select;
    }
    function draw(){
      const schema=reviewed.schema||[],rows=reviewed.rows||[];
      const errors=node("p","","syncError");
      const unresolved=schema.some(change=>change.conflict&&!schemaChoices[change.key]);
      host.replaceChildren(node("h3",["结构差异","Schema changes"]));
      if(schema.length)host.append(grid(heading,schema.map(change=>[
        [change.table,change.field].filter(Boolean).join(" · "),change.base||"—",change.local||"—",change.upstream||"—",
        change.conflict?picker(schemaChoices,change.key,()=>{
          original="";
          for(const key of Object.keys(choices))delete choices[key];
          draw();
        }):["随三方合并自动处理","Merged automatically"][+isEnglish()]
      ])));
      if(reviewed.blocked){
        const reasons={
          "Base schema is unavailable":["共同版本的 Schema 无法从快照或日志恢复。可先备份 Fork，再从有记录的版本重新分叉。","The common schema could not be recovered from snapshots or the journal."],
          "Ambiguous historical schema":["同一提交对应多个 Schema，无法安全确定共同版本。","Multiple schemas were published at the same common commit."],
          "Unsupported catalog objects":["此库包含暂不支持混合合并的目录对象。","Some catalog objects do not support mixed merge."],
          "Too many conflicts for one review":["冲突数超过单次评审上限。","Too many conflicts for one review."]
        };
        host.append(node("p",reasons[reviewed.blocked]||reviewed.blocked,"error"));
      }
      if(unresolved||!original){
        const refresh=btn(["预览数据冲突","Preview data conflicts"],async()=>{
          if(busy)return;
          busy=true;close.disabled=refresh.disabled=true;
          try{
            const result=await api(endpoint,{op:"sync-preview",schemaChoices});
            if(result.head!==observed.head||result.main!==observed.main||!result.mixed)
              throw Error(isEnglish()?"Heads changed. Reopen the preview.":"两侧提交已变化，请关闭并重新预览。");
            reviewed=result.mixed;original=reviewed.revision;draw();
          }catch(error){errors.textContent=error.message}
          finally{busy=false;close.disabled=false}
        });
        refresh.disabled=unresolved;
        host.append(errors,refresh);
        return;
      }
      if(reviewed.blocked)return;
      host.append(node("h3",["数据冲突","Data conflicts"]));
      function check(){apply.disabled=busy||rows.some(row=>!choices[row.key])}
      if(rows.length)host.append(grid(heading,rows.map(row=>[
        [row.table||["文件或记录","File or record"][+isEnglish()],row.field,row.key.slice(0,18)].filter(Boolean).join(" · "),
        row.base||"—",row.local||"—",row.upstream||"—",picker(choices,row.key,check,row.allowed)
      ])));
      else host.append(node("p",["没有数据冲突。双方不冲突的数据改动会一起保留。","No data conflicts. Non-conflicting edits from both sides are retained."]));
      const apply=btn(["确认同步","Confirm sync"],async()=>{
        if(busy)return;
        busy=true;close.disabled=true;check();
        try{
          await api(endpoint,{op:"sync-apply",...observed,schemaRevision:original,schemaChoices,choices});
          box.close();
          notice(["已同步上游","Upstream merged"]);
          await done();
        }catch(error){errors.textContent=error.message}
        finally{busy=false;close.disabled=false;check()}
      },"primary");
      check();
      host.append(errors,apply);
    }
    draw();
  }

  function syncButton(database,done,maySync=()=>true,independent=false){
    return btn(["同步上游","Sync upstream"],async()=>{
      if(!maySync())return;
      const endpoint=(independent?"/api/database-fork":"/api/sync")+"?db="+encodeURIComponent(database);
      const plan=await api(endpoint,independent?{op:"sync-preview"}:undefined);
      if(!maySync())return;
      const {box,content,close}=modal(["同步上游","Sync upstream"]);
      content.append(div(node("code","main · "+plan.main.slice(0,10)),node("span","→"),node("strong",["我的 Fork","My fork"]),node("code",plan.head.slice(0,10))));
      if(plan.current){
        content.append(node("p",["我的 Fork 已包含 main 的最新提交。","Your fork already contains the latest main commit."]));return;
      }
      if(plan.mixed){
        content.append(node("p",["同步会一次性更新此 Fork 的 main。","Sync updates this fork’s main in one commit."]));
        return mixedSyncReview({box,content,close,endpoint,plan,done});
      }
      if(independent)content.append(node("p",["同步会更新此 Fork 的 main。","Sync updates this fork’s main."]));
      const choices={},errors=node("p","","syncError");
      let schemaChoice;
      if(plan.schema){
        const schema=plan.schema;
        content.append(node("h3",["结构差异","Schema changes"]));
        if(schema.changes.length)content.append(grid(
          [["对象","Object"],["当前 Fork","Current fork"],["上游","Upstream"]],
          schema.changes.map(change=>[change.path,change.before||"—",change.after||"—"])));
        else content.append(node("p",["目录元数据不同，表和字段摘要相同。","Catalog metadata differs. Table and column summaries match."]));
        if(!schema.choices.length){
          content.append(node("p",schema.extraBranches?
            ["Fork 有其他分支，不能替换共享 Schema。","Other fork branches share this schema. Replacement is unavailable."]:
            ["两边的数据改动无法安全合并，暂不能同步。","The data changes cannot be combined safely with a schema choice."]));
          return;
        }
        schemaChoice=node("select");
        schemaChoice.add(new Option(isEnglish()?"Choose the schema to keep":"选择保留哪一侧的 Schema",""));
        for(const side of schema.choices)schemaChoice.add(new Option(
          side==="source"?(isEnglish()?"Use upstream schema":"使用上游 Schema"):(isEnglish()?"Keep fork schema":"保留 Fork Schema"),side));
        schemaChoice.onchange=()=>check();
        content.append(field(["同步后的 Schema","Schema after sync"],schemaChoice));
      }
      if(!independent)content.append(link(["查看分支差异 ↗","Compare branches ↗"],"/?"+new URLSearchParams({db:database,fork:"mine",view:"diff",from:plan.main,to:plan.head})));
      if(plan.conflicts.length){
        content.append(node("strong",[plan.conflicts.length+" 处冲突，请逐项选择要保留的版本。",plan.conflicts.length+" conflicts. Choose which version to keep for each."]));
        for(const c of plan.conflicts){
          const row=node("article"),pick=node("select");
          for(const [key,title] of [["",["请选择","Choose a version"]],["TARGET",["保留我的版本","Keep my version"]],["SOURCE",["使用上游版本","Use upstream version"]]]){
            const o=node("option",title);o.value=key;pick.add(o);
          }
          const values=node("div","","cols");
          for(const [side,v] of [[["我的 Fork","My fork"],c.local],["main",c.upstream]]){
            const pane=node("div");pane.append(node("small",side),node("pre",v||"—"));values.append(pane);
          }
          row.append(div(node("strong",c.table||["文件或记录","File or record"]),node("code",c.key.slice(0,18)),pick),values);
          pick.onchange=()=>{choices[c.key]=pick.value;check()};
          content.append(row);
        }
      }else if(!plan.schema)content.append(node("p",["未发现冲突，可安全合并上游提交。","No conflicts found. Ready to merge upstream changes."]));
      const apply=btn(["确认同步","Confirm sync"],async()=>{
        close.disabled=apply.disabled=true;box.oncancel=e=>e.preventDefault();
        try{
          await api(endpoint,{head:plan.head,main:plan.main,choices,confirm:true,...(independent?{op:"sync-apply"}:{}),...(plan.schema?{schemaRevision:plan.schema.revision,schemaChoice:schemaChoice.value}:{})});
          box.close();notice(["已同步上游","Upstream merged"]);await done();
        }catch(e){errors.textContent=e.message}
        finally{close.disabled=false;box.oncancel=null;check()}
      },"primary");
      function check(){apply.disabled=!!schemaChoice&&!schemaChoice.value||plan.conflicts.some(c=>!choices[c.key])}
      check();content.append(errors,apply);
    });
  }
  function starButton(p){
    if(!p.member)return link("☆ Star · "+p.stars,"/login","outline");
    const star=btn("",async()=>{
      const result=await api("/api/star?db="+encodeURIComponent(p.database),{starred:!p.starred});
      Object.assign(p,result);paint();
    });
    function paint(){
      star.textContent=(p.starred?"★ ":"☆ ")+"Star · "+p.stars;
      star.setAttribute("aria-pressed",String(p.starred));star.classList.toggle("starred",p.starred);
    }
    paint();return star;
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
        const a=node("article","","project");
        a.append(div(link(p.owner,"/"+p.owner+"/"),node("span","/"),link(p.database,"/"+slug,"tableLink"),node("small",["公开","Public"],"pill"),node("small","☆ "+p.stars,"push"),node("code","⑂ main")),
          node("p",p.description||["浏览表数据与结构","Browse data and schema"]),node("small",p.license||["未声明许可证","License not specified"]));
        list.append(a);
      }
      if(!list.children.length)list.append(node("p",items.length?["没有匹配的数据库","No matches"]:["目前没有公开的数据库","No databases have been published yet"],"empty"));
    }
    search.oninput=draw;draw();
    main.append(div(link(signedIn?["进入个人工作台 →","Open dashboard →"]:["登录并参与协作 →","Sign in to contribute →"],signedIn?"/":"/login"),link("PollyDB Studio ↗","/admin","push")));
  }
  let publicProject;
  async function project(previousTicket=null){
    const controller=publicProject;
    const target=(previousTicket===null&&controller?.target)||new URL(location.href);
    const selectedRoute=routes.parse(target.pathname);
    const params=embedded?new URLSearchParams():new URLSearchParams(target.search),branch=embedded?.branch||params.get("ref")||"main";
    if(!embedded&&previousTicket===null&&selectedRoute?.tab&&selectedRoute.tab!=="overview"){
      params.set("tab",selectedRoute.tab);
      if(selectedRoute.id&&selectedRoute.tab==="history")params.set("commit",selectedRoute.id);
    }
    const query="?"+new URLSearchParams({repo:path.slice(1),branch,db:path.split("/")[2]});
    const start=$("projectStart");
    if(start){
      $("openingBranch").textContent=branch;
      $("openingState").replaceWith(node("small",["正在加载数据库…","Loading database…"]));
    }
    const compact=params.has("tab")&&params.get("tab")!=="overview"?"&outline=1":"";
    let endpoint="/api/explore"+query,p;
    try{
      if(signedIn){
        try{p=await api("/api/project"+query+compact);endpoint="/api/project"+query}
        catch(e){if(branch!=="main"||![401,403].includes(e.status))throw e}
      }
      p??=await api(endpoint+compact);
    }catch(e){
      if(embedded?.signal.aborted||controller!==publicProject||previousTicket!==null&&previousTicket!==ticket)return;
      const failure=node("section");
      failure.append(node("p",e.message),btn(["重新加载","Retry"],()=>location.reload())," ",link(["返回探索","Explore"],"/explore"));
      main.replaceChildren(failure);return;
    }
    if(embedded?.signal.aborted||controller!==publicProject||previousTicket!==null&&previousTicket!==ticket)return;
    const href=(ref,tab="overview",id="",options={})=>routes.url(path,ref,tab,id,options);
    const date=ms=>ms?new Date(ms).toLocaleString():"—";
    const authorLink=name=>/^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62}$/.test(name||"")?link(name,"/"+name+"/"):node("span",name||"—");
    const label=b=>b===p.mine?["我的 Fork","My fork"]:b.startsWith("studio_fork_")?"Fork · "+b.slice(-8):b;
    const work=(b,view,extra={})=>path+(view==="files"?"/files":
      p.admin&&!extra.sql&&["data","structure"].includes(view)?view==="structure"?"/schema":"/data":"/workspace")
      +"?"+new URLSearchParams({branch:b,view,...extra});
    const diff=(b,head)=>work(b,"diff",{from:p.main,to:head});
    if(!main.hidden)document.title=p.owner+" / "+p.database+" · PollyHub";
    const title=div(link(p.owner,"/"+p.owner+"/"),node("span","/"),node("h1",p.database),
      node("small",p.visibility==="public"?["公开","Public"]:["私有","Private"],"pill"));
    title.classList.add("repoTitle");
    function share(permalink){
      const {content}=modal(["分享链接","Share links"]);
      content.append(node("p",["链接沿用原有访问权限。私有分支和未公开的表需要登录并获得授权。","Links preserve permissions. Private branches and unpublished tables require authorized access."]));
      const lines=new Map();
      const add=(label,relative)=>{if(!lines.has(relative))lines.set(relative,copyLine(label,new URL(relative,location.origin).href))};
      if(permalink)add(["提交链接","Commit link"],permalink);
      else if(mode!=="overview")add(["当前页面","Current view"],location.pathname+location.search);
      add(["当前分支","Current branch"],href(branch));
      add(["库首页","Project home"],path);
      content.append(...lines.values());
    }
    let mode="",editor,dirty=false,firstView=true,viewArgs,entryURL=location.pathname+location.search;
    const savedPosition=history.state?.projectPosition;
    let restoringPosition=!!savedPosition;
    if(!embedded)history.scrollRestoration="manual";
    function savePosition(){
      if(embedded||restoringPosition||entryURL!==location.pathname+location.search)return;
      const list=body.querySelector(".grid");
      history.replaceState({...history.state,projectPosition:{url:entryURL,y:window.scrollY,top:list?.scrollTop,left:list?.scrollLeft}},"");
    }
    if(!embedded){
      let scrollTimer;
      function queueSave(){
        if(scrollTimer)return;
        scrollTimer=setTimeout(()=>{scrollTimer=null;savePosition()},180);
      }
      stopSavingPosition?.();
      window.addEventListener("pagehide",savePosition);
      window.addEventListener("scroll",queueSave,true);
      stopSavingPosition=()=>{
        clearTimeout(scrollTimer);
        window.removeEventListener("pagehide",savePosition);
        window.removeEventListener("scroll",queueSave,true);
      };
    }
    const star=starButton(p);star.classList.add("push");title.append(star);
    if(signedIn)title.append(watchControl(p.database,path.slice(1)));
    const forkLabel="Fork · "+p.forkCount;
    const forkBadge=p.showForks?link(forkLabel,href(branch,"forks"),"outline"):node("code",forkLabel);
    title.append(forkBadge);
    function independent(){
      const {content,close}=modal(["创建独立数据库 Fork","Fork into a private database"]);
      const name=input(),error=node("p","","error");
      name.maxLength=63;
      content.append(node("p",["复制 main 的提交历史、数据和文件。新库默认私有，使用独立的数据库名。","Copy main, including history, data and files. Choose a unique name for your private database."]),
        field(["新数据库名","New database name"],name),node("code",p.main.slice(0,12)),error,
        btn(["创建私有 Fork","Create private fork"],async()=>{
          close.disabled=true;
          try{
            const result=await api("/api/database-fork",{op:"create",name:name.value.trim(),head:p.main});
            location.assign(result.path);
          }catch(e){error.textContent=e.message;close.disabled=false}
        },"primary"));
    }
    function crossPull(){
      const {content}=modal(["向上游提交 PR","Open upstream pull request"]);
      const title=input(),comment=node("textarea"),error=node("p","","error"),detail=node("div");
      title.maxLength=120;comment.maxLength=4000;
      const preview=btn(["发送快照并预览","Send snapshot and preview"],async()=>{
        try{
          const plan=await api("/api/database-fork",{op:"preview",head:p.main});
          if(plan.existing)return location.assign(plan.path);
          detail.replaceChildren(node("code",plan.head.slice(0,10)+" → "+plan.targetHead.slice(0,10)),
            node("p",["冲突 · "+plan.conflicts,"Conflicts · "+plan.conflicts]));
          for(const row of plan.summary)detail.append(div(node("code",row.name),node("small",row.source?"+ "+row.source.INSERT+"   ~ "+row.source.UPDATE+"   − "+row.source.DELETE:["无法对比","Unavailable"],"push")));
          detail.append(field(["标题","Title"],title),field(["说明","Description"],comment),btn(["提交合并申请","Open pull request"],async()=>{
            try{
              const r=await api("/api/database-fork",{op:"submit",head:plan.head,targetHead:plan.targetHead,title:title.value,comment:comment.value});
              location.assign(r.path);
            }catch(e){error.textContent=e.message}
          },"primary"));
          error.textContent="";preview.remove();
        }catch(e){error.textContent=e.message}
      });
      content.append(node("code",path+" @ main → "+p.upstream+" @ main"),
        node("p",["预览会将 main 的完整历史和文件复制到上游评审分支。关闭窗口不会撤销复制。提交 PR 后，后续 main 提交将自动同步到上游评审，直到 PR 关闭。","Preview copies main history and files to an upstream review branch. Closing this dialog keeps that copy. After submission, future main commits are shared with upstream reviewers until the PR closes."]),preview,detail,error);
    }
    if(p.upstream){
      title.append(link(["上游 ↗","Upstream ↗"],p.upstream));
      const counts=p.upstreamComparison;
      if(counts)title.append(node("small",["领先 "+counts.ahead+" · 落后 "+counts.behind,"Ahead "+counts.ahead+" · Behind "+counts.behind],"pill"));
      if(p.canSync&&branch==="main")title.append(syncButton(p.database,()=>embedded?location.reload():project(),()=>!dirty,true));
      if(p.activePull)title.append(link(["查看已有 PR","View open PR"],p.activePull,"primary"));
      else if(p.canSubmit&&branch==="main")title.append(btn(["向上游发 PR","Open upstream PR"],crossPull,"primary"));
    }else if(p.child)title.append(link(["我的独立 Fork","My database fork"],p.child,"primary"));
    else if(p.member&&p.allowFork)title.append(btn(["独立 Fork","Fork database"],()=>independent(),"primary"));
    if(!p.member)title.append(link(["登录参与协作","Sign in to contribute"],"/login","primary"));
    const tabs=div(),bar=div(),body=node("div"),select=node("select");
    tabs.classList.add("repoTabs");bar.classList.add("repoBar");
    main.replaceChildren(title,node("p",p.description),tabs,bar,body);
    const ref=node("select");
    ref.setAttribute("aria-label","分支 / Branch");
    for(const b of p.branches){const o=node("option",label(b));o.value=b;ref.add(o)}
    ref.value=branch;ref.disabled=p.branches.length===1;
    bar.append(node("strong","⑂"),ref,node("small",[p.tables.length+" 张表",p.tables.length+" tables"]));
    if(p.fileCount)bar.append(link([p.fileCount+" 个文件",p.fileCount+" files"],work(branch,"files",{files:"1"})));
    if(p.license)bar.append(node("small",p.license,"pill"));
    bar.append(btn(["分享","Share"],()=>share(),"push"),btn(["连接","Connect"],()=>connect(p)));
    if(p.member)bar.append(link(["SQL Console","SQL Console"],work(branch,"data",{sql:"1"})));
    select.setAttribute("aria-label","数据表 / Table");
    for(const t of p.tables)select.add(new Option(t.name,t.id));
    if(params.has("table")&&["data","schema"].includes(params.get("tab"))){
      const at=p.tables.findIndex(t=>t.name===params.get("table"));
      if(at<0){
        notice(["表不存在或没有访问权限。","Table unavailable or access denied."],true);
        body.append(link(["返回库首页","Back to project"],path));return;
      }
      select.selectedIndex=at;
    }
    select.onchange=()=>show(mode);
    bar.append(select);

    const actions={};
    const canLeave=()=>!dirty||confirm(isEnglish()?"Discard your README edits?":"放弃未保存的 README 修改？");
    if(embedded)embedded.canLeave=canLeave;
    if(!embedded&&!controller)window.onpopstate=()=>{
      if(canLeave()){dirty=false;location.reload()}
      else history.pushState(null,"",entryURL);
    };
    if(!p.outline)addEventListener("beforeunload",e=>{if(dirty){e.preventDefault();e.returnValue=""}},
      embedded?{signal:embedded.signal}:undefined);

    ref.onchange=()=>{
      if(embedded){embedded.navigate(href(ref.value));ref.value=branch;return}
      if(!canLeave()){ref.value=branch;return}
      dirty=false;savePosition();
      const section=["data","schema","branches","forks","history"].includes(mode)?mode:"overview";
      location.assign(href(ref.value,section,"",{table:select.hidden?null:p.tables[select.selectedIndex]?.name}));
    };
    const scripts=new Map();
    function load(src){
      if(!scripts.has(src))scripts.set(src,new Promise((resolve,reject)=>{
        const s=document.createElement("script");s.src=src;s.onload=resolve;s.onerror=()=>reject(Error("Unable to load "+src));document.head.append(s);
      }));
      return scripts.get(src);
    }
    async function markdown(out,text,assets){
      await load("/assets/readme.js");
      if(!out.isConnected)return;
      out.innerHTML=PollyMarkdown.render(text);
      if(!p.member||!assets)return;
      const file=(op,key)=>api("/api/files?"+new URLSearchParams({branch,snapshot:p.head}),{op,key});
      for(const a of out.querySelectorAll("[data-file]")){
        a.href="#";a.onclick=async e=>{
          e.preventDefault();
          try{
            const key=a.dataset.file,r=await file("download",key);
            const download=node("a");download.download=key.split("/").pop();download.href=r.get;download.click();
          }catch(e){notice(e.message,true)}
        };
      }
      for(const target of [...out.querySelectorAll("[data-media]")].slice(0,12)){
        if(!target.isConnected)return;
        try{
          const r=await file("read",target.dataset.media);
          if(!/^image\/(png|jpeg|webp|gif)$/i.test(r.type))continue;
          const img=node("img");img.alt=target.textContent;img.src="data:"+r.type+";base64,"+r.data;target.replaceWith(img);
        }catch{ /* keep the image description */ }
      }
    }
    async function documentCard(seq){
      const d=p.document,box=node("section","","readme"),top=div(node("strong","README.md"));
      const out=node("div","","markdown");box.append(top,out);body.append(box);
      if(d.error){
        out.append(node("p",d.error==="large"?["README 超过 1 MiB，请使用文件库查看。","README exceeds 1 MiB. Open Files to view it."]:["暂时无法读取 README。","README temporarily unavailable."]));return;
      }
      if(d.legacy)top.append(node("small",["来自发布配置，保存后将创建文件","From publishing settings. Save to create the file."]));
      async function edit(){
        await load("/assets/studio-editors.js");
        if(ticket!==seq||editor)return;
        const cols=node("div","","cols"),source=node("div","","mdSource");
        cols.append(source,out);box.append(cols);
        const start=d.text||"# "+p.database+"\n\n"+p.description+"\n";
        let timer;
        const doc=editor=StudioEditors.documentView(source,start,"markdown",()=>{
          dirty=doc.value()!==start;
          clearTimeout(timer);timer=setTimeout(()=>{if(editor===doc)markdown(out,doc.value(),false)},130);
        });
        top.replaceChildren(node("strong","README.md"),node("code",label(branch),"pill"),
          btn(["取消","Cancel"],()=>show("overview"),"push"),
          btn(["提交修改","Commit changes"],async()=>{
            const text=doc.value();
            if(!text.trim()||text===d.text)return notice(["请先修改内容","Make a change first"],true);
            if(new Blob([text]).size>1048576)return notice("README > 1 MiB",true);
            if(branch==="main"&&p.visibility==="public"&&!confirm(isEnglish()?"Publish README.md on public main?":"提交至 main 并公开 README.md？"))return;
            source.inert=true;
            try{
              await api("/api/readme",{branch,head:p.head,etag:d.etag,text});
              dirty=false;location.replace(href(branch));
            }finally{source.inert=false}
          },"primary"));
        await markdown(out,start,false);doc.view.focus();
      }
      if(p.editable)top.append(btn(d.etag?["编辑","Edit"]:["创建 README","Create README"],edit,"push"));
      if(p.editable&&params.get("edit")==="1"){params.delete("edit");return edit()}
      if(d.text)await markdown(out,d.text,true);
      else out.append(node("p",["这个分支还没有 README.md。","This branch has no README.md yet."]));
    }
    function overview(seq){
      const box=node("section","","overview");
      if(p.latest){
        const [id,msg,author,at]=p.latest;
        box.append(div(authorLink(author),node("span",msg),node("code",id,"push"),node("small",date(at))));
      }
      const cols=[["数据表","Table"],["行数","Rows"],["字段数","Columns"]];
      if(p.history)cols.push(["最近数据提交","Latest data commit"],["更新时间","Updated"]);
      box.append(grid(cols,p.tables.map((t,i)=>{
        const tableLink=embedded||p.admin&&branch==="main"?link(t.name,work(branch,"data",{table:t.name}),"tableLink"):
          btn(t.name,()=>{select.selectedIndex=i;return show("data")},"tableLink");
        const row=[tableLink,t.count,t.columns.length];
        if(p.history)row.push(t.last?.[1]||"—",date(t.last?.[3]));
        return row;
      })));
      body.append(box);
      return documentCard(seq);
    }
    const commitLink=id=>href(branch,"history",id);
    async function show(next,page=1,commit="",fromHistory=false){
      if(!canLeave())return;
      dirty=false;editor?.view.destroy();editor=null;
      viewArgs=[next,page,commit];mode=next;const seq=++ticket;
      for(const [k,b] of Object.entries(actions)){
        const current=k===mode;
        if(!b)continue;
        b.classList.toggle("on",current);
        if(current)b.setAttribute("aria-current","page");
        else b.removeAttribute("aria-current");
      }
      if(!embedded&&!main.hidden)for(const item of document.querySelectorAll(".projectTabs a")){
        if(item.dataset.projectTab===mode)item.setAttribute("aria-current","page");
        else item.removeAttribute("aria-current");
      }
      select.hidden=!["data","schema"].includes(mode)||!p.tables.length;
      savePosition();
      body.replaceChildren();
      const target=href(branch,mode,commit,{
        table:select.hidden?null:p.tables[select.selectedIndex].name,page:mode==="data"&&page>1?page:null
      });
      if(!embedded&&!main.hidden&&(!controller||!fromHistory)){
        if(firstView)history.replaceState(history.state,"",target);
        else if(!fromHistory&&target!==location.pathname+location.search)history.pushState(null,"",target);
      }
      entryURL=location.pathname+location.search;
      firstView=false;
      if(mode==="files"){
        const section=node("section");
        section.append(node("h2",["文件库","Files"]),node("p",signedIn?
          ["当前账号没有此库的文件访问权限。","Your account does not have access to this database’s files."]:
          ["登录后可按权限访问此库文件。","Sign in to access files with your account’s permissions."]));
        if(!signedIn)section.append(link(["登录","Sign in"],"/login?returnTo="+encodeURIComponent(href(branch,"files")),"primary"));
        body.append(section);return;
      }
      if(["data","schema"].includes(mode)&&!p.tables.length){
        body.append(node("section",["没有可访问的数据表","No accessible tables"]));return;
      }
      if(mode==="overview"){
        if(!p.outline)return overview(seq);
        body.append(node("section",["正在加载概览…","Loading overview…"]));
        return project(seq);
      }
      const t=p.tables[select.selectedIndex],box=node("section");body.append(box);
      if(p.member&&mode==="schema")
        box.append(div(link(["查看和管理结构","Open schema workspace"],
          work(branch,"structure",{table:t.name}),"primary")));
      if(mode==="schema"){
        box.append(grid([["字段","Column"],["类型","Type"],["主键","Primary key"],["非空","Required"]],
          t.columns.map(c=>[c.name,c.type,t.keys.includes(c.name)?"✓":"",c.required?"✓":""])));return;
      }
      box.append(node("small",["正在加载…","Loading…"]));
      let data;
      try{data=await api(endpoint+"&section="+mode+(mode==="data"?"&table="+select.value+"&page="+page:commit?"&commit="+encodeURIComponent(commit):""))}
      catch(e){
        if(seq===ticket)box.replaceChildren(node("p",e.message),btn(["重试","Retry"],()=>show(next,page,commit)));
        return;
      }
      if(seq!==ticket)return;
      box.replaceChildren();
      if(mode==="data"){
        const pager=div(node("code",["每页 25 行","25 rows per page"]));
        if(page>1)pager.append(btn(["上一页","Previous"],()=>show(mode,page-1)));
        pager.append(node("code",String(page)));
        if(data.more)pager.append(btn(["下一页","Next"],()=>show(mode,page+1)));
        box.append(grid(t.columns.map(c=>c.name),data.rows),pager);
        if(p.member)pager.append(link(["打开表格工作区","Open table workspace"],work(branch,"data",{table:t.name}),"push"));
      }else if(mode==="forks"||mode==="branches"){
        box.append(grid([mode==="forks"?["用户","User"]:["分支","Branch"],["创建时间","Created"],["最新提交","Last commit"],["相对 main","Compared with main"],["操作","Actions"]],
          data.items.map(r=>{
            const controls=div(),b=r.branch;
            if(r.href)controls.append(link(r.href,r.href));
            else if(b){
              controls.append(link(["查看","View"],href(b)));
              if(b!=="main"&&r.head&&p.main&&p.main!==r.head)controls.append(link(["对比","Compare"],diff(b,r.head)));
            }else controls.append(node("small",["受限","Restricted"]));
            const state=r.ahead===null?["历史不完整","Incomplete history"]:!r.ahead&&!r.behind?["已同步","In sync"]:
              ["↑ 领先 "+r.ahead+"  ↓ 落后 "+r.behind,"↑ "+r.ahead+" ahead  ↓ "+r.behind+" behind"];
            return [mode==="forks"?r.user?link(r.user,"/"+encodeURIComponent(r.user)+"/"):"—":r.user?r.user+" / "+p.database:node("code",label(b)),
              r.created?date(r.created):node("small",["未记录","Not recorded"]),date(r.updated),node("strong",state),controls];
          })));
      }else if(mode==="history"){
        if(commit)box.append(div(btn(["所有提交","All commits"],()=>show("history")),node("code",commit,"commitId")));
        box.append(grid(["Commit",["提交说明","Message"],["作者","Author"],["时间","Time"],["操作","Actions"]],
          data.items.map(([short,msg,author,at,id,parent])=>{
            const controls=div(btn(["分享","Share"],()=>share(commitLink(id))));
            if(p.member&&parent)controls.append(link(["差异","Diff"],work(branch,"diff",{from:parent,to:id})));
            return [link(short,commitLink(id),"commitLink"),msg,authorLink(author),date(Number(at)),controls];
          })));
      }
    }
    const count=p.commitCount+(p.more?"+":"");
    for(const key of ["overview","data","schema"])actions[key]=null;
    for(const [key,title,visible] of [
      ["history",["提交记录 · "+count,"Commits · "+count],p.history],["branches",["分支 · "+p.branches.length,"Branches · "+p.branches.length],p.member],
      ["forks",["Fork 列表","Forks"],p.showForks]]){
      if(!visible)continue;
      tabs.append(embedded?link(title,href(branch,key)):actions[key]=btn(title,()=>show(key)));
    }
    if(p.settings)tabs.append(link(["设置","Settings"],path+"/settings","push"));
    if(controller)Object.assign(controller,{
      canLeave,savePosition,show(target){
        const next=routes.parse(target.pathname);
        const index=p.tables.findIndex(t=>t.name===target.searchParams.get("table"));
        if(index>=0)select.selectedIndex=index;
        document.title=p.owner+" / "+p.database+" · PollyHub";
        return show(next.tab,Number(target.searchParams.get("page"))||1,next.id||"",true);
      }
    });
    const tab=params.get("tab");
    if((tab&&tab!=="files"&&!Object.hasOwn(actions,tab))||(tab==="history"&&params.has("commit")&&!/^[a-f0-9]{64}$/.test(params.get("commit"))))return notice(["页面不存在或没有访问权限。","Page unavailable or access denied."],true);
    const page=Number(params.get("page")||1);
    stopLive?.();
    stopLive=window.pollyLive?.(p.database,async()=>{
      if(main.hidden||!viewArgs||!["overview","branches","forks","history"].includes(mode))return;
      const last=ticket;
      const fresh=await api(endpoint+(mode==="overview"?"":"&outline=1"));
      if(last!==ticket||!body.isConnected)return;
      if(editor||dirty){
        if(fresh.head!==p.head)notice(["分支已更新，当前 README 草稿已保留。","Branch updated. Your README draft is preserved."]);
        return;
      }
      const top=window.scrollY;
      forkBadge.textContent="Fork · "+fresh.forkCount;
      const count=fresh.commitCount+(fresh.more?"+":"");
      for(const [key,text] of [["history",["提交记录 · "+count,"Commits · "+count]],["branches",["分支 · "+fresh.branches.length,"Branches · "+fresh.branches.length]]]){
        if(!actions[key])continue;
        bindings.set(actions[key],text);actions[key].textContent=text[+isEnglish()];
      }
      if(mode==="overview"&&p.head===fresh.head&&p.document?.etag===fresh.document?.etag)return;
      if(mode==="overview"&&(fresh.tables.length!==p.tables.length||!fresh.tables.every((t,i)=>t.id===p.tables[i]?.id))){
        notice(["表结构已变化，请重新打开数据库。","Table structure changed. Reopen this database."]);return;
      }
      if(mode==="overview")Object.assign(p,fresh);
      else {p.main=fresh.main;p.branches=fresh.branches}
      await show(...viewArgs);
      if(window.scrollY!==top)window.scrollTo(0,top);
    });
    embedded?.signal.addEventListener("abort",()=>{stopLive?.();ticket++},{once:true});
    await show(tab||"overview",Number.isSafeInteger(page)&&page>0?page:1,tab==="history"?params.get("commit")||"":"",!!controller);
    if(!embedded&&!main.hidden&&restoringPosition&&body.isConnected&&savedPosition?.url===entryURL){
      const list=body.querySelector(".grid");
      if(list){list.scrollTop=savedPosition.top||0;list.scrollLeft=savedPosition.left||0}
      if(window.scrollY!==savedPosition.y)window.scrollTo(0,savedPosition.y);
    }
    restoringPosition=false;
  }
  const send=data=>api("/api/signup",data);
  const userLabel=["用户名","Username"];
  async function registration(){
    const box=$("signupContent"),navigation=$("signupNav");
    box.replaceChildren();
    navigation.replaceChildren(link(["返回登录","Sign in"],"/login"));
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
      }
      return;
    }
    const {registration:mode}=await api("/api/explore");
    box.append(node("h1",mode==="open"?["注册账号","Sign up"]:["申请账号","Request an account"]));
    if(mode==="invite"){box.append(node("p",["仅限邀请，请使用管理员提供的专属链接。","Invitation only. Use the private link from your administrator."]));return}
    const form=node("form"),submit=node("button",mode==="open"?["注册","Sign up"]:["提交申请","Apply"],"primary");
    const name=input(),reason=node("textarea");name.autocomplete="username";reason.maxLength=500;
    form.append(field(userLabel,name),node("small",["仅限字母、数字、下划线和短横线","Use letters, digits, underscores or hyphens."]));
    const pwd=input("","password"),repeat=input("","password");
    pwd.autocomplete=repeat.autocomplete="new-password";
    form.append(field(["密码 · 12–1024 字节","Password · 12–1024 bytes"],pwd),field(["确认密码","Confirm password"],repeat));
    if(mode==="open")form.append(node("p",["注册后自动登录，可读取整个数据库和已有文件，在自己的 Fork 中编辑、上传并提交 PR。新建独立数据库需审批。","Sign up to read the full database and files, edit and upload to your fork, and submit PRs. Creating a separate database requires approval."]));
    if(mode==="review")form.append(field(["申请说明","Application note"],reason),
      node("small",["审核通过后，使用此用户名和密码直接登录。","Once approved, sign in with this username and password."]));
    name.name="user";pwd.name="password";repeat.name="confirmation";
    name.required=pwd.required=repeat.required=true;
    form.append(submit);box.append(form);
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
        node("p",["你可以关闭此页面。管理员批准后，请在 7 天内使用申请时的密码首次登录。","You can close this page. Sign in with your chosen password within 7 days of approval."]));
      navigation.replaceChildren(link(["前往登录","Sign in"],"/login","primary"));
    }
    form.onsubmit=async event=>{
      event.preventDefault();
      if(submit.disabled)return;
      submit.disabled=true;notice("");
      try{await apply()}catch(error){notice(error.message,true)}finally{submit.disabled=false}
    };
  }
  async function reviewMigration(database){
    const endpoint="/api/database-fork?db="+encodeURIComponent(database);
    const plan=await api(endpoint+"&op=legacy-preview");
    const {content,close}=modal(["预览个人分支迁移","Preview personal branch migration"]);
    const sections=node("div","","managementStack"),error=node("p","","error");
    error.setAttribute("role","status");
    content.append(node("p",plan.existing?
      ["历史将复制到现有 Fork 的 legacy_personal 分支。","History will be copied to legacy_personal in your existing fork."]:
      ["历史将复制到新建的私有 Fork。","History will be copied to a new private fork."]),
      node("code",plan.base.slice(0,10)+" → "+plan.head.slice(0,10)),sections);
    const names={"新增":["新增","Added"],"修改":["修改","Modified"],"删除":["删除","Deleted"]};
    const list=(title,items,render)=>{
      if(!items?.length)return;
      sections.append(node("h3",title),...items.map(render));
    };
    list(["表数据变更","Table changes"],plan.tables,row=>div(node("code",row.name),
      node("small",row.source?"+ "+row.source.INSERT+" · ~ "+row.source.UPDATE+" · − "+row.source.DELETE:["差异不可用","Unavailable"])));
    list(["结构变更","Schema changes"],plan.structure,row=>div(node("code",row.path),node("small",names[row.action]||row.action)));
    list(["文件变更","File changes"],plan.files,row=>div(node("code",row.key),node("small",names[row.action]||row.action)));
    if(plan.files===null||plan.moreFiles)sections.append(node("small",["文件差异未完整显示。","The file comparison is incomplete."]));
    if(plan.reviews.length)sections.append(node("p",["一并迁移评审 "+plan.reviews.map(x=>"#"+x).join("、"),
      "Reviews to migrate "+plan.reviews.map(x=>"#"+x).join(", ")]));
    const diffLink=link(["查看完整差异","View full diff"],plan.diff);
    Object.assign(diffLink,{target:"_blank",rel:"noopener"});
    sections.append(diffLink);
    const name=input();name.maxLength=63;
    if(!plan.existing)content.append(field(["新数据库名","New database name"],name));
    const confirm=btn(["确认迁移","Confirm migration"],async()=>{
      try{
        if(!plan.existing&&!name.value.trim()){name.focus();throw Error(isEnglish()?"Enter a database name.":"请输入新数据库名。")}
        close.disabled=true;error.textContent="";
        const result=await api(endpoint,{op:"migrate",name:name.value.trim(),head:plan.main,legacyHead:plan.head});
        location.assign(result.path);
      }catch(e){error.textContent=e.message;close.disabled=false}
    },"primary");
    content.append(error,confirm);
  }
  async function dashboard(live=false){
    document.title="PollyHub · Dashboard";
    const info=await api("/api/dashboard");
    const {user,role,database,owner,main:upstream,forkPath,requests,canMigrate}=info;
    const phases={pending:["待审核","Pending"],approved:["已批准","Approved"],changes:["需修改","Changes requested"],
      merged:["已合并","Merged"],rejected:["已驳回","Rejected"],withdrawn:["已撤回","Withdrawn"],outdated:["版本已更新","Outdated"]};
    const roles={sysadmin:["系统管理员","System admin"],admin:["数据库管理员","Database admin"],reader:["只读用户","Reader"],writer:["读写用户","Writer"]};
    const date=ms=>ms>0?new Date(ms).toLocaleString():"—";
    const hash=id=>node("code",id?.slice(0,10)||"—");
    const pending=requests.filter(r=>["pending","changes","approved"].includes(r.status));
    const prURL=r=>"/"+owner+"/"+database+"/pulls/"+r.number;
    const project=owner+" / "+database;
    const header=div(node("h1",["个人工作台","Dashboard"]),link(user,"/"+user+"/","push"),node("small",roles[role],"pill"),
      btn(["刷新","Refresh"],dashboard));
    if(["sysadmin","admin"].includes(role)){
      header.append(Object.assign(link("PollyDB Studio ↗","/admin"),{target:"_blank",rel:"noopener"}));
    }
    const card=node("section","","forkCard");
    card.append(div(node("h2",user+" / "+database),node("small",forkPath?"Fork":["尚未创建 Fork","No fork yet"],"pill")));
    const upstreamLine=div(node("small",["上游","Upstream"]),link(project,"/"+owner+"/"+database),node("code","main"),hash(upstream),
      node("small",info.visibility==="public"?["公开","Public"]:["私有","Private"]));
    card.append(upstreamLine);
    if(forkPath)card.append(div(link(["打开独立 Fork","Open database fork"],forkPath,"primary"),
      link(["提交历史","Commit history"],forkPath+"/commits")));
    else{
      card.append(div(link(["打开数据库","Open database"],"/"+owner+"/"+database,"primary")));
      card.append(node("p",info.allowFork?
        ["从数据库首页创建独立 Fork，完成修改后向上游提交合并申请。","Create an independent fork on the database page and submit a pull request upstream."]:
        ["管理员已关闭新 Fork。你仍可浏览上游数据。","New forks are disabled. You can still browse upstream."]));
    }
    if(canMigrate){
      const entry=btn(["查看待迁移内容","Review pending migration"],()=>reviewMigration(database));
      entry.id="legacyMigrationEntry";
      card.append(div(node("small",["个人分支仍有独有提交或待迁移评审。","Your personal branch has unique commits or reviews to migrate."]),entry));
    }
    const reviews=node("section");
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
        item.append(div(link(r.title,prURL(r)),node("small",phases[r.status]||r.status,"pill push")),
          div(hash(r.head),node("small",date(r.updated)),node("small",r.unresolved?
            [r.unresolved+" 条未解决讨论",r.unresolved+" unresolved threads"]:"")));
        if(r.note)item.append(node("p",r.note));
        body.append(item);
      }
      if(!body.children.length)body.append(node("p",["暂无合并申请","No pull requests"],"empty"));
    }
    if(live===true)all.value=main.querySelector('[aria-label="PR status"]')?.value||"all";
    all.onchange=render;render();
    reviews.append(div(node("h2",["我的合并申请","My pull requests"]),node("code",pending.length+" / "+requests.length,"pill"),all),body);
    reviews.id="dashboardReviews";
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
    header.insertBefore(link(project,"/"+owner+"/"+database),picker.nextSibling);
    if(live===true){
      if($("hubDatabase")?.value!==database)return;
      main.querySelector(".forkCard")?.replaceWith(card);
      $("dashboardReviews")?.replaceWith(reviews);
      return;
    }
    stopLive?.();stopLive=window.pollyLive?.(database,()=>dashboard(true));
    main.replaceChildren(header,card,reviews);
    const saved=node("section");saved.append(node("h2",["我的收藏","Starred databases"]));
    main.append(saved);
    const favorites=await api("/api/stars");
    if(!favorites.items.length)saved.append(link(["去探索数据库，点击 ☆ Star 收藏","Explore databases and click ☆ Star"],"/explore"));
    for(const item of favorites.items){
      const slug=item.owner+"/"+item.database;
      saved.append(div(link("★ "+slug,"/"+slug),node("small",item.description),btn(["取消收藏","Unstar"],async()=>{
        await api("/api/star?db="+encodeURIComponent(item.database),{starred:false});await dashboard();
      },"push")));
    }
    await databasePanel(main,false);
  }
  if(embedded){
    if(embedded.kind==="discussion"){
      embedded.discussion=discussionPanel(main,embedded.navigate,root.host);
      return;
    }
    return project();
  }
  if(path==="/notifications")return inbox();
  if(route?.db&&document.querySelector(".projectNav")){
    const outer=main,discussion=node("div"),projectContent=node("div");
    projectContent.append(...outer.childNodes);
    outer.append(projectContent,discussion);
    main=projectContent;
    const board=discussionPanel(discussion,url=>drawProject(new URL(url,location.origin),true));
    const sections=["overview","data","schema","files","issues","reviews","history","forks","branches"];
    const nav=document.querySelector(".projectNav");
    let current;
    const remembered=new Map();
    const viewKey=url=>JSON.stringify([routes.parse(url.pathname)?.tab,url.searchParams.get("ref")||"main"]);
    async function drawProject(url,push=false){
      const selected=routes.parse(url.pathname);
      if(url.origin!==location.origin||selected?.base!==path||!sections.includes(selected.tab)){
        if(push)location.assign(url);
        else location.reload();
        return;
      }
      const onDiscussion=["issues","reviews"].includes(selected.tab);
      const ref=url.searchParams.get("ref")||"main";
      if(!onDiscussion&&publicProject?.ref!==ref&&publicProject?.canLeave&&!publicProject.canLeave()){
        if(!push&&current)history.pushState(null,"",current);
        return;
      }
      if(!onDiscussion&&!discussion.hidden)board.hide();
      if(current&&!projectContent.hidden){
        const previous=push?new URL(location.href):current;
        remembered.set(viewKey(previous),{url:previous,x:scrollX,y:scrollY});
        if(push)publicProject?.savePosition?.();
      }
      if(push&&url.href!==location.href)history.pushState(null,"",url);
      current=url;
      projectContent.hidden=onDiscussion;
      discussion.hidden=!onDiscussion;
      for(const item of nav.querySelectorAll("[data-project-tab]")){
        if(item.dataset.projectTab===selected.tab)item.setAttribute("aria-current","page");
        else item.removeAttribute("aria-current");
      }
      if(onDiscussion)return board.draw(url);
      if(!publicProject||publicProject.ref!==ref){
        publicProject={ref,target:url};
        publicProject.task=project();
        await publicProject.task;
      }else{
        await publicProject.task;
        if(current===url)await publicProject.show?.(url);
      }
      if(current!==url)return;
      const position=remembered.get(viewKey(url));
      if(position?.url.href===url.href)window.scrollTo(position.x,position.y);
    }
    nav.addEventListener("click",event=>{
      if(event.defaultPrevented||event.button||event.metaKey||event.ctrlKey||event.shiftKey||event.altKey)return;
      const link=event.target.closest("a[href]");
      if(!link)return;
      event.preventDefault();
      const url=new URL(link.href);
      const next=routes.parse(url.pathname);
      const saved=["overview","data","schema","files"].includes(next?.tab)&&remembered.get(viewKey(url));
      void drawProject(saved?.url||url,true);
    });
    window.addEventListener("popstate",()=>void drawProject(new URL(location.href)));
    history.scrollRestoration="manual";
    const target=new URL(location.href);
    if(route.tab==="overview"&&target.searchParams.get("tab")==="reviews"){
      target.pathname=path+"/pulls";
      target.searchParams.delete("tab");
      history.replaceState(history.state,"",target);
    }
    return drawProject(target);
  }
  return (personal?dashboard:path==="/signup"?registration:["/","/explore"].includes(path)?home:project)();
}
