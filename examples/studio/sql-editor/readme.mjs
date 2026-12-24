import MarkdownIt from "markdown-it";
const md=new MarkdownIt({html:false,linkify:false});
function local(value){
  if(!value||/^[a-zA-Z][\w+.-]*:|^[\\/#?]/.test(value))return "";
  try{
    const key=decodeURIComponent(value.replace(/^\.\//,""));
    if(/[\x00-\x1f\\]/.test(key)||key.split("/").some(s=>!s||s===".."||s==="."))return "";
    return key;
  }catch{return ""}
}
md.renderer.rules.image=(tokens,i)=>{
  const token=tokens[i],key=local(token.attrGet("src")),alt=md.utils.escapeHtml(token.content);
  return key?'<span data-media="'+md.utils.escapeHtml(key)+'">'+alt+'</span>':alt;
};
md.renderer.rules.link_open=(tokens,i)=>{
  const url=tokens[i].attrGet("href"),key=local(url);
  if(key)return '<a data-file="'+md.utils.escapeHtml(key)+'">';
  return /^(https?:\/\/|mailto:|#)/i.test(url)?'<a rel="noreferrer noopener" href="'+md.utils.escapeHtml(url)+'">':'<a>';
};
export function render(text){return md.render(text)}
