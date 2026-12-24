import {embeddedProjectScript} from "./community.mjs";
import {hubPages} from "./hub-pages.mjs";
import {hubRoutes} from "./hub-routes.mjs";
import {restoreDiscussionLinks} from "./project-navigation.mjs";
import {subscribe} from "./live-client.mjs";
import {workflowCSS,reviewWorkflow} from "./review-workflow.mjs";
import {reviewPage,reviewHTML,reviewCSS} from "./review-page.mjs";
import {adminAccounts,accountMenu,accountHTML,accountCSS} from "./account-menu.mjs";
import {storageView,storageCSS} from "./storage.mjs";
import {transferCenter} from "./transfers.mjs";
import {blobBrowser} from "./blob-browser.mjs";
import { graphJS } from "./graph-vendor.mjs";
import { graphHistory,compareGraph } from "./graph.mjs";
import { gridCSS,gridJS } from "./grid-vendor.mjs";
import { dataGrid } from "./grid.mjs";
import { mark } from "./brand.mjs";
import {fileBrowser} from "./file-browser.mjs";
import {nodePlan} from "./nodes.mjs";
import { transfer } from "./transfer.mjs";
import { ddl } from "./schema.mjs";
import { client } from "./client.mjs";

import {siteChromeCSS,siteFooter} from "./site-chrome.mjs";
import {languageButton,localeScript,english} from "./locale.mjs";
const basePage = hub=>`<!doctype html>
<html data-app="${hub?'pollyhub':'studio'}" ${hub?'data-guest="yes" ':''}lang="zh-CN">
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<link rel="icon" href="${mark}">
<title>${hub?"PollyHub":"PollyDB Studio"}</title>
<style>${gridCSS}

*{box-sizing:border-box}
:root{--workspace-gap:12px;--line:#d7e2eb;--ink:#1e3548;--sub:#586f82;--green:#007582;--mint:#d8f1f3;--mono:ui-monospace,SFMono-Regular,Consolas,monospace}
body{margin:0;color:var(--ink);font:14px -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;height:100dvh;display:grid;grid-template:56px minmax(0,1fr) auto / 232px minmax(0,1fr)}
button,input,select,textarea{font:inherit;color:inherit}button,select{cursor:pointer;border:1px solid var(--line);background:white;border-radius:7px;padding:7px 11px;display:inline-flex;align-items:center;justify-content:center;gap:7px;white-space:nowrap}
button:hover{background:#eef5f2}button:disabled{opacity:.45;cursor:default}
:focus-visible{outline:2px solid #46a78b;outline-offset:2px}
svg{width:17px;height:17px;flex:none;vertical-align:middle}
header,.row,nav,footer{display:flex;align-items:center;gap:12px}
header{grid-column:1/-1;border-bottom:1px solid var(--line);padding:0 24px;gap:10px}
.brand{font-size:19px;letter-spacing:-.6px;font-weight:700}.brand span{font-weight:400;color:var(--sub)}
.logo{width:31px;height:31px}.push{margin-left:auto}
small,.muted,footer{color:var(--sub);font-size:13px}
.dot{display:inline-block;width:7px;height:7px;background:#15a478;border-radius:50%;margin-right:7px}
aside{background:#f6f9f8;border-right:1px solid var(--line);padding:24px 15px;overflow:auto;min-height:0}
.label{font-size:12px;color:var(--sub);margin:0 7px 13px;font-weight:550;letter-spacing:.7px}
.db{font:600 15px var(--mono);padding:0 7px 20px}
.db svg{color:var(--green)}
.search{border:1px solid #dbe3e0;background:white;border-radius:7px;padding:9px 10px;gap:8px;color:var(--sub);margin-bottom:20px}
input{border:0;background:transparent;outline:none!important;width:100%;font-size:13px}.search:focus-within{border-color:var(--green)}
#tree button{background:transparent;border:0;width:100%;justify-content:flex-start;gap:10px;padding:10px 12px;margin:2px 0;font:14px var(--mono)}
#tree button:hover{background:#edf2f0}#tree .chosen{background:var(--mint);color:#05684e;font-weight:600}
#tree span{overflow:hidden;text-overflow:ellipsis}
main{min-width:0;min-height:0;display:flex;flex-direction:column;padding:24px 30px 20px;gap:var(--workspace-gap)}
h1{font:600 24px var(--mono);margin:0;overflow:hidden;text-overflow:ellipsis}
nav{border-bottom:1px solid var(--line);gap:22px}
nav button{border:0;border-radius:0;border-bottom:2px solid transparent;background:none;padding:7px 2px 13px;color:var(--sub);font-weight:500}
nav .on{border-color:var(--green);color:var(--green);font-weight:600}
.primary{background:var(--green);color:white;border-color:var(--green)}.primary:hover{background:#075c49}
.panel{border:1px solid var(--line);border-radius:10px;overflow:auto;min-height:0}
table{border-collapse:separate;border-spacing:0;width:100%;white-space:nowrap;text-align:left;font-size:14px;font-variant-numeric:tabular-nums}
td,th{padding:0 18px;height:45px;border-bottom:1px solid #edf0ef;max-width:400px;overflow:hidden;text-overflow:ellipsis}
td+td,th+th{border-left:1px solid #edf0ef}
th{background:#f6f9f8;position:sticky;top:0;z-index:1;font:600 13px var(--mono);height:51px}
th button{background:none;border:0;font:inherit;padding:5px 0}
th small{font:11px var(--mono);color:#778884;margin-left:9px}
tr:last-child td{border-bottom:none}tbody tr:hover{background:#f5faf8}
.tag{font-size:12px;display:inline-block;padding:3px 9px;border-radius:12px;background:var(--mint);color:var(--green)}.out{color:#995319;background:#fff0dd}
footer{gap:9px}footer button{padding:6px}select{padding:6px}
#editor{display:grid;flex:none;gap:var(--workspace-gap);min-width:0}
#query:focus-within{border-color:#75adb9}
#editor .row{background:#f4f8fb;border:1px solid var(--line);border-radius:5px;padding:6px 9px;gap:8px;flex-wrap:wrap}
#editor .row button{font-size:13px;padding:5px 9px;border-radius:5px}
#editor small{font-size:12px}
#query{height:clamp(150px,29vh,360px);resize:vertical;min-height:100px;max-height:54vh;min-width:0;overflow:auto;background:white;border:1px solid var(--line);border-radius:5px}
#query .cm-editor{height:100%;font:14px/1.65 var(--mono)}
#query .cm-editor.cm-focused{outline:none}
#query .cm-scroller{font-family:inherit}
#query .cm-content{padding:10px 0;caret-color:var(--green)}
#query .cm-line{padding:0 12px}
#query .cm-gutters{background:#f6f9fc;border-right:1px solid #e0eaf2;color:#8195a5}
#query .cm-activeLine,#query .cm-activeLineGutter{background:#edf7fa}
#query .cm-activeLineGutter{color:var(--green)}
#query .cm-search input{width:auto;border:1px solid var(--line);background:white}
#sqlStale{color:#94540d;font-size:12px}
body .cm-tooltip-autocomplete .cm-completionIcon:after{font:600 11px var(--mono)}
body .cm-tooltip-autocomplete .cm-completionIcon-keyword:after{content:"K"}
body .cm-tooltip-autocomplete .cm-completionIcon-property:after{content:"C"}
body .cm-tooltip-autocomplete .cm-completionIcon-class:after{content:"T"}
#queryPosition{font:12px var(--mono);color:var(--sub)}
body .cm-tooltip.cm-tooltip-autocomplete{border:1px solid var(--line);border-radius:5px;background:white;overflow:hidden;box-shadow:0 5px 20px #19364d22;z-index:10}
body .cm-tooltip.cm-tooltip-autocomplete>ul{font:13px/1.85 var(--mono);max-height:min(250px,36vh)}
body .cm-tooltip.cm-tooltip-autocomplete ul li[aria-selected="true"]{background:#006f7b;color:white}
body .cm-tooltip-autocomplete .cm-completionDetail{font-style:normal;opacity:.8;margin-left:18px;font-size:12px}
@media(max-width:1000px){#queryPosition{display:none}}
@media(max-width:680px){#editor .row small{display:none}#editor .row{gap:4px;padding:5px}#editor .row button{padding:5px 7px}#query{height:25vh}}

textarea{font:15px/1.7 var(--mono);padding:15px 18px;width:100%;height:clamp(105px,20vh,260px);resize:vertical;border:0;outline-offset:-2px!important;display:block;color:#20544b}

#notice{white-space:pre-wrap;overflow-wrap:anywhere;color:var(--sub);font-size:13px}
#notice.error{color:#ad3939}#notice:empty,[hidden]{display:none!important}
#menu{display:none}
@media(max-width:1350px){th,td{padding-inline:10px}th small{margin-left:3px}th button{gap:3px}}
@media(max-width:850px){body{grid-template-columns:195px minmax(0,1fr)}main{padding:20px 16px}th,td{padding:0 12px}th small{display:none}}
@media(max-width:680px){body{grid-template-columns:100%;grid-template-rows:55px minmax(0,1fr) auto}aside{display:none;position:fixed;top:55px;bottom:0;left:0;width:245px;z-index:3;box-shadow:15px 0 28px #19342e14}aside.open{display:block}#menu{display:flex}header{padding:0 12px}.brand{font-size:16px}.logo,.wide{display:none}nav{gap:15px}nav button{font-size:13px}footer{gap:5px;flex-wrap:wrap}.row{gap:8px}h1{font-size:19px}}
#branch{max-width:170px;font:13px var(--mono)}
nav{overflow:auto;flex:none}#compare,#diffDetails{flex-wrap:wrap}#diffDetails select{max-width:100%}#diffDetails small{overflow-wrap:anywhere}#compare select{max-width:35%}
dialog{border:1px solid var(--line);border-radius:15px;padding:24px;width:min(470px,95vw);color:var(--ink)}
dialog::backdrop{background:#0c292d50}
dialog h2{font-size:19px;margin:0 0 8px}
#form{display:grid;gap:15px}#fields{display:grid;gap:12px;max-height:52vh;overflow:auto}
#fields label{display:grid;grid-template-columns:105px 1fr auto;gap:8px;align-items:center;overflow-wrap:anywhere}
dialog input:not([type=checkbox]){border:1px solid #ccd8d4;padding:9px;border-radius:6px;min-width:0}
dialog input:disabled{background:#f5f7f7;color:var(--sub)}dialog input[type=checkbox]{width:auto}
#failure,.danger{color:#ae3838}#save.danger{background:#b73e38;color:white;border-color:transparent}
td button{font-size:13px;border:0;padding:5px 8px;color:var(--green)}
tbody tr{background:white}
#rows .old{color:#983d39;background:#fff3f1}#rows .new{color:#096449;background:#ecfaf4}
#rows .wrap{white-space:pre-wrap;overflow-wrap:anywhere;padding-block:9px}
@media(max-width:680px){.branchLabel{display:none}#branch{max-width:95px}nav{gap:9px}nav i{display:none}}
#fields>div{white-space:pre-wrap;line-height:1.65;overflow-wrap:anywhere}
#mergeTools,#resolve{flex-wrap:wrap}#source,#destination{max-width:35%;overflow:hidden;text-overflow:ellipsis}
#branchCompare{gap:8px;flex-wrap:wrap;padding:8px 12px;border-bottom:1px solid var(--line);font-size:13px}
#branchCompare select{max-width:min(230px,35vw);font:12px var(--mono)}
#branchCompare button{font-size:12px;padding:5px 9px}
.commitLine .delta:empty{display:none}
.commitLine span.delta:not(.commitMsg){font:600 12px var(--mono)}
.commitLine span.delta.minus:not(.commitMsg){color:#924408;background:#fff1df}
#network:not([hidden]){display:flex;align-items:flex-start;overflow:auto}
.branchChart{position:sticky;left:0;flex:none;padding:0 0 0 4px;background:#f6f9fc;border-right:1px solid var(--line);min-height:100%}
.branchChart svg{display:block;width:auto;height:auto}
@media(max-width:680px){.branchChart{position:static}.commitLine{gap:6px;padding:0 8px}}
.commitList{min-width:max-content;flex:1}
.commitLine{height:var(--commit-step);border-bottom:1px solid var(--line);padding:0 12px;gap:9px;font-size:13px}
.commitLine:hover{background:#f4f8fb}
.currentCommit{background:#ecf8f9}
.commitLine strong,.commitLine span:not(.commitMsg){background:var(--mint);color:var(--green);padding:3px 6px;border-radius:4px;font:12px var(--mono)}
.commitLine strong{background:var(--green);color:white}
.commitMsg{max-width:360px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
.commitLine small{margin-left:auto}.commitLine code{font:13px var(--mono);color:#225887}
.commitLine button{padding:4px 8px;color:var(--green)}
input[type=checkbox]{width:auto;accent-color:var(--green);cursor:pointer}
.large{width:min(710px,96vw);max-height:92dvh}
.stack{display:grid;gap:13px;min-width:0;grid-template-columns:minmax(0,1fr)}
.tools{flex-wrap:wrap;gap:8px}.tools select{max-width:100%}
#newName{flex:1;min-width:150px}
#columnBox{overflow-x:auto;padding-bottom:3px}
.definition{display:grid;grid-template-columns: minmax(130px,1fr) 150px 78px 40px 40px 36px;min-width:532px;gap:8px;align-items:center}
.definition input[type=checkbox]{justify-self:start}
#ddl,.item pre{font:13px/1.6 var(--mono);background:#f3f7f6;padding:13px;border-radius:8px;white-space:pre-wrap;overflow-wrap:anywhere;margin:0;color:#235849}
.warning{background:#fff5e8;color:#935715;padding:12px;border-radius:8px;font-size:13px}
#items{max-height:45vh;overflow:auto}.item{border:1px solid var(--line);border-radius:9px;padding:12px;overflow-wrap:anywhere}
.item pre{margin-top:7px}
#batchBar{flex-wrap:wrap;padding:9px 12px;background:#eef8f4;border-radius:8px}
#batchBar button,#structureBar button,.item button{font-size:13px;padding:6px 10px}
#basketBtn{color:var(--green);background:#edf8f4;border-color:#cae6db}
#nsFilter{flex:1;min-width:0}#manage,#newTable{font-size:13px;padding:7px}
#newTable{margin-left:auto;color:var(--green)}
#tree .pending{margin-left:auto;font:11px var(--mono);color:#935715}



#structureBar{flex-wrap:wrap}
@media(max-width:780px){#schema{display:none}#basketBtn,#insert{padding:7px}#batchBar{gap:5px}}
#tableTools{gap:8px;flex-wrap:wrap}
#tableTools button{font-size:13px;padding:6px 11px}
#summary{overflow:hidden;white-space:nowrap;text-overflow:ellipsis;flex:1;min-width:50px}
#filterBtn.active{background:var(--mint);color:var(--green);border-color:#bfe3d8}
#rules .row>*,#keyList select{min-width:0}
#rules select{flex:0 0 24%;width:24%}
#rules input{flex:1 1 0}
@media(max-width:600px){#rules .row{display:grid;grid-template-columns:1fr 1fr 34px}#rules select{width:100%}#rules input{grid-column:1/3}#rules button{grid-column:3;grid-row:1/3}}
#keyList select{flex:1}
#progress,#importError,#indexError{overflow-wrap:anywhere}
#indexSQL{margin:0;white-space:pre-wrap;overflow-wrap:anywhere;background:#f3f7f6;color:#235849;padding:16px;border-radius:7px}
#importPreview{max-height:34vh}
#importBox #firstRow{width:82px}

@media(max-width:680px){#summary{display:none}#rules .row{gap:4px}#rules select{padding:6px 1px}}
[data-guest]:not([data-independent]) :is(#manage,#newTable,#structureBar,#addIndex),[data-guest] #merge,html:not([data-guest]) #restart,.past :is(#insert,#create,#branch,.branchLabel,#manage,#newTable,#importBtn,#basketBtn,nav button:not(#data):not(#nodes)),body:not(.past) #timeBar{display:none!important}
#home,#tour,#clock,#restart,#lesson,#merge{display:none!important}
html[data-readonly] :is(#insert,#basketBtn,#manage,#newTable,#structureBar,#addIndex,#importBtn){display:none!important}
[data-guest] #restart{margin-left:auto}
#timeBar{background:#fff5dd;border-radius:8px;padding:6px 12px}
#mdBox{width:min(1100px,96vw)}
#mdPanes>.writer,#mdPanes>#previewMD{height:68dvh;overflow:auto}
#mdPanes>#previewMD{padding:8px 16px}
#previewMD,#hits{overflow-wrap:anywhere;line-height:1.7}
#previewMD blockquote{margin-left:0;border-left:3px solid #007582;padding-left:12px;color:#526864}
#previewMD code,mark{background:#dcf5e9;border-radius:4px;padding:2px 4px}
#hits{max-height:52vh;overflow:auto}#hits article{padding:12px;border-top:1px solid var(--line)}
#hits strong{margin-right:auto}#hits p{margin:6px 0;color:#536662}#terms{flex:1;min-width:0}
#tableTools,#mdTools,#hits .row{flex-wrap:wrap}
html:not([data-guest]) :is(#home,#tour,#clock,#lesson){display:none!important}
#home{color:var(--green);text-decoration:none}#clock{font:13px var(--mono);color:var(--sub);white-space:nowrap}
#lesson{flex-wrap:wrap;padding:14px;background:#edf8f1;border:1px solid #cce7d9;border-radius:10px}
#lesson div{flex:1;min-width:180px;line-height:1.6}#lesson small{display:block;color:#36594e}
#lesson strong{color:#065e49}
@media(max-width:820px){[data-guest] header{flex-wrap:wrap;gap:7px;padding:8px 12px}[data-guest] body{grid-template-rows:auto minmax(0,1fr) auto}[data-guest] .brand span{display:none}[data-guest] aside.open{top:90px}[data-guest] main{overflow:auto}[data-guest] #panel{min-height:180px}}
#failure:empty{display:none}
#dialog.rowEdit{width:min(860px,95vw);padding:26px 30px;max-height:95dvh;box-shadow:0 15px 60px #102f3026}
.rowEdit #form{gap:18px;grid-template-columns:minmax(0,1fr)}
.rowEdit #heading{margin:0;font-size:20px}
.rowEdit #target{margin-top:-10px;overflow-wrap:anywhere}
.rowEdit #fields{gap:16px;max-height:calc(95dvh - 255px);min-height:60px;padding:2px 3px 2px 1px}
.rowEdit #fields label{grid-template-columns:minmax(90px,16%) minmax(0,1fr) auto auto;gap:10px;align-items:baseline}
.rowEdit #fields label>input:not([type=checkbox]),.rowEdit #fields textarea{grid-column:2/-1}
.rowEdit #fields label:has(>.fieldEditors,>small)>:is(input,textarea){grid-column:2/4}
.rowEdit #fields label:has(>.fieldEditors):has(>small)>textarea{grid-column:2/3}
.rowEdit #fields label>.fieldEditors{grid-column:4;align-self:start;color:var(--green);font-size:13px;margin-top:2px}
.rowEdit #fields label>small{white-space:nowrap}
.rowEdit #fields label:has(textarea:disabled) button{visibility:hidden}
.rowEdit #fields textarea,.rowEdit input:not([type=checkbox]){font:14px/1.55 system-ui,sans-serif;border:1px solid #ccd8d4;border-radius:7px;padding:10px 12px;min-width:0;color:var(--ink)}
.rowEdit #fields textarea{height:44px;min-height:44px;resize:vertical}
.rowEdit #fields textarea.longValue{height:clamp(160px,33dvh,360px);font:14px/1.7 var(--mono)}
.rowEdit #fields :is(input,textarea):disabled{background:#f5f7f7;color:var(--sub)}
.rowEdit #fields textarea:focus,.rowEdit input:not([type=checkbox]):focus{border-color:#13836b;box-shadow:0 0 0 2px #00758218;outline:none!important}
.rowEdit #msgLabel{display:grid;gap:8px;border-top:1px solid var(--line);padding-top:16px}
.rowEdit #form>.row{gap:10px;flex-wrap:wrap}.rowEdit #form>.row button{padding:10px 16px}
@media(max-width:640px){
#dialog.rowEdit{padding:18px 14px}
.rowEdit #form{gap:14px}
.rowEdit #fields label{grid-template-columns:1fr auto auto;align-items:center;gap:7px}
.rowEdit #fields label>.fieldEditors{grid-column:3;grid-row:1;margin:0;padding:5px 8px}
.rowEdit #fields label>small{grid-column:2;grid-row:1}
.rowEdit #fields label>:is(textarea,input:not([type=checkbox])){grid-row:2;grid-column:1/-1!important;font-size:16px}
.rowEdit #form>.row button{padding:9px 10px}.rowEdit #form>.row{gap:6px}
}
.writer{min-height:260px;order:1;flex:1;display:flex;flex-direction:column;border:1px solid #c8d9d3;border-radius:10px;overflow:hidden}
.writer:focus-within{border-color:#69ad96}
.writerBar,.writerTools,.writerModes,.writerPanes{display:flex;align-items:center;gap:4px}
.writerBar{background:#f6f9f8;padding:8px 12px;border-bottom:1px solid var(--line);gap:16px}
.writerBar>small{margin-left:auto;white-space:nowrap}
.writerBar button{background:transparent;border:0;padding:5px 10px;border-radius:5px;color:#48625d}
.writerBar button:hover{background:#e6efeb}
.writerTools button{font:600 16px Georgia,serif;min-width:32px;height:30px;padding:3px}
.writerTools button:nth-child(3){font-style:italic}
.writerTools button:first-child{font:600 14px var(--mono)}
.writerModes{border:1px solid #dce6e2;border-radius:7px;padding:2px;background:white;font-size:13px}
.writerModes [aria-pressed=true]{color:#076448;background:#dbf2e9;font-weight:600}
.writerPanes{align-items:stretch;min-height:0;flex:1;gap:0}
.writer .docSource,.writer article{width:0;flex:1;height:100%;resize:none;padding:22px 26px;overflow:auto;border:0;border-radius:0;outline:none!important;color:var(--ink)}

.writer[data-mode=split] article{border-left:1px solid var(--line)}
.writer[data-mode=write] article,.writer[data-mode=read] .docSource,.writer[data-mode=read] .writerTools{display:none}
.prose{font:16px/1.8 system-ui,sans-serif;overflow-wrap:anywhere}
.prose :is(h1,h2,h3){font:650 1.2em/1.5 system-ui,sans-serif;white-space:normal;margin:1.1em 0 .5em}
.prose h1{font-size:1.55em}.prose>:first-child{margin-top:0}
.prose p,.prose ul,.prose ol{margin:.65em 0}.prose ul,.prose ol{padding-left:1.4em}
.prose li::marker{color:var(--green)}.prose blockquote{border-left:3px solid #4aa78a;margin:12px 0;padding-left:14px;color:#507068}
.prose code,.prose pre{padding:3px 6px;background:#edf6f1;border-radius:4px;white-space:pre-wrap}
@media(max-width:760px){
.writerBar{padding:6px;gap:0;justify-content:space-between}.writerTools{gap:0}.writerTools button{min-width:26px}
.writerModes{margin-left:auto}.writerModes button{padding:5px 7px}
.writerBar>small,.writerModes [data-mode=split]{display:none}
.writer .docSource,.writer article{padding:15px;font-size:16px}
.writer{min-height:180px}
}
#nodeBox{display:grid;gap:var(--workspace-gap);padding:16px;background:#f6f9f8;border:1px solid var(--line);border-radius:10px}
#nodeBox .row{flex-wrap:wrap;gap:10px}
#nodeBox label{display:flex;align-items:center;gap:8px;color:var(--sub);font-size:13px}
#nodeBox select,#nodeBox input{font-size:14px;background:white;color:var(--ink);border:1px solid #c8d7d2;border-radius:7px;padding:8px 10px;max-width:100%;min-width:0}
#nodeBox input{width:170px;flex:1}
#nodeBox #nodeCompare{max-width:min(52vw,380px)}
#nodeBox summary{font:13px var(--mono);color:var(--green);cursor:pointer}
#nodeBox details[open]>:is(#nodeBranches,#nodeSQL){margin-block-start:var(--workspace-gap)}
#nodeBranches{display:flex;gap:15px;flex-wrap:wrap;max-height:20vh;overflow:auto;padding-block-end:10px}
#nodeBranches details{padding-left:12px;border-left:1px solid #bcd9cf}
#nodeBranches button{display:block;background:none;border:none;font:13px var(--mono);padding:6px 8px}
#nodeBranches button:is(:hover,.chosen){background:#d8eee5;color:var(--green)}
#nodeSQL{margin-bottom:0;white-space:pre-wrap;overflow-wrap:anywhere;max-height:18vh;overflow:auto;line-height:1.6}
#nodeBox:not([hidden])~#panel td.wrap{font:14px/1.7 var(--mono);overflow-wrap:anywhere}
@media(max-width:760px){#nodeBox{padding:9px;max-height:46vh;overflow:auto;flex:none}#nodeBox label{max-width:100%}}
#files{width:100%;border:none;justify-content:start;background:transparent;padding:11px 12px;margin-bottom:15px;gap:10px}
#files:hover,.inFiles #files{background:var(--mint);color:var(--green);font-weight:600}
.inFiles main>nav,.inFiles #basketBtn,#fileActions:empty,#fileStatus:empty{display:none}
#fileTools{display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:12px;border-top:1px solid var(--line);padding-top:18px}
#fileTools .row,#fileActions,.fileVersion{flex-wrap:wrap;gap:7px}
#fileVersion{max-width:min(340px,60vw)}

#fileTitle,.fileVersion span,#fileContent{overflow-wrap:anywhere}
#fileStatus{color:#a24533}
#fileContent{display:grid;gap:12px;grid-template-columns:minmax(0,1fr);max-height:65dvh;overflow:auto}
.filePreview,.fileLines{padding:16px;border:1px solid var(--line);border-radius:9px}
.filePreview img{display:block;max-width:100%;max-height:52dvh;margin:auto}
.filePreview details>*:not(summary){margin-left:18px}.filePreview details{font:14px/1.9 var(--mono)}.filePreview summary{cursor:pointer;color:var(--green)}
.filePreview pre,.fileLines{margin:0;white-space:pre-wrap;line-height:1.65}
.fileVersion{padding:12px 0;border-bottom:1px solid var(--line)}.fileVersion span{flex:1;min-width:140px}
.filePair{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}
.fileLines>*{display:block;text-decoration:none}.fileLines del{background:#ffedeb;color:#9f342d}.fileLines ins{background:#ddf6e8;color:#05664c}
#fileSubmit{justify-self:end}
@media(max-width:680px){.filePair{grid-template-columns:1fr}#fileTools .row{max-width:100%}.inFiles #schema{display:none}}
#uploadTasks:empty,#uploadInfo:empty{display:none}
#uploadTasks{display:grid;gap:8px;max-height:24vh;overflow:auto}
.uploadTask{background:#f0f7f4;border:1px solid #d6e8e2;border-radius:9px;padding:10px 12px;flex-wrap:wrap}
.uploadTask span{min-width:100px;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
progress{accent-color:var(--green);height:12px;max-width:100%}
#fileBox:has(#uploadDashboard){width:min(780px,96vw);max-height:96dvh;padding:20px}
#fileBox:has(#uploadDashboard) #fileContent{max-height:76dvh;gap:9px}
.uploadPath label{white-space:nowrap;font-size:13px}
.uploadPath input{flex:1;min-width:0;font:13px var(--mono)}
#uploadInfo{display:grid;gap:5px;font:12px var(--mono);color:var(--sub);max-height:90px;overflow:auto}
#uploadInfo>div{display:grid;grid-template-columns:minmax(90px,1fr) minmax(145px,1.2fr) minmax(65px,1fr) auto;gap:10px;align-items:center;padding:4px 1px}
#uploadInfo strong{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--ink)}
#uploadInfo progress{width:100%;accent-color:var(--green);height:9px}
#uploadInfo code{font:inherit;text-align:right}
@media(max-width:650px){#uploadInfo>div{grid-template-columns:minmax(70px,1fr) auto;gap:4px}#uploadInfo{max-height:120px}}
#uploadDashboard{min-height:250px;overflow-wrap:normal}
#uploadDashboard .uppy-Dashboard-inner{border:1px solid var(--line);border-radius:6px;background:#f6f9fc}
#uploadDashboard .uppy-StatusBar-actionBtn--upload{background:var(--green)}
#uploadDashboard .uppy-Dashboard-browse{color:var(--green)}
#uploadDashboard .uppy-Dashboard-AddFiles-title{font:500 17px/1.65 system-ui;color:var(--ink)}
#uploadDashboard svg{width:revert;height:revert}

/* Database workspace */
header{box-shadow:inset 0 3px #04577b;padding-inline:14px;gap:9px;background:white}
.logo{display:block;width:48px;height:44px;object-fit:contain}
.brand{color:#073f60;white-space:nowrap}.brand span{color:#007987}
#home{color:var(--green);margin-left:10px}
#schema,#range,#number,#metrics,#branch,#database{font:12px var(--mono);font-variant-numeric:tabular-nums}
#database{font-size:14px;font-weight:600;overflow:hidden;text-overflow:ellipsis}
#schema{background:#edf3f8;color:#395976;border:1px solid #dce6ed;padding:3px 6px;border-radius:4px}
aside{background:#f3f7fa;padding:15px 11px}
.label{margin-bottom:8px}.db{padding-bottom:8px}#files{margin-bottom:11px;padding:7px}
.search{padding:6px 8px;margin-bottom:12px;border-radius:4px}
#tree button{font-size:13px;padding:7px 8px;gap:8px;margin:0}
#tree button:hover{background:#e8eff5}#tree .chosen{color:#006876;background:var(--mint);box-shadow:inset 3px 0 #008892}
#tree small{font:11px var(--mono);margin-left:auto;overflow:hidden;text-overflow:ellipsis}
#tree .pending+small{margin-left:0}
.columnTree{margin:3px 8px 6px 16px;padding-left:5px;border-left:1px solid #cddce6;max-height:30vh;overflow:auto}
.columnTree div{display:flex;align-items:center;gap:5px;height:25px;font:12px var(--mono)}
.columnTree b,.grid th b{font:600 10px var(--mono);color:#92a9b9;min-width:16px}
.columnTree .key b,.grid th b{color:#995608;background:#fff0cd;border-radius:3px;text-align:center;padding:2px}
.columnTree small{max-width:47%}
main{padding:15px 18px 12px}
h1{font-size:20px}nav{gap:19px}nav button{padding:5px 1px 10px}
header,aside,nav,#tableTools,main>.row,footer{font-size:13px}
:is(header,aside,main>.row) :is(button,select){border-radius:5px;padding:5px 9px}
table{font-size:13px}th,td{padding-inline:11px;height:35px;border-color:#e2eaf0}
td+td,th+th{border-color:#e2eaf0}th{height:38px;background:#eef4f8;color:#29475e}
.panel{border-radius:5px}
#sheet{flex:1 1 0;min-height:130px;background:white;border:1px solid var(--line);border-radius:5px;font:13px var(--mono);color:var(--ink)}
#sheet .tabulator-header,#sheet .tabulator-col{background:#eef4f8;border-color:var(--line);color:#29475e}
#sheet .tabulator-col-content{padding:6px 9px}
#sheet .tabulator-col-title button{display:grid;grid-template-columns:auto auto auto;justify-content:start;gap:2px 5px;background:none;border:none;font:600 13px var(--mono);padding:0}
#sheet .tabulator-col-title small{grid-row:2;grid-column:1/-1;color:var(--sub);text-align:left;font:11px var(--mono)}
#sheet .tabulator-col-title b{font:600 10px var(--mono);background:#fff0cd;color:#995608;padding:2px}
#sheet .tabulator-col-resize-handle:hover{background:#00889266}
#sheet .tabulator-row{background:white;color:var(--ink)}
#sheet .tabulator-row-even{background:#f7fafd}
#sheet .tabulator-row:hover{background:#edf7fb}
#sheet .tabulator-cell{padding:9px;border-color:#dee7ee;border-bottom:1px solid #dee7ee;line-height:17px;min-height:36px}
#sheet .tabulator-cell.tabulator-frozen{background:#f2f7fa}
#sheet.limitFreeze .tabulator-frozen{position:relative!important;left:auto!important}
#sheet .tabulator-frozen-left{border-right:2px solid #75a4b6}
#sheet .numeric{color:#15589b}
#sheet .nullValue{font-style:italic;color:#77899c}
#sheet .marked{background:#fffaf0}
#sheet .changed{background:#fff1c9;box-shadow:inset 3px 0 #da9409}
#sheet .tabulator-cell.tabulator-range-selected{background:#d7eff4;outline:1px solid var(--green);outline-offset:-1px}
/* Highlight the component's selected cells rather than an overlay spanning frozen panes. */
#sheet .tabulator-range-overlay{display:none}
#sheet .tabulator-cell.pick.tabulator-range-selected{background:inherit;outline:none}
#sheet .tabulator-cell.changed.tabulator-range-selected{background:#fef1cb}
#sheet .tabulator-cell.tabulator-editing{padding:0;border:2px solid var(--green);background:white}
#sheet .tabulator-cell :is(input:not([type=checkbox]),textarea){font:13px/1.55 var(--mono);min-height:32px;max-height:240px}
#sheet .tabulator-cell button{border:0;background:transparent;color:var(--green);padding:0 5px;font:12px system-ui}
#sheet .tabulator-cell button.danger{color:#ae3838}
#sheet .pick input{vertical-align:middle;margin:0 7px 0 0}
#sheet .pick small{font:11px var(--mono)}
#sheet .tag{line-height:14px;padding-block:2px}
#freeze{max-width:150px}
#gridHelp{font-size:12px}
@media(max-width:1100px){#gridHelp{display:none}#importBtn{margin-left:auto}}
footer{background:#f4f8fb;padding:5px 9px;border-top:1px solid var(--line)}
#metrics{border-left:1px solid #c8d6e0;padding-left:10px}
@media(max-width:900px){#metrics{display:none}main{padding:10px}header{gap:6px;padding-inline:8px}}
@media(max-width:680px){.logo{width:35px;height:33px}.brand span,#schema{display:none}main>.row{flex-wrap:wrap}footer{padding:4px}#range,#number,footer select{font-size:11px}header .brand{font-size:15px}}
.fieldEditors{display:flex;align-self:start;gap:4px}
.fieldEditors button{font:12px system-ui;padding:6px;color:var(--green)}
.writer .docSource{padding:0;min-width:0;background:#fbfcfe}
.writer .cm-editor{height:100%;font:14px/1.7 var(--mono)}
.writer .cm-scroller{font-family:inherit}
.writer .cm-editor.cm-focused{outline:none}
.writer .cm-content{padding:12px 0}
.writer .cm-line{padding-inline:10px}
.writer .cm-gutters{background:#f3f7fa;border-color:var(--line)}
.writer:has(.jsonTree) .writerTools button{font:13px system-ui;padding:4px 8px}
.jsonTree{font:13px/1.8 var(--mono);overflow-wrap:anywhere}
.jsonTree details>div{padding-left:14px;border-left:1px solid var(--line)}
.jsonTree button{display:inline;text-align:left;border:none;color:#145482;white-space:pre-wrap;overflow-wrap:anywhere;padding:3px}
.prose [tabindex]{cursor:pointer}
.prose [tabindex]:hover{color:var(--green);text-decoration:underline}
.docError,.docPlan{margin:0;padding:8px 14px;border-top:1px solid var(--line);max-height:15vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;font-size:12px}
.docError{color:#a03630}.docError:empty,.docPlan:empty{display:none}
#mdBox .stack,#mdPanes,.writerPanes{min-width:0}
@media(max-width:640px){.rowEdit #fields label>.fieldEditors{padding:0}#docTitle{font-size:15px}.writerBar{flex-wrap:wrap}.writer .cm-editor{font-size:16px}}
#fileList:not([hidden]){flex:1;min-height:300px;display:flex;flex-direction:column}
#fileRows{min-height:245px;flex:1;overflow:hidden;position:relative}
#fileRows>div{height:100%;--wx-color-primary:#007582;--wx-color-primary-hover:#006675;--wx-font-family:system-ui,sans-serif}
#fileSelection{padding:8px 12px;min-height:48px;border-top:1px solid var(--line);background:#f6f9fc;flex-wrap:wrap;gap:6px}
#fileSelection strong{max-width:36%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#fileSelection strong+small{margin-right:auto}
#fileSelection button{font-size:13px;padding:5px 9px}
#fileRows .wx-filemanager input{width:100%}
#fileRows .wx-filemanager .wx-file-icon{max-width:100%}
#fileRows .wxi-folder{color:#bc7a19}
#fileRows .wxi-file{color:#147792}
#fileTools{padding-top:10px}
#fileRows .wx-toolbar .wx-left>.wx-name{display:none}
#fileRows .wx-toolbar .wx-search-input{max-width:100%}
#fileRows .wx-modes button:has(.wxi-view-column){display:none}
#fileRows .wx-filemanager .wx-content{min-width:0}
#fileRows .wx-filemanager .wx-content-wrapper{margin-block-start:var(--workspace-gap)}
#fileRows .wx-filemanager{--wx-font-family:system-ui,sans-serif}
.docPlan{line-height:1.5}
#mdBox .row{flex-wrap:wrap}
#docTitle{min-width:0;overflow-wrap:anywhere}
@media(max-width:760px){.inFiles main{overflow:auto}#fileList:not([hidden]){min-height:380px}}
.blobField{display:grid;grid-template-columns:minmax(90px,16%) minmax(0,1fr);gap:10px;align-items:baseline}
.blobPicker{padding:12px;display:grid;gap:9px;overflow-wrap:anywhere;background:#f7fafc;border:1px dashed #aac2cc;border-radius:7px}
.blobPicker.drag{background:var(--mint);border-color:var(--green)}.blobPicker .row{flex-wrap:wrap}
#sheet .blobCell{display:inline-flex;align-items:center;gap:5px;width:100%}
#sheet .blobCell button:first-child{font:12px var(--mono);color:var(--green);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#sheet .blobCell button:last-child{flex-shrink:0}
#blobBox{width:min(920px,95vw);max-height:94dvh}
#blobBox h2{font:600 17px var(--mono);margin:0;overflow-wrap:anywhere}
#blobKey,#blobList button,#blobMeta{overflow-wrap:anywhere}
#blobDownload{background:var(--green);padding:8px 12px;border-radius:6px;color:white;text-decoration:none;white-space:nowrap}
.blobSplit{display:grid;grid-template-columns:minmax(0,1fr) minmax(200px,28%);gap:16px}
#blobView{min-height:250px;height:44dvh;background:#f5f8fb;border:1px solid var(--line);border-radius:6px;display:grid;place-items:center;overflow:auto}
#blobView pre{font:12px/1.65 var(--mono);padding:14px;white-space:pre-wrap;overflow-wrap:anywhere;align-self:start;justify-self:stretch;min-width:0}
#blobView img,#blobView video,#blobView audio{max-width:100%;max-height:43dvh;object-fit:contain}
#blobMeta{white-space:pre-wrap;color:var(--sub);font:12px/1.65 var(--mono);margin-top:10px}
#blobList{display:flex;flex-direction:column;gap:6px;max-height:55dvh;overflow:auto}
#blobList button{display:grid;gap:4px;text-align:left;white-space:normal;line-height:1.5;justify-content:stretch;flex:none}
#blobList .active{background:var(--mint);border-color:var(--green)}
@media(max-width:660px){.blobSplit,.blobField{grid-template-columns:minmax(0,1fr)}#blobList{max-height:23dvh}#blobView{height:32dvh;min-height:150px}}
#transfers{width:min(790px,96vw);padding:18px}
#transfers h2{font-size:17px;margin:0}
#transfers>.row{flex-wrap:wrap;gap:8px var(--workspace-gap)}
#transferBtn{white-space:nowrap;color:var(--green)}
#transferList{margin:var(--workspace-gap) 0;max-height:62vh;overflow:auto;border-block:1px solid var(--line)}
#transferList section{display:grid;align-items:center;grid-template-columns:62px minmax(0,1fr) auto;gap:7px 12px;padding:13px 4px}
#transferList section+section{border-top:1px solid var(--line)}
#transferList b{color:var(--green);font:600 12px var(--mono)}
#transferList strong,#transferList small{overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
#transferList small{max-width:230px}
#transferList progress{grid-column:1/3;width:100%;height:9px;accent-color:var(--green)}
#transferList code{font:12px var(--mono);justify-self:end}
#transferList span{grid-column:1/3;font-size:12px;overflow-wrap:anywhere;color:var(--sub)}
#transferList .row{justify-content:end;flex-wrap:wrap;gap:5px}
#transferList button{padding:5px 9px;font-size:12px}
#transferError{color:#ad3c32}
@media(max-width:670px){#transferList section{grid-template-columns:54px minmax(0,1fr)}#transferList section>:nth-child(n+3){grid-column:1/-1;justify-self:start}#transferList small{max-width:100%}#transferScope{font-size:11px}#transferBtn{padding:6px}}
.headerControls{display:flex;align-items:center;flex:1;gap:inherit;min-width:0;overflow-x:auto;scrollbar-width:none;padding-block:4px}
.headerControls>*{flex-shrink:0}
header>.siteLanguage{margin-inline-start:4px}
:lang(en) nav{gap:15px}
:lang(en) nav button{white-space:nowrap}
${hub?"":storageCSS}
${hub?"/* project navigation styles */":""}
[data-guest] body:has(>.projectChrome){grid-template-rows:auto auto minmax(0,1fr) auto;scrollbar-gutter:stable}
body>.projectChrome,body>.workspaceToolbar{grid-column:1/-1}
#projectOverview,#projectDiscussions{grid-column:1/-1;grid-row:3;min-width:0;overflow:auto;background:#f4f7fa;font:14px/1.6 system-ui,sans-serif}
[data-guest] .projectChrome .projectHeader{box-shadow:inset 0 3px #00796e}
.workspaceToolbar{min-width:0;min-height:40px;padding:4px 14px;border-bottom:1px solid var(--line);background:white;overflow-x:auto;gap:8px}
.workspaceToolbar>*{flex:none}
.workspaceToolbar .branchLabel{margin-left:0}
.workspaceToolbar :is(button,select){padding:5px 9px;border-radius:5px}
@media(max-width:680px){
  body:has(>.projectChrome)>main{grid-column:1;grid-row:3}
  body:has(>.projectChrome)>aside.open{grid-column:1;grid-row:3;position:relative;inset:auto;width:min(245px,100%)}
}
.brand a{color:inherit;text-decoration:none}
[data-app=pollyhub] header{box-shadow:inset 0 3px #00796e}
[data-app=pollyhub] .brand span{display:inline;font-weight:700}
${accountCSS}
${reviewCSS}
${workflowCSS}
${siteChromeCSS}
body>.siteFooter{grid-column:1/-1;grid-row:3}
body:has(>.projectChrome)>.siteFooter{grid-row:4}
</style>
<header>
<div class="headerControls">
<button id="menu" aria-label="数据库浏览器">☰</button>
<img class="logo" src="${mark}" alt="">
<div class="brand"><a href="${hub?'/':'/admin'}" target="_blank" rel="noopener">${hub?'Polly<span>Hub</span>':'PollyDB <span>Studio</span>'}</a></div>
<button id="connection" popovertarget="accountMenu">正在连接…</button>
<a id="home" href="/">体验首页</a><button id="tour">操作引导</button><small id="clock"></small><button id="restart">重置</button>
<small class="push branchLabel">⑂ 分支</small>
<select id="branch" aria-label="切换分支"></select><button id="create" title="新建分支">＋ 分支</button>
<button id="review">合并申请</button>
</div>
${languageButton}
</header>
${accountHTML(!hub)}
<aside><div class="label">数据库浏览器</div>
<div class="row db"><i data-icon="db"></i><span id="database" hidden>—</span><select id="dbPicker" aria-label="切换数据库" style="flex:1;min-width:0;font:600 14px var(--mono)"></select><button id="tabMode" hidden title="在新标签页打开" aria-pressed="true">↗</button><button hidden id="createDb" title="新建数据库">+</button></div>
<button id="files"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6"><path d="M3 19V5h7l2 3h9v11zM3 10h18"/></svg>文件库</button>
${hub?'':'<button hidden id="storage"><i data-icon="db"></i>存储管理</button>'}
<div class="row tools" style="margin-bottom:12px"><select id="nsFilter" aria-label="筛选 Schema"><option value="">全部 Schema</option></select><button id="manage">管理</button></div>
<label class="row search"><i data-icon="search"></i><input type="search" id="search" placeholder="搜索数据表" aria-label="搜索数据表"></label>
<div class="row label">数据表 <span id="count"></span><button id="newTable">＋ 建表</button></div>
<div id="tree"></div></aside>
<main>
<section class="row" id="lesson" hidden aria-live="polite"><div><strong id="stepTitle"></strong><small id="stepText"></small></div>
<button id="go" class="primary"></button><button id="skip">退出引导</button></section>
<div class="row"><h1 id="title">Studio</h1><small id="schema"></small>
<button class="push" id="refresh" title="刷新目录和数据" aria-label="刷新"><i data-icon="refresh"></i></button><button id="transferBtn" disabled>传输中心</button><button id="basketBtn">暂存区 · 0</button><button id="insert" hidden class="primary">＋ 新增行</button></div>
<div class="row" id="timeBar"><strong id="version"></strong><button class="push" id="live">返回最新</button></div>
<nav><button id="data"><i data-icon="grid"></i>表数据</button><button id="structure"><i data-icon="fields"></i>表结构</button><button id="indexes">索引</button><button id="nodes">节点查询</button><button id="sql"><i data-icon="sql"></i>SQL Console</button><button id="history">历史记录</button><button id="diff">差异</button><button id="graph">分支图谱</button><button id="merge">合并</button></nav>
<form id="nodeBox" hidden>
<div class="row"><label>字段<select id="nodeColumn"></select></label>
<select id="nodeKind" aria-label="数据格式"><option value="markdown">Markdown</option><option value="json">JSON</option></select>
<label>节点<select id="nodeList"></select></label>
<input id="nodePath" aria-label="JSON 路径" maxlength="180" placeholder="例如 items.0.sku">
<input id="nodeTerm" aria-label="结果筛选" maxlength="100" placeholder="结果包含…">
<button id="nodeRun" class="primary">执行查询</button></div>
<div class="row"><label>对比版本<select id="nodeCompare"></select></label>
<small>→ 当前视图</small></div>
<details id="nodeTree"><summary>节点树</summary><div id="nodeBranches"></div></details>
<details><summary>SQL 预览</summary><pre id="nodeSQL"></pre></details>
</form>
<div class="row" id="mergeTools" hidden>来源 <select id="source" aria-label="来源分支"></select> → 目标 <strong id="destination"></strong><button id="previewDiff" hidden></button><button hidden class="primary push" id="applyMerge">合并…</button></div>
<div class="row" id="resolve" hidden>全部冲突统一采用<select id="resolution"><option value="">选择解决方式</option><option value="SOURCE">来源分支</option><option value="TARGET">目标分支</option></select></div>
<div class="row" id="compare" hidden><select id="from" aria-label="旧版本"></select> → <select id="to" aria-label="新版本"></select><button id="compareGo">对比</button></div>
<div class="row" id="diffDetails" hidden></div>
<div id="editor" hidden><div id="query"></div>
<div class="row"><small>只读 SELECT · 最多 200 行</small><span id="queryPosition"></span><span hidden id="sqlStale">下方为上次查询结果</span>
<select id="sqlShelf" class="push" style="max-width:180px" aria-label="SQL 历史与收藏"></select><button id="sqlStar" title="收藏 SQL">☆</button><button id="example">示例 SQL</button>
<button id="completeSQL" title="显示补全建议 · Ctrl + Space">补全</button>
<button id="formatSQL" title="格式化 SQL · Shift + Alt + F">格式化</button>
<button id="run" class="primary" title="运行 SQL · Ctrl / ⌘ + Enter"><i data-icon="play"></i>运行<span class="wide" id="runKey">⌘ ↵</span></button></div></div>
<div class="row" id="tableTools" hidden><button id="fulltext">全文搜索</button><button id="filterBtn">筛选</button><small id="summary"></small><button id="clearFilters" hidden>清除</button><select id="freeze" aria-label="冻结左侧列"></select><button id="resetGrid" title="重置列宽和冻结列">重置列</button><small class="push" id="gridHelp" title="Enter 确认，Esc 取消，多行用 Shift + Enter 确认。使用 ⌘ / Ctrl + C、V 复制粘贴。"></small><button id="importBtn">导入</button><button id="exportBtn">导出</button></div>
<div class="row" id="indexBar" hidden><small>按字段顺序查看索引，主键和唯一约束受保护。</small><button class="push primary" id="addIndex">＋ 新建索引</button></div>
<div class="row" id="batchBar" hidden><strong id="picked"></strong><button class="push" id="bulkUpdate">批量编辑</button><button class="danger" id="bulkDelete">批量删除</button><button id="unpick">取消选择</button></div>
<div class="row" id="structureBar" hidden><button id="addField">＋ 添加字段</button><button id="rename">重命名表</button><button id="moreDDL">Schema 管理</button></div>
${hub?'':'<section id="storagePanel" hidden></section>'}
<div id="fileTools" hidden><small id="fileCount"></small>
<div class="row"><select id="fileVersion" aria-label="文件快照"></select><button id="filePrev" hidden>上一页</button><button id="fileNext" hidden>下一页</button><button id="findFileHistory">按路径查历史</button><button id="uploadFile" class="primary push">↑ 上传文件</button></div></div>
<div id="uploadTasks" hidden></div>
<div class="row" id="branchCompare" hidden></div>
<div id="notice" role="status"></div>
<div class="panel" id="fileList" hidden><div id="fileRows"></div><div class="row" id="fileSelection"></div></div>
<div class="panel" id="network" hidden></div>
<div id="sheet" hidden></div>
<div class="panel" id="panel" hidden><table><thead id="head"></thead><tbody id="rows"></tbody></table></div>
<footer hidden><span id="range"></span><span id="metrics" title="返回列数和本页请求耗时"></span><select class="push" id="size" aria-label="每页行数"><option value="10">10 行 / 页</option><option value="25">25 行 / 页</option><option value="50">50 行 / 页</option></select>
<button id="prev" aria-label="上一页"><i data-icon="left"></i></button><span id="number"></span><button id="next" aria-label="下一页"><i data-icon="right"></i></button></footer>
</main>
${siteFooter}
<dialog id="transfers" aria-labelledby="transferTitle">
<div class="row"><h2 id="transferTitle">传输中心</h2><small id="transferScope"></small><button class="push" data-close="transfers">关闭</button></div>
<div id="transferList"></div>
<div id="transferError" role="alert"></div>
<small>关闭面板后下载继续。刷新后可在此标签页续传。移除任务会清除浏览器缓存，已另存的文件保留。</small>
</dialog>
<dialog id="fileBox" class="large"><div class="stack">
<div class="row"><h2 id="fileTitle"></h2><button class="push" data-close="fileBox">关闭</button></div>
<div id="fileActions" class="row"></div><div id="fileStatus" role="status"></div><div id="fileContent"></div></div></dialog>
<dialog id="mdBox" class="large"><div class="stack">
<div class="row"><h2 id="docTitle">Markdown</h2><button class="push" data-close="mdBox">关闭</button><button class="primary" id="applyMD">应用到表单</button></div>
<div id="mdPanes"></div>
</div></dialog>
<dialog id="findBox" class="large"><form class="stack" id="findForm">
<div class="row"><h2>全文搜索</h2><button class="push" type="button" data-close="findBox">关闭</button></div>
<div class="row"><input id="terms" maxlength="160" required placeholder="输入关键词，空格分隔" aria-label="关键词"><button class="primary" id="findGo">搜索</button></div>
<label id="scanChoice"><input type="checkbox" id="scan"> 扫描所有文本字段（含标题）</label>
<small role="status" id="searchStatus"></small><div id="hits"></div></form></dialog>
<dialog id="blobBox" aria-labelledby="blobTitle">
<div class="stack"><div class="row"><h2 id="blobTitle"></h2><a class="push" id="blobDownload" hidden>下载原件</a><button data-close="blobBox">关闭</button></div>
<small id="blobKey"></small><div class="blobSplit"><div><div id="blobView" role="status"></div><div id="blobMeta"></div></div><div id="blobList" aria-label="文件版本"></div></div></div>
</dialog>
<dialog id="dialog"><form id="form">
<h2 id="heading"></h2><small id="target"></small>
<div id="fields"></div>
<label id="msgLabel">提交说明<input id="message" maxlength="300" required></label>
<div id="failure" role="alert"></div>
<div class="row"><button class="push" id="cancel" type="button">取消</button><button type="submit" id="stage" formnovalidate hidden>加入暂存区</button><button id="save" class="primary">提交</button></div>
</form></dialog>
 <dialog id="designer" class="large"><form id="designForm" class="stack">
<div class="row"><h2>Schema 管理</h2><button type="button" class="push" id="closeDesign">关闭</button></div>
<div class="row tools">
<select id="operation" aria-label="结构操作">
<option value="createTable">新建数据表</option><option value="createSchema">新建 Schema</option>
<option value="renameTable">重命名表</option><option value="addColumn">添加字段</option><option value="renameColumn">重命名字段</option>
<option value="dropColumn">删除字段</option><option value="dropTable">删除表</option><option value="dropSchema">删除空 Schema</option></select>
<select id="namespace" aria-label="Schema"></select><select id="relation" aria-label="数据表"></select>
<select id="attribute" aria-label="字段"></select><input id="newName" aria-label="新名称" maxlength="63">
</div>
<div id="columnBox" class="stack"><div class="definition muted"><span>字段名</span><span>类型</span><span>长度</span><span>主键</span><span>非空</span></div>
<div class="stack" id="definitions"></div><button type="button" id="more">＋ 添加字段</button></div>
<div class="stack"><strong>SQL 预览</strong><pre id="ddl"></pre></div>
<div class="warning">表结构由所有分支共享。执行后立即生效，不能通过行数据的 Revert 撤销。</div>
<input id="confirmName" autocomplete="off" aria-label="输入待删除对象名称">
<div class="danger" id="designError" role="alert"></div>
<div class="row"><label><input type="checkbox" id="ack"> 确认对全库执行以上 SQL</label><button class="push primary" id="applyDDL">执行变更</button></div>
</form></dialog>
<dialog id="basket" class="large"><form id="basketForm" class="stack">
<div class="row"><h2>暂存区</h2><button class="push" type="button" id="closeBasket">关闭</button></div>
<small id="stageInfo"></small><div id="items" class="stack"></div>
<label>提交说明<input id="commitMsg" required maxlength="300" placeholder="说明本次变更的目的"></label>
<div id="stageError" class="danger" role="alert"></div>
<div class="row"><button type="button" class="danger" id="discard">清空暂存</button><button class="primary push" id="publish">统一提交</button></div>
</form></dialog>
<dialog class="large" id="filterBox"><form class="stack" id="filterForm">
<div class="row"><h2>高级筛选</h2><button type="button" class="push" data-close="filterBox">取消</button></div>
<div class="row"><select id="joinMode"><option value="AND">满足全部条件 · AND</option><option value="OR">满足任一条件 · OR</option></select><small>最多 10 个条件</small></div>
<div class="stack" id="rules"></div>
<div class="row"><button type="button" id="moreRule">＋ 条件</button><button type="button" id="resetRule" class="push">清除筛选</button><button class="primary">应用筛选</button></div>
</form></dialog>
<dialog id="indexBox" class="large"><form id="indexForm" class="stack">
<div class="row"><h2 id="indexTitle">新建索引</h2><button type="button" class="push" data-close="indexBox">取消</button></div>
<label id="indexLabel">索引名称<input id="indexName" maxlength="63"></label>
<div class="stack" id="indexFields"><small>按索引顺序选择字段，可创建复合索引。</small>
<div class="stack" id="keyList"></div><button type="button" id="moreKey">＋ 字段</button></div>
<pre id="indexSQL"></pre>
<div class="warning">索引定义由所有分支共享。普通索引在当前分支回填。</div>
<input id="indexConfirm" aria-label="输入要删除的索引名">
<div id="indexError" role="alert" class="danger"></div>
<div class="row"><label><input type="checkbox" id="indexAck"> 确认以上 SQL</label><button class="primary push" id="indexApply">执行</button></div>
</form></dialog>
<dialog id="importBox" class="large"><form class="stack" id="importForm">
<div class="row"><h2>导入新行</h2><button type="button" class="push" data-close="importBox">取消</button></div>
<small id="importTarget"></small>
<input type="file" id="importFile" accept=".csv,.json,text/csv,application/json">
<small>UTF-8 CSV（首行为字段名）或 JSON 对象数组，最大 2 MiB。CSV 中未加引号的 &#92;N 表示 NULL。主键必须填写，已有主键不会被覆盖。</small>
<div class="row tools" id="slice" hidden>从第 <input id="firstRow" type="number" min="1" value="1" required> 行开始 <span id="sliceInfo"></span></div>
<div id="importPreview" class="panel" hidden></div>
<div id="importError" class="danger" role="alert"></div>
<div class="row"><small>仅加入暂存区，确认提交后写入。</small><button id="importApply" class="primary push" disabled>加入暂存区</button></div>
</form></dialog>
${reviewHTML}
<dialog id="exportBox"><form id="exportForm" class="stack">
<div class="row"><h2>导出数据</h2><button type="button" class="push" data-close="exportBox">关闭</button></div>
<small id="exportTarget"></small>
<select id="scope" aria-label="导出范围"></select>
<select id="format" aria-label="文件格式"><option value="csv">CSV · UTF-8</option><option value="json">JSON · 对象数组</option></select>
<small>导出已提交的数据，沿用当前排序与筛选。建议用 JSON 保留原始字符串和 NULL。</small>
<div role="status" id="progress"></div><button class="primary" id="download">下载文件</button>
</form></dialog>
`;
const vendors=`<script>${gridJS}</script>
<script>${graphJS}</script>
<script src="/assets/studio-editors.js"></script>
`;

