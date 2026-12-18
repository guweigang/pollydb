import assert from "node:assert/strict";
import {transfer} from "../../pollydb-studio/transfer.mjs";
const {csv,parse}=transfer();
const names=["id","label","note"];
const table={columns:names.map(name=>({name})),keys:["id"]};
const rows=[{id:"1",label:'中文, "标签"\r\n第二行',note:null},{id:"2",label:"",note:"\\N"},
  {id:"3",label:"=1+1",note:"'@demo"},{id:"4",label:"-45",note:"  +1"}];
const text=csv(names,rows);
assert.ok(text.includes("'=1+1"));
for(const [format,input] of [["csv",text],["json",JSON.stringify(rows)]]){
  assert.deepEqual(JSON.parse(JSON.stringify(parse(input,format,table))),rows);
}
for(const bad of ['id,id\n1,2','id,label\n1','id\n1\n1','id\n"1','other\n3'])
  assert.throws(()=>parse(bad,"csv",table));
assert.throws(()=>parse('[{"id":9223372036854775807}]',"json",table));
console.log("CSV/JSON round trip and invalid input tests passed");
