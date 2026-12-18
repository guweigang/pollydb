// Runs in a fresh browser on the local visitor demo. Commits only on its new sandbox branch.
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
let js=async expression=>(await send('Runtime.evaluate',{expression,returnByValue:true,awaitPromise:true})).result.value;
await send('Runtime.enable');await send('Page.navigate',{url:'http://127.0.0.1:'+(process.env.PORT||19876)+'/'});

const wait=async expr=>{for(let i=0;i<320;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
try{
await wait('!!document.querySelector("#free")')
await js('document.querySelector("a[href*=files]").click()')
await wait('document.documentElement.dataset.guest==="yes"')
await wait('fileRows.innerText.includes("发布说明")&&!fileVersion.disabled')
const assert=require('node:assert/strict')
const add=async(...list)=>{
 await wait('!!document.querySelector(".uppy-Dashboard input[type=file]")')
 await js('(()=>{let p=Array.from(document.querySelectorAll(".uppy-Dashboard input[type=file]")).find(x=>!x.webkitdirectory),dt=new DataTransfer();for(const [name,size,n] of '+JSON.stringify(list)+'){const data=new Uint8Array(size);data[0]=42;data[size-1]=n;dt.items.add(new File([data],name,{type:"application/octet-stream"}))}p.files=dt.files;p.dispatchEvent(new Event("change",{bubbles:true}))})()')
 await sleep(240)
}

const press=async selector=>{await wait('!!document.querySelector('+JSON.stringify(selector)+')');await js('document.querySelector('+JSON.stringify(selector)+').click()')}
const submit=()=>press(".uppy-StatusBar-actionBtn--upload")
const close=()=>press("#fileBox [data-close]:not(:disabled)")
const big=11*1024*1024+7

await click("uploadFile")
await wait('!!document.querySelector(".uppy-Dashboard")')
const waitFor=label=>wait('uploadInfo.innerText.includes('+JSON.stringify(label)+')')
await add(["记录.bin",big,3])
await submit()
await waitFor("上传分片 1")
await press('.uppy-StatusBar-actionCircleBtn[title="暂停"]')
await waitFor("已暂停")


await send("Page.reload",{ignoreCache:true})
await wait('!!document.querySelector(".uploadTask button")&&!fileVersion.disabled')
assert.match(await js('uploadTasks.innerText'),/45%/)
await press(".uploadTask button")
await add(["记录.bin",big,4]);await submit()
await waitFor("内容与原文件不一致");console.log("wrong file rejected")
await close();await sleep(160)
await press(".uploadTask button")
await js(`{
  window.sent=[];
  const proto=XMLHttpRequest.prototype,open=proto.open,send=proto.send;
  proto.open=function(method,url,...rest){
    this.targetPart=method==="PUT"&&url.startsWith("/playground/_parts?")?Number(new URL(url,location.href).searchParams.get("partNumber")):0;
    return open.call(this,method,url,...rest);
  };
  proto.send=function(body){sent.push(body instanceof Blob?this.targetPart:0);return send.call(this,body)};
}`)
await add(["记录.bin",big,3]);await submit()
await waitFor("已上传")
await wait('!!document.querySelector(".uppy-StatusBar-actionBtn--done")')
assert.deepEqual(await js('sent'),[2,3])

await close();await sleep(160)
await wait('uploadTasks.innerText.includes("Commit")')
assert.equal(await js('fileRows.innerText.includes("记录.bin")'),false)
await send("Page.reload",{ignoreCache:true})
await wait('uploadTasks.innerText.includes("Commit")&&!fileVersion.disabled')
await click("transferBtn")
await wait('transferList.innerText.includes("Commit")')
await press("#transferList button")
await wait('fileRows.innerText.includes("记录.bin")&&!fileVersion.disabled&&!uploadTasks.children.length')
console.log("pause, reload, original verified and resume passed")
await send("Browser.setDownloadBehavior",{behavior:"allow",downloadPath:profile})
await js('Array.from(fileRows.querySelectorAll("*")).find(e=>!e.childElementCount&&e.textContent.includes("记录")).click()')
await wait('fileSelection.innerText.includes("下载")')
await js('Array.from(fileSelection.querySelectorAll("button")).find(b=>b.textContent==="下载").click()')
await wait('transfers.open&&transferList.innerText.includes("已完成")')
assert.equal(await js("transferList.querySelector('progress').value"),big)
await press("#transferList button:last-child")
await press("#transfers [data-close]")
console.log("file manager download passed")

await click("uploadFile")
await js(`{
  window.traces=[];window.inFlight=0;window.maxActive=0;
  const proto=XMLHttpRequest.prototype,open=proto.open,send=proto.send;
  proto.open=function(method,url,...rest){
    const params=new URL(url,location.href).searchParams;
    this.uploadID=params.get("uploadId");this.partNumber=Number(params.get("partNumber"));
    return open.call(this,method,url,...rest);
  };
  proto.send=function(body){
    traces.push([this.uploadID,this.partNumber]);
    if(this.partNumber===2&&!window.failed){window.failed=this.uploadID;setTimeout(()=>this.onerror(),20);return}
    window.maxActive=Math.max(window.maxActive,++window.inFlight);
    this.addEventListener("loadend",()=>window.inFlight--);
    return send.call(this,body);
  };
}`)
await add(["one.bin",6*1024*1024,1],["two.bin",6*1024*1024,3],["notes.txt",16,1])
await submit()
await wait('uploadInfo.innerText.includes("网络中断")&&uploadInfo.innerText.match(/已上传/g)?.length===2')
await sleep(300)
await press('[data-cy="retry"]')
await wait('uploadInfo.innerText.match(/已上传/g)?.length===3')
await wait('!!document.querySelector(".uppy-StatusBar-actionBtn--done")')
await press(".uppy-StatusBar-actionBtn--done");await sleep(250)
for(let n=3;n>0;n--){
  await wait('uploadTasks.children.length==='+n+'&&!fileVersion.disabled')
  await press(".uploadTask button")
  await wait('uploadTasks.children.length==='+ (n-1)+'&&!fileVersion.disabled')
  await sleep(250)
}
await wait('!fileVersion.disabled&&fileRows.innerText.includes("two.bin")&&fileRows.innerText.includes("one.bin")&&fileRows.innerText.includes("notes.txt")&&!uploadTasks.children.length')
assert.ok(await js("maxActive>=2"))
assert.deepEqual(await js('traces.filter(t=>t[0]===window.failed).map(t=>t[1])'),[1,2,2])
console.log("concurrent uploads/retry passed")
}finally{
  const cleaned=await js(`(async()=>{
    const token=sessionStorage.getItem("studio-visitor");
    if(!token)return false;
    const response=await fetch("/api/reset",{method:"POST",headers:{"Content-Type":"application/json",
      "X-Studio":"query","X-Playground-Session":token},body:JSON.stringify({confirm:"reset"})});
    return response.ok;
  })()`)
  ws.close()
  if(!cleaned)throw Error("Could not release the disposable visitor session")
}
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
