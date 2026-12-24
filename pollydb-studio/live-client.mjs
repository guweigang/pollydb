// Serialized into both the Studio and PollyHub pages.
export function subscribe(database,refresh){
  if(!database)return ()=>{};
  let stopped=false,paused=false,checking=null,timer,revision,latest,busy=false;
  const url="/studio/_events?mode=revision&db="+encodeURIComponent(database);
  function schedule(delay){clearTimeout(timer);timer=setTimeout(check,delay)}
  function active(){return !stopped&&!paused&&document.visibilityState!=="hidden"}
  async function check(){
    if(!active()||checking)return;
    const controller=new AbortController();
    checking=controller;
    const timeout=setTimeout(()=>controller.abort(),6000);
    let delay=5000+Math.random()*1000;
    try{
      const response=await fetch(url,{cache:"no-store",signal:controller.signal});
      if(!response.ok){delay=15000;return}
      const result=await response.json();
      if(!active()||controller.signal.aborted||typeof result.revision!=="string")return;
      latest=result.revision;
      revision??=latest;
      if(revision!==latest&&!busy)void update();
    }catch{delay=10000}
    finally{
      clearTimeout(timeout);
      if(checking===controller){
        checking=null;
        if(active())schedule(delay);
      }
    }
  }
  async function update(){
    if(!active()||busy)return;
    busy=true;
    try{
      while(active()&&revision!==latest){
        const observed=latest;
        try{await refresh()}catch{break}
        revision=observed;
      }
    }finally{busy=false}
  }
  function cancel(){clearTimeout(timer);checking?.abort();checking=null}
  function hide(){paused=true;cancel()}
  function show(){paused=false;if(active())schedule(100+Math.random()*300)}
  function visibility(){if(active())show();else cancel()}
  addEventListener("pagehide",hide);
  addEventListener("pageshow",show);
  document.addEventListener("visibilitychange",visibility);
  show();
  return ()=>{
    stopped=true;
    cancel();
    removeEventListener("pagehide",hide);
    removeEventListener("pageshow",show);
    document.removeEventListener("visibilitychange",visibility);
  };
}
