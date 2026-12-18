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

const wait=async expr=>{for(let i=0;i<500;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
const assert=require("node:assert/strict");
assert.equal(process.env.PORT,"19875","Use only the disposable BLOB preview");
await wait('!!document.querySelector(".blobCell button")');
await js('document.querySelector(".blobCell button").click()');
await wait('blobBox.open && blobDownload.href.startsWith("blob:")');
const bytes=()=>js('fetch(blobDownload.href).then(r=>r.arrayBuffer()).then(b=>crypto.subtle.digest("SHA-256",b)).then(d=>new Uint8Array(d).toHex())');
const before=await bytes();
assert.equal(before.length,64);
await js('blobBox.querySelector("[data-close]").click();document.querySelector(".blobCell button:last-child").click()');
await wait('dialog.open && !!dialog.querySelector(".blobPicker button")');
assert(await js('!!dialog.querySelector("[name=name]") && !!dialog.querySelector("[name=id]")'));
const head=()=>js('fetch("/api/catalog").then(r=>r.json()).then(c=>c.head)');
const initial=await head();
assert(initial);
const add=async(...list)=>{
 await wait('!!document.querySelector(".uppy-Dashboard input[type=file]")')
 await js('(()=>{let p=Array.from(document.querySelectorAll(".uppy-Dashboard input[type=file]")).find(x=>!x.webkitdirectory),dt=new DataTransfer();for(const [name,size,n] of '+JSON.stringify(list)+'){const data=new Uint8Array(size);data[0]=42;data[size-1]=n;dt.items.add(new File([data],name,{type:"application/octet-stream"}))}p.files=dt.files;p.dispatchEvent(new Event("change",{bubbles:true}))})()')
 await sleep(240)
}

const press=async selector=>{await wait('!!document.querySelector('+JSON.stringify(selector)+')');await js('document.querySelector('+JSON.stringify(selector)+').click()')}
const submit=()=>press(".uppy-StatusBar-actionBtn--upload")
const close=()=>press("#fileBox [data-close]:not(:disabled)")
const big=11*1024*1024+7+Math.floor(Math.random()*10000)

await press(".blobPicker button");
await wait('!!document.querySelector(".uppy-Dashboard")')
const waitFor=label=>wait('uploadInfo.innerText.includes('+JSON.stringify(label)+')')
await add(["记录.bin",big,3])
await submit()
await waitFor("上传分片 1")
await press('.uppy-StatusBar-actionCircleBtn[title="暂停"]')
await waitFor("已暂停")


await send("Page.reload",{ignoreCache:true})
await wait('!!document.querySelector(".blobCell button")&&!transferBtn.disabled')
await click("transferBtn")
await wait('transferList.innerText.includes("继续上传")')
await press("#transferList button")
await wait('dialog.open && fileBox.open')
await add(["记录.bin",big,4]);await submit()
await waitFor("内容与原文件不一致");console.log("wrong file rejected")
await close();await sleep(160)
await press(".blobPicker button")
await js(`{
  window.sent=[];
  const proto=XMLHttpRequest.prototype,open=proto.open,send=proto.send;
  proto.open=function(method,url,...rest){
    this.targetPart=method==="PUT"&&url.startsWith("/studio/_parts?")?Number(new URL(url,location.href).searchParams.get("partNumber")):0;
    return open.call(this,method,url,...rest);
  };
  proto.send=function(body){sent.push(body instanceof Blob?this.targetPart:0);return send.call(this,body)};
}`)
await add(["记录.bin",big,3]);await submit()
await waitFor("已上传")
assert.deepEqual(await js('sent'),[2,3])
assert.equal(await head(),initial)
await close();await sleep(160)
await wait('dialog.innerText.includes("待提交")')
await click("stage");
await wait('!dialog.open && !!document.querySelector(".blobCell") && sheet.innerText.includes("记录.bin")');
assert.equal(await head(),initial);
await click("basketBtn");
await js('commitMsg.value="blob browser test";publish.click()');
await wait('!basket.open && document.body.innerText.includes("blob browser test")');
await click("data");
await wait('!!document.querySelector(".blobCell button")');
await js('document.querySelector(".blobCell button").click()');
await wait('blobBox.open && blobDownload.href.startsWith("blob:")');
assert.notEqual(await head(),initial);
const expected=Buffer.alloc(big);expected[0]=42;expected[big-1]=3;
assert.equal(await js('fetch(blobDownload.href).then(r=>r.arrayBuffer()).then(b=>crypto.subtle.digest("SHA-256",b)).then(d=>new Uint8Array(d).toHex())'),require("crypto").createHash("sha256").update(expected).digest("hex"));
await js('blobList.querySelector("button:last-child").click()');
await wait('blobList.querySelectorAll("button strong").length>=3');
await js('blobList.querySelectorAll("button")[2].click()');
await wait('blobDownload.href.startsWith("blob:")');
assert.deepEqual(await bytes(),before);
console.log("PASS: full row, upload, stage, commit, download and historical bytes");
ws.close()
}finally{chrome.kill()}
});
