import fs from "node:fs";
import {dataDirectory,hash,fetchRecord,saveRecord,recordFiles} from "./access.mjs";

const entries=dir=>recordFiles(dir).filter(name=>/^[a-f0-9]{64}\.json$/.test(name))
  .map(name=>fetchRecord(dir,name.slice(0,-5))).filter(Boolean);
const issues=db=>dataDirectory("issues-"+db.oid);
const watchers=db=>dataDirectory("watch-"+db.oid);
const watchKey=identity=>hash(String(identity));
const issueKey=number=>hash(String(number));
const problem=(status,message)=>{throw Object.assign(Error(message),{status})};

function locked(dir,operation){
  const path=dir+"/.lock";
  try{fs.mkdirSync(path,{mode:0o700})}
  catch(error){
    if(error.code==="EEXIST")problem(409,"Busy, retry shortly");
    throw error;
  }
  try{return operation()}
  finally{fs.rmdirSync(path)}
}

export function watchState(db,identity){
  return !!identity&&!!fetchRecord(watchers(db),watchKey(identity))?.since;
}

export function setWatch(db,actor,enabled){
  if(typeof enabled!=="boolean")problem(422,"Invalid watch setting");
  const dir=watchers(db),id=watchKey(actor.identity);
  return locked(dir,()=>{
    const previous=fetchRecord(dir,id);
    const ended=previous?.ended||[];
    if(enabled&&!previous?.since)saveRecord(dir,id,{since:Date.now(),ended});
    if(!enabled&&previous?.since)saveRecord(dir,id,{since:null,ended:[...ended,{from:previous.since,to:Date.now()}]});
    return {watching:enabled};
  });
}

export function issueRecords(db){return entries(issues(db))}

const text=(value,max,required=true)=>{
  if(typeof value!=="string"||value.length>max||required&&!value.trim())problem(422,"Invalid issue content");
  return value.trim();
};
const numberValue=value=>typeof value==="number"&&Number.isSafeInteger(value)&&value>0;
const summary=issue=>({number:issue.number,title:issue.title,user:issue.user,state:issue.state,
  created:issue.created,updated:issue.updated,comments:issue.events.filter(event=>event.kind==="comment").length});
function detail(issue,actor,admin){
  return {...summary(issue),description:issue.description,version:issue.version,
    canManage:!!actor&&(admin||issue.identity===actor.identity),
    events:issue.events.slice(1).map(({kind,user,at,body})=>({kind,user,at,body}))};
}

export function readIssues(db,actor,admin,query){
  if(query.number!==null&&query.number!==undefined){
    if(!numberValue(query.number))problem(404,"Not found");
    const issue=fetchRecord(issues(db),issueKey(query.number));
    if(!issue)problem(404,"Not found");
    return detail(issue,actor,admin);
  }
  const list=issueRecords(db);
  const state=["open","closed"].includes(query.state)?query.state:"all";
  const page=Number.isSafeInteger(query.page)&&query.page>0?query.page:1;
  const filter=String(query.search||"").slice(0,120).toLowerCase();
  const matching=list.filter(issue=>(state==="all"||issue.state===state)&&
    (!filter||issue.title.toLowerCase().includes(filter)||String(issue.number)===filter));
  matching.sort((a,b)=>b.updated-a.updated||b.number-a.number);
  return {items:matching.slice((page-1)*25,page*25).map(summary),page,more:matching.length>page*25,
    open:list.filter(issue=>issue.state==="open").length};
}

export function writeIssue(db,actor,admin,input){
  if(!actor)problem(401,"Sign in required");
  if(!["create","edit","comment","close","reopen"].includes(input?.op))problem(422,"Invalid issue operation");
  const dir=issues(db);
  return locked(dir,()=>{
    const at=Date.now(),kind=input.op;
    const event={kind,user:actor.user,identity:actor.identity,at,mentions:actor.mentions||[]};
    let issue;
    if(kind==="create"){
      const number=entries(dir).reduce((max,item)=>Math.max(max,item.number),0)+1;
      issue={number,user:actor.user,identity:actor.identity,title:text(input.title,160),
        description:text(input.description,12000,false),created:at,state:"open",version:0,events:[]};
    }else{
      if(!numberValue(input.number))problem(404,"Not found");
      issue=fetchRecord(dir,issueKey(input.number));
      if(!issue)problem(404,"Not found");
      if(kind!=="comment"){
        if(!admin&&issue.identity!==actor.identity)problem(403,"Access denied");
        if(input.version!==issue.version)problem(409,"Issue changed");
      }
      if(kind==="edit"){
        issue.title=text(input.title,160);
        issue.description=text(input.description,12000,false);
      }
      if(kind==="comment")event.body=text(input.body,6000);
      if(kind==="close"||kind==="reopen"){
        const next=kind==="close"?"closed":"open";
        if(issue.state===next)return detail(issue,actor,admin);
        issue.state=next;
      }
    }
    issue.events.push(event);
    issue.version++;
    issue.updated=at;
    saveRecord(dir,issueKey(issue.number),issue);
    return detail(issue,actor,admin);
  });
}

