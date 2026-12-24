import {currentUser,localAdmin,forkFor} from "./access.mjs";
import {roles,resolveNamespace,saveNamespace,editMember,controls,organizationRole,namespaceChoices,group} from "./namespaces.mjs";
import {databases,accessibleDatabases} from "./databases.mjs";
import {profileFor,transferProject} from "./publication.mjs";
import {inBranch,metadata} from "./repository.mjs";
import {projectLog,commitInfo} from "./project.mjs";
import {starState} from "./collaboration.mjs";
import {reviewStore} from "./reviews.mjs";

export async function namespaceAPI(ctx){
  const get=ctx.method==="GET",pool=ctx.runtime.db;
  if(!get&&ctx.method!=="POST")return ctx.json({error:"Invalid request"},405);
  if(!get&&ctx.bodyText("").length>98304)return ctx.json({error:"Invalid profile"},413);
  try{
    const cookie=currentUser(ctx),accounts=await roles(pool);
    const viewer=cookie&&accounts.find(r=>r.enabled&&r.name===cookie.user&&r.id===cookie.identity);
    const systemAdmin=!!viewer?.super&&localAdmin(viewer.name);
    const actor={identity:viewer?.id,systemAdmin};
    if(!get){
      if(!viewer)return ctx.json({error:"Access denied"},401);
      const input=ctx.jsonBody(null);
      let result;
      if(input?.op==="transfer"){
        const [db]=await accessibleDatabases(pool,viewer.name,systemAdmin,true,input.database);
        if(!db||db.name!==input.database)return ctx.json({error:"Access denied"},403);
        result=await transferProject(db,actor,accounts,input);
      }else if(input?.op)result=await editMember(pool,actor,input);
      else result=await saveNamespace(pool,actor,input);
      return ctx.json(result,result.status||200);
    }
    const ns=resolveNamespace(ctx.queryParam("name",""),accounts);
    if(!ns)return ctx.json({error:"Not found"},404);
    const person=ns.type==="user",self=person&&viewer?.id===ns.id;
    const data={type:ns.type,name:ns.name,display:ns.display||ns.name,bio:ns.bio||"",readme:ns.readme||"",
      editable:person?self:systemAdmin,self,version:ns.version,projects:[],forks:[],stars:[],activity:[]};
    const entries=await databases(pool);
    const allowed=new Map(viewer?(await accessibleDatabases(pool,viewer.name,systemAdmin,true)).map(d=>[d.oid,d.role]):[]);
    const activity=ctx.queryParam("activity","")==="1";
    if(!activity&&viewer){
      const role=organizationRole(ns,actor);
      if(!person&&(role||systemAdmin)){
        data.role=role;
        data.manageRoles=controls(ns,actor);
        data.editable=data.manageRoles||role==="admin";
        data.members=(ns.members||[]).flatMap(m=>{
          const u=accounts.find(u=>u.id===m.id);
          return u?[{user:u.name,enabled:u.enabled,role:m.role,since:m.since}]:[];
        });
      }
      if(self||controls(ns,actor)){
        const choices=await namespaceChoices(pool,accounts);
        data.targets=choices.filter(n=>n!==ns.name&&(systemAdmin||n===viewer.name||controls(group(n),actor)));
        if(self)data.organizations=choices.flatMap(name=>{
          const role=organizationRole(group(name),actor);
          return role?[{name,role}]:[];
        });
      }
    }
    const branch=person?forkFor(ns.id):"";
    for(const db of entries){
      const p=profileFor(db.name,db.oid),role=allowed.get(db.oid);
      if(!role&&p.visibility!=="public")continue;
      const {owner,database,description,visibility,license}=p;
      const mine=owner===ns.name;
      const item={owner,database,description,visibility,license};
      if(!activity){
        const state=starState(db.oid,self?viewer.id:null);
        if(mine){
          if(data.targets&&role)Object.assign(item,{version:p.version,oid:db.oid});
          data.projects.push({...item,stars:state.stars});
        }
        if(self&&state.starred)data.stars.push(item);
        continue;
      }
      // Only public summaries or explicitly authorized history leave this route.
      const refs=person&&(p.forkList||role);
      const history=!!role||p.history;
      const reviews=p.reviews||role==="admin"||person&&self&&role;
      if(!refs&&!history&&!reviews||!person&&!mine)continue;
      try{
        await inBranch(db,"main",async(q,head,branches)=>{
          const [current]=metadata((await q("SELECT oid,datname FROM pg_catalog.pg_database WHERE datname=current_database()")).rows);
          if(!current||current.DATNAME!==db.name||String(current.OID)!==String(db.oid))throw Error("Wrong catalog");
          const hasFork=refs&&branches.some(b=>b.BRANCH_NAME===branch);
          if(hasFork)data.forks.push({...item,ref:role&&(self||role==="admin")?branch:null});
          const log=history?await projectLog(q,"main",100):[];
          if(hasFork&&self&&role){
            const upstream=new Set(log.map(c=>c.COMMIT_CID));
            for(const c of await projectLog(q,branch,100)){
              if(upstream.has(c.COMMIT_CID)||c.AUTHOR!==ns.name)continue;
              const [,title,,at]=commitInfo(c);
              data.activity.push({owner,database,title,at,kind:"commits",id:c.COMMIT_CID,ref:branch});
            }
          }
          if(reviews){
            for(const r of reviewStore(db.scope).openReviews(branches,null,true)){
              if(person&&r.identity!==ns.id)continue;
              if(!p.reviews&&role!=="admin"&&r.identity!==viewer?.id)continue;
              data.activity.push({owner,database,at:r.at,title:r.title,kind:"pulls",id:r.number});
            }
          }
          if(history){
            for(const c of log){
              if(person&&c.AUTHOR!==ns.name)continue;
              const [,title,,at]=commitInfo(c);
              data.activity.push({owner,database,title,at,kind:"commits",id:c.COMMIT_CID});
            }
          }
        },{readOnly:true});
      }catch{data.partial=true}
    }
    if(activity)return ctx.json({forks:data.forks,partial:!!data.partial,activity:data.activity.sort((a,b)=>b.at-a.at).slice(0,100)},200);
    return ctx.json(data,200);
  }catch{return ctx.json({error:"Profile unavailable"},503)}
}
