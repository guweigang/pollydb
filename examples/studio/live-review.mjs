import {createRequire} from 'node:module';
const {JSDOM}=createRequire(import.meta.url)('jsdom');
import assert from 'node:assert/strict';
import {reviewHTML,reviewPage} from '../../pollydb-studio/review-page.mjs';
import {reviewWorkflow} from '../../pollydb-studio/review-workflow.mjs';
const w=new JSDOM('<button id="review"></button>'+reviewHTML,{runScripts:'outside-only',pretendToBeVisual:true,url:'http://localhost/admin?db=studio&pr=abc#review'}).window;
const $=id=>w.document.getElementById(id);
const ui={t:s=>s,set(n,s,key){const v=typeof s==='function'?s(ui.t):s;if(key)n.setAttribute(key,v);else n.textContent=v},option:(f,v)=>new w.Option(f(ui.t),v)};
const el=(tag,t)=>{let n=w.document.createElement(tag);ui.set(n,t);return n};
const button=(t,fn)=>Object.assign(el('button',t),{onclick:fn});
let push,off=false,version=1,head='aaa',price=359,discussion=false,conflicts=[];
w.pollyLive=(_,cb)=>{push=cb;return ()=>off=true};
const request=async path=>{
 const r={user:"a",id:"abc",title:"PR",at:1,status:"pending",version,threads:[],events:[]};
 if(discussion){r.events=[{user:'b',action:'comment',thread:'t',at:5}];r.threads=[{id:'t',side:'source',table:'b',key:'[1]',commit:head,messages:[{user:'b',text:'hello'}]}]}
 if(path==='reviews')return {requests:[r]};
 if(path.includes('table='))return {keys:['id'],changes:[{key:'[1]',fields:['price'],before:{price:399},after:{price}}]};
 return {request:r,plan:{SOURCE_COMMIT:head,TARGET_COMMIT:'main',BASE_COMMIT:'base',source:'fork',conflicts,CONFLICT_COUNT:conflicts.length},summary:['a','b'].map(table=>({table,name:table,source:{total:1,INSERT:0,DELETE:0,UPDATE:1},target:{total:0}}))};
};
const init=w.eval('('+reviewPage.toString()+')');
init(w.eval('('+reviewWorkflow.toString()+')'),{$,ui,el,button,request,guest:false,state:()=>({labelFor:x=>x,branches:[]})}).route();
const tick=()=>new Promise(r=>setTimeout(r,20));
await tick();
assert.ok($('reviewTables').children.length,$('reviewStatus').textContent);
$('reviewTables').children[1].click();await tick();
$('reviewRows').scrollTop=65;
version++;head='bbb';price=339;await push();
assert.equal($('reviewRows').scrollTop,65);
assert.match($('reviewRows').textContent,/339/);
assert.equal($('reviewTables').children[1].getAttribute('aria-pressed'),'true');
$('reviewRows').querySelector('.threadBtn').click();
$('reviewMessage').value='unfinished';
discussion=true;version++;await push();
assert.match($('reviewLog').textContent,/hello/);
assert.equal($('reviewMessage').value,'unfinished');
head='ccc';version++;price=309;await push();
assert.equal($('reviewUpdate').hidden,false);
assert.equal($('reviewMessage').value,'unfinished');
assert.ok($('reviewControls').inert);
assert.match($('reviewRows').textContent,/339/);
await $('reviewLatest').onclick();
assert.match($('reviewPrevious').value,/unfinished/);
assert.match($('reviewRows').textContent,/309/);
conflicts=[{ROW_KEY_HEX:'abc',TABLE_NAME:'b'}];version++;head='ddd';await push();
$('reviewConflicts').click();await tick();
const select=$('reviewRows').querySelector('select');select.value='SOURCE';select.onchange();
head='eee';version++;await push();assert.equal(select.value,'SOURCE');assert.equal($('reviewUpdate').hidden,false);
await $('reviewLatest').onclick();assert.equal($('reviewRows').querySelector('select').value,'');
$('reviewBack').click();assert.ok(off);
console.log('Review refresh, anchors, discussion, draft and conflicts OK')
const {subscribe}=await import('../../pollydb-studio/live-client.mjs');
let revision="1",refreshes=0,checks=0;
w.fetch=async url=>{
  assert.equal(url,'/studio/_events?mode=revision&db=studio');
  checks++;
  return {ok:true,json:async()=>({revision})};
};
const setTimer=w.setTimeout.bind(w);
w.setTimeout=(callback,ms)=>setTimer(callback,ms===6000?ms:5);
const stop=w.eval('('+subscribe.toString()+')')('studio',()=>refreshes++);
async function until(condition){
  for(let attempt=0;attempt<40;attempt++){
    if(condition())return;
    await tick();
  }
  assert.fail("Timed out waiting for revision polling");
}
await until(()=>checks>=2);assert.equal(refreshes,0);
revision="2";revision="3";await until(()=>refreshes===1);
w.dispatchEvent(new w.Event('pagehide'));
const paused=checks;await tick();assert.equal(checks,paused);
revision="4";w.dispatchEvent(new w.Event('pageshow'));await until(()=>refreshes===2);
stop();const stopped=checks;await tick();assert.equal(checks,stopped);
console.log('Revision polling, coalescing, pause and resume OK');
w.close();
