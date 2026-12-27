import { execFileSync } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";

const dir = mkdtempSync(join(tmpdir(), "polly-conversations-"));
const repo = join(dir, "repo");
const bin = process.env.POLLY_BIN || fileURLToPath(new URL("../../build/polly", import.meta.url));
const file = name => readFileSync(new URL(name, import.meta.url), "utf8");
process.on("exit", () => rmSync(dir, {recursive:true,force:true}));
for (const signal of ["SIGTERM","SIGINT"]) process.on(signal, () => process.exit());
function run(args,input) {
  return execFileSync(bin,args,{input,encoding:"utf8",timeout:15000,
    env:{...process.env,POLLYTREE_META_DIR:join(dir,"meta"),NO_COLOR:"1"}});
}
function query(script) {
  return JSON.parse(run(["sql","--json",repo,"main"],script)).map(({columns,rows}) =>
    rows.map(row => Object.fromEntries(columns.map((key,i)=>[key.toLowerCase(),row[i]]))));
}
const sql = script => query(script).at(-1);
const head = () => sql("SELECT commit_cid FROM POLLY_LOG('main',1)")[0].commit_cid;
const ref = (id,cid) => `REF(messages,${id},'${cid}')`;
const at = (id,cid) => `SELECT body FROM DEREF(${ref(id,cid)});`;
run(["init",repo,"main"]);
sql(file("schema.sql"));
const first = head();
sql(`INSERT INTO messages VALUES
 (3,1,2,1,${ref(1,first)},'我可以！有人一起坐地铁吗？'),
 (4,1,4,1,${ref(1,first)},'已记录：12 月 20 日 19:00，湖畔餐厅。');`);
const second = head();
sql(`INSERT INTO messages VALUES (5,1,3,3,${ref(3,second)},'我也坐地铁，六点半在北站集合吧。');
UPDATE messages SET body='改到 12 月 25 日晚上七点，地点不变。' WHERE id=1;`);

function state() {
  const [topics,channels,threads,messages,log] = query(`
    SELECT * FROM topics;
    SELECT c.id,c.subject,h.channel_name,l.topic_id FROM conversations c
      JOIN channels h ON c.channel_id=h.id JOIN topic_links l ON c.id=l.conversation_id ORDER BY c.id;
    SELECT * FROM threads;
    SELECT m.id,m.actor_id,m.conversation_id,m.reply_to,m.reply_ref,m.body,a.display_name,a.kind
      FROM messages m JOIN actors a ON m.actor_id=a.id ORDER BY m.id;
    SELECT commit_cid FROM POLLY_LOG('main',1);`);
  const cid=log[0].commit_cid;
  for(const thread of threads){
    thread.ids=sql(`SELECT node_id FROM POLLY_DESCENDANTS('messages','reply_to',${thread.root_id},'${cid}',64)`).map(row=>row.node_id);
  }
  return {topics,channels,threads,messages,cid};
}
function inspect(s,m) {
  const [history,tree] = query(`
    SELECT * FROM POLLY_HISTORY(${ref(m.id,s.cid)},100);
    SELECT * FROM POLLY_DESCENDANTS('messages','reply_to',${m.id},'${s.cid}',64);`);
  const scripts = history.map(h=>at(m.id,h.commit_cid));
  if(m.reply_ref) scripts.push(`SELECT body FROM DEREF('${m.reply_ref.replaceAll("'","''")}');`);
  const data = scripts.length ? query(scripts.join("\n")) : [];
  history.forEach((h,i)=>h.body=data[i][0]?.body);
  return {history,tree,quote:m.reply_ref ? data.at(-1)[0]?.body : null};
}
function change(s,m,action,text) {
  if(typeof text!=="string" || !text.trim() || text.length>500 || text.includes("\0")) throw Error("invalid text");
  const body = text.trim().replaceAll("'","''");
  if(action==="edit" && m.actor_id==="1") sql(`UPDATE messages SET body='${body}' WHERE id=${m.id};`);
  else if(action==="reply") sql(`INSERT INTO messages VALUES (${Number(s.messages.at(-1).id)+1},${m.conversation_id},1,${m.id},${ref(m.id,s.cid)},'${body}');`);
  else throw Error("invalid action");
}
if(process.argv.includes("--check")){
  let s = state();
  assert.match(inspect(s,s.messages[2]).quote,/20/);
  assert.equal(inspect(s,s.messages[0]).history.length,2);
  assert.equal(inspect(s,s.messages[0]).tree.length,3);
  change(s,s.messages[0],"reply","That's fine.");
  s = state();
  change(s,s.messages[0],"edit","26 日");
  s = state();
  assert.equal(s.messages.at(-1).body,"That's fine.");
  assert.match(inspect(s,s.messages.at(-1)).quote,/25/);
  assert.equal(inspect(s,s.messages[0]).history[0].body,"26 日");
  console.log("Conversation smoke passed");
  process.exit();
}

const server=createServer(async(req,res)=>{
  function send(code,value){
    res.writeHead(code,{"Content-Type":"application/json","Cache-Control":"no-store"});
    res.end(JSON.stringify(value));
  }
  const host="127.0.0.1:"+server.address().port;
  if(req.headers.host!==host) return send(403,{});
  try{
    if(req.method==="GET" && req.url==="/"){
      res.writeHead(200,{"Content-Type":"text/html;charset=utf-8"});
      return res.end(file("index.html"));
    }
    if(req.method==="GET" && req.url==="/state") return send(200,state());
    if(req.method!=="POST" || req.url!=="/message" || req.headers.origin!=="http://"+host ||
       req.headers["content-type"]!=="application/json") return send(403,{});
    let raw="";
    req.setEncoding("utf8");
    for await(const chunk of req){raw+=chunk;if(raw.length>4096)return send(413,{});}
    const {id,cid,action,text}=JSON.parse(raw);
    const s=state(),m=s.messages.find(row=>row.id===id);
    if(!m || cid!==s.cid) return send(409,{});
    if(action==="inspect") return send(200,inspect(s,m));
    change(s,m,action,text);
    send(200,state());
  }catch(e){console.error(e.message);send(400,{});}
});
server.listen(Number(process.env.PORT||4387),"127.0.0.1",()=>console.log("http://127.0.0.1:"+server.address().port));