const publicReviewKinds=new Set(["pending","approved","changes","rejected","withdrawn","resubmit","merged"]);
const reviewKinds=new Set(["pending","comment","reply","approved","changes","rejected","withdrawn","resubmit","merged","updated","migration","synchronized","base_updated","reviewers"]);

export function notificationItems(projects,actor){
  const result=[];
  for(const {db,profile,role,reviews} of projects){
    const watch=fetchRecord(watchers(db),watchKey(actor.identity));
    const subscribed=at=>!!(watch?.since&&at>=watch.since||
      watch?.ended?.some(period=>at>=period.from&&at<period.to));
    const prefix="/"+encodeURIComponent(profile.owner)+"/"+encodeURIComponent(db.name);
    function append(type,subject,event,index,reason=null){
      const id=hash([db.oid,type,subject.number,index,event.at].join(":"));
      result.push({id,type,reason,action:event.kind||event.action,number:subject.number,user:event.user,at:event.at,
        title:subject.title,project:profile.owner+"/"+db.name,
        href:prefix+"/"+(type==="issue"?"issues":"pulls")+"/"+subject.number});
    }
    for(const issue of issueRecords(db)){
      let participates=issue.identity===actor.identity;
      for(const [index,event] of issue.events.entries()){
        if(event.identity===actor.identity){
          if(event.kind==="comment")participates=true;
          continue;
        }
        const mentioned=event.mentions?.includes(actor.identity);
        if(mentioned||participates||subscribed(event.at))append("issue",issue,event,index,mentioned?"mention":null);
      }
    }
    for(const review of reviews){
      const author=review.identity===actor.identity;
      const assigned=role&&review.reviewers?.find(person=>person.id===actor.identity);
      const canReview=author||!!assigned||role==="admin";
      if(!canReview&&(!watch||!profile.reviews||profile.visibility!=="public"))continue;
      if(!Number.isSafeInteger(review.number)||review.number<1)continue;
      for(const [index,event] of review.events.entries()){
        if(event.user===actor.user||!reviewKinds.has(event.action))continue;
        const reason=assigned&&event.recipients?.includes(actor.identity)?"assignment":
          canReview&&event.mentions?.includes(actor.identity)?"mention":null;
        if(!reason&&!author&&!(assigned&&event.at>=(assigned.since??0))&&!subscribed(event.at))continue;
        if(!canReview&&!publicReviewKinds.has(event.action))continue;
        append("pull",review,canReview||["pending","resubmit","withdrawn"].includes(event.action)?
          event:{...event,user:"PollyHub"},index,reason);
      }
    }
  }
  return result.sort((a,b)=>b.at-a.at||a.id.localeCompare(b.id));
}

export function notifications(projects,actor,query,input=null){
  const items=notificationItems(projects,actor);
  const dir=dataDirectory("notification-read"),key=watchKey(actor.identity);
  if(input!==null)return locked(dir,()=>{
    const read=new Set(fetchRecord(dir,key)?.ids||[]);
    if(input.op==="read-all"){
      for(const item of items)read.add(item.id);
    }else if(["read","unread"].includes(input.op)&&items.some(item=>item.id===input.id)){
      if(input.op==="read")read.add(input.id);
      else read.delete(input.id);
    }else problem(404,"Not found");
    saveRecord(dir,key,{ids:[...read]});
    return {ok:true};
  });
  const read=new Set(fetchRecord(dir,key)?.ids||[]);
  const filtered=query.unread?items.filter(item=>!read.has(item.id)):items;
  const page=Number.isSafeInteger(query.page)&&query.page>0?query.page:1;
  return {items:filtered.slice((page-1)*25,page*25).map(item=>({...item,unread:!read.has(item.id)})),
    unread:items.filter(item=>!read.has(item.id)).length,page,more:filtered.length>page*25,
    watched:projects.filter(({db})=>watchState(db,actor.identity)).map(({db,profile})=>({database:db.name,owner:profile.owner}))};
}
