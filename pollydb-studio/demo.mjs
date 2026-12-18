import {languageButton,localeScript} from "./locale.mjs";
import { mark } from "./brand.mjs";
// The landing page must not allocate a database branch.
export const home=`<!doctype html>
<html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="${mark}">
<title>在线体验 · PollyDB Studio</title>
<style>
*{box-sizing:border-box}body{margin:0;background:#f6f9fc;border-top:3px solid #04577b;color:#073b59;font:16px/1.75 system-ui,sans-serif}
header,main,footer{width:min(1120px,90%);margin:auto}header,footer,.actions,.line{display:flex;align-items:center;gap:14px}
header{padding:10px 0;border-bottom:1px solid #dce5df;font-size:20px;letter-spacing:-.6px}
header small,footer span{margin-left:auto}small,footer{color:#536d80;font-size:14px;letter-spacing:0}
.hero{display:grid;grid-template-columns:1.05fr 1fr;align-items:center;gap:6%;padding:clamp(52px,9vh,110px) 0}
.kicker,b{font:600 13px ui-monospace,monospace;color:#007582;letter-spacing:1.4px}
h1{font-size:clamp(38px,4.6vw,64px);line-height:1.23;margin:20px 0;letter-spacing:-.05em}em{color:#007582;font-style:normal}
p{color:#465f74;margin:10px 0;max-width:28em}.actions{margin:28px 0 12px;flex-wrap:wrap}
a{color:#10546d;text-decoration:none;padding:11px 19px;background:white;border:1px solid #cadad3;border-radius:5px;font-weight:600}
#guided{background:#007582;color:white;border-color:#007582}a:hover,#guided:hover{background:#124136;color:white}
figure{margin:0;background:white;border:1px solid #c6d6e2;border-radius:7px;overflow:hidden;box-shadow:0 10px 28px #093a5710;font:13px/1.6 ui-monospace,monospace}
.logo{width:56px;height:49px;object-fit:contain}
.line{padding:11px 16px;color:white;background:#063e5b;justify-content:space-between}.line small{color:#abdfed;font:12px system-ui}
table{border-collapse:collapse;width:100%;text-align:left}th,td{border:1px solid #deE7ef;padding:7px 12px}
th{background:#eff5fa}th small{display:block;font:11px monospace}
td:first-child{text-align:right;color:#165d9b}tr:nth-child(3){background:#def4f5}
figcaption{padding:12px 14px;color:#48637a}ins{display:block;background:#e5f8ef;color:#00694b;text-decoration:none;padding:7px 14px}
ol{list-style:none;padding:0;margin:0;display:grid;grid-template-columns:repeat(3,1fr);gap:4%}
li{border-top:1px solid #cfded6;padding:22px 0}h2{font-size:20px;margin:6px 0}li p{font-size:15px}
footer{padding:22px 0;border-top:1px solid #dce5df}#status{color:#08654c}
@media(max-width:800px){.hero,ol{grid-template-columns:1fr;gap:0}figure{margin-top:30px;font-size:11px}th,td{padding:5px}header small,footer span{display:none}.hero{padding:36px 0}a{padding:10px 14px}}
#language{font:13px system-ui;color:#07576e;background:white;border:1px solid #c8d6e0;border-radius:5px;padding:5px 9px;cursor:pointer;margin-left:auto}
</style>
<header><img class="logo" src="${mark}" alt="">
<strong>PollyDB Studio</strong><small>在线体验 · 无需注册</small>${languageButton}</header>
<main><section class="hero"><div>
<div class="kicker">POLLYDB  /  public.docs</div>
<h1>改一行数据，<br><em>回到修改前。</em></h1>
<p>在独立分支里，为一份发布说明添加更新。提交后，看看数据库怎样记录差异，再回到过去读一遍原文。</p>
<div class="actions"><a id="guided" href="/studio?guide=1">跟着做一次 →</a><a id="free" href="/studio">自由探索</a></div>
<small id="status">体验分支保留 4 小时，到期自动重置。请勿填写敏感信息。</small></div>
<figure aria-label="发布说明的版本差异示例">
<div class="line"><code>public.docs</code><small>示例分支 · main</small></div>
<table><tr><th>id <small>bigint · PK</small></th><th>title <small>varchar</small></th><th>body <small>varchar</small></th></tr>
<tr><td>1</td><td>版本数据库入门</td><td># 版本数据库入门</td></tr>
<tr><td>2</td><td>发布说明</td><td># 发布说明</td></tr>
<tr><td>3</td><td>搜索指南</td><td># 搜索指南</td></tr>
<tr><td>4</td><td>订单查询笔记</td><td># 订单查询笔记</td></tr></table>
<figcaption>差异 · docs[id = 2].body</figcaption>
<ins>+ ## 发布确认<br>+ 已通知运营团队。</ins></figure></section>
<div class="actions"><strong>更多体验</strong><a href="/studio?nodes=markdown">Markdown 标题与链接</a><a href="/studio?nodes=json">JSON 物流状态</a><a href="/studio?blobs">BLOB 单元格与历史</a><a href="/studio?files">文件库与版本对比</a></div>
<ol><li><b>01 / COMMIT</b><h2>提交修改</h2><p>编辑一篇 Markdown 文档，写下修改说明，留下一个版本。</p></li>
<li><b>02 / DIFF</b><h2>核对变化</h2><p>在提交历史中找到刚才的操作，并排对照字段修改前后的值。</p></li>
<li><b>03 / TIME TRAVEL</b><h2>浏览旧快照</h2><p>只读查看提交前的数据，再返回最新版本。刚才的修改依然保留。</p></li></ol></main>
<footer>PollyDB Studio · Powered by vhttpd<span>独立访客分支 · 共享示例数据</span></footer>
<script>
const {t}=${localeScript(true)};
function refresh(){
 const token=sessionStorage.getItem("studio-visitor");
 const remaining=Number(token?.split("_")[1])-Date.now();
 const active=remaining>0;
 if(token&&!active){
   sessionStorage.removeItem("studio-uploads:"+JSON.stringify(["playground","main",token]));
   sessionStorage.removeItem("pollydb-stage:"+JSON.stringify(["playground","main",token]));
   sessionStorage.removeItem("studio-visitor");sessionStorage.removeItem("studio-guide");
 }
 document.getElementById("free").textContent=active?t("继续探索"):t("自由探索");
 document.getElementById("status").textContent=active?t("当前分支剩余 ")+Math.ceil(remaining/60000)+t(" 分钟，继续使用已有数据。"):
 (token||location.search==="?expired"?t("上次体验已到期。"):"")+t("进入后分配独立分支，4 小时后自动重置。");
}
addEventListener("studio-language-change",refresh);addEventListener("pageshow",refresh);setInterval(refresh,30000);
</script></html>`;
export const homeEnglish=home.replace('lang="zh-CN"','lang="en"');
