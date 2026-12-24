import {dataDirectory,fetchRecord,hash,saveRecord,localAdmin,roleFor,validName} from "./access.mjs";
import {roles} from "./namespaces.mjs";

const key=hash("review-policy");
const directory=scope=>dataDirectory(scope?"review-policy-"+scope:"review-policy");
const defaults={version:0,minimum:1,requireAssigned:false,preventSelf:false,resolveThreads:false};

export function reviewPolicy(scope=""){
  return {...defaults,...fetchRecord(directory(scope),key)};
}

// Mutations use the same repository lock as PR approval and publication.
export function saveReviewPolicy(scope,input){
  const policy=reviewPolicy(scope);
  if(input?.version!==policy.version)throw Error("审批规则已更新，请刷新");
  if(!Number.isInteger(input.minimum)||input.minimum<1||input.minimum>10||
    ![input.requireAssigned,input.preventSelf,input.resolveThreads].every(v=>typeof v==="boolean"))
    throw Error("审批规则无效");
  const {minimum,requireAssigned,preventSelf,resolveThreads}=input;
  const next={version:policy.version+1,minimum,requireAssigned,preventSelf,resolveThreads};
  saveRecord(directory(scope),key,next);
  return next;
}

export function mentionNames(...texts){
  const names=new Set();
  for(const value of texts){
    if(typeof value!=="string")continue;
    for(const match of value.matchAll(/(?:^|[^\p{L}\p{N}_@.+-])@([a-zA-Z0-9_][a-zA-Z0-9_.-]{0,62})(?![\p{L}\p{N}_.-])/gu)){
      const name=match[1].replace(/\.+$/,"");
      if(validName(name))names.add(name);
      if(names.size>=20)return [...names];
    }
  }
  return [...names];
}

export async function mentionRecipients(pool,names){
  if(!names.length)return [];
  return (await roles(pool)).filter(item=>item.enabled&&names.includes(item.name)).map(item=>item.id);
}

export async function reviewMembers(pool,db){
  const grants=await pool.query("SELECT * FROM POLLY_GRANTS('"+db.name+"')");
  if(!grants.ok)throw Error("无法读取评审权限");
  return (await roles(pool)).filter(account=>account.enabled).flatMap(account=>{
    const role=account.super&&localAdmin(account.name)?"admin":roleFor(grants.rows,account.name);
    return ["admin","writer","reader"].includes(role)?[{id:account.id,user:account.name,role}]:[];
  });
}

export function reviewerNames(value){
  if(!Array.isArray(value)||value.length>10||value.some(name=>typeof name!=="string"||!validName(name)))
    throw Error("Reviewer 名称无效");
  return [...new Set(value)];
}

export function approvalsFor(request,plan,policy,members){
  const assigned=new Set((request.reviewers||[]).map(person=>person.id));
  const allowed=person=>{
    if(policy.preventSelf&&(person.identity===request.identity||person.user===request.user))return false;
    if(!members)return true;
    const current=members.find(member=>person.identity?member.id===person.identity:policy.version===0&&member.user===person.user);
    return !!current&&(current.role==="admin"||assigned.has(current.id));
  };
  const versioned=request.approvals??(request.approval?[request.approval]:[]);
  const distinct=new Map();
  for(const approval of versioned){
    if(approval.source===plan.SOURCE_COMMIT&&approval.target===plan.TARGET_COMMIT&&allowed(approval))
      distinct.set(approval.identity||approval.user,approval);
  }
  const approvals=[...distinct.values()];
  const approvedIds=new Set(approvals.map(person=>person.identity));
  const missingAssigned=policy.requireAssigned?(request.reviewers||[]).filter(person=>!approvedIds.has(person.id)):[];
  const unresolved=policy.resolveThreads?(request.threads||[]).filter(thread=>!thread.resolved&&!thread.outdated).length:0;
  return {approvals,count:approvals.length,minimum:policy.minimum,needReviewer:policy.requireAssigned&&!assigned.size,
    missingAssigned,unresolved,ready:approvals.length>=policy.minimum&&!missingAssigned.length&&!unresolved&&(!policy.requireAssigned||assigned.size>0)};
}
