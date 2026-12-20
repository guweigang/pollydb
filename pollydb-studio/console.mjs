// Studio uses a service connection. Only expose ordinary expressions and
// SELECTs over the active branch's user tables, never service-account metadata.
const functions=new Set(`count sum min max avg coalesce nullif lower upper length
  char_length character_length octet_length substring trim ltrim rtrim replace
  concat abs round floor ceil ceiling mod power sqrt cast current_database
  markdown_selector markdown_metric markdown_values polly_json_node
  polly_blob_sha256 polly_blob_hex`.split(/\s+/));
const syntax=new Set("select distinct all from where join on having and or not in exists as when then else by over partition".split(" "));
const forbidden=new Set(`insert update delete merge truncate into copy call execute
  prepare create alter drop grant revoke set reset switch branch commit rollback
  begin start savepoint explain analyze vacuum show describe lock next nextval setval
  with table values session_user current_user current_role current_schema user
  system_user current_catalog information_schema lateral`.split(/\s+/));

export function consoleSelect(input,tables){
  if(typeof input!=="string"||input.length>16000)return null;
  const sql=input.trim().replace(/;$/,"").trim();
  if(!sql||/[\0\\]/.test(sql))return null;
  // Consume every character. Reject comments, parameters, dollar strings,
  // unbalanced delimiters and unknown token forms instead of rewriting them.
  const token=/\s+|'(?:''|[^'])*'|"(?:[^"]|"")*"|[A-Za-z_][A-Za-z_0-9]*|[0-9]+(?:\.[0-9]+)?|[().,*+\-\/%=<>!|]/gy;
  const words=[];
  for(let i=0;i<sql.length;){
    if(sql.startsWith("--",i)||sql.startsWith("/*",i))return null;
    const m=token.exec(sql);
    if(!m)return null;
    i=token.lastIndex;
    if(!/^\s/.test(m[0]))words.push(m[0]);
  }
  if(words[0]?.toLowerCase()!=="select")return null;
  const lower=words.map(x=>x.toLowerCase());
  const name=x=>x?.startsWith('"')?x.slice(1,-1).replaceAll('""','"'):x?.toLowerCase();
  const same=(x,actual)=>x?.startsWith('"')?name(x)===actual:name(x)===actual.toLowerCase();
  const sources=[false];
  for(let i=0;i<words.length;i++){
    const raw=words[i],w=lower[i],next=lower[i+1],level=sources.length-1;
    if(w==="("){if(level>=32)return null;sources.push(false);continue}
    if(w===")"){if(!level)return null;sources.pop();continue}
    if(raw.startsWith("'"))continue;
    if(w==="from"||w==="join"||w===","&&sources[level]){
      sources[level]=true;
      if(next==="("){
        if(lower[i+2]!=="select")return null;
      }else{
        const qualified=words[i+2]===".";
        const schema=qualified?words[i+1]:"public",table=words[i+(qualified?3:1)];
        if(!tables.some(t=>same(schema,t.schema)&&same(table,t.name)))return null;
      }
    }
    if(["where","group","having","order","limit","offset","union","intersect","except"].includes(w))sources[level]=false;
    const id=name(raw).toLowerCase();
    if(/^(pg_|polly_|_+polly|pollydb_|information_schema$)/.test(id)&&!(functions.has(w)&&next==="("))return null;
    if(forbidden.has(w)||w==="as"&&next==="of")return null;
    if(next==="("&&/^[a-z_"]/i.test(raw)&&!syntax.has(w)&&!functions.has(w))return null;
  }
  return sources.length===1?sql:null;
}
