// Shared by the browser and the round-trip tests. No file leaves the browser.
export function transfer(){
  function csv(columns,rows){
    function cell(value){
      if(value===null)return "\\N";
      let text=String(value);
      if(/^(?:'|[\t\r\n]|\s*[=+@-])/.test(text) && !/^-\d+(\.\d+)?$/.test(text))text="'"+text;
      return '"'+text.replace(/"/g,'""')+'"';
    }
    return "\uFEFF"+[columns.map(cell).join(","),...rows.map(r=>columns.map(k=>cell(r[k])).join(","))].join("\r\n");
  }
  function parseCSV(text){
    const records=[];
    let row=[],field="",quoted=false,closed=false,escaped=false;
    function end(){
      let value=field;
      if(!escaped && field==="\\N")value=null;
      if(escaped && /^'(?:'|[\t\r\n]|\s*[=+@-])/.test(field))value=field.slice(1);
      row.push(value);field="";closed=escaped=false;
    }
    for(let i=0;i<text.length;i++){
      const ch=text[i];
      if(quoted){
        if(ch!=='"')field+=ch;
        else if(text[i+1]==='"'){field+='"';i++}
        else{quoted=false;closed=true}
      }else if(ch===",")end();
      else if(ch==="\n" || ch==="\r"){
        if(row.length||field||escaped){end();records.push(row);row=[]}
        if(ch==="\r" && text[i+1]==="\n")i++;
      }else if(closed)throw Error("CSV 引号后需要逗号或换行");
      else if(ch==='"'){
        if(field)throw Error("CSV 字段中的双引号需要转义");
        escaped=quoted=true;
      }else field+=ch;
    }
    if(quoted)throw Error("CSV 引号未闭合");
    if(row.length||field||escaped){end();records.push(row)}
    const names=records.shift()||[];
    if(names.some(k=>!k)||new Set(names).size!==names.length)throw Error("CSV 表头为空或重复");
    return records.map((cells,i)=>{
      if(cells.length!==names.length)throw Error("数据行 "+(i+1)+" 与表头列数不符");
      return Object.fromEntries(names.map((k,j)=>[k,cells[j]]));
    });
  }
  function parse(text,format,table){
    text=text.replace(/^\uFEFF/,"");
    const records=format==="json"?JSON.parse(text):parseCSV(text);
    if(!Array.isArray(records)||!records.length)throw Error("请提供 CSV 表头和数据行，或 JSON 对象数组");
    const columns=new Set(table.columns.map(c=>c.name));
    const keys=new Set();
    return records.map((record,i)=>{
      const fail=reason=>{throw Error("数据行 "+(i+1)+" · "+reason)};
      if(!record||typeof record!=="object"||Array.isArray(record))fail("需要对象");
      const values=Object.create(null);
      for(const [k,value] of Object.entries(record)){
        if(!columns.has(k))fail("未知字段 "+k);
        if(value!==null&&table.columns.find(c=>c.name===k)?.type==="blob")fail("请在编辑行中上传 BLOB 原件");
        if(value!==null && !["string","number","boolean"].includes(typeof value))fail(k+" 不支持嵌套值");
        if(typeof value==="number" && (!Number.isFinite(value)||Math.abs(value)>Number.MAX_SAFE_INTEGER))fail(k+" 请用字符串保存大数");
        if(String(value).includes("\0"))fail(k+" 含空字符");
        values[k]=value===null?null:String(value);
      }
      for(const c of table.columns)if(c.required && values[c.name]===null)fail(c.name+" 不可为空");
      const key=table.keys.map(k=>values[k]);
      if(!key.length||key.some(v=>v==null||v===""))fail("缺少主键 "+table.keys.join(", "));
      const encoded=JSON.stringify(key);
      if(keys.has(encoded))fail("文件中主键重复 "+encoded);
      keys.add(encoded);
      return values;
    });
  }
  return {csv,parse};
}
