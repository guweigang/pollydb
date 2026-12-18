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
await send('Runtime.enable');await send('Page.navigate',{url:'http://127.0.0.1:'+(process.env.PORT||19874)+'/'});

const wait=async expr=>{for(let i=0;i<160;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
const assert=require("node:assert/strict");
await wait('document.querySelector("#tree button")');
await click("storage");
await wait('document.querySelector("#storagePanel article")');
const content=()=>js('document.querySelector("#storagePanel").innerText');
console.log((await content()).slice(0,340));
assert.match(await content(),/迁移进度/);
if(process.env.TEST_STORAGE_CONTROLS==="isolated"){
  assert.equal(process.env.PORT,"19875");
  const trigger=async name=>{
    const target='document.querySelector("[data-storage-action='+name+']:not(:disabled)")';
    await wait(target);
    await js(target+'.click()');
  };
  await trigger("start");
  await trigger("pause");
  await wait('document.querySelector("[data-storage-action=resume]")');
  await click("language");
  assert.match(await content(),/Resume migration/);
  await click("language");
  await trigger("resume");
  await wait('document.querySelector("#storagePanel").innerText.includes("已验证")');
  await js("window.confirm=()=>false");
  await trigger("clear-cache");
  assert.equal(await js('document.querySelector("[data-storage-action=clear-cache]").disabled'),false);
  await js("window.confirm=()=>true");
  await trigger("clear-cache");
  await wait('document.querySelector("#storagePanel").innerText.includes("读缓存已清理")');
  assert.equal(await js('document.querySelector("[data-storage-action=clear-cache]").disabled'),true);
  await trigger("gc");
  await wait('document.querySelector("#storagePanel tbody tr")');
  await sleep(1300);
  await trigger("gc");
  await wait('document.querySelector("#storagePanel").innerText.includes("回收记录 · 1")');
  console.log("Storage controls OK");
}
if(process.env.TEST_STORAGE_PAGING){
  await wait('document.querySelectorAll("#storagePanel tbody tr").length===25');
  await js('document.querySelector("#storagePanel .storageTabs button:last-of-type").click()');
  await wait('document.querySelectorAll("#storagePanel tbody tr").length>0 && document.querySelectorAll("#storagePanel tbody tr").length<25');
}
await js('document.querySelector("#storagePanel .storageTabs button:nth-of-type(2)").click()');
if(process.env.TEST_STORAGE_PAGING)assert.match(await content(),/已删除/);
await click("language");
assert.match(await content(),/Collection history/);
assert.match(await content(),/Read cache/);
await click("language");
await js('document.querySelector("#tree button").click()');
await wait('document.querySelector("#storagePanel").hidden');
console.log("Storage navigation and live language switch OK");
ws.close();
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
