// Shared by the HTTP handler and the browser. ref, table and page are view
// parameters. An explicit path wins over legacy tab/commit query parameters.
export function hubRoutes(){
  const parts={overview:"",data:"data",schema:"schema",files:"files",workspace:"workspace",history:"commits",branches:"branches",forks:"forks",reviews:"pulls",issues:"issues",settings:"settings"};
  function parse(path){
    const m=/^\/([\w][\w.-]{0,62})(?:\/([\w][\w.-]{0,62})(?:\/([a-z]+)(?:\/([\da-f]+))?)?)?\/?$/.exec(path);
    if(!m)return null;
    const [,owner,db,section,id]=m;
    const tab=Object.keys(parts).find(k=>parts[k]===(section||""));
    if(!tab||id&&!(tab==="history"&&id.length===64||tab==="reviews"&&(/^[1-9]\d{0,8}$/.test(id)||id.length===64)||tab==="issues"&&/^[1-9]\d{0,8}$/.test(id)))return null;
    return {owner,db,tab,id,base:"/"+owner+"/"+(db||"")};
  }
  function url(base,ref,tab="overview",id="",options={}){
    const query=new URLSearchParams();
    if(ref&&ref!=="main")query.set("ref",ref);
    for(const [key,value] of Object.entries(options))if(value)query.set(key,value);
    return base+(parts[tab]?"/"+parts[tab]:"")+(id?"/"+id:"")+(query.toString()?"?"+query:"");
  }
  return {parse,url};
}
