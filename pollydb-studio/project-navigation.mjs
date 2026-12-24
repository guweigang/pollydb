import {languageControl} from "./site-chrome.mjs";
import {mark} from "./brand.mjs";
import {hubRoutes} from "./hub-routes.mjs";

const tabs=[
  ["overview","概览","Overview"],["data","数据","Data"],["schema","结构","Schema"],
  ["files","文件","Files"],["issues","Issues","Issues"],["reviews","PR","PR"]
];

export function projectNavigation(ctx,base,tab,viewer,localized=true){
  const en=localized&&/(?:^|;\s*)pollydb_locale=en(?:;|$)/.test(ctx.header("cookie")||"");
  const branch=ctx.queryParam("branch",ctx.queryParam("ref","main"));
  const ref=/^[\w][\w./-]{0,99}$/.test(branch)?branch:"main";
  if(tab==="workspace")tab=ctx.queryParam("files",null)!==null||ctx.queryParam("view","")==="files"?"files":
    ctx.queryParam("view","")==="structure"?"schema":"data";
  if(tab==="overview"&&ctx.queryParam("tab","")==="reviews")tab="reviews";
  const href=hubRoutes().url,query=new URLSearchParams(ctx.query);
  const login="/login?returnTo="+encodeURIComponent(ctx.path+(query.size?"?"+query:""));
  const label=zh=>en?projectLabels[zh]||zh:zh;
  const name=viewer?.replaceAll("&","&amp;").replaceAll("<","&lt;").replaceAll(">","&gt;");
  const account=viewer?`<a href="/notifications">${label("通知")}</a><a class="projectViewer" href="/${encodeURIComponent(viewer)}/">@${name}</a>`:
    `<a href="${login}">${label("登录")}</a><a href="/signup">${label("申请账号")}</a>`;
  return `<div class="projectChrome">
<header class="projectHeader"><a class="projectBrand" href="/"><img src="${mark}" alt="">PollyHub</a><a href="/explore">${label("探索")}</a><div class="projectAccount">${account}${languageControl("language",en)}</div></header>
<nav class="projectNav" aria-label="${label("数据库导航")}"><a class="projectPath" href="${href(base,ref)}">${base.slice(1)}</a><div class="projectTabs">${tabs.map(([key,zh])=>
    `<a href="${href(base,ref,key)}" data-project-tab="${key}"${tab===key?' aria-current="page"':""}>${label(zh)}</a>`).join("")}</div></nav>
</div>`;
}

export const projectLabels=Object.fromEntries([
  ...tabs.map(([,zh,en])=>[zh,en]),["数据库导航","Database navigation"],["探索","Explore"],
  ["通知","Notifications"],["登录","Sign in"],["申请账号","Sign up"]
]);

// Keep the discussion list URLs available when returning from other project views.
export function restoreDiscussionLinks(nav,viewer){
  if(!nav)return;
  const base=nav.querySelector(".projectPath").pathname;
  try{
    const saved=JSON.parse(sessionStorage.getItem("pollyhub-discussions:"+JSON.stringify([viewer,base])))?.lists;
    for(const [tab,section] of [["issues","issues"],["reviews","pulls"]]){
      const link=nav.querySelector('[data-project-tab="'+tab+'"]');
      const target=new URL(saved?.[tab]||link.href,location.origin);
      if(target.origin!==location.origin||target.pathname!==base+"/"+section)continue;
      const ref=new URL(link.href).searchParams.get("ref");
      if(ref)target.searchParams.set("ref",ref);
      else target.searchParams.delete("ref");
      link.href=target.href;
    }
  }catch{ /* Browser storage may be unavailable. */ }
}

export const projectNavigationCSS=`
@view-transition{navigation:auto}
::view-transition-group(*),::view-transition-old(*),::view-transition-new(*){animation-duration:0s}
.projectChrome{position:sticky;top:0;view-transition-name:pollyhub-project-chrome;z-index:4;min-width:0;color:#1e3548;font:13px/1.4 system-ui,sans-serif}
.projectChrome .projectHeader{display:flex;align-items:center;flex-wrap:nowrap;gap:14px;height:56px;padding:3px 14px 0;overflow:hidden;background:white;box-shadow:inset 0 3px #00796e;border-bottom:1px solid #d7e2eb}
.projectChrome a{color:#006d7b;text-decoration:none}
.projectChrome a:hover{text-decoration:underline}
.projectChrome .projectBrand{display:flex;align-items:center;gap:7px;color:#003f60;font-size:17px;font-weight:700;white-space:nowrap}
.projectBrand img{width:31px;height:31px}
.projectChrome .projectAccount{display:flex;padding:0;margin:0 0 0 auto;align-items:center;justify-content:flex-end;gap:12px;min-width:0;white-space:nowrap}
.projectAccount .projectViewer{overflow:hidden;text-overflow:ellipsis}
.projectChrome .projectNav{display:flex;align-items:stretch;gap:0;min-width:0;height:40px;margin:0;padding:0 8px 0 14px;background:#f6f9fb;border-bottom:1px solid #d7e2eb;overflow:hidden;flex-wrap:nowrap}
.projectChrome .projectPath{align-self:center;flex:0 1 auto;min-width:0;max-width:34%;padding-inline-end:12px;margin-inline-end:4px;border-inline-end:1px solid #d7e2eb;color:#1e3548;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.projectTabs{display:flex;align-items:stretch;min-width:0;overflow:auto;scrollbar-width:none}
.projectTabs a{display:flex;align-items:center;white-space:nowrap;padding:0 10px;border-bottom:2px solid transparent;font-weight:600}
.projectTabs a[aria-current=page]{color:#005d61;background:#e6f3f3;border-bottom-color:#008875}
.projectTabs a:hover{background:#eef7f7;text-decoration:none}
@media(max-width:520px){
  .projectChrome .projectHeader,.projectChrome .projectAccount{gap:8px}
  .projectChrome .projectHeader,.projectChrome .projectNav{padding-inline:8px}
  .projectChrome .projectHeader>a:nth-child(2),.projectAccount a[href="/notifications"]{display:none}
  .projectChrome .projectPath{padding-inline-end:6px}
  .projectTabs a{padding-inline:7px}
}
`;
