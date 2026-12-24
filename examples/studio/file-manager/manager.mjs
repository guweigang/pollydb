import {createElement as h} from "react";
import {createRoot} from "react-dom/client";
import {Filemanager,Willow,getMenuOptions} from "@svar-ui/react-filemanager";
import {Locale} from "@svar-ui/react-core";
import {en as english,cn as base} from "@svar-ui/core-locales";
import {en,cn} from "@svar-ui/filemanager-locales";

const words=()=>document.documentElement.lang==="en"?{...english,...en}:{...base,filemanager:{...cn.filemanager,
  "My files":"文件库",Name:"名称",Size:"大小",Date:"修改时间",Download:"下载",Count:"数量",
  Found:"找到",Search:"搜索本页",Preview:"预览","Search results in":"搜索范围",
  "Select file or folder to view details":"选择文件或目录查看详情","Multiple files":"多个文件",
  multiple:"多项","Looks like nothing is here":"当前目录为空"
}};
let mode="table";
export function mount(host,{folder,folders,files,navigate,open,select,download,refresh,position={},ready=()=>{}}){
  const root=createRoot(host),data=[],byId=new Map();
  const path="/"+folder.replace(/\/$/,"");
  const dirs=new Map();
  for(const key of [folder,...folders]){
    let id="";
    for(const segment of key.split("/").filter(Boolean)){
      id+="/"+segment;
      dirs.set(id,id.slice(1)+"/");
    }
  }
  for(const id of dirs.keys())data.push({id,type:"folder",open:path===id||path.startsWith(id+"/")});
  for(const file of files){
    let id="/"+file.key;
    // An object and a prefix can share the same path in object storage.
    while(dirs.has(id)||byId.has(id)||id==="/wx-filemanager-parent-link")id+="\u200b";
    byId.set(id,file);
    data.push({id,type:"file",size:file.size,date:new Date(file.modified)});
  }
  const listing=()=>host.querySelector(".wx-grid .wx-scroll, .wx-cards");
  let api,frame,restored=false,disposed=false;
  function init(component){
    api=component;
    // All mutations go through PollyDB's versioned file API.
    for(const event of ["create-file","delete-files","move-files","copy-files","rename-file"])
      api.intercept(event,()=>false);
    api.intercept("set-mode",ev=>ev.mode!=="panels");
    api.intercept("request-data",()=>{refresh();return false});
    api.intercept("set-path",({id})=>{
      if(id!==path&&(id==="/"||dirs.has(id)))navigate(dirs.get(id)||"");
      return false;
    });
    let clearPending=false,clearing=false;
    api.intercept("filter-files",({text})=>{
      if(text){clearPending=false;return true}
      if(clearing||!api.getState().search)return true;
      // SVAR clears its search immediately before opening a result. Leave
      // that listing in place when the app opens a preview above it.
      clearPending=true;
      queueMicrotask(()=>{
        if(!clearPending||disposed)return;
        clearPending=false;clearing=true;
        try{api.exec("filter-files",{text:""})}finally{clearing=false}
      });
      return false;
    });
    api.intercept("open-file",({id})=>{
      clearPending=false;
      if(byId.has(id))open(byId.get(id));
      return false;
    });
    api.intercept("download-file",({id})=>{if(byId.has(id))download(byId.get(id));return false});
    api.on("set-mode",ev=>{if(["table","cards"].includes(ev.mode))mode=ev.mode});
    const selection=()=>{
      const state=api.getState(),ids=state.panels[state.activePanel].selected;
      select(ids.length===1?byId.get(ids[0]):null);
    };
    api.on("select-file",selection);api.on("filter-files",()=>select(null));
    api.on("set-active-panel",selection);
    if(position.search)api.exec("filter-files",{text:position.search});
    frame=requestAnimationFrame(()=>{
      frame=requestAnimationFrame(()=>{
        const area=listing();
        if(area){area.scrollTop=position.top||0;area.scrollLeft=position.left||0}
        restored=true;ready();
      });
    });
  }
  const manager=h(Filemanager,{
    data,mode,readonly:true,icons:"simple",init,panels:[{path,selected:[]},{path,selected:[]}],
    menuOptions:type=>!type||type==="file"?getMenuOptions("file").filter(x=>x.id==="download"):[]
  });
  const render=()=>root.render(h(Willow,{fonts:false},h(Locale,{words:words()},manager)));
  render();
  window.addEventListener("studio-language-change",render);
  return {
    position(){
      const area=restored?listing():null;
      return {search:api?.getState().search??position.search??"",
        top:area?.scrollTop??position.top??0,left:area?.scrollLeft??position.left??0};
    },
    destroy(){
      disposed=true;
      cancelAnimationFrame(frame);
      window.removeEventListener("studio-language-change",render);
      root.unmount();
    }
  };
}
