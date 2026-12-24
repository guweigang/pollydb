// Isolate Tabulator's editable model from PollyDB's committed rows and keys.
export function dataGrid({onBuilt,ui,$,el,button,blobs,table,rows,offset,sort,dir,order,stage,changes,readOnly,notice,edit,markdown,picks,pickAll,checked}){
  let host=$("sheet");
  const freeze=$("freeze"), fields=table.columns;
  const pref="studio-grid:"+JSON.stringify([document.documentElement.dataset.owner,document.documentElement.dataset.oid,$("database").textContent,table.sqlName,fields.map(c=>c.name)]);
  let layout={widths:[],frozen:0};
  try{const saved=JSON.parse(localStorage.getItem(pref));if(Array.isArray(saved?.widths)&&Number.isInteger(saved.frozen)&&saved.frozen>=0&&saved.frozen<fields.length)layout=saved}catch{}
  const save=()=>{try{localStorage.setItem(pref,JSON.stringify(layout))}catch{}};
  const field=i=>"v"+i;
  const index=cell=>Number(cell.getField().slice(1));
  const pending=r=>changes(rows[r]);
  const value=(r,i)=>{
    const name=fields[i].name, draft=pending(r);
    return draft?.action==="update" && Object.hasOwn(draft.values,name)?draft.values[name]:rows[r][name];
  };
  const data=rows.map((_,r)=>Object.fromEntries([["id",r],...fields.map((c,i)=>[field(i),value(r,i)])]));
  const canWrite=(r,i)=>fields[i].type!=="blob"&&!readOnly&&!table.keys.includes(fields[i].name)&&pending(r)?.action!=="delete";
  function write(r,i,matrix){
    if(!Number.isInteger(i)||i<0||r+matrix.length>rows.length||i+matrix[0].length>fields.length)
      throw Error(ui.t("选区超出本页或字段范围，未暂存"));
    const edits=[];
    matrix.forEach((line,y)=>{
      if(line.length!==matrix[0].length)throw Error(ui.t("各行列数不一致"));
      const values=Object.create(null);
      line.forEach((v,x)=>{
        const col=fields[i+x], fail=msg=>{throw Error(ui.t("第 ")+(offset+r+y+1)+ui.t(" 行 · ")+col.name+" "+ui.t(msg))};
        if(!canWrite(r+y,i+x))fail("只读，未暂存");
        if(v===value(r+y,i+x))return;
        if(v===null){if(col.required)fail("不能为 NULL")}
        else{
          if(v.includes("\0"))fail("含有空字符");
          if(/^(bigint|integer|smallint)$/.test(col.type)&&!/^[-+]?\d+$/.test(v))fail("需要整数");
          if(/^(numeric|double|real)$/.test(col.type)&&!/^[-+]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?$/i.test(v))fail("需要数值");
        }
        values[col.name]=v;
      });
      if(Object.keys(values).length)edits.push({before:rows[r+y],values});
    });
    if(edits.length)stage(edits);
    notice(tr=>edits.length?tr("已更新 ")+edits.length+tr(" 行的暂存状态，提交后写入数据库。"):"");
  }
  function paint(cell){
    const r=cell.getRow().getIndex(), i=index(cell), c=fields[i], v=cell.getValue();
    const node=cell.getElement();
    node.classList.toggle("changed",v!==rows[r][c.name]);
    node.classList.toggle("nullValue",v===null);
    if(c.type==="blob"){
      node.title=v===null?"NULL":v.sha256||v.name;
      const span=el("span","");span.className="blobCell";
      if(table.keys.length && (v!=null || rows[r][c.name]===null)){
        const inspect=button(tr=>v===null?tr("NULL · 历史"):blobs.label(v),()=>blobs.open(rows[r],c,v));
        ui.set(inspect,tr=>tr("预览、下载或查看历史版本"),"title");span.append(inspect);
      }else span.append(v===null?"NULL":blobs.label(v));
      if(!readOnly&&pending(r)?.action!=="delete")span.append(button(tr=>v===null?tr("上传"):tr("替换"),()=>edit("update",rows[r])));
      return span;
    }
    node.title=v===null?"NULL":v;
    const span=el("span",v===null?"NULL":v===""?'""':v);
    if(c.name==="status"&&["在售","缺货"].includes(v))span.className=v==="在售"?"tag":"tag out";
    if(c.name==="body"&&v!=null)span.prepend(button(tr=>tr("阅读"),()=>markdown(v))," ");
    return span;
  }
  const definitions=fields.map((c,i)=>{
    const pk=table.keys.includes(c.name),numeric=/^(bigint|integer|smallint|numeric|real|double)$/.test(c.type);
    return {
      field:field(i),title:"",headerSort:false,minWidth:c.type==="blob"?240:88,
      widthGrow:c.name==="body"?4:numeric?1:1.6,hozAlign:numeric?"right":"left",
      cssClass:numeric?"numeric":"",formatter:paint,
      titleFormatter:()=>{
        const label=button(c.name,()=>order(i));
        if(pk)label.append(el("b","PK"));
        label.append(i===sort?(dir==="asc"?" ↑":" ↓"):" ↕",el("small",c.type));
        return label;
      },
      editor:readOnly||pk||c.type==="blob"?false:(c.name==="body"||c.type==="text"||rows.some((_,r)=>/[\r\n]/.test(value(r,i)))?"textarea":"input"),
      editorParams:{selectContents:true,shiftEnterSubmit:true},
      editable:cell=>canWrite(cell.getRow().getIndex(),i)
    };
  });
  const pick={title:"",field:"pick",cssClass:"pick",width:66,resizable:false,headerSort:false,
    titleFormatter:()=>{
      const label=el("label",""),input=el("input","");input.type="checkbox";input.id="pickAll";
      ui.set(input,tr=>tr("全选本页"),"aria-label");input.onchange=()=>pickAll(input.checked);
      label.append(input," #");return label;
    },
    formatter:cell=>{
      const r=cell.getRow().getIndex(),span=el("span",""),input=el("input","");
      input.type="checkbox";input.record=rows[r];input.checked=checked().includes(rows[r]);input.onchange=picks;
      ui.set(input,tr=>tr("选择行 ")+(offset+r+1),"aria-label");
      span.append(input,el("small",offset+r+1));return span;
    }};
  const actions={title:"",titleFormatter:()=>el("span",tr=>tr("操作")),field:"actions",cssClass:"actions",width:102,resizable:false,headerSort:false,
    formatter:cell=>{
      const row=rows[cell.getRow().getIndex()],span=el("span","");
      const del=button(tr=>tr("删除"),()=>edit("delete",row));del.className="danger";
      span.append(button(tr=>tr("编辑"),()=>edit("update",row)),del);return span;
    }};
  let grid;
  function refresh(r){
    const row=grid.getRow(r);
    row.getElement().classList.toggle("marked",!!pending(r));
    fields.forEach((_,i)=>{
      const cell=row.getCell(field(i)),v=value(r,i);
      if(cell.getValue()!==v)cell.setValue(v);
    });
  }
  function paste({matrix}){
    try{
      const range=grid.getRanges()[0], start=range?.getStructuredCells()[0]?.[0];
      if(!start||!start.getField().startsWith("v"))throw Error(ui.t("请选择起始数据单元格"));
      const r=start.getRow().getIndex();
      write(r,index(start),matrix);
      matrix.forEach((_,y)=>refresh(r+y));
    }catch(e){notice(e.message,true)}
  }
  function parse(text){
    try{
      if(text.length>1000000)throw Error(ui.t("粘贴内容过大，请使用导入"));
      const result=Papa.parse(text.replace(/(?:\r\n|\n|\r)$/,""),{delimiter:"\t",preview:51});
      if(!text.length)return false;
      if(result.errors.length||!result.data.length||result.data.length>50)throw Error(ui.t("请粘贴 1 至 50 行制表符分隔的数据"));
      return {matrix:result.data.map(line=>line.map(v=>v==="\\N"?null:v.replace(/^\\\\/,"\\")))};
    }catch(e){notice(e.message,true);return false}
  }
  function copy(type){
    if(type!=="plain")return "";
    const cells=grid.getRanges()[0]?.getStructuredCells()||[];
    const matrix=cells.map(line=>line.filter(c=>c.getField().startsWith("v")).map(c=>{
      const v=c.getValue();
      if(v&&typeof v==="object")return blobs.label(v);
      return v===null?"\\N":v.replace(/^\\/,"\\\\");
    }));
    return Papa.unparse(matrix,{delimiter:"\t",escapeFormulae:/^[=+@\t\r]|^-(?!\d)/});
  }
  freeze.replaceChildren(ui.option(tr=>tr("冻结列"),0),...fields.slice(0,-1).map((c,i)=>ui.option(tr=>tr("冻结至 ")+c.name,i+1)));
  freeze.value=String(layout.frozen);
  freeze.onchange=()=>{if(layout.frozen)ui.set(freeze.options[layout.frozen],tr=>tr("冻结至 ")+fields[layout.frozen-1].name);layout.frozen=Number(freeze.value);save();mount()};
  $("resetGrid").onclick=()=>{layout.widths=[];freeze.value="0";freeze.onchange()};
  function fitFrozen(){
    // Keep at least one scrollable field accessible on a narrow viewport.
    const width=grid.getColumns().filter(col=>col.getDefinition().frozen)
      .reduce((sum,col)=>sum+col.getWidth(),0);
    const limited=width>0 && width+88>host.clientWidth;
    host.classList.toggle("limitFreeze",limited);
    ui.set(freeze,tr=>limited?tr("可用宽度不足，暂时取消冻结"):tr("冻结左侧列"),"title");
    ui.set(freeze.options[layout.frozen],tr=>layout.frozen?
      (limited?tr("宽度不足 · "):tr("冻结至 "))+fields[layout.frozen-1].name:tr("冻结列"));
  }
  function unmount(){
    // Tabulator's clipboard module registers anonymous native listeners on its root.
    // Dispose the root too, so a paste never reaches a previous table or branch.
    grid.destroy();
    const next=el("div","");
    next.id="sheet";host.replaceWith(next);host=next;
  }
  function mount(){
    if(grid)unmount();
    const columns=definitions.map((col,i)=>({...col,width:layout.widths[i],frozen:i<layout.frozen}));
    if(!readOnly){columns.unshift({...pick,frozen:layout.frozen>0});columns.push(actions)}
    grid=new Tabulator(host,{
      data,columns,layout:"fitColumns",renderVertical:"basic",editTriggerEvent:"dblclick",
      selectableRange:1,clipboard:true,clipboardCopyRowRange:"range",clipboardCopyStyled:false,
      clipboardCopyConfig:{columnHeaders:false,rowHeaders:false},clipboardCopyFormatter:copy,
      clipboardPasteParser:parse,clipboardPasteAction:paste,
      rowFormatter:row=>row.getElement().classList.toggle("marked",!!pending(row.getIndex()))
    });
    grid.on("columnResized",column=>{
      if(column.getField().startsWith("v")){layout.widths[index(column)]=column.getWidth();save()}
    });
    grid.on("cellEdited",cell=>{
      const r=cell.getRow().getIndex(),i=index(cell);
      const original=value(r,i);
      if(cell.getValue()===original)return;
      // Tabulator normalizes untouched NULL to an empty editor string.
      if(original===null&&cell.getValue()===""){refresh(r);return}
      try{write(r,i,[[cell.getValue()]])}catch(e){notice(e.message,true)}
      refresh(r);
    });
    grid.on("tableBuilt",()=>{fitFrozen();if(!readOnly)picks();onBuilt?.()});
    grid.on("renderComplete",fitFrozen);
    grid.on("columnResized",fitFrozen);
  }
  host.hidden=false;mount();
  return ()=>{unmount();host.hidden=true;freeze.onchange=$("resetGrid").onclick=null};
}
