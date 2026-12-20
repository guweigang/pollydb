import {mark} from "./brand.mjs";

function community(render,signedIn){
  const $=id=>document.getElementById(id),main=$("main"),path=location.pathname;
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
  let database=new URLSearchParams(location.search).get("db")||(/^\/[^/]+\/[^/]+$/.test(path)&&!path.startsWith("/admin/")?path.split("/")[2]:"");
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
  function language(){
    document.documentElement.lang=en?"en":"zh-CN";
    const filter=document.querySelector("input[type=search]"),invite=document.querySelector(".cols input[placeholder]");
    if(filter)filter.placeholder=en?"Search databases":"搜索数据库";
    if(invite)invite.placeholder=en?"Username":"用户名";
    $("lang").textContent=en?"中文":"English";
    for(const n of document.querySelectorAll("*"))if(bindings.has(n))n.textContent=bindings.get(n)[+en];
  }
  $("lang").onclick=()=>{en=!en;document.cookie="pollydb_locale="+(en?"en":"zh-CN")+"; Path=/; Max-Age=31536000; SameSite=Lax";language()};
  language();
  async function api(url,data){
    const res=await fetch(scoped(url),data?{method:"POST",headers:{"Content-Type":"application/json","X-Studio":"query"},body:JSON.stringify(data)}:{});
    const result=await res.json();
    if(res.status===401&&personal)location.reload();
    if(!res.ok){
      const zh={"Invalid database request":"请检查数据库名和用途","Already requested":"已申请该数据库，请等待审批","Database unavailable":"数据库名已被使用","Account unavailable":"申请账号已不可用","Status changed":"状态已变化，请刷新","Invalid username or note":"请检查用户名和申请说明","Username unavailable":"用户名不可用，请选择其他名称","Invalid settings":"请检查路径前缀和注册策略，开放注册需要公开数据库","Registration policy changed":"注册策略已变更，请联系管理员","Password must be 12–1024 bytes":"密码长度须为 12 至 1024 字节","Not found":"未找到记录","Too many requests":"申请过于频繁，请稍后再试","Settings changed":"设置已更新，请刷新后重试","Access denied":"无权访问","Activation failed. Contact administrator.":"激活失败，请联系管理员"};
      throw Error((en?result.error:zh[result.error]||result.error)||"Unavailable");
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
    const box=node("section");container.append(box);
    async function draw(){
      const {items}=await api(url);
      const bar=div(node("h2",review?["建库审批","Database approvals"]:["我的建库申请","My database requests"]));
      box.replaceChildren(bar);
      if(!review){
        const name=input(),reason=node("textarea"),fields=node("div");
        name.maxLength=63;reason.maxLength=500;fields.hidden=true;
        bar.append(btn(["申请建库","Request a database"],()=>{fields.hidden=!fields.hidden;if(!fields.hidden)name.focus()},"push"));
        fields.append(field(["数据库名","Database name"],name),field(["用途","Purpose"],reason),
          node("p",["使用字母、数字、下划线或短横线，以字母或下划线开头。管理员批准后将创建独立数据库并授予你该库的管理权限。","Start with a letter or underscore. Letters, digits, underscores and hyphens are allowed. Approval creates a separate database and grants you admin access to it."]),
          btn(["提交申请","Apply"],async()=>{await api(url,{op:"apply",name:name.value.trim(),reason:reason.value});await draw()},"primary"));
        box.append(fields);
      }
      const stages={...status,created:["已建库","Created"],failed:["建库失败","Creation failed"],ungranted:["已建库，需手动授权","Created, grant required"]};
      if(!items.length)box.append(node("small",["暂无建库申请","No database requests"]));
      for(const r of items){
        const row=div(node("code",r.name),node("strong",r.user),node("small",stages[r.status],"pill"),node("small",new Date(r.at).toLocaleString()));
        const item=node("article");item.append(row,node("p",r.reason));
        if(review&&r.status==="pending"){
          const decide=async op=>{
            if(op==="approve"&&!confirm(en?"Create "+r.name+" and grant database admin to "+r.user+"?":"创建 "+r.name+" 并授予 "+r.user+" 该库管理权限？"))return;
            await api(url,{op,id:r.id});await draw();
          };
          row.append(btn(["批准建库","Approve creation"],()=>decide("approve"),"push"),btn(["拒绝","Reject"],()=>decide("reject")));
        }
        box.append(item);
      }
    }
    await draw();
  }
  render({$,main,path,signedIn,personal,api,btn,link,field,check,input,node,div,notice,status,secretLink,databasePanel,bindings,isEnglish:()=>en})
    .catch(e=>notice(e.message,true));
}

export function communityPage(render,brand,home,signedIn=false){
  return `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${brand}</title>
  <link rel="icon" href="${mark}"><style>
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
  </style><header><div><a class="brand" href="${home}"><img alt="" src="${mark}"><strong>${brand}</strong></a><nav id="nav"></nav><button id="lang"></button></div></header>
  <div id="notice" role="status"></div><main id="main"></main><script>(${community.toString()})(${render.toString()},${signedIn})</script></html>`;
}