// Shared validators also run server-side. Select the browser error language
// on each call, keeping the same client, editor and upload instances.
function validator(fn){
  return `(...args)=>(document.documentElement.lang==="en"?(${english(fn.toString())}):(${fn.toString()}))(...args)`;
}
const browserTransfer=`((factory)=>({csv:factory().csv,parse:(...args)=>factory().parse(...args)}))(${validator(transfer)})`;
function renderWorkspace(hub){
  const menu=`($,ui,el,request)=>(${accountMenu.toString()})($,ui,el,request,${hub?"null":adminAccounts.toString()})`;
  const script=`window.pollyLive=${subscribe.toString()};(${client.toString()})(${validator(ddl)},${browserTransfer},${validator(nodePlan)},${fileBrowser.toString()},${dataGrid.toString()},${validator(graphHistory)},${validator(compareGraph)},${blobBrowser.toString()},${transferCenter.toString()},${hub?"null":storageView.toString()},${menu},args=>(${reviewPage.toString()})(${reviewWorkflow.toString()},args),${localeScript()},${restoreDiscussionLinks.toString()},${hub?`(${hubRoutes.toString()})(),${embeddedProjectScript(hubPages)}`:"null,null"});`;
  return basePage(hub)+vendors+"<script>"+script+"</script></html>";
}
export const guestPage=renderWorkspace(true);
export const page=renderWorkspace(false);
export const guestEnglish=guestPage.replace('lang="zh-CN"','lang="en"');
export const pageEnglish=page.replace('lang="zh-CN"','lang="en"');
