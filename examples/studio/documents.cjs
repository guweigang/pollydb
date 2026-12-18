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

const wait=async expr=>{for(let i=0;i<80;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
try{
await wait('!!document.querySelector("#free")')
await click("free")
await wait('document.documentElement.dataset.guest==="yes"')
await wait('!!document.querySelector("#sheet .actions button")')
await js('document.querySelector("#sheet .actions button").click()')
await wait('document.querySelector("#fields [name=id]").disabled && document.querySelectorAll("#fields button").length===4')
const assert=require("node:assert/strict")

await js('document.querySelector("#fields [name=body]").parentNode.querySelector("button").click()')
await wait('!!document.querySelector(".writer .prose h1")&&!!document.querySelector(".writer .cm-content")')
await sleep(200)
await js('document.querySelector(".prose h1").click()')
await wait('document.querySelector(".docPlan").textContent.includes("MARKDOWN_VALUES")')
await js('document.querySelector(".writerTools button:nth-child(2)").click()')
await click("applyMD");await sleep(100)
assert.ok(await js('document.querySelector("#fields [name=body]").value.includes("**粗体**")'))
await js('document.querySelector("#fields [name=body]").parentNode.querySelector("button:last-child").click()')
await wait('applyMD.disabled&&!!document.querySelector(".docError")')
const type=async text=>{await js('document.querySelector(".writer .cm-content").focus()');for(const type of ["keyDown","keyUp"])await send("Input.dispatchKeyEvent",{type,key:"a",code:"KeyA",windowsVirtualKeyCode:65,modifiers:await js('/Mac/.test(navigator.platform)?4:2')});await send("Input.insertText",{text});await sleep(250)}
await type('{"order":9007199254740993,"delivery":{"status":"已发送"}}')
await wait('!applyMD.disabled')
await js('document.querySelector(".writerTools button").click()')
await js('Array.from(document.querySelectorAll(".jsonTree button")).find(b=>b.innerText.includes("status")).click()')
await wait('document.querySelector(".docPlan").innerText.includes("delivery.status")')
await sleep(180)
await js('document.querySelector(".writerTools button:last-child").click()')
await click('applyMD')
assert.equal(await js('document.querySelector("#fields [name=body]").value'),'{"order":9007199254740993,"delivery":{"status":"已发送"}}')
console.log("CodeMirror Markdown toolbar and preview, JSON validation, format, compress, precision and node SQL passed")
await click("stage")
await wait('!!sheet.querySelector(".marked")')
await js('document.querySelector("#sheet .marked .actions button").click()')
assert.ok(await js('document.querySelector("#fields [name=body]").value.includes("9007199254740993")'))
await click("cancel")
await js('window.confirm=()=>true')
await click("basketBtn");await click("discard")
await wait('!!sheet.querySelector(".tabulator-row")&&!sheet.querySelector(".marked")')
await click("files")
const ready=async name=>wait('fileRows.innerText.includes('+JSON.stringify(name)+')&&!fileVersion.disabled')
const pick=async(name,n=1)=>{
 await ready(name);await sleep(170)
 let pt=await js('(()=>{let b=Array.from(fileRows.querySelectorAll(".wx-name-cell")).find(b=>b.innerText.includes('+JSON.stringify(name)+'));if(!b)return null;let r=b.getBoundingClientRect();return [r.x+45,r.y+14]})()')
 if(!pt)throw Error(await js('fileRows.innerText'))
 for(let i=1;i<=n;i++)for(let type of ["mousePressed","mouseReleased"])await send("Input.dispatchMouseEvent",{type,x:pt[0],y:pt[1],button:"left",clickCount:i})
 await sleep(250)
}
const action=async(id,name)=>js('Array.from(document.querySelectorAll("#'+id+' button")).find(b=>b.innerText==="'+name+'")?.click()')
const close=async()=>{await js('fileBox.close()');await sleep(120)}
await pick("发布说明")


await action("fileSelection","历史")
await wait('fileContent.innerText.includes("对比最新")')
await action("fileContent","对比最新")
await wait('!!fileContent.querySelector("del")&&!!fileContent.querySelector("ins")')
await close()
console.log("History and diff passed")
await pick("pollydb.png",2)
await wait('fileContent.querySelector("img")?.naturalWidth>0')
await close()
await pick("orders",2)
await ready("101.json")

await pick("101.json",2)
await wait('!!fileContent.querySelector("details")')
await action("fileActions","编辑文件")
await wait('!!document.querySelector(".jsonTree button")')
await js('document.querySelector(".writerTools button").click()')
await sleep(150)
await js('mdBox.close()');await close()
await js('fileRows.querySelector(".wx-breadcrumbs .wx-item").click()')
await ready("发布说明")
console.log("Folder, preview, JSON editor and breadcrumb passed")
await pick("发布说明",2)
await wait('!!fileContent.querySelector("h1")')
await action("fileActions","编辑文件")
await wait('!!document.querySelector(".writer .cm-content")')
await send("Input.insertText",{text:"测试编辑文件\n"})
await click("applyMD")
await wait('!fileBox.open&&!mdBox.open&&!fileVersion.disabled')
await pick("发布说明",2)
await wait('fileContent.innerText.includes("测试编辑文件")')
await close()
console.log("File edit, commit and readback passed")
await click("uploadFile")
await wait('!!document.querySelector(".uppy-Dashboard input[type=file]")')
await js('(()=>{const dt=new DataTransfer(),input=document.querySelector(".uppy-Dashboard input[type=file]");dt.items.add(new File(["新文件"],"notes.txt",{type:"text/plain"}));input.files=dt.files;input.dispatchEvent(new Event("change",{bubbles:true}))})()')
await wait('!!document.querySelector(".uppy-StatusBar-actionBtn--upload")')
await js('document.querySelector(".uppy-StatusBar-actionBtn--upload").click()')
await wait('uploadInfo.innerText.includes("已提交")')
await close()
await ready("notes.txt")
await js('fileVersion.selectedIndex=2;fileVersion.onchange()')
await wait('document.body.classList.contains("past")&&uploadFile.hidden&&!fileVersion.disabled&&fileRows.innerText.includes("发布说明")')
await pick("发布说明",2)
await wait('!!fileContent.querySelector("h1")')
assert.ok(await js('!fileActions.innerText.includes("编辑文件")'))
await close();await click("live")
await wait('!uploadFile.hidden&&!fileVersion.disabled')
console.log("Upload and read-only snapshot passed")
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
