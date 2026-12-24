import {mark} from "./brand.mjs";

export function languageControl(id="language", en=false){
  return `<button type="button" id="${id}" class="siteLanguage" lang="${en?"zh-CN":"en"}">${en?"中文":"English"}</button>`;
}

const vhttpd='<a href="https://vhttpd.dev" target="_blank" rel="noopener">vhttpd</a>';
const pollydb='<a href="https://pollydb.com" target="_blank" rel="noopener">PollyDB</a>';
export const siteFooter=`<footer class="siteFooter">
  <span>Copyright &copy; <a href="https://www.bullsoft.org" target="_blank" rel="noopener">Bullsoft.org</a></span>
  <span class="siteCredits" lang="zh-CN">由 ${vhttpd} 和 ${pollydb} 驱动</span>
  <span class="siteCredits" lang="en">Powered by ${vhttpd} and ${pollydb}</span>
</footer>`;

export const siteChromeCSS=`
button.siteLanguage{border:0;border-radius:0;background:transparent;padding:4px 2px;min-height:28px;
  font:inherit;font-size:13px;color:#006d7b;cursor:pointer;white-space:nowrap;flex:none}
button.siteLanguage:hover{background:transparent;text-decoration:underline;text-underline-offset:3px}
button.siteLanguage:focus-visible,.siteFooter a:focus-visible{outline:2px solid #008875;outline-offset:2px}
footer.siteFooter{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:4px 16px;
  width:100%;margin:auto 0 0;padding:8px clamp(12px,2vw,24px);border-top:1px solid #d7e2eb;
  background:#f6f9fb;color:#526c80;font:12px/1.5 system-ui,sans-serif}
.siteFooter .siteCredits{margin-inline-start:auto;text-align:right}
.siteFooter a{color:#006d7b;background:transparent;border:0;padding:0;font-weight:inherit;text-decoration:underline;text-underline-offset:2px}
.siteFooter a:hover{color:#004652;background:transparent}
html:not([lang=en]) .siteCredits[lang=en],html[lang=en] .siteCredits[lang=zh-CN]{display:none}
`;

export const footerPageCSS=`body{min-height:100dvh;display:flex;flex-direction:column}`;

export function accountPage(brand,home,content,script){
  return `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>${brand}</title><link rel="icon" href="${mark}"><style>
*{box-sizing:border-box}body{margin:0;font:16px system-ui;color:#19312c;background:#f1f6f3}
.loginHeader{background:white;border-top:3px solid #00796e;border-bottom:1px solid #d7e2eb}
.loginHeader>div{min-height:53px;max-width:1160px;margin:auto;padding:8px clamp(12px,2vw,24px);
  display:flex;align-items:center;justify-content:space-between;gap:12px}
.loginBrand{display:flex;align-items:center;gap:7px;color:#003f60;font-size:17px;font-weight:700;text-decoration:none}
.loginBrand img{width:31px;height:31px}
.loginLayout{flex:1;display:grid;place-items:center;padding:24px 16px}
.accountCard{width:min(26rem,100%);min-width:0;background:white;border:1px solid #c4dad0;border-radius:12px;padding:clamp(20px,5vw,32px);overflow-wrap:anywhere}
.accountCard h1{margin-top:0;font-size:1.5rem}
.accountCard label{display:grid;gap:.4rem;margin:.9rem 0}
.accountCard :is(input,textarea){width:100%;min-width:0;border:1px solid #a9beb6;border-radius:6px}
.accountCard textarea{min-height:5rem;resize:vertical}
.accountCard :is(input,textarea,button){font:inherit;padding:.6rem}
.accountCard button,.accountCard a.primary{background:#006c58;color:#fff;border:0;border-radius:6px;cursor:pointer}
.accountCard form>button{display:block;margin-block-start:12px}
.accountCard button:disabled{opacity:.6;cursor:default}
.accountCard a.primary{display:inline-block;padding:.6rem;text-decoration:none}
.accountCard nav,.accountCard .row{display:flex;flex-wrap:wrap;align-items:center;gap:.75rem}
.accountCard nav{margin-top:1rem}
.accountCard a{color:#006c58}
.accountCard .pill{background:#e3f5f2;color:#00665d;border-radius:6px;padding:2px 9px}
.accountCard [role=status]:empty{display:none}
.accountCard .error{color:#a52d22}
${footerPageCSS}
${siteChromeCSS}
</style><header class="loginHeader"><div><a class="loginBrand" href="${home}"><img src="${mark}" alt="">${brand}</a>${languageControl("lang")}</div></header>
<div class="loginLayout">${content}</div>${siteFooter}${script}</html>`;
}
