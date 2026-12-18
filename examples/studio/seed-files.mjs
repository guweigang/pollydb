// Run once on the local playground seed, after nodes.sql. Never overwrites existing keys.
import {readFile} from "node:fs/promises";
import {writeObject} from "../../pollydb-studio/objects.mjs";
async function put(key,body,type,etag=""){
  const result=await writeObject(true,"main",key,Buffer.from(body),type,etag);
  console.log(result.commit.slice(0,10),key);
  return result.etag;
}
const key="发布说明.md";
const first=await put(key,"# 无线耳机发布计划\n\n## 进度\n\n促销方案待审核。\n\n- 核对商品价格\n- 确认库存\n","text/markdown");
await put("orders/101.json",JSON.stringify({id:101,customer:{city:"杭州"},delivery:{status:"运输中",express:true}},null,2),"application/json");
await put("pollydb.png",await readFile(new URL("../../assets/pollydb_logo.png",import.meta.url)),"image/png");
await put(key,"# 无线耳机发布计划\n\n## 进度\n\n促销方案已通过审核，周五发布。\n\n- 核对商品价格\n- 确认库存\n- 通知运营团队\n","text/markdown",first);
