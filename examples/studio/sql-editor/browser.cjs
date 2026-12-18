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
let js=async expression=>(await send('Runtime.evaluate',{expression,returnByValue:true})).result.value;
await send('Runtime.enable');await send('Page.navigate',{url:'http://127.0.0.1:'+(process.env.PORT||19874)+'/'});

const wait=async expr=>{for(let i=0;i<80;i++){if(await js(expr))return;await sleep(100)}throw Error(expr+' '+await js('document.body.innerText.slice(-500)'))};
const click=id=>js('document.getElementById("'+id+'").click()');
await wait('!!document.querySelector("#sheet .tabulator-row .pick input")')
await sleep(200)
const assert=require("node:assert/strict")
await click("sql")
await wait('!!query.querySelector(".cm-content")')
await sleep(180)
const content=()=>js('Array.from(query.querySelectorAll(".cm-line"),line=>line.textContent).join("\\n")')
const mod=await js('/Mac/.test(navigator.platform)?4:2')
const key=async(k,code,modifiers=0)=>{for(const type of ["keyDown","keyUp"])await send("Input.dispatchKeyEvent",{type,key:k,code:k.length===1?"Key"+k.toUpperCase():k,windowsVirtualKeyCode:code,modifiers})}
const type=async text=>{await js('query.querySelector(".cm-content").focus()');await key("a",65,mod);await send("Input.insertText",{text});await sleep(250)}
assert.match(await content(),/products/)
assert.ok(await js('new Set(Array.from(query.querySelectorAll(".cm-line span"),s=>getComputedStyle(s).color)).size')>=3)
const original="select id,name,price from products where stock>0 order by price desc limit 5"
await type(original)
await click("formatSQL");await sleep(150)
const formatted=await content()
console.log(formatted)
assert.match(formatted,/^SELECT\s+id,\n/)
assert.ok(await js('panel.hidden'))
await key("z",90,mod)
assert.equal(await content(),original)
await key("f",70,9)
await sleep(120)
assert.equal(await content(),formatted)
await key("Enter",13,mod)
await wait('rows.children.length===5')
console.log("highlight, format, undo and run passed")

const expectOption=async (text,target)=>{
 await type(text)
 await wait('Array.from(document.querySelectorAll(".cm-completionLabel"),n=>n.textContent).includes('+JSON.stringify(target)+')')
 console.log(text,await js('Array.from(document.querySelectorAll(".cm-completionLabel"),n=>n.textContent).slice(0,5)'))
}
await expectOption("SEL","SELECT")
await expectOption("SELECT * FROM public.pro","products")
await expectOption("SELECT products.pr","price")
await key("Tab",9)
assert.equal(await content(),"SELECT products.price")
await expectOption("SELECT products.","stock")
assert.ok(await js('!sqlStale.hidden && document.querySelector(".cm-tooltip-autocomplete").innerText.includes("PK")'))
await key("Escape",27)
await click("completeSQL")
await wait('!!document.querySelector(".cm-completionLabel")')
await key("Escape",27)
await type('select id from products limit 3')
await js('document.querySelector("#tree button[title=customers]").click()')
await wait('!!sheet.querySelector(".tabulator-row")')
await click("sql")
assert.equal(await content(),"select id from products limit 3")
await click("example")
assert.match(await content(),/customers/)
await type("select 'a  b' as label")
await click("formatSQL")
assert.ok((await content()).includes("'a  b'"))
await click("run")
await wait('rows.innerText.includes("a  b")||rows.textContent.includes("a  b")')
await type('select 1')
await send("Input.insertText",{text:"x".repeat(16001)})
assert.equal(await content(),"select 1")
assert.match(await js("notice.innerText"),/16000/)
await type("select 1; select 2")
await click("run")
await wait('!run.disabled&&notice.classList.contains("error")&&!notice.textContent.includes("16000")')
console.log("schema, field and table completion, draft, example, strings and SELECT restrictions passed")
ws.close()
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
