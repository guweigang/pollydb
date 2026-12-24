import {accountPage,footerPageCSS,languageControl,siteChromeCSS,siteFooter} from "./site-chrome.mjs";
import {subscribe} from "./live-client.mjs";
import {hubRoutes} from "./hub-routes.mjs";
import {projectLabels,projectNavigationCSS,restoreDiscussionLinks} from "./project-navigation.mjs";
import {mark} from "./brand.mjs";

function community(render,signedIn,viewer,routes,projectLabels,restoreDiscussionLinks,embedded){
  const root=embedded?.root||document;
  const $=id=>root.getElementById(id),main=$("main"),rawPath=location.pathname;
  const route=routes.parse(rawPath);
  const path=route?.db&&!rawPath.startsWith("/admin/")?route.base:rawPath;
  const personal=path==="/"&&signedIn;
  let en=document.cookie.split("; ").includes("pollydb_locale=en");
  const bindings=new WeakMap();
  function node(tag,text="",cls=""){
    const n=document.createElement(tag);n.className=cls;
    if(Array.isArray(text)){bindings.set(n,text);n.textContent=text[+en]}
    else n.textContent=text;
    return n;
  }
  const div=(...children)=>{const d=node("div","","row");d.append(...children);return d};
  let database=route?.db&&!rawPath.startsWith("/admin/")?route.db:new URLSearchParams(location.search).get("db")||"";
  const scoped=url=>{
    if(!database||!(url==="/"||url==="/login"||url==="/signup"||url==="/admin"||url.startsWith("/?")||url.startsWith("/api/")||url.startsWith("/admin/api/")))return url;
    const target=new URL(url,location.origin);
    if(!target.searchParams.has("db"))target.searchParams.set("db",database);
    return target.pathname+target.search+target.hash;
  };
  const link=(label,url,cls="")=>Object.assign(node("a",label,cls),{href:scoped(url)});
  const btn=(label,fn,cls="")=>{
    const b=node("button",label,cls);b.type="button";
    b.onclick=async()=>{b.disabled=true;notice("");try{await fn()}catch(e){notice(e.message,true)}finally{b.disabled=false}};
    return b;
  };
  const input=(value="",type="text")=>Object.assign(node("input"),{type,value});
  const field=(title,item)=>{const l=node("label");l.append(node("span",title),item);return l};
  const check=(label,value)=>{const c=input("","checkbox");c.checked=value;const l=node("label","","check");l.append(c,node("span",label));return [l,c]};
  function notice(text,error=false){$("notice").replaceChildren(node("span",text));$("notice").className=error?"error":""}
  const projectNav=root.querySelector(".projectNav");
  restoreDiscussionLinks(projectNav,viewer);
  const languageButton=$("language")||$("lang");
  for(const item of document.querySelectorAll(".projectChrome a")){
    const zh=Object.keys(projectLabels).find(key=>key===item.textContent||projectLabels[key]===item.textContent);
    if(zh)bindings.set(item,[zh,projectLabels[zh]]);
  }
  function language(){
    document.documentElement.lang=en?"en":"zh-CN";
    const filter=root.querySelector("input[type=search]"),invite=root.querySelector(".cols input[placeholder]");
    if(filter)filter.placeholder=en?"Search databases":"搜索数据库";
    if(invite)invite.placeholder=en?"Username":"用户名";
    if(languageButton){
      languageButton.textContent=en?"中文":"English";
      languageButton.lang=en?"zh-CN":"en";
    }
    projectNav?.setAttribute("aria-label",en?projectLabels["数据库导航"]:"数据库导航");
    for(const n of root.querySelectorAll("*"))if(bindings.has(n))n.textContent=bindings.get(n)[+en];
  }
  if(embedded)window.addEventListener("studio-language-change",()=>{
    en=document.documentElement.lang==="en";language();
  },{signal:embedded.signal});
  else languageButton.onclick=()=>{en=!en;document.cookie="pollydb_locale="+(en?"en":"zh-CN")+"; Path=/; Max-Age=31536000; SameSite=Lax";language()};
  language();
  async function api(url,data){
    const res=await fetch(scoped(url),data?{method:"POST",headers:{"Content-Type":"application/json","X-Studio":"query"},body:JSON.stringify(data)}:{signal:embedded?.signal});
    const result=await res.json();
    if(res.status===401&&personal)location.reload();
    if(!res.ok){
      const zh={"Invalid issue content":"请填写标题或评论，并检查内容长度","Issue changed":"Issue 已更新，请刷新后重试","Sign in required":"请登录后继续","Discussion unavailable":"暂时无法加载讨论，请稍后重试","Too many records for one mixed review":"本次混合评审的数据量过大","Mixed sync unavailable":"无法预览混合合并，请检查库状态和访问权限","Unresolved conflicts":"请先解决全部冲突","Schema choice would discard data":"此结构选择会丢失一侧的数据改动，请先合并数据或调整结构","Sync changed":"提交或 Schema 已变化，请重新预览","Invalid pull request":"请填写标题，最多 120 字","Branch transfer failed":"分支传输失败，请检查源库和目标库","Incompatible catalogs":"两个库的结构不兼容，或存在需要单独迁移的序列","No changes":"没有可提交的更改","Fork already exists":"你已经创建过独立 Fork","Database fork operation failed":"独立库操作失败，请检查数据库状态","Invalid transfer":"请检查目标空间和完整库名","Invalid member":"请检查账号和角色","Check membership":"成员状态有变或账号已加入","An active owner is required":"请至少保留一名可登录的所有者","Invalid namespace":"名称格式无效或已被系统保留","Namespace unavailable":"名称已被使用","Namespace busy":"名称正在使用中，请重试","Invalid profile":"请检查资料长度","Profile unavailable":"暂时无法加载主页","Sync changed":"分支已更新，请重新预览同步。","Sync unavailable":"同步暂不可用，请刷新后检查分支状态。","Unresolved conflicts":"请逐项解决全部冲突。","Incomplete preview":"冲突预览不完整，已停止同步。","Branch changed":"分支已有更新，草稿已保留，请复制草稿并刷新后比较。","README unavailable":"README 保存失败，请检查文件服务。","Invalid README":"README 内容无效。","Invalid database request":"请检查数据库名和用途","Already requested":"已申请该数据库，请等待审批","Database unavailable":"数据库名已被使用","Account unavailable":"申请账号已不可用","Status changed":"状态已变化，请刷新","Invalid username or note":"请检查用户名和申请说明","Username unavailable":"用户名不可用，请选择其他名称","Invalid settings":"请检查路径前缀和注册策略，开放注册需要公开数据库","Registration policy changed":"注册策略已变更，请联系管理员","Password must be 12–1024 bytes":"密码长度须为 12 至 1024 字节","Not found":"未找到记录","Too many requests":"申请过于频繁，请稍后再试","Settings changed":"设置已更新，请刷新后重试","Access denied":"无权访问","Activation failed. Contact administrator.":"激活失败，请联系管理员"};
      throw Object.assign(Error((en?result.error:zh[result.error]||result.error)||"Unavailable"),{status:res.status});
    }
    if(url==="/api/dashboard")database=result.database;
    if(url==="/admin/api/community"&&result.profile)database=result.profile.database;
    return result;
  }
  const status={pending:["待审核","Pending"],approved:["已批准","Approved"],rejected:["已拒绝","Rejected"],invited:["已邀请","Invited"],expired:["已过期","Expired"],active:["已激活","Active"],failed:["激活失败","Failed"],creating:["处理中","Processing"]};
  function secretLink(box,token){
    const url=location.origin+scoped("/signup")+"#"+token;
    const value=input(url);value.readOnly=true;value.onclick=()=>value.select();
    box.append(field(["保存此专属链接，7 天内有效。仅交给申请人。","Save this private link. Valid for 7 days. Share only with the applicant."],value));
  }
  async function databasePanel(container,review){
    const url=(review?"/admin":"")+"/api/database-requests";
    const box=node("section","","managementStack");container.append(box);
    async function draw(){
      const {items}=await api(url);
      const bar=div(node("h2",review?["建库审批","Database approvals"]:["我的建库申请","My database requests"]));
      bar.classList.add("managementActions");
      box.replaceChildren(bar);
      if(!review){
        const name=input(),reason=node("textarea"),fields=node("div","","managementStack");
        name.maxLength=63;reason.maxLength=500;fields.hidden=true;
        bar.append(btn(["申请建库","Request a database"],()=>{fields.hidden=!fields.hidden;if(!fields.hidden)name.focus()},"push"));
        fields.append(field(["数据库名","Database name"],name),field(["用途","Purpose"],reason),
          node("p",["使用字母、数字、下划线或短横线，以字母或下划线开头。管理员批准后将创建独立数据库并授予你该库的管理权限。","Start with a letter or underscore. Letters, digits, underscores and hyphens are allowed. Approval creates a separate database and grants you admin access to it."]),
          btn(["提交申请","Apply"],async()=>{await api(url,{op:"apply",name:name.value.trim(),reason:reason.value});await draw()},"primary"));
        box.append(fields);
      }
      const stages={...status,created:["已建库","Created"],failed:["建库失败","Creation failed"],ungranted:["已建库，需手动授权","Created, grant required"]};
      const list=node("div","","managementStack approvalList");
      box.append(list);
      if(!items.length)list.append(node("small",["暂无建库申请","No database requests"]));
      for(const r of items){
        const row=div(node("code",r.name),node("strong",r.user),node("small",stages[r.status],"pill"),node("small",new Date(r.at).toLocaleString()));
        row.classList.add("managementActions");
        const item=node("article","","managementStack");item.append(row);
        if(r.reason)item.append(node("p",r.reason));
        if(review&&r.status==="pending"){
          const decide=async op=>{
            if(op==="approve"&&!confirm(en?"Create "+r.name+" and grant database admin to "+r.user+"?":"创建 "+r.name+" 并授予 "+r.user+" 该库管理权限？"))return;
            await api(url,{op,id:r.id});await draw();
          };
          row.append(btn(["批准建库","Approve creation"],()=>decide("approve"),"push"),btn(["拒绝","Reject"],()=>decide("reject")));
        }
        list.append(item);
      }
    }
    await draw();
  }
  if(viewer&&$("nav"))$("nav").append(link("@"+viewer,"/"+viewer+"/","profileLink"));
  return render({$,main,root,embedded,path,route,routes,signedIn,viewer,personal,api,btn,link,field,check,input,node,div,notice,status,secretLink,databasePanel,bindings,isEnglish:()=>en})
    .catch(e=>{if(!embedded?.signal.aborted)notice(e.message,true)});
}

