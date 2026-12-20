import {pollyHub} from "./pollyhub.mjs";
import {studio} from "./studio.mjs";
import {tables} from "./catalog.mjs";
import {pullRequest} from "./pulls.mjs";

export default async function handle(ctx) {
  ctx.header("cache-control","no-store");
  ctx.header("content-security-policy","default-src 'none'; style-src 'unsafe-inline'; script-src 'self' 'unsafe-inline'; worker-src 'self'; connect-src 'self' blob:; img-src blob: data:; media-src 'self' blob:; frame-ancestors 'none'; base-uri 'none'");
  const host = ctx.header("host");
  if (!/^(127\.0\.0\.1|localhost)(:\d+)?$/.test(host)) return ctx.json({error:"Local only"},403);
  if(ctx.path==="/internal/pulls"&&ctx.method==="POST"){
    const result=await pullRequest(ctx.runtime.db,ctx.bodyText(""),tables);
    return ctx.json(result.data,result.status);
  }
  if(ctx.path==="/api/health" && ctx.method==="GET")return ctx.json({ok:true,project:"pollydb-studio"},200);
  if(ctx.method==="POST"&&(ctx.header("x-studio")!=="query"||
    (ctx.header("origin")&&ctx.header("origin")!=="http://"+host)))
    return ctx.json({error:"仅支持本地同源请求"},403);
  if(ctx.path==="/admin"||ctx.path.startsWith("/admin/"))return studio(ctx);
  return pollyHub(ctx);
}
