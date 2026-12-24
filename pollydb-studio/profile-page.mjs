export async function profilePage({$,main,route,api,btn,link,node,div,notice,field,input,signedIn,isEnglish}){
  const endpoint="/api/namespace?name="+encodeURIComponent(route.owner);
  $("hubPrimary").append(link(["探索","Explore"],"/explore"));
  $("nav").append(signedIn?link(["个人工作台","Dashboard"],"/","primary"):link(["登录","Sign in"],"/login"));
  const p=await api(endpoint),person=p.type==="user";
  document.title=p.display+" (@"+p.name+") · PollyHub";
  const badge=node("strong",p.display.slice(0,2).toUpperCase(),"monogram");
  const identity=node("aside");
  const kind=person?["个人","User"]:["组织","Organization"];
  identity.append(badge,div(node("h1",p.display),node("small",kind,"pill")),node("code","@"+p.name),node("p",p.bio));
  const body=node("div","","profileBody"),layout=node("div","","profileLayout");
  layout.append(identity,body);main.replaceChildren(layout);
  let md;
  function markdown(box,text){
    md??=new Promise((resolve,reject)=>{
      const script=node("script");script.src="/assets/readme.js";script.onload=resolve;script.onerror=reject;document.head.append(script);
    });
    md.then(()=>box.innerHTML=PollyMarkdown.render(text)).catch(()=>box.textContent=text);
  }
  if(p.editable)identity.append(btn(["编辑主页","Edit profile"],()=>{
    const dialog=node("dialog","","hubDialog"),name=input(p.display),bio=input(p.bio),source=node("textarea"),preview=node("div","","markdown");
    name.maxLength=80;bio.maxLength=300;source.maxLength=16384;source.rows=10;source.value=p.readme;
    preview.hidden=true;
    const err=node("p","","error");
    dialog.append(node("h2",["编辑公开主页","Edit public profile"]),field(["显示名称","Display name"],name),field(["简介","Bio"],bio),
      field("README.md",source),preview,err,div(btn(["预览","Preview"],()=>{
        preview.hidden=!preview.hidden;if(!preview.hidden)markdown(preview,source.value);
      }),btn(["取消","Cancel"],()=>dialog.close(),"push"),btn(["保存并公开","Save and publish"],async()=>{
        try{
          await api(endpoint,{name:p.name,version:p.version,display:name.value,bio:bio.value,readme:source.value});
          dialog.close();location.reload();
        }catch(e){err.textContent=e.message}
      },"primary")));
    document.body.append(dialog);dialog.onclose=()=>dialog.remove();dialog.showModal();
  }));
  const labels={owner:["所有者","Owner"],admin:["管理员","Admin"],member:["成员","Member"]};
  if(p.role)identity.append(node("small",labels[p.role],"pill"));
  if(p.organizations?.length){
    identity.append(node("h3",["我的组织","My organizations"]));
    for(const org of p.organizations)identity.append(div(link("@"+org.name,"/"+org.name+"/#members"),node("small",labels[org.role],"push")));
  }
  function chooseRole(role){
    const select=node("select");
    for(const key of p.manageRoles?["member","admin","owner"]:["member"]){
      const opt=node("option",labels[key]);opt.value=key;select.add(opt);
    }
    select.value=role;return select;
  }
  function members(){
    const box=node("section","","profileList");
    box.append(node("h3",["组织成员","Organization members"]),
      node("p",["所有者管理角色和库归属。管理员可编辑主页、添加和移除普通成员。成员可查看名册。数据库访问单独授权。","Owners manage roles and ownership. Admins edit the profile and add or remove regular members. Members can see this list. Database grants are separate."]));
    async function change(op,user,role){
      if(!user)return notice(["请输入用户名","Enter a username"],true);
      const message=op==="remove"?["移除成员","Remove member"]:["确认角色","Confirm role"];
      if(!confirm(message[+isEnglish()]+" @"+user+(role?" → "+labels[role][+isEnglish()]:"")))return;
      await api(endpoint,{op,name:p.name,user,role,version:p.version});
      location.hash="members";location.reload();
    }
    if(p.editable){
      const user=input(),role=chooseRole(!p.members.length&&p.manageRoles?"owner":"member");
      user.maxLength=63;
      box.append(div(field(["已有账号","Existing username"],user),field(["角色","Role"],role),
        btn(["添加成员","Add member"],()=>change("add",user.value.trim(),role.value),"primary")));
    }
    for(const m of p.members){
      const item=node("article"),row=div(m.enabled?link("@"+m.user,"/"+m.user+"/"):node("code","@"+m.user),
        node("small",labels[m.role],"pill"),node("small",new Date(m.since).toLocaleDateString()));
      if(!m.enabled)row.append(node("small",["已禁用","Disabled"]));
      if(p.manageRoles&&m.enabled){
        const select=chooseRole(m.role);
        row.append(select,btn(["更新角色","Change role"],()=>select.value!==m.role&&change("change",m.user,select.value)));
      }
      if(p.manageRoles||p.editable&&m.role==="member")row.append(btn(["移除","Remove"],()=>change("remove",m.user),"push"));
      item.append(row);box.append(item);
    }
    return box;
  }
  function transfer(d){
    const dialog=node("dialog","","hubDialog"),target=node("select"),check=input(),err=node("p","","error");
    const slug=p.name+"/"+d.database,preview=node("code");
    for(const n of p.targets){const opt=node("option",n);opt.value=n;target.add(opt)}
    target.onchange=()=>preview.textContent="/"+slug+" → /"+target.value+"/"+d.database;target.onchange();
    dialog.append(node("h2",["转移数据库所有权","Transfer database ownership"]),field(["目标空间","Destination"],target),preview,
      node("p",["仅变更 PollyHub 归属。旧链接自动跳转，SQL 授权、公开范围和数据保持不变。","Changes PollyHub ownership. Old links redirect. SQL grants, visibility and data stay unchanged."]),
      field(["输入 "+slug+" 确认","Type "+slug+" to confirm"],check),err,div(btn(["取消","Cancel"],()=>dialog.close()),
        btn(["确认转移","Confirm transfer"],async()=>{
          try{
            const result=await api(endpoint,{op:"transfer",name:p.name,to:target.value,oid:d.oid,database:d.database,version:d.version,confirm:check.value});
            location.assign(result.path);
          }catch(e){err.textContent=e.message}
        },"primary")));
    document.body.append(dialog);dialog.onclose=()=>dialog.remove();dialog.showModal();
  }
  const tabs=div(),panel=node("div"),actions=new Map();
  tabs.classList.add("repoTabs");body.append(tabs,panel);
  let current="overview",recent=null;
  function list(items,fork=false){
    const box=node("section","","profileList");
    for(const d of items){
      const base="/"+d.owner+"/"+d.database;
      const dest=base+(fork&&d.ref?"?ref="+encodeURIComponent(d.ref):"");
      const row=node("article");
      const title=div(link(d.owner+"/"+d.database,dest),node("small",d.visibility==="public"?["公开","Public"]:["私有","Private"],"pill"));
      if(fork&&!d.ref)title.append(node("small",["仅查看上游","Upstream only"]));
      if(d.stars!=null)title.append(node("code","☆ "+d.stars,"push"));
      if(!fork&&d.oid&&p.targets?.length)title.append(btn(["转移所有权","Transfer ownership"],()=>transfer(d)));
      row.append(title,node("p",d.description||d.license||""));box.append(row);
    }
    if(!items.length)box.append(node("p",["暂无可见记录","No visible entries"],"empty"));
    return box;
  }
  function timeline(){
    if(!recent)return node("p",["正在加载动态…","Loading activity…"]);
    const box=node("section","","timeline");
    if(recent.partial)box.append(node("p",["部分动态暂不可用","Some activity is unavailable"]));
    const days=new Map(),today=new Date();
    for(const a of recent.activity){
      const key=new Date(a.at).toDateString();days.set(key,(days.get(key)||0)+1);
    }
    const heat=node("div","","heat");
    for(let i=181;i>=0;i--){
      const d=new Date(today);d.setDate(today.getDate()-i);
      const count=days.get(d.toDateString())||0,tile=node("i");
      tile.dataset.level=Math.min(count,3);tile.title=d.toLocaleDateString()+" · "+count;heat.append(tile);
    }
    box.append(node("h2",["近期动态","Recent activity"]),node("small",["最近 26 周 · 最多 100 条可见提交和合并申请","Last 26 weeks · up to 100 visible commits and pull requests"]),heat);
    for(const a of recent.activity.slice(0,12)){
      const slug=a.owner+"/"+a.database;
      box.append(div(node("code",a.kind==="pulls"?"PR #"+a.id:a.id.slice(0,8)),link(a.title||slug,"/"+slug+"/"+a.kind+"/"+a.id+(a.ref?"?ref="+encodeURIComponent(a.ref):"")),
        node("small",slug),node("small",new Date(a.at).toLocaleDateString(),"push")));
    }
    if(!recent.activity.length)box.append(node("p",["暂无公开动态","No visible activity"]));
    return box;
  }
  function show(key){
    current=key;panel.replaceChildren();
    for(const [id,b] of actions)b.classList.toggle("on",key===id);
    if(key==="overview"){
      if(p.readme){
        const card=node("section","","readme"),content=node("div","","markdown");
        card.append(div(node("strong","README.md")),content);panel.append(card);markdown(content,p.readme);
      }
      if(p.projects.length)panel.append(list(p.projects.slice(0,6)));
      if(person&&recent?.forks.length)panel.append(node("h3","Fork"),list(recent.forks.slice(0,4),true));
      panel.append(timeline());
    }else if(key==="forks")panel.append(recent?list(recent.forks,true):timeline());
    else if(key==="members")panel.append(members());
    else panel.append(list(p[key]));
  }
  function tab(id,label){
    const b=btn(label,()=>{history.replaceState(null,"","#"+id);show(id)});tabs.append(b);actions.set(id,b);
  }
  tab("overview",["概览","Overview"]);
  tab("projects",["数据库 · "+p.projects.length,"Databases · "+p.projects.length]);
  if(person)tab("forks","Fork");
  if(p.self)tab("stars",["收藏 · "+p.stars.length,"Stars · "+p.stars.length]);
  if(p.members)tab("members",["成员 · "+p.members.length,"Members · "+p.members.length]);
  show(actions.has(location.hash.slice(1))?location.hash.slice(1):current);
  try{recent=await api(endpoint+"&activity=1")}
  catch{recent={partial:true,activity:[],forks:[]};notice(["动态加载失败","Activity unavailable"],true)}
  if(person)actions.get("forks").textContent="Fork · "+recent.forks.length;
  if(current==="overview"||current==="forks")show(current);
}
