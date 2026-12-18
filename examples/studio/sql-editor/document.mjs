import {basicSetup} from "codemirror";
import {EditorView,keymap} from "@codemirror/view";
import {Compartment} from "@codemirror/state";
import {indentWithTab,isolateHistory} from "@codemirror/commands";
import {markdown} from "@codemirror/lang-markdown";
import {json,jsonParseLinter} from "@codemirror/lang-json";
import {linter} from "@codemirror/lint";
import {format,applyEdits,createScanner,SyntaxKind,parseTree} from "jsonc-parser";

export function documentView(parent,doc,kind,update){
  const jsonMode=kind==="json",attributes=new Compartment();
  const contentAttributes=()=>EditorView.contentAttributes.of({"aria-label":(jsonMode?"JSON":"Markdown")+(isEnglish()?" content":" 正文"),spellcheck:"false"});
  const view=new EditorView({parent,doc,extensions:[
    basicSetup,EditorView.lineWrapping,keymap.of([indentWithTab]),
    attributes.of(contentAttributes()),
    jsonMode?[json(),linter(jsonParseLinter(),{delay:200})]:markdown(),
    EditorView.updateListener.of(change=>{if(change.docChanged)update()})
  ]});
  const value=()=>view.state.doc.toString();
  function wrap(left,right,placeholder){
    const {from,to}=view.state.selection.main;
    const start=right?from:view.state.doc.lineAt(from).from;
    const raw=view.state.sliceDoc(start,to)||placeholder;
    const insert=right?left+raw+right:raw.split("\n").map(s=>left+s).join("\n");
    view.dispatch({changes:{from:start,to,insert},selection:{anchor:start+left.length,head:start+insert.length-right.length}});
    view.focus();
  }
  function reformat(compact){
    const text=value();
    JSON.parse(text);
    // Only change whitespace. Round-tripping JS values loses large integers and duplicate keys.
    let insert="";
    if(compact){
      const scanner=createScanner(text,true);
      while(scanner.scan()!==SyntaxKind.EOF)insert+=text.slice(scanner.getTokenOffset(),scanner.getPosition());
    }else insert=applyEdits(text,format(text,undefined,{tabSize:2,insertSpaces:true,eol:"\n"}));
    if(insert!==text)view.dispatch({changes:{from:0,to:text.length,insert},annotations:isolateHistory.of("full")});
    view.focus();
  }
  const localize=()=>view.dispatch({effects:attributes.reconfigure(contentAttributes())});
  return {view,value,wrap,reformat,localize,tree:(out,select)=>showJSON(value(),out,select,view)};
}

export function showJSON(text,out,select,view){
    JSON.parse(text);
    const root=parseTree(text);
    let left=400;
    const label=(tag,s)=>{const n=document.createElement(tag);n.textContent=s;return n};
    function walk(parent,node,key,path,depth){
      const line=label("div","");
      const group=node.type==="object"||node.type==="array";
      const caption=group?key+" · "+node.children.length:key+"  "+text.slice(node.offset,node.offset+node.length);
      const jump=label(view?"button":"span",caption);
      if(view)jump.title=(isEnglish()?"View source":"定位源码")+(path&&select?(isEnglish()?" and query node SQL":"并查看节点 SQL"):"");
      if(view)jump.onclick=e=>{
        e.preventDefault();
        view.dispatch({selection:{anchor:node.offset,head:node.offset+node.length},scrollIntoView:true});
        if(select)select(path);
      };
      if(group&&depth<10){
        const box=label("details",""),summary=label("summary","");
        box.open=depth<2;summary.append(jump);box.append(summary);line.append(box);
        for(const [i,item] of node.children.entries()){
          if(--left<0)break;
          const prop=item.type==="property",part=prop?item.children[0].value:String(i);
          const next=path!==null&&/^[a-zA-Z0-9_\u4e00-\u9fff-]+$/.test(part)?(path?path+".":"")+part:null;
          walk(box,prop?item.children[1]:item,part,next,depth+1);
        }
      }else line.append(jump);
      parent.append(line);
    }
    out.replaceChildren();walk(out,root,"JSON","",0);
    if(left<0)out.append(label("small",(isEnglish()?"Showing first 400 nodes":"仅显示前 400 个节点")));
  }

const isEnglish=()=>globalThis.document?.documentElement?.lang==="en";
