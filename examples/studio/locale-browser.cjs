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

const wait=async expr=>{for(let i=0;i<65;i++){if(await js("Boolean("+expr+")"))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
const assert=require("node:assert/strict");
await wait('document.querySelector(".tabulator-row")');
const toggle=async (scope,lang)=>{
  assert.equal(await js('document.querySelectorAll(".language").length'),1);
  assert.ok(await js('!!document.querySelector("header > #language")'));
  if(scope==="header"){
    const [x,y]=await js(`(()=>{const r=document.querySelector("${scope} .language").getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()`);
    for(const type of ["mousePressed","mouseReleased"])await send("Input.dispatchMouseEvent",{type,x,y,button:"left",clickCount:1});
  }else{
    // A modal makes the header inert. Exercise live localization programmatically.
    assert.equal(await js('document.querySelector("dialog .language")'),null);
    await click("language");
  }
  await sleep(130);
  assert.equal(await js('document.documentElement.lang'),lang);
  assert.equal(await js('window.pageIdentity===document'),true);
};
const type=async text=>{await send("Input.insertText",{text});await sleep(100)};
const editor=async (scope,selector,lang)=>{
  const before=await js(`window.editNode=document.querySelector("${selector}");editNode.focus(); editNode.innerText`);
  await type("draft_123");
  const edited=await js('editNode.innerText');
  assert.ok(edited.includes("draft_123"));
  await js("window.caret=document.getSelection().anchorOffset");
  await toggle(scope,lang);
  assert.ok(await js('editNode.isConnected && document.activeElement===editNode && document.getSelection().anchorOffset===caret'));
  assert.equal(await js('editNode.innerText'),edited);
  for(const type of ["keyDown","keyUp"])await send("Input.dispatchKeyEvent",{type,key:"z",code:"KeyZ",windowsVirtualKeyCode:90,modifiers:process.platform==="darwin"?4:2});
  await sleep(130);
  assert.equal(await js('editNode.innerText'),before);
  console.log(selector,"selection, draft, undo OK");
};
await js("window.pageIdentity=document");
await click("sql");
await wait('document.querySelector("#query .cm-content")');
await editor("header","#query .cm-content","en");
assert.match(await js('document.querySelector("#queryPosition").innerText'),/Line/);
await click('data');
await wait('document.querySelector(".tabulator-row .actions button")');
await js('document.querySelector(".tabulator-row .actions button").click()');
await wait('document.querySelector("#dialog[open] textarea")');
await js('window.field=document.querySelector("#dialog textarea");field.value="历史记录";field.focus();field.setSelectionRange(1,3);document.querySelector("#message").value="Draft message"');
await toggle('#dialog','zh-CN');
assert.ok(await js('field===document.activeElement && field.selectionStart===1 && field.selectionEnd===3 && field.value==="历史记录" && document.querySelector("#message").value==="Draft message"'));
assert.equal(await js('document.querySelector("#heading").innerText'),"编辑行");
console.log("Row, selection and message OK");
for(const [kind,lang] of [["Markdown","en"],["JSON","zh-CN"]]){
  await js(`Array.from(field.parentElement.querySelectorAll("button")).find(x=>x.textContent==="${kind}").click()`);
  await wait('document.querySelector("#mdBox[open] .cm-content")');
  await editor("#mdBox","#mdBox .cm-content",lang);
  await js('document.querySelector("#mdBox [data-close]").click()');
  await sleep(120);
}
assert.equal(await js('field.value'),"历史记录");
await js('document.querySelector("#dialog").close()');
await click("history");
await wait('document.querySelector("#head th")');
await toggle("header","en");
assert.equal(await js('document.querySelector("#head th").innerText'),"Commit");
assert.equal(await js('document.querySelector("#graph").innerText'),"Graph");
await send("Page.reload");
await sleep(500);
await wait('document.documentElement.lang==="en" && document.querySelector("#history").innerText==="History"');
console.log("History and persistence OK");
await js("window.pageIdentity=document");
await wait('document.querySelector(".tabulator-row")');
const [cx,cy]=await js('(()=>{const r=document.querySelector(\'.tabulator-cell[tabulator-field="v1"]\').getBoundingClientRect();return [r.x+r.width/2,r.y+14]})()');
for(const clickCount of [1,2])for(const type of ["mousePressed","mouseReleased"])await send("Input.dispatchMouseEvent",{type,x:cx,y:cy,button:"left",clickCount});
await wait('document.querySelector(".tabulator-editing input")');
await type("inline-draft");
await toggle("header","zh-CN");
assert.ok(await js('document.activeElement.matches(".tabulator-editing input") && document.activeElement.value.includes("inline-draft")'));
await send("Input.dispatchKeyEvent",{type:"keyDown",key:"Escape",windowsVirtualKeyCode:27});
console.log("Inline editing OK");
await click("files");
await wait('!document.querySelector("#uploadFile").hidden && document.querySelector("#uploadFile").offsetWidth');
await toggle("header","en");
await wait('document.querySelector("main").innerText.includes("My files")');
await click("uploadFile");
await wait('document.querySelector(".uppy-Dashboard input[type=file]")');
await js('(()=>{const input=Array.from(document.querySelectorAll(".uppy-Dashboard input[type=file]")).find(x=>!x.webkitdirectory),dt=new DataTransfer();dt.items.add(new File(["draft"],"draft-test.txt"));input.files=dt.files;input.dispatchEvent(new Event("change",{bubbles:true}))})()');
await wait('document.querySelector(".uppy-StatusBar-actionBtn--upload")');
await toggle("#fileBox","zh-CN");
assert.match(await js('document.querySelector(".uppy-Dashboard").innerText'),/draft-test/);
assert.match(await js('document.querySelector(".uppy-StatusBar-actionBtn--upload").innerText'),/上传/);
await toggle("#fileBox","en");
assert.match(await js('document.querySelector(".uppy-StatusBar-actionBtn--upload").innerText'),/upload/i);
console.log("Files and upload queue OK");
await send("Page.navigate",{url:"http://127.0.0.1:19876/"});
await wait('document.querySelector("#guided")');
await js("window.pageIdentity=document");
await toggle("header","zh-CN");
assert.match(await js('document.querySelector("#free").innerText'),/探索/);
console.log("Demo OK");
ws.close();
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
