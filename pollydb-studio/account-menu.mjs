export const accountCSS=`
header .logo{width:32px;height:31px}
header .brand{font-size:16px;letter-spacing:-.4px}
#connection{border:0;background:transparent;position:relative;gap:4px;padding:5px 6px;color:var(--sub);font:12px var(--mono);white-space:nowrap}
#connection:hover,#connection:focus-visible{background:#edf4f7;color:var(--ink)}
#connection .dot{width:6px;height:6px;margin-right:2px}
#connection .shortName{max-width:12ch;overflow:hidden;text-overflow:ellipsis}
#accountMenu{position:fixed;inset:auto;margin:0;width:min(232px,92vw);padding:6px;border:1px solid var(--line);border-radius:9px;box-shadow:0 8px 28px #17384c20;color:var(--ink)}
#accountMenu .identity{display:grid;gap:4px;padding:9px 10px 12px;border-bottom:1px solid var(--line);margin-bottom:4px;overflow-wrap:anywhere}
#accountMenu button{justify-content:flex-start;border:0;width:100%;font-size:13px}
#usersDialog{width:min(670px,95vw);padding:18px;border-radius:10px}
#usersDialog h2{font-size:16px;margin:0}
#usersDialog .row{gap:8px;flex-wrap:wrap}
#usersDialog button,#usersDialog select{font-size:13px}
#userList{max-height:45vh;overflow:auto;border-block:1px solid var(--line)}
#userList>div{display:grid;grid-template-columns:minmax(0,1fr) 76px 128px 128px 82px;align-items:center;gap:10px;min-height:45px;padding:7px 4px}
#userList>div+div{border-top:1px solid var(--line)}
#userList code{overflow-wrap:anywhere;font:13px var(--mono)}
#userList small{text-align:right}
#userList .status{font-size:12px;color:var(--green)}
#userList [data-state=disabled] .status{color:var(--sub)}
#userList .status:before{content:"";display:inline-block;width:6px;height:6px;border-radius:50%;background:currentColor;margin-right:5px}
#userList [data-state=enabled] .toggleLogin{color:#a32e29}
#userList [data-state=disabled] .toggleLogin{color:var(--green)}
#usersDialog>:is(#userFilter,#userList,#userEmpty,#accountForm){margin-block-start:var(--workspace-gap)}
#userList:not(:has(>div:not([hidden]))){display:none}
#userEmpty{margin-block-end:0;text-align:center;color:var(--sub);font-size:13px}
@media(max-width:670px){
  #userList>div{grid-template-columns:1fr 1fr auto;gap:6px}
  #userList code{grid-column:span 2}
  #userList button{padding:4px}
}
#accountForm{display:grid;gap:var(--workspace-gap)}
#accountForm label{display:grid;gap:5px;font-size:13px}
#accountForm .row{justify-content:flex-end}
#accountNotice{margin-top:10px;font-size:13px;color:var(--green)}
#accountNotice:empty{display:none}
#accountNotice.error{color:#a32e29}
@media(max-width:820px){#connection .shortName{display:none}#connection:before{content:"";display:block;width:14px;height:14px;background:radial-gradient(circle at 50% 25%,currentColor 3px,transparent 3.5px),radial-gradient(ellipse at 50% 100%,currentColor 6px,transparent 6.5px)}}
`;
const adminButtons=`  <button id="instance" hidden>实例管理</button>
  <button id="community" hidden>公开与注册</button>
  <button id="manageUsers" hidden>用户管理</button>
`;
export const accountHTML=admin=>`
<div id="accountMenu" popover>
  <div class="identity"><strong id="userName"></strong><small id="userRole"></small></div>
  <button id="dashboardLink">${admin?"PollyHub ↗":"个人工作台"}</button>
${admin?adminButtons:'  <button id="exploreLink">探索</button>'}
  <button id="signout">退出</button>
</div>
${admin?userDialog:""}`;
const userDialog=`<dialog id="usersDialog" aria-labelledby="usersTitle">
  <div class="row"><h2 id="usersTitle">用户管理</h2><small id="usersDatabase"></small>
    <button class="push" id="userRefresh">刷新</button><button id="userCreate" class="primary">创建用户</button>
    <button id="usersClose" data-close="usersDialog">关闭</button>
  </div>
  <div id="userFilter" class="row"><select id="loginState"></select><small id="userCount"></small></div>
  <div id="userList"></div><p id="userEmpty" hidden></p>
  <form id="accountForm" hidden>
    <strong id="accountAction"></strong>
    <label>用户名<input id="accountName" autocomplete="off" required maxlength="63" pattern="[a-zA-Z0-9_][a-zA-Z0-9_\\-]{0,62}"></label>
    <label id="roleField">数据库权限<select id="accountRole"></select></label>
    <label id="passwordField">新密码<input id="accountPassword" type="password" autocomplete="new-password" required maxlength="1024" placeholder="12 至 1024 字节"></label>
    <label id="repeatField">确认密码<input id="accountRepeat" type="password" autocomplete="new-password" required maxlength="1024"></label>
    <small id="accountHelp"></small>
    <div class="row"><button type="button" id="accountCancel">取消</button><button class="primary" id="accountSubmit">保存</button></div>
  </form>
  <div id="accountNotice" role="status"></div>
</dialog>`;

