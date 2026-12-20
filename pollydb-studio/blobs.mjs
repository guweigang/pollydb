import {downloadLinks,maxBytes} from "./objects.mjs";
import {identifier,metadata} from "./repository.mjs";

// The caller scopes the connection to a branch and checks snapshot access.
// Never accept a filesystem path or an object digest as a read capability.
export async function inspectBlob(query,table,branch,id,body,database){
  const column=table.columns.find(c=>c.name===body?.column && c.type==="blob");
  if(!column || !table.keys.length)throw Error("需要主键和 BLOB 字段");
  const field=identifier(column.name);
  const params=table.keys.map(k=>body.key?.[k]);
  if(params.some(v=>typeof v!=="string"||v.includes("\0")))throw Error("主键不完整");
  const where=table.keys.map((k,i)=>identifier(k)+"=$"+(i+1)).join(" AND ");
  const read=async(cid,projection)=>{
    if(!/^[a-f0-9]{64}$/.test(cid))throw Error("无效版本");
    const sql="SELECT "+projection+" FROM "+table.sqlName+" AS OF COMMIT '"+cid+"' WHERE "+where;
    return metadata((await query(sql,params)).rows)[0];
  };
  if(body.op==="download"){
    const row=await read(id,"OCTET_LENGTH("+field+") AS bytes, POLLY_BLOB_DOWNLOAD("+field+", CAST('"+id+"' AS VARCHAR(64))) AS ticket");
    if(!row?.TICKET)throw Error("此版本没有文件");
    return {...downloadLinks(database,id,{blob:row.TICKET}),bytes:Number(row.BYTES)};
  }
  if(body.op==="history"){
    const history=metadata((await query("SELECT * FROM POLLY_LOG('"+branch+"', 100)")).rows);
    const first=history.findIndex(c=>c.COMMIT_CID===id);
    if(first<0)throw Error("仅可追溯最近 100 次提交");
    const offset=body.offset??0;
    if(!Number.isInteger(offset)||offset<0||offset>99)throw Error("无效页码");
    const log=history.slice(first),items=[];
    for(const c of log.slice(offset,offset+10)){
      const row=await read(c.COMMIT_CID,"OCTET_LENGTH("+field+") AS bytes, POLLY_BLOB_SHA256("+field+") AS digest");
      items.push({id:c.COMMIT_CID,message:c.MESSAGE,time:Number(c.COMMITTED_AT),
        value:row?.DIGEST?{bytes:Number(row.BYTES),sha256:row.DIGEST}:row?null:undefined});
    }
    return {items,more:offset+items.length<log.length};
  }
  const start=body.offset??0;
  if(body.op!=="read"||!Number.isSafeInteger(start)||start<0||start>maxBytes)throw Error("读取参数无效");
  const row=await read(id,"OCTET_LENGTH("+field+") AS bytes, POLLY_BLOB_HEX("+field+", CAST("+start+" AS BIGINT), CAST(131072 AS INTEGER)) AS part");
  if(!row||row.BYTES==="")throw Error("此版本没有文件");
  return {bytes:Number(row.BYTES),hex:row.PART};
}