const communityCSS=`
  *{box-sizing:border-box}body{margin:0;background:#f4f7fa;color:#18354c;font:14px/1.6 system-ui,sans-serif;border-top:3px solid #005974}
  header{border-bottom:1px solid #d3dfe7;background:white}header>div,main{max-width:1160px;margin:auto;padding:12px 24px}
  header>div,nav,.row,.brand,.check{display:flex;align-items:center;gap:12px;flex-wrap:wrap}
  a{color:#006d7b;text-decoration:none}a:hover{text-decoration:underline}.brand{font-size:19px;gap:5px;color:#003f60}.brand img{width:37px}nav,.push,input[type=search]{margin-left:auto}
  h1,h2,h3{margin:0;font-size:21px}h2{font-size:17px}h3{font-size:14px;margin-top:18px}p,small{color:#526c80}p{margin:7px 0 14px}
  main{padding-top:32px}section{margin:18px 0;padding:20px;border:1px solid #d3dfe7;border-radius:8px;background:white;min-width:0}
  .project{display:block;padding:10px}.project strong{font-size:18px}.project:hover{background:#f4fafb;text-decoration:none}
  .pill{padding:2px 9px;background:#e3f5f2;color:#00665d;border-radius:6px}.narrow{max-width:450px;margin:auto;padding:26px}
  .forkCard{display:grid;gap:13px;border-left:3px solid #007568;margin-bottom:0}.forkCard .row:last-child{border-top:1px solid #e0e8ee;padding-top:14px}
  .cols article .row+.row{margin-top:6px}.cols article a{font-weight:600;overflow-wrap:anywhere;max-width:100%}.cols article p{margin-bottom:0}
  .cols{display:grid;grid-template-columns:1fr 1fr;gap:20px}label{display:block;margin:10px 0}label span{display:block;margin-bottom:4px}.check span{margin:0}
  button,.primary,input,select,textarea{padding:7px 11px;font:inherit;border:1px solid #cbdbe5;border-radius:5px;background:white;color:inherit;max-width:100%}
  label input:not([type=checkbox]),label select,textarea{width:100%}textarea{min-height:85px}button,.primary{cursor:pointer}.primary,.on{background:#007568;border-color:#007568;color:white}
  button:hover{border-color:#087784}button:disabled{opacity:.6}.grid{overflow:auto;max-height:64vh;margin-bottom:12px}
  table{border-collapse:separate;border-spacing:0;min-width:100%;text-align:left;font:13px/1.6 ui-monospace,monospace}
  th,td{padding:8px 12px;white-space:pre-wrap;overflow-wrap:anywhere;border:solid #dfe8ee;border-width:0 1px 1px 0;min-width:95px;max-width:420px}
  th{position:sticky;top:0;background:#edf3f7}article{border-top:1px solid #dfe8ee;padding:14px 0;margin-top:12px}pre,p,article{white-space:pre-wrap;overflow-wrap:anywhere}
  .empty{text-align:center;padding:42px 0}#notice{position:sticky;top:0;text-align:center;background:#ecfffb;color:#00665d;z-index:2}#notice.error{color:#ac3829;background:#fff1ee}
  @media(max-width:760px){.cols{grid-template-columns:1fr;gap:0}header>div,main{padding:12px}.row{gap:7px}input[type=search]{width:100%}nav{margin:0}}
  .hubHeader>div{display:grid;grid-template-columns:auto minmax(min-content,1fr) minmax(0,max-content)}
  .hubHeader .brand{flex-wrap:nowrap;white-space:nowrap}
  .hubPrimary{grid-column:2;margin:0}
  .hubPrimary:empty{display:none}
  .hubAccount{grid-column:3;grid-row:1;display:flex;align-items:center;justify-content:flex-end;gap:12px;min-width:0}
  .hubAccount nav{margin:0;justify-content:flex-end;min-width:0}
  @media(max-width:760px){
    .hubHeader>div,.hubAccount,.hubAccount nav{gap:8px}
    .hubHeader .brand{font-size:17px}.hubHeader .brand img{width:28px}
  }
  @media(max-width:400px){.hubPrimary{grid-column:1/-1;grid-row:2}}
  .issueActions{margin-inline-start:auto;justify-content:flex-end}
  .listSearch{display:flex;align-items:center;gap:8px;flex:0 1 300px;max-width:100%;margin-inline-start:auto}
  .listSearch input[type=search]{flex:1;min-width:0;width:auto;margin:0}
  .listSearch button{flex:none;white-space:nowrap}
  :is(.row,h2,h3)+.grid,.listToolbar+:is(article,.empty){margin-block-start:12px}
  @media(max-width:520px){.listSearch{flex-basis:100%}}
  .instanceSection{display:grid;grid-template-columns:minmax(0,1fr);gap:12px}
  .instanceSection>:is(.grid,p),.instanceToolbar p{margin:0}
  .instanceToolbar>div{flex:1 1 260px;min-width:0}
  .instanceToolbar .instanceSearch{flex:0 1 280px;width:min(280px,100%)}
  .instanceToolbar .instanceName{flex:0 1 210px;min-width:0}
  @media(max-width:520px){.instanceToolbar :is(.instanceSearch,.instanceName){flex-basis:100%;width:100%;margin-inline-start:0}}
  .managementStack:not([hidden]){display:grid;grid-template-columns:minmax(0,1fr);align-content:start;gap:12px}
  .managementStack>:is(section,article,label,p,h3){margin-block:0}
  .managementStack>:is(button,a,select){justify-self:start}
  .managementStack>code{overflow-wrap:anywhere}
  .managementActions{row-gap:12px}
  .managementActions>input{flex:1 1 140px;min-width:0}
  .managementActions>button{max-width:100%}
  #invite:empty{display:none}
  @media(max-width:520px){
    .managementActions>input{flex-basis:100%;width:100%}
    .managementActions>.push{margin-inline-start:0}
  }
  .issueText{white-space:pre-wrap;overflow-wrap:anywhere}
  .repoTitle{gap:9px}.repoTitle h1,.repoTitle>a:first-child{font-size:22px;overflow-wrap:anywhere}
  .outline{border:1px solid #cbdbe5;border-radius:5px;padding:6px 12px;background:#fff;font-weight:600}
  .repoTabs{border-bottom:1px solid #cbdbe5;gap:3px;margin-top:18px}
  .repoTabs button,.tableLink{border:0;background:transparent;border-radius:0}
  .repoTabs button,.repoTabs .repoTab{border-bottom:3px solid transparent;padding:9px 13px;color:#466276}
  .repoTabs button.on,.repoTabs button:hover,.repoTabs .repoTab[aria-current=page],.repoTabs .repoTab:hover{
    color:#005d61;border-color:#008875;text-decoration:none
  }
  .repoTabs button.on,.repoTabs .repoTab[aria-current=page]{font-weight:600}
  .repoBar{margin:17px 0;gap:9px}.repoBar select{max-width:60%;text-overflow:ellipsis}
  .overview,.readme{padding:0;overflow:hidden}.overview>.row,.readme>.row{padding:11px 16px;gap:10px;background:#f5f9fb;border-bottom:1px solid #dbe5ec}
  .overview>.row span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:56%}
  .overview .grid{margin-block-end:0}.overview th,.overview td{border-right:0;padding:10px 16px}.overview th{background:#fff;color:#526c80}
  .overview tr:hover{background:#f3faf9}.tableLink{padding:0;color:#006d7b;font-weight:600}.tableLink:hover{text-decoration:underline}
  .markdown{padding:22px 30px;min-width:0;font-size:15px;overflow-wrap:anywhere;overflow:auto}
  .markdown p,.markdown li{color:#243f50;white-space:normal}.markdown h1,.markdown h2{padding-bottom:6px;border-bottom:1px solid #e1e8ed;margin-bottom:14px}
  .markdown h1{font-size:24px}.markdown h2{margin-top:22px;font-size:19px}.markdown h3{font-size:16px}
  .markdown pre,.markdown code{background:#f1f5f7;border-radius:4px}.markdown pre{padding:14px;white-space:pre;overflow:auto}
  .markdown code{padding:2px 4px}.markdown img{max-width:100%}.markdown th{position:static}.markdown a[href]{text-decoration:underline}
  .markdown blockquote{border-left:3px solid #87aab6;margin:12px 0;padding-left:12px}
  .readme .cols{gap:0;grid-template-columns:repeat(2,minmax(0,1fr))}.mdSource{border-right:1px solid #d3dfe7}
  .mdSource .cm-editor,.readme .cols .markdown{height:55vh;overflow:auto}.mdSource .cm-scroller{overflow:auto}.mdSource button,.mdSource input{padding:2px}
  @media(max-width:760px){.readme .cols{grid-template-columns:100%}.markdown{padding:16px}.mdSource .cm-editor,.readme .cols .markdown{height:38vh}.repoTabs button,.repoTabs .repoTab{padding:7px}}
  .hubDialog{width:min(710px,94vw);max-height:86vh;padding:20px 24px;border:1px solid #cadbe5;border-radius:10px;color:inherit;box-shadow:0 12px 64px #1235;overflow:auto}
  .hubDialog::backdrop{background:#102d426e}.hubDialog>.row{margin-bottom:16px;padding-bottom:12px;border-bottom:1px solid #e0e8ed}
  .hubDialog article pre{max-height:170px;overflow:auto;background:#f3f7fa;padding:10px}.hubDialog .cols{grid-template-columns:repeat(2,minmax(0,1fr))}
  .copyLine{margin:12px 0}.copyLine .row{margin-top:4px;padding:6px 8px 6px 12px;background:#f3f7fa;border-radius:6px}
  .copyLine code{flex:1;min-width:140px;overflow-wrap:anywhere;user-select:all}.commitId{overflow-wrap:anywhere;max-width:100%}.commitLink{white-space:nowrap}
  .starred{color:#815400;background:#fff8dc;border-color:#ecd486}.syncError{color:#ab352a}
  @media(max-width:650px){.hubDialog{padding:14px}.hubDialog .cols{grid-template-columns:100%}.repoTitle button,.repoTitle a.outline{font-size:13px}.repoBar .push{margin-left:0}}
  #projectStart .repoTitle{min-height:38px}#projectStart .repoBar{min-height:38px}
  #projectStart i,.loadingGrid i{display:block;background:#e4ebf0;border-radius:4px;height:12px}
  .loadingGrid{display:grid;gap:26px;padding:24px 16px}
  .loadingGrid i{background:linear-gradient(90deg,#e4ebf0 22%,transparent 22% 30%,#eef3f6 30% 38%,transparent 38% 52%,#e4ebf0 52% 74%,transparent 74% 80%,#eef3f6 80%)}
  .loadingGrid i:nth-child(2n){width:92%}#openingBranch{max-width:70%;overflow:hidden;text-overflow:ellipsis}
  @media(prefers-reduced-motion:no-preference){.loadingGrid{animation:reading 1.1s ease-in-out infinite alternate}@keyframes reading{to{opacity:.6}}}
  .profileLink{font:600 13px ui-monospace,monospace}.profileLayout{display:grid;grid-template-columns:238px minmax(0,1fr);gap:36px}
  .profileLayout aside{overflow-wrap:anywhere}.profileLayout aside p{white-space:pre-line;margin-top:14px}
  .monogram{display:grid;place-items:center;background:#005974;color:white;width:78px;height:78px;border-radius:18px;font-size:31px;margin-bottom:15px}
  .profileLayout .repoTabs{margin-top:0}.profileList{padding:0 20px}.profileList article{padding:16px 0;overflow-wrap:anywhere}
  .profileList article+article,.timeline>.row{border-top:1px solid #e2e9ed}.profileList a{font-size:16px;font-weight:600}.profileList p{margin:4px 0 0}
  .timeline>.row{padding:12px 0;overflow-wrap:anywhere}.heat{display:grid;grid-template-rows:repeat(7,1fr);grid-auto-flow:column;grid-auto-columns:minmax(4px,14px);gap:3px;margin:15px 0 20px}
  .heat i{background:#e6edf1;aspect-ratio:1;border-radius:2px}.heat i[data-level="1"]{background:#84cfbf}.heat i[data-level="2"]{background:#269d8a}.heat i[data-level="3"]{background:#006358}
  @media(max-width:720px){.profileLayout{grid-template-columns:100%;gap:14px}.monogram{float:left;margin:0 14px 8px 0;width:56px;height:56px;font-size:22px}}
`;

