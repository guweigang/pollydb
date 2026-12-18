import Uppy,{BasePlugin} from "@uppy/core";
import Dashboard from "@uppy/dashboard";
import zh from "@uppy/locales/lib/zh_CN";
import PQueue from "p-queue";

// Each worker yields its slot at a part boundary. Paused jobs keep no network slot.
class PollyUpload extends BasePlugin {
  id="PollyUpload";
  type="uploader";
  transfers=new PQueue({concurrency:3});
  commits=new PQueue({concurrency:1});
  jobs=new Map();
  stopped=false;
  install(){
    this.uppy.setState({capabilities:{...this.uppy.getState().capabilities,resumableUploads:true}});
    this.uppy.addUploader(this.upload);
    for(const event of ["upload-pause","resume-all","pause-all","file-removed"])this.uppy.on(event,this.wake);
  }
  uninstall(){
    this.stopped=true;
    this.wake();
    this.uppy.removeUploader(this.upload);
    for(const event of ["upload-pause","resume-all","pause-all","file-removed"])this.uppy.off(event,this.wake);
  }
  wake=()=>{
    for(const job of this.jobs.values())job.resume?.();
  };
  update(){
    if(!this.stopped)this.opts.lock([...this.jobs.values()].some(job=>!job.resume));
  }
  upload=async ids=>{
    const files=ids.map(id=>this.uppy.getFile(id)).filter(Boolean);
    this.uppy.emit("upload-start",files);
    await Promise.all(files.map(file=>this.run(file)));
  };
  async run(file){
    const {id,data}=file,uppy=this.uppy;
    const job={resume:null};
    this.jobs.set(id,job);
    this.update();
    const alive=()=>!this.stopped&&this.jobs.get(id)===job&&uppy.getFile(id)?.data===data;
    const report=(label,bytes)=>{
      if(!alive())return;
      this.opts.report(file,label,bytes);
      if(bytes!=null)uppy.emit("upload-progress",uppy.getFile(id),{
        bytesTotal:data.size,bytesUploaded:Math.min(bytes,Math.floor(data.size*.99)),
        uploadStarted:uppy.getFile(id).progress.uploadStarted
      });
    };
    const step=async (work,serial=false)=>{
      for(;;){
        if(!alive())throw Error((isEnglish()?"Upload stopped":"上传已停止"));
        if(uppy.getFile(id).isPaused){
          report((isEnglish()?"Paused":"已暂停"));
          await new Promise(resolve=>{job.resume=resolve;this.update()});
          job.resume=null;this.update();continue;
        }
        // Recheck after waiting for a slot, before reading bytes or writing a commit.
        const schedule=()=>this.transfers.add(async()=>{
          if(!alive()||uppy.getFile(id).isPaused)return null;
          return {value:await work()};
        });
        const result=await (serial?this.commits.add(schedule):schedule());
        if(result)return result.value;
      }
    };
    try{
      const result=await this.opts.send(file,step,report);
      if(alive()){
        report((isEnglish()?"Uploaded · Pending commit":"已上传 · 待提交"),data.size);
        uppy.emit("upload-success",uppy.getFile(id),{status:200,body:result});
      }
    }catch(error){
      if(alive()){
        report(error.message);
        uppy.emit("upload-error",uppy.getFile(id),error);
      }
    }finally{
      if(this.jobs.get(id)===job)this.jobs.delete(id);
      this.update();
    }
  }
}

export function mount({target,blob=false,initial,single,lock,send,report,prepare,selection,done}){
  const uppy=new Uppy({
    ...(isEnglish()?{}:{locale:zh}),allowMultipleUploadBatches:false,
    restrictions:{maxFileSize:5*1024**3,maxNumberOfFiles:single?1:null},
    onBeforeUpload(files){return prepare(Object.values(files))?files:false}
  });
  uppy.use(PollyUpload,{lock,send,report});
  uppy.use(Dashboard,{target,inline:true,width:"100%",height:340,proudlyDisplayPoweredByUppy:false,
    disableThumbnailGenerator:true,showLinkToFileUploadResult:false,
    hideProgressDetails:true,singleFileFullScreen:false,doneButtonHandler:done,
    locale:isEnglish()?{strings:{done:"Done"}}:{strings:{uploadXFiles:blob?"上传文件":"上传 %{smart_count} 个文件",done:"完成"}}});
  uppy.on("files-added",()=>selection(uppy.getFiles()));
  uppy.on("file-removed",file=>selection(uppy.getFiles(),file));
  if(initial)uppy.addFile({data:initial,name:initial.name,type:initial.type});
  const localize=()=>uppy.setOptions({locale:isEnglish()?{strings:{done:"Done"}}:
    {...zh,strings:{...zh.strings,uploadXFiles:blob?"上传文件":"上传 %{smart_count} 个文件",done:"完成"}}});
  window.addEventListener("studio-language-change",localize);
  return ()=>{window.removeEventListener("studio-language-change",localize);uppy.destroy()};
}

const isEnglish=()=>globalThis.document?.documentElement?.lang==="en";