export function accountMenu($,ui,el,request,manage){
  const menu=$("accountMenu"),trigger=$("connection");
  const labels={sysadmin:"系统管理员",admin:"数据库管理员",reader:"只读用户",writer:"读写用户",none:"无权限"};
  menu.addEventListener("beforetoggle",event=>{
    if(event.newState!=="open")return;
    const rect=trigger.getBoundingClientRect();
    menu.style.top=rect.bottom+6+"px";
    menu.style.left=Math.max(4,Math.min(rect.left,innerWidth-240))+"px";
  });
  $("dashboardLink").onclick=()=>{menu.hidePopover();window.open("/?db="+encodeURIComponent(document.documentElement.dataset.database),"_blank","noopener")};
  if(manage)manage({$,ui,el,request,menu,labels});
  else $("exploreLink").onclick=()=>{menu.hidePopover();window.open("/explore","_blank","noopener")};
  return ({user,role})=>{
    const dot=el("span","");dot.className="dot";
    const short=el("span",user);short.className="shortName";
    trigger.replaceChildren(dot,short,el("span","⌄"));
    ui.set(trigger,t=>user+" · "+t(labels[role]),"title");
    ui.set(trigger,t=>user+" · "+t(labels[role]),"aria-label");
    $("userName").textContent=user;
    ui.set($("userRole"),t=>t(labels[role]));
    if(manage)$("instance").hidden=$("community").hidden=$("manageUsers").hidden=role!=="sysadmin";
  };
}