function communityScript(render,signedIn,viewer){
  return `<script>window.pollyLive=${subscribe.toString()};(${community.toString()})(${render.toString()},${signedIn},${JSON.stringify(viewer)},(${hubRoutes.toString()})(),${JSON.stringify(projectLabels)},${restoreDiscussionLinks.toString()})</script>`;
}

export function registrationPage(render,viewer=""){
  return accountPage("PollyHub","/",`<main id="main" class="accountCard">
  <div id="signupContent"></div><p id="notice" role="status"></p><nav id="signupNav"></nav></main>`,
  communityScript(render,!!viewer,viewer));
}

export function communityPage(render,brand,home,signedIn=false,project=null,viewer="",profile=null,chrome=""){
  const hub=home==="/";
  const escape=text=>String(text||"").replaceAll("&","&amp;").replaceAll("<","&lt;").replaceAll(">","&gt;");
  // Only publication fields already authorized by the page route appear here.
  const initial=profile?`<div class="row repoTitle" aria-busy="true"><h1>${escape(profile.display||profile.name)}</h1><code>@${escape(profile.name)}</code></div><section class="loadingGrid"><i></i><i></i><i></i></section>`:project?`<div id="projectStart" aria-busy="true">
    <div class="row repoTitle"><a href="/${encodeURIComponent(project.owner)}/">${escape(project.owner)}</a><span>/</span><h1>${escape(project.database)}</h1>
    <small class="pill">${project.visibility==="public"?"Public":"Private"}</small></div>
    <p>${escape(project.description)}</p>
    <div class="row repoBar"><strong>⑂</strong><code id="openingBranch"></code><small role="status" id="openingState"></small></div>
    <section class="loadingGrid" aria-hidden="true"><i></i><i></i><i></i><i></i></section>
  </div>`:"";
  return `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${brand}</title>
  <link rel="icon" href="${mark}"><style>
  ${communityCSS}
  ${footerPageCSS}
  ${siteChromeCSS}
  body>main{width:100%;margin:0 auto}
  ${chrome?projectNavigationCSS+"body{border-top:none;scrollbar-gutter:stable} #notice{top:96px}":""}
  </style>${chrome||`<header${hub?' class="hubHeader"':""}><div><a class="brand" href="${home}"><img alt="" src="${mark}"><strong>${brand}</strong></a>
  ${hub?'<nav id="hubPrimary" class="hubPrimary"></nav><div class="hubAccount">':""}<nav id="nav"></nav>${languageControl("lang")}${hub?"</div>":""}</div></header>`}
  <div id="notice" role="status"></div><main id="main">${initial}</main>${siteFooter}${communityScript(render,signedIn,viewer)}</html>`;
}


// Community panels use their existing renderer in a shadow root so their styles,
// dialogs and event handlers remain independent of the table workspace.
export function embeddedProjectScript(render){
  const css=JSON.stringify(communityCSS).replaceAll("<","\\u003c");
  return `(host,branch,viewer,navigate,signal,kind)=>{
    const root=host.shadowRoot||host.attachShadow({mode:"open"});
    const style=document.createElement("style");
    style.textContent=${css};
    const notice=document.createElement("div"),main=document.createElement("main");
    notice.id="notice";notice.setAttribute("role","status");
    main.id="main";main.textContent=document.documentElement.lang==="en"?"Loading…":"正在加载…";
    root.replaceChildren(style,notice,main);
    const embedded={root,branch,navigate,signal,kind};
    (${community.toString()})(${render.toString()},true,viewer,(${hubRoutes.toString()})(),{},()=>{},embedded);
    return embedded;
  }`;
}
