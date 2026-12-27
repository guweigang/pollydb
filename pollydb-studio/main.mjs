import {footerPageCSS,siteChromeCSS,siteFooter} from "./site-chrome.mjs";
import {withHubRecords,startQueryTiming} from "./hub-state.mjs";
import {reviewEvent} from "./database-forks.mjs";
import {pollyHub} from "./pollyhub.mjs";
import {studio} from "./studio.mjs";
import {tables} from "./catalog.mjs";
import {pullRequest} from "./pulls.mjs";
import {configureStudio,localHost,requestOrigin} from "./runtime-config.mjs";

export default async function handle(ctx) {
  try{configureStudio(ctx.runtime)}
  catch{return ctx.json({error:"Studio configuration unavailable"},503)}
  ctx.header("cache-control","no-store");
  ctx.header("content-security-policy","default-src 'none'; style-src 'unsafe-inline'; script-src 'self' 'unsafe-inline'; worker-src 'self'; connect-src 'self' blob:; img-src blob: data:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'");
  const host = ctx.header("host");
  const origin=requestOrigin(host);
  if(!origin)return ctx.json({error:"Host not allowed"},403);
  if(ctx.path==="/api/health"&&ctx.method==="GET")return ctx.json({ok:true,project:"pollydb-studio"},200);
  if(ctx.path.startsWith("/internal/")&&!localHost(host))return ctx.json({error:"Not found"},404);
  if(ctx.method==="POST"&&!["/internal/pulls","/internal/review-events"].includes(ctx.path)&&
    (ctx.header("x-studio")!=="query"||(ctx.header("origin")&&ctx.header("origin")!==origin)))
    return ctx.json({error:"仅支持同源请求"},403);
  const queryOnly=(ctx.method==="GET"||ctx.method==="POST")&&/^\/(?:admin\/)?api\/(?:rows|sql)$/.test(ctx.path);
  const writes=ctx.method==="POST"&&!queryOnly||/\/api\/(?:reviews?|dashboard)$/.test(ctx.path)||
    ctx.path==="/api/project"&&ctx.queryParam("section","")==="reviews";
  const trace=startQueryTiming(ctx);
  try{return await withHubRecords(()=>dispatch(ctx),writes,{trace,dbApi:ctx.runtime.db,queryContext:queryOnly?ctx:undefined})}
  catch{
    if(ctx.path.startsWith("/api/")||ctx.path.startsWith("/internal/")||ctx.path.includes("/api/"))
      return ctx.json({error:"Hub storage unavailable"},503);
    const en=/(?:^|;\s*)pollydb_locale=en(?:;|$)/.test(ctx.header("cookie")||"");
    return ctx.html(`<!doctype html><html lang="${en?"en":"zh-CN"}"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>PollyHub</title><style>*{box-sizing:border-box}body{margin:0;font:16px system-ui;color:#173247}main{padding:24px}${footerPageCSS}${siteChromeCSS}</style>
<main><h1>${en?"PollyHub is temporarily unavailable":"PollyHub 暂时无法访问"}</h1><p>${en?"Try reloading in a moment.":"请稍后刷新页面。"}</p></main>${siteFooter}</html>`,503);
  }finally{trace?.finish()}
}

async function dispatch(ctx){
  if(ctx.path==="/internal/review-events"&&ctx.method==="POST")return reviewEvent(ctx);
  if(ctx.path==="/internal/pulls"&&ctx.method==="POST"){
    const result=await pullRequest(ctx.runtime.db,ctx.bodyText(""),tables);
    return ctx.json(result.data,result.status);
  }
  if(ctx.path==="/admin"||ctx.path.startsWith("/admin/"))return studio(ctx);
  return pollyHub(ctx);
}