export function adminAccounts({$,ui,el,request,menu,labels}){
  const box=$("usersDialog"),form=$("accountForm");
  const list=$("userList"),role=$("accountRole"),name=$("accountName"),password=$("accountPassword"),repeat=$("accountRepeat");
  const message=(value,error=false)=>{
    $("accountNotice").classList.toggle("error",error);
    ui.set($("accountNotice"),value);
  };
  for(const id of ["none","reader","writer","admin"])role.add(ui.option(t=>t(labels[id]),id));
  const filter=$("loginState");
  ui.set(filter,t=>t("账号状态"),"aria-label");
  for(const [key,label] of Object.entries({all:"全部状态",enabled:"已启用",disabled:"已禁用"}))
    filter.add(ui.option(t=>t(label),key));
  ui.set($("userEmpty"),t=>t("没有符合条件的账号"));
  function applyFilter(){
    let count=0;
    for(const line of list.children){
      line.hidden=filter.value!=="all"&&filter.value!==line.dataset.state;
      if(!line.hidden)count++;
    }
    $("userCount").textContent=count+" / "+list.children.length;
    $("userEmpty").hidden=list.hidden||count>0;
  }
  filter.onchange=applyFilter;
  let action,target,pending=false;
  function reset(){
    form.reset();form.hidden=true;list.hidden=$("userFilter").hidden=false;applyFilter();
    $("userCreate").hidden=$("userRefresh").hidden=false;
    message("");
  }
  function show(op,item){
    reset();action=op;target=item;
    $("userFilter").hidden=$("userEmpty").hidden=list.hidden=$("userCreate").hidden=$("userRefresh").hidden=true;
    form.hidden=false;
    name.value=item?.user||"";name.readOnly=op!=="create";
    $("roleField").hidden=role.disabled=op!=="grant";
    $("passwordField").hidden=$("repeatField").hidden=password.disabled=repeat.disabled=op==="grant";
    role.value=item?.role||"none";
    ui.set($("accountAction"),t=>t({create:"创建用户",grant:"分配权限",password:"重置密码"}[op]));
    ui.set($("accountHelp"),t=>t(op==="create"?"创建后请单独分配数据库权限。":op==="password"?"密码对所有数据库生效，原工作台会话将失效。":"仅修改当前库的权限。读写用户可通过数据库连接直接写入。"));
    (op==="grant"?role:op==="create"?name:password).focus();
  }
  async function toggleLogin(item){
    if(pending)return;
    const prompt=item.enabled?"禁用后将禁止登录所有数据库，当前工作台会话将失效。数据库权限保留。":"启用后可使用原有权限重新登录。";
    if(!confirm(ui.t(item.enabled?"禁用":"启用")+" "+item.user+"?\n"+ui.t(prompt)))return;
    pending=true;
    list.inert=filter.disabled=$("usersClose").disabled=$("userRefresh").disabled=$("userCreate").disabled=true;
    try{
      await request("users",{op:item.enabled?"disable":"enable",user:item.user});
      await refresh(item.enabled?"已禁用":"已启用",item.user);
    }catch(e){message(e.message,true)}
    finally{
      pending=false;
      list.inert=filter.disabled=$("usersClose").disabled=$("userRefresh").disabled=$("userCreate").disabled=false;
    }
  }
  async function refresh(success="",user=""){
    reset();list.replaceChildren();
    $("userEmpty").hidden=filter.disabled=true;
    $("userCount").textContent="";
    $("userCreate").disabled=$("userRefresh").disabled=true;
    try{
      const data=await request("users");
      $("usersDatabase").textContent=data.database;
      for(const item of data.users){
        const line=el("div",""),locked=item.protected;
        line.dataset.state=item.enabled?"enabled":"disabled";
        const status=el("span",t=>t(item.enabled?"已启用":"已禁用"));
        status.className="status";
        const permission=el(locked?"small":"button",t=>t(labels[item.role]));
        const change=el(locked?"small":"button",t=>t(locked?"受保护":"重置密码"));
        if(!locked){
          ui.set(permission,t=>t("分配权限")+" · "+item.user,"aria-label");
          permission.onclick=()=>show("grant",item);
          change.onclick=()=>show("password",item);
        }
        line.append(el("code",item.user),status,permission,change);
        if(!locked){
          const label=item.enabled?"禁用":"启用";
          const toggle=el("button",t=>t(label));
          toggle.className="toggleLogin";
          ui.set(toggle,t=>t(label)+" · "+item.user,"aria-label");
          toggle.onclick=()=>toggleLogin(item);
          line.append(toggle);
        }
        list.append(line);
      }
      applyFilter();
      if(success)message(t=>(user?user+" · ":"")+t(success));
    }catch(e){message(e.message,true)}
    finally{filter.disabled=$("userCreate").disabled=$("userRefresh").disabled=false}
  }
  $("instance").onclick=()=>{menu.hidePopover();window.open("/admin/instance?db="+encodeURIComponent(document.documentElement.dataset.database),"_blank","noopener")};
  $("community").onclick=()=>{menu.hidePopover();window.open("/admin/community?db="+encodeURIComponent(document.documentElement.dataset.database),"_blank","noopener")};
  $("manageUsers").onclick=()=>{menu.hidePopover();filter.value="all";box.showModal();refresh()};
  $("userRefresh").onclick=()=>refresh();
  $("userCreate").onclick=()=>show("create");
  $("accountCancel").onclick=reset;
  box.onclose=reset;
  box.oncancel=e=>{if(pending)e.preventDefault()};
  form.onsubmit=async event=>{
    event.preventDefault();
    if(pending)return;
    if(action!=="grant"&&password.value!==repeat.value)return message(t=>t("两次密码不一致"),true);
    const payload={op:action,user:name.value};
    if(action==="grant"){payload.role=role.value;payload.previous=target.role}
    else payload.password=password.value;
    pending=true;
    $("accountSubmit").disabled=$("accountCancel").disabled=$("usersClose").disabled=true;
    try{
      await request("users",payload);
      if(action==="create")filter.value="all";
      await refresh(action==="create"?"已创建，请点击无权限分配角色。":"已保存");
    }catch(e){message(e.message,true)}
    finally{
      password.value=repeat.value="";
      pending=false;
      $("accountSubmit").disabled=$("accountCancel").disabled=$("usersClose").disabled=false;
    }
  };
}
