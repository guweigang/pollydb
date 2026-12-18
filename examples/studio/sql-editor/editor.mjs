import {basicSetup} from "codemirror";
import {Compartment,EditorState,Prec} from "@codemirror/state";
import {EditorView,keymap,tooltips} from "@codemirror/view";
import {indentWithTab,isolateHistory} from "@codemirror/commands";
import {ifNotIn,acceptCompletion,closeCompletion,startCompletion} from "@codemirror/autocomplete";
import {keywordCompletionSource,schemaCompletionSource,PostgreSQL} from "@codemirror/lang-sql";
import {HighlightStyle,syntaxHighlighting} from "@codemirror/language";
import {tags} from "@lezer/highlight";
import {formatDialect,postgresql} from "sql-formatter";

const colors=HighlightStyle.define([
  {tag:tags.keyword,color:"#6940b2",fontWeight:"600"},
  {tag:tags.string,color:"#00715f"},
  {tag:tags.number,color:"#ac4a0a"},
  {tag:tags.operator,color:"#006689"},
  {tag:tags.comment,color:"#637d8a",fontStyle:"italic"},
  {tag:[tags.name,tags.typeName],color:"#145482"},
  {tag:tags.bool,color:"#993e65"}
]);
function language(tables,selected){
  const schema=Object.create(null);
  const entry=(name,type,detail)=>({
    label:name,type,detail,
    apply:/^[a-z_][a-z_0-9]*$/.test(name)?name:'"'+name.replaceAll('"','""')+'"'
  });
  const key=name=>name.replaceAll(".","\\.");
  for(const t of tables){
    const ns=schema[key(t.schema)]??={self:entry(t.schema,"namespace","Schema"),children:Object.create(null)};
    ns.children[key(t.name)]={
      self:entry(t.name,"class",t.schema+(isEnglish()?" · Table":" · 表")),
      children:t.columns.map(c=>({...entry(c.name,"property",c.type+(t.keys.includes(c.name)?" · PK":"")),boost:5}))
    };
  }
  const catalog=schemaCompletionSource({dialect:PostgreSQL,schema,
    defaultSchema:selected?.schema||"public",defaultTable:selected?.name});
  const words=keywordCompletionSource(PostgreSQL,true);
  const lang=PostgreSQL.language;
  return [lang,lang.data.of({autocomplete:ifNotIn(["String","LineComment","BlockComment"],catalog)}),
    lang.data.of({autocomplete:context=>context.matchBefore(/\.\s*[\w$]*$/)?null:words(context)})];
}

export function mount({parent,doc,tables,selected,run,status,error,changed}){
  const dialect=new Compartment(),attributes=new Compartment();
  const value=()=>view.state.doc.toString();
  function replace(text){
    if(text.length>16000){error((isEnglish()?"SQL exceeds 16000 characters. Original retained.":"SQL 超过 16000 字符，已保留原文"));return}
    closeCompletion(view);
    if(text!==value())view.dispatch({changes:{from:0,to:view.state.doc.length,insert:text},
      selection:{anchor:0},scrollIntoView:true,annotations:isolateHistory.of("full")});
  }
  function format(){
    try{
      const original=value();
      if(original.trim())replace(formatDialect(original,{dialect:postgresql,keywordCase:"upper",indentStyle:"tabularLeft",tabWidth:2}));
    }catch(e){error((isEnglish()?"Formatting failed. Original retained. ":"无法格式化，已保留原文。")+e.message)}
    view.focus();
    return true;
  }
  function position(state){
    const pos=state.selection.main.head,line=state.doc.lineAt(pos);
    status.textContent=(isEnglish()?"Line ":"行 ")+line.number+(isEnglish()?" · Col ":" · 列 ")+(pos-line.from+1);
  }
  const contentAttributes=()=>EditorView.contentAttributes.of({"aria-label":isEnglish()?"SQL query":"SQL 查询",spellcheck:"false",autocapitalize:"off"});
  const view=new EditorView({parent,doc,extensions:[
    Prec.highest(keymap.of([
      {key:"Mod-Enter",run:()=>{closeCompletion(view);run();return true}},
      {key:"Shift-Alt-f",run:format},
      {key:"Tab",run:acceptCompletion},indentWithTab
    ])),
    basicSetup,syntaxHighlighting(colors),dialect.of(language(tables,selected)),
    tooltips({parent:document.body}),EditorView.lineWrapping,
    attributes.of(contentAttributes()),
    EditorState.transactionFilter.of(tr=>{
      if(tr.newDoc.length<=16000)return tr;
      error((isEnglish()?"SQL limit: 16000 characters. Input ignored.":"SQL 最多 16000 字符，本次输入未应用"));return [];
    }),
    EditorView.updateListener.of(update=>{if(update.docChanged)changed();if(update.docChanged||update.selectionSet)position(update.state)})
  ]});
  position(view.state);
  return {value,format,replace,
    localize(tables,selected){
      view.dispatch({effects:[attributes.reconfigure(contentAttributes()),dialect.reconfigure(language(tables,selected))]});
      position(view.state);
    },
    complete(){view.focus();startCompletion(view)},
    update(tables,selected){
      closeCompletion(view);
      view.dispatch({effects:dialect.reconfigure(language(tables,selected))});
      view.requestMeasure();
    }
  };
}
export {documentView,showJSON} from "./document.mjs";

const isEnglish=()=>globalThis.document?.documentElement?.lang==="en";
