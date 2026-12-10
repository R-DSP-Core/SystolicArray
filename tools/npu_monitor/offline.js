// Same UI and API shapes as the live observer; all data stays inside this file.
async function installOfflineCapture() {
 async function unpack(id,json=false) {
  const encoded=document.getElementById(id).textContent.trim();
  const bytes=Uint8Array.from(atob(encoded),c=>c.charCodeAt(0));
  const stream=new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'));
  const response=new Response(stream);
  return json?response.json():response.arrayBuffer();
 }
 const [payload,binary]=await Promise.all([unpack('capture-json',true),unpack('capture-cycles')]);
 const view=new DataView(binary),count=Math.floor(binary.byteLength/16);
 const samples=payload.samples,instructions=payload.code.instructions,files=payload.code.files;
 const positions=new Map(instructions.map((x,i)=>[x.pc,i])),sources=new Map();
 function lookup(pc) {
  const index=positions.get(pc);
  if(index===undefined)return {available:false,pc,message:'此地址没有匹配的 ELF 指令。'};
  const current=instructions[index],block=Math.floor(index/32)*32;
  if(!sources.has(current.file))sources.set(current.file,(files[current.file]||[]).map((text,i)=>({number:i+1,text})));
  const source=sources.get(current.file);
  return {available:true,pc,current,assembly:instructions.slice(block,block+32),source,message:source.length?'':'此指令没有可用源码行。'};
 }
 function snapshot(cycle) {
  let lo=0,hi=samples.length;
  while(lo<hi){const mid=(lo+hi)>>1;if(samples[mid].cycle<=cycle)lo=mid+1;else hi=mid;}
  return lo?samples[lo-1]:null;
 }
 window.fetch=async function(input) {
  const url=new URL(String(input),'http://offline/');
  if(url.pathname==='/api') {
   const after=Number(url.searchParams.get('after')||0);
   return Response.json({meta:payload.meta,samples:samples.slice(after,after+512),capacity:Math.max(20000,samples.length),
    latest:samples.length,first:samples.length?1:0,ended:payload.ended,error:payload.error,cycle_count:count,
    activity:payload.activity,exit_code:payload.exit_code,replay:true,offline:true,output:payload.output,log:null});
  }
  if(url.pathname==='/api/cycle') {
   let cycle=Number(url.searchParams.get('cycle')||1);
   if(url.searchParams.get('next_active')==='1') {
    const range=payload.activity.ranges.find(r=>r[1]>cycle);
    cycle=range?Math.max(cycle+1,range[0]):0;
   }
   if(!Number.isInteger(cycle)||cycle<1||cycle>count)return new Response('Cycle outside capture',{status:400});
   const offset=(cycle-1)*16,lo=view.getUint32(offset,true),hi=view.getUint32(offset+4,true);
   const pc=view.getUint32(offset+8,true),flags=view.getUint32(offset+12,true);
   return Response.json({cycle,pe:Array.from({length:64},(_,p)=>((p<32?lo:hi)>>>(p%32))&1),pc,
    dma:!!(flags&1),controller:!!(flags&2),acc:!!(flags&4),array:!!(flags&8),ws:!!(flags&16),
    retired:!!(flags&32),wb_valid:!!(flags&64),state:(flags>>8)&7,spm_snapshot:snapshot(cycle),code:flags&64?lookup(pc):null});
  }
  return new Response('Offline capture has no such resource',{status:404});
 };
}
