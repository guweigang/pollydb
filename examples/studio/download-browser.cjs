const {spawn}=require('child_process'),fs=require('fs');
const profile=fs.mkdtempSync(require('os').tmpdir()+'/studio-chrome-');
const chrome=spawn(process.env.CHROME||'chromium',['--headless','--remote-debugging-port=0','--user-data-dir='+profile,'--window-size=1250,820','about:blank']);
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
let started=false;
chrome.stderr.on('data',async chunk=>{
let m=String(chunk).match(/ws:\/\/127.0.0.1:(\d+)/);if(!m||started)return;started=true;
try{
let [target]=await (await fetch('http://127.0.0.1:'+m[1]+'/json')).json();
let ws=new WebSocket(target.webSocketDebuggerUrl); await new Promise(r=>ws.onopen=r);
let id=0,callbacks={};ws.onmessage=e=>{let o=JSON.parse(e.data);if(o.id)callbacks[o.id](o.result);if(o.method==='Runtime.exceptionThrown')console.log(o.params.exceptionDetails.exception.description)};
let send=(method,params={})=>new Promise(r=>{callbacks[++id]=r;ws.send(JSON.stringify({id,method,params}))});
let js=async expression=>(await send('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true})).result.value;
await send('Runtime.enable');await send('Page.navigate',{url:'http://127.0.0.1:'+(process.env.PORT||19875)+'/'});

const wait=async expr=>{for(let i=0;i<160;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
const assert=require("node:assert/strict");
assert.equal(process.env.PORT,"19875","Use only the disposable BLOB preview");
await send("Browser.setDownloadBehavior",{behavior:"allow",downloadPath:profile});
await wait('!!document.querySelector(".blobCell button")');
await js('document.querySelector(".blobCell button").click()');
await wait('blobBox.open && !blobDownload.hidden');
await js(`window.Worker=class extends Worker{
 constructor(...args){
   super(...args);
   this.addEventListener("message",e=>{if(e.data.pos>0&&!window.paused){
    window.paused=true;
    queueMicrotask(()=>Array.from(transferList.querySelectorAll("button")).find(b=>b.textContent==="暂停")?.click());
   }});
 }
}`);
await click("blobDownload");
await wait('transfers.open && transferList.innerText.includes("已暂停")');
const pos=await js('transferList.querySelector("progress").value');
assert(pos>=4194304);
console.log("Paused at",pos);
await send("Page.reload",{ignoreCache:true});
await wait('!!document.querySelector(".blobCell button")&&!transferBtn.disabled');
await click("transferBtn");
await wait('transferList.innerText.includes("继续下载")');
assert.equal(await js('transferList.querySelector("progress").value'),pos);
await js('transferList.querySelector("button").click()');
await wait('transferList.innerText.includes("已完成")');
const task=await js('JSON.parse(sessionStorage.getItem("studio-downloads"))[0]');
assert.equal(task.pos,task.total);
assert(!JSON.stringify(task).includes("X-Amz"));
const expected=await js('fetch("/api/rows?table=assets").then(r=>r.json()).then(d=>d.rows[0].payload.sha256)');
const digest=await js(`(async()=>{const dir=await navigator.storage.getDirectory(),f=await (await dir.getFileHandle("studio-"+${JSON.stringify(task.id)})).getFile();return new Uint8Array(await crypto.subtle.digest("SHA-256",await f.arrayBuffer())).toHex()})()`);
assert.equal(digest,expected);
await js('Array.from(transferList.querySelectorAll("button")).find(b=>b.textContent==="移除").click()');
await wait('!transferList.querySelector("section")');
console.log("PASS: BLOB pause, refresh, resume and SHA-256");
ws.close();
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
