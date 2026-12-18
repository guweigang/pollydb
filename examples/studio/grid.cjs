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
const mouse=(type,x,y,count=1)=>send("Input.dispatchMouseEvent",{type,x,y,button:"left",buttons:type==="mouseReleased"?0:1,clickCount:count})
const point=async (f,r=0)=>js('(()=>{let p=document.querySelectorAll(\'.tabulator-cell[tabulator-field="v'+f+'"]\')['+r+'].getBoundingClientRect();return [p.x+p.width/2,p.y+14]})()')
const tap=async(f,r=0,n=1)=>{let pt=await point(f,r);for(let i=1;i<=n;i++){await mouse("mousePressed",...pt,i);await mouse("mouseReleased",...pt,i)}}
const key=async(k,code,modifiers=0)=>{for(const type of ["keyDown","keyUp"])await send("Input.dispatchKeyEvent",{type,key:k,windowsVirtualKeyCode:code,modifiers})}
const paste=async text=>js('(()=>{let data=new DataTransfer();data.setData("text/plain",'+JSON.stringify(text)+');document.activeElement.dispatchEvent(new ClipboardEvent("paste",{clipboardData:data,bubbles:true,cancelable:true}));return notice.textContent})()')
const check=async()=>console.log(await js('[document.activeElement.className,notice.textContent,basketBtn.innerText,Array.from(document.querySelectorAll(".tabulator-cell.changed"),e=>e.innerText)]'))
await tap(1,0,2)
await wait('!!document.querySelector(".tabulator-editing input")')
await send("Input.insertText",{text:"测试商品"});await key("Enter",13);await sleep(100);await check()
await wait('basketBtn.innerText.includes("1")&&sheet.innerText.includes("测试商品")')
await tap(3)
console.log(await paste("120\t10\n130\t20"));await check()
assert.equal(await js('sheet.querySelectorAll(".changed").length'),5)
await tap(3)
console.log(await paste("500\t8\n800\tx"))
assert.equal(await js('sheet.querySelectorAll(".changed")[1].innerText'),"120")
await tap(0)
assert.match(await paste("77"),/只读/)
await js('freeze.value="1";freeze.onchange()')
await sleep(300)
const handle=await js('(()=>{let p=document.querySelector(\'.tabulator-col[tabulator-field="v1"]\').getBoundingClientRect();return [p.right-2,p.y+12,document.elementFromPoint(p.right-2,p.y+12).className]})()')
let [x,y]=handle
await mouse("mousePressed",x,y);await mouse("mouseMoved",x+380,y);await mouse("mouseReleased",x+380,y);await sleep(250)
let old=await point(0)
assert.ok(await js('(()=>{let t=sheet.querySelector(".tabulator-tableholder");t.scrollLeft=150;return t.scrollLeft})()'))
await sleep(250)
assert.deepEqual(await point(0),old)

let a=await point(3),b=await point(4,1)
await mouse("mousePressed",...a);await mouse("mouseMoved",...b);await mouse("mouseReleased",...b)
await js('document.addEventListener("copy",e=>{window.copied=e.clipboardData.getData("text/plain");e.clipboardData.clearData();e.preventDefault()})')
await key("c",67,2)
console.log(await js('[window.copied,document.querySelectorAll(".tabulator-cell.tabulator-range-selected").length]'))
assert.equal(await js('window.copied?.replaceAll("\\r","")'),"120\t10\n130\t20")
await tap(3)

assert.match(await paste("121\t11\n131\t21"),/2 行/)
await check()
assert.equal(await js('sheet.querySelectorAll(".changed")[4].innerText'),"21")
const width=await js("sheet.querySelectorAll('.tabulator-col')[2].offsetWidth")
assert.ok(width>400)
await click("refresh");await wait('!!sheet.querySelector(".changed")')
await sleep(200)
await check()
assert.equal(await js('sheet.querySelectorAll(".changed").length'),5)
assert.equal(await js('freeze.value'),"1")
assert.equal(await js("sheet.querySelectorAll('.tabulator-col')[2].offsetWidth"),width)
await js('sheet.querySelector(".tabulator-row .pick input").click()')
await wait('!batchBar.hidden')
await click("resetGrid")
await wait('!!sheet.querySelector(".tabulator-row .pick input:checked")')
assert.equal(await js('freeze.value'),"0")
await click("basketBtn")
await wait('items.innerText.includes("测试商品")&&items.innerText.includes("131")')
await click("closeBasket")
await js('document.querySelector("#tree button[title=customers]").click()')
await wait('!!sheet.querySelector(".tabulator-row")&&document.querySelector("h1").textContent==="customers"')
await tap(1)
assert.match(await paste("切换表测试"),/1 行/)
await click("basketBtn")
assert.equal(await js('items.querySelectorAll(".item").length'),3)
assert.ok(await js('items.lastElementChild.innerText.includes("customers")'))
console.log("grid checks passed")
ws.close()
}finally{chrome.kill();chrome.once("exit",()=>fs.rmSync(profile,{recursive:true,force:true}))}
});
