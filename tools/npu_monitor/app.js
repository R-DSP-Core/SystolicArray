'use strict';
let meta=null, frames=[], after=0, cycleCount=0, selectedCycle=1, playing=false;
let capacity=20000, requestId=0, displayTimer=null, lastRenderedCycle=0, ended=false;
let playbackTimer=null,playbackBusy=false,lastSourceLine=null,spacePlaybackKey=false;
let selectedSpmCycle=null,selectedSpmSnapshot=null;
// Wait for the first busy range even when the live index arrives after cycle 1.
// Any user navigation cancels this automatic initial positioning.
let initialSelectionPending=true;
let spmReads=[[],[],[]],spmWrites=[[],[],[]];
let peCells=[], activity=null, busyRanges=[], busyPrefix=[0], codeCache={asm:'',source:'',cycle:null};
const $=id=>document.getElementById(id), sum=a=>a.reduce((x,y)=>x+y,0);
const percent=x=>(100*x).toFixed(2)+'%';
const hex=x=>'0x'+x.toString(16).padStart(8,'0');
// Refresh never starts playback or following, including restored form state.
$('follow').checked=false;
window.addEventListener('pageshow',()=>{playing=false;$('follow').checked=false;$('play').textContent='播放';});
function coverageColor(v){v=Math.max(0,Math.min(1,v));return `rgb(${[65,151,127].map((x,i)=>Math.round([26,40,56][i]*(1-v)+x*v)).join(',')})`;}
function makeGrids(){
 $('pe').style.gridTemplateColumns=`20px repeat(${meta.dim},22px)`;
 $('pe').replaceChildren();peCells=[];
 const axis=value=>{const el=document.createElement('span');el.className='axis';el.textContent=value;$('pe').append(el);};
 axis('');for(let c=0;c<meta.dim;c++)axis(c);
 for(let r=0;r<meta.dim;r++){axis(r);for(let c=0;c<meta.dim;c++){const el=document.createElement('div');el.className='cell';el.setAttribute('role','img');$('pe').append(el);peCells.push(el);}}
 $('spms').replaceChildren();
 spmReads=[[],[],[]];spmWrites=[[],[],[]];
 ['A','B','C'].forEach((name,s)=>{
 const wrap=document.createElement('div');wrap.className='spm-card';wrap.innerHTML=`<div class="spmhead"><strong>${name}-SPM</strong><span id="used${s}"></span></div><div id="map${s}" class="spmmap"></div>`;
 $('spms').append(wrap);const map=$('map'+s);map.style.gridTemplateColumns=`20px repeat(${meta.bins},minmax(0,1fr)) 18px 18px`;map.style.gridTemplateRows=`18px repeat(${meta.dim},minmax(14px,1fr))`;
 const label=(text,extra='')=>{const el=document.createElement('span');el.className='spm-axis '+extra;el.textContent=text;map.append(el);};
 label('B');for(let p=0;p<meta.bins;p++)label(p);label('R','read-label');label('W','write-label');
 for(let bank=0;bank<meta.dim;bank++){
 label(bank);
 for(let p=0;p<meta.bins;p++){const cell=document.createElement('div');cell.className='slot';map.append(cell);}
 for(const [kind,store] of [['read',spmReads],['write',spmWrites]]){const cell=document.createElement('div');cell.className='io '+kind;map.append(cell);store[s].push(cell);}
 }
 });
}
function renderSPM(cycle){
 let lo=0,hi=frames.length;while(lo<hi){const mid=(lo+hi)>>1;if(frames[mid].cycle<=cycle)lo=mid+1;else hi=mid;}
 const f=selectedSpmCycle===cycle?selectedSpmSnapshot:frames[lo-1];
 $('spmCycle').textContent=f?`统计截止 cycle ${f.cycle}，最近窗口 ${f.span} 周期。`:'所选周期之前尚无保留的完整统计窗口。';
 for(let s=0;s<3;s++){
 const depth=meta.depths?.[s]??meta.depth,rowsPerBin=Math.ceil(depth/meta.bins);
 const spm=f?.spm[s],size=meta.dim*depth*meta.word_bytes[s];
 $('used'+s).textContent=spm?`${sum(spm.used)*meta.word_bytes[s]} / ${size} B`:'—';
 const cells=[...$('map'+s).children].filter(x=>x.classList.contains('slot'));
 cells.forEach((el,i)=>{const bin=i%meta.bins,first=bin*rowsPerBin,last=Math.min(depth,first+rowsPerBin);el.style.background=coverageColor(spm?spm.used[i]/(last-first):0);el.title=`bank ${Math.floor(i/meta.bins)}, row ${first}–${last-1}：${spm?spm.used[i]:'—'} 个位置已写入`;});
 for(let bank=0;bank<meta.dim;bank++)for(const [kind,store,word] of [['read',spmReads,'读'],['write',spmWrites,'写']]){
 const value=spm?.[kind][bank]||0,el=store[s][bank];el.className='io '+kind+(value?' active':'');
 el.title=spm?`bank ${bank}：窗口 ${f.cycle-f.span+1}–${f.cycle}，${word} ${value} 次`:`bank ${bank}：暂无${word}统计`;el.setAttribute('aria-label',el.title);
 }
 }
}
function updateCodeLines(container,rows,signature,key,number,text){
 if(codeCache[key]===signature)return;
 const pane=$(container),scroll=pane.scrollTop;pane.replaceChildren();
 for(const row of rows){const el=document.createElement('div');el.className='line';el.dataset.position=number(row);const n=document.createElement('span');n.className='number';n.textContent=(container==='assembly'?hex(number(row)):String(number(row)))+' ';el.append(n,document.createTextNode(text(row)));pane.append(el);}
 pane.scrollTop=scroll;codeCache[key]=signature;
}
function markCode(container,current){
 const pane=$(container);let highlighted=null;
 for(const el of pane.children){const match=current!==null&&Number(el.dataset.position)===current;el.className='line'+(match?' current':'');if(match)highlighted=el;}
 if(highlighted&&(container!=='source'||$('sourceFollow').checked)){const top=highlighted.offsetTop;if(top<pane.scrollTop||top+highlighted.offsetHeight>pane.scrollTop+pane.clientHeight)pane.scrollTop=Math.max(0,top-pane.clientHeight/2);}
}
function renderCode(f){
 $('cpuState').textContent=!f.wb_valid?'WB 无有效指令':f.retired?'本拍退休':'WB 有效，本拍未退休';
 $('pc').textContent=f.wb_valid?hex(f.pc):'—';const code=f.code,available=f.wb_valid&&code?.available;
 $('assembly').className='code'+(available?'':' stale');$('source').className='code'+(available?'':' stale');
 if(!available){lastSourceLine=null;markCode('assembly',null);markCode('source',null);$('asmMappingState').textContent=!f.wb_valid?'WB 空泡：本周期没有可高亮指令':'当前 PC 不在固件反汇编中';$('sourceMappingState').textContent=!f.wb_valid?'WB 空泡：本周期没有对应源码行':'当前 PC 没有源码映射';$('codeInfo').textContent=(!f.wb_valid?'本周期 WB 无有效指令。':code?.message||'当前 PC 没有源码映射。')+(codeCache.cycle!==null?` 保留 cycle ${codeCache.cycle} 的上下文，已取消高亮。`:' 尚无代码上下文。');return;}
 const sourceLine=code.source.some(row=>row.number===code.current.line)?code.current.line:null;
 $('asmMappingState').textContent='当前 WB 指令已高亮';
 $('sourceMappingState').textContent=sourceLine!==null?`源码第 ${sourceLine} 行已高亮${$('sourceFollow').checked?'':'（滚动跟随已关闭）'}`:'调试信息没有有效源码行号，无法高亮 C 行';
 $('asmFunction').textContent=`${code.current.function} · ${hex(f.pc)}`;
 $('sourceFile').textContent=code.current.file?`${code.current.file}${sourceLine===null?'（无有效行号）':':'+sourceLine}（共 ${code.source.length} 行）`:'无源码位置';
 $('sourceFile').title=$('sourceFile').textContent;
 $('codeInfo').textContent=sourceLine===null?(code.message||'反汇编可定位，但该指令没有有效的 DWARF 源码行号；仅高亮汇编，不推测 C 行。'):'高亮为本周期 WB 指令及其调试行号。代码框固定高度，空泡只取消高亮；优化可能使源码行号跳跃。';
 updateCodeLines('assembly',code.assembly,code.assembly.map(x=>x.pc).join(','),'asm',x=>x.pc,x=>x.asm);
 updateCodeLines('source',code.source,code.current.file+':'+code.source.length,'source',x=>x.number,x=>x.text);
 lastSourceLine=sourceLine;markCode('assembly',f.pc);markCode('source',lastSourceLine);codeCache.cycle=f.cycle;
}
// Manual reading suspends automatic scrolling, but keeps the active-line highlight.
for(const event of ['wheel','touchstart','pointerdown'])$('source').addEventListener(event,()=>{$('sourceFollow').checked=false;if(lastSourceLine!==null)$('sourceMappingState').textContent=`源码第 ${lastSourceLine} 行已高亮（滚动跟随已关闭）`;},{passive:true});
$('sourceFollow').onchange=()=>{if($('sourceFollow').checked)markCode('source',lastSourceLine);if(lastSourceLine!==null)$('sourceMappingState').textContent=`源码第 ${lastSourceLine} 行已高亮${$('sourceFollow').checked?'':'（滚动跟随已关闭）'}`;};
function setActivity(value){
 activity=value;busyRanges=value?.ranges||[];busyPrefix=[0];
 for(const [first,last] of busyRanges)busyPrefix.push(busyPrefix.at(-1)+last-first+1);
 $('totalUtil').textContent=value?.busy_cycles?percent(value.utilization):'—';
 $('busyStats').textContent=value?`累计 ${value.busy_cycles.toLocaleString()} 个忙周期`:'等待忙周期统计';
 $('activityInfo').textContent=value?`已索引 ${value.indexed_cycles.toLocaleString()} / ${cycleCount.toLocaleString()} 周期，${busyRanges.length} 个连续忙区间。`:'正在建立忙周期索引…';
 $('followLabel').textContent=$('busyOnly').checked?'跟随最新忙周期':'跟随最新';
 syncSeek();
}
function busyCycleAt(position){
 const total=busyPrefix.at(-1);if(!total)return null;position=Math.max(1,Math.min(total,Math.round(position)));
 let lo=0,hi=busyRanges.length;while(lo<hi){const m=(lo+hi)>>1;if(busyPrefix[m+1]<position)lo=m+1;else hi=m;}
 return busyRanges[lo][0]+position-busyPrefix[lo]-1;
}
function busyPosition(cycle){
 if(!busyRanges.length)return 0;
 let lo=0,hi=busyRanges.length;while(lo<hi){const m=(lo+hi)>>1;if(busyRanges[m][1]<cycle)lo=m+1;else hi=m;}
 if(lo===busyRanges.length)return busyPrefix.at(-1);
 if(cycle>=busyRanges[lo][0])return busyPrefix[lo]+cycle-busyRanges[lo][0]+1;
 if(lo===0||busyRanges[lo][0]-cycle<cycle-busyRanges[lo-1][1])return busyPrefix[lo]+1;
 return busyPrefix[lo];
}
function nearestBusy(cycle){return busyCycleAt(busyPosition(cycle));}
function syncSeek(){
 const busy=$('busyOnly').checked&&busyPrefix.at(-1)>0;
 $('seek').max=Math.max(1,busy?busyPrefix.at(-1):cycleCount);$('seek').value=busy?busyPosition(selectedCycle):selectedCycle;
 $('prev').textContent=busy?'上一忙周期':'上一周期';$('next').textContent=busy?'下一忙周期':'下一周期';
 $('seek').style.background=busy?'#168866':'#26364a';
}
function timelineTarget(fraction,busyLane){
 fraction=Math.max(0,Math.min(1,fraction));
 if(busyLane&&busyPrefix.at(-1))return busyCycleAt(1+Math.round(fraction*(busyPrefix.at(-1)-1)));
 return 1+Math.round(fraction*Math.max(0,cycleCount-1));
}
function timeline(){
 const canvas=$('timeline'),w=canvas.width=Math.max(600,Math.round(canvas.clientWidth*devicePixelRatio)),h=canvas.height=84*devicePixelRatio;
 const ctx=canvas.getContext('2d');ctx.clearRect(0,0,w,h);if(!cycleCount)return;
 const bar=h*.3,top=h*.06,bottom=h*.55;
 ctx.fillStyle='#233143';ctx.fillRect(0,top,w,bar);ctx.fillRect(0,bottom,w,bar);
 for(let i=0;i<busyRanges.length;i++){
 const [first,last]=busyRanges[i];ctx.fillStyle='#24c38b';ctx.fillRect((first-1)/cycleCount*w,top,Math.max(devicePixelRatio,(last-first+1)/cycleCount*w),bar);
 ctx.fillStyle=i%2?'#168866':'#24c38b';ctx.fillRect(busyPrefix[i]/busyPrefix.at(-1)*w,bottom,(last-first+1)/busyPrefix.at(-1)*w,bar);
 }
 ctx.fillStyle='#fff';ctx.fillRect((selectedCycle-1)/Math.max(1,cycleCount-1)*w,top,2*devicePixelRatio,bar);
 if(nearestBusy(selectedCycle)===selectedCycle)ctx.fillRect((busyPosition(selectedCycle)-1)/Math.max(1,busyPrefix.at(-1)-1)*w,bottom,2*devicePixelRatio,bar);
}
function renderCycle(f){
 selectedSpmCycle='spm_snapshot' in f?f.cycle:null;selectedSpmSnapshot=f.spm_snapshot||null;
 $('cycle').textContent=f.cycle.toLocaleString();$('dma').textContent=f.dma?'忙':'闲';$('util').textContent=percent(sum(f.pe)/f.pe.length);$('utilCount').textContent=`${sum(f.pe)} / ${f.pe.length} 个 PE`;
 peCells.forEach((el,p)=>{el.className='cell'+(f.pe[p]?' busy':'');el.title=`周期 ${f.cycle} · PE [${Math.floor(p/meta.dim)},${p%meta.dim}]：${f.pe[p]?'执行乘加':'未执行乘加'}`;});
 $('detail').textContent=`${f.ws?'WS':'OS'}；控制器 state=${f.state}，${f.controller?'忙':'闲'}；ACC ${f.acc?'忙':'闲'}；阵列${f.array?'推进':'未推进'}。均为本周期状态。`;
 syncSeek();$('cycleInput').max=cycleCount;$('cycleInput').value=f.cycle;
 $('range').textContent=`逐周期记录范围 1–${cycleCount.toLocaleString()}；当前为 cycle ${f.cycle}。当前${$('busyOnly').checked?'仅忙周期模式，空闲段被跳过':'完整周期模式'}。`;
 renderSPM(f.cycle);renderCode(f);timeline();lastRenderedCycle=f.cycle;
}
async function selectCycle(cycle,{manual=true,nextActive=false}={}){
 if(!meta||!cycleCount)return;
 clearTimeout(displayTimer);
 if(manual){initialSelectionPending=false;$('follow').checked=false;playing=false;$('play').textContent='播放';}
 const id=++requestId;
 cycle=Math.max(1,Math.min(cycleCount,Math.round(cycle)));
 try{const response=await fetch(`/api/cycle?cycle=${nextActive?cycle-1:cycle}${nextActive?'&next_active=1':''}`);if(!response.ok)throw Error(nextActive?'后续尚无乘加活动；可返回开头或等待更多记录。':'周期数据尚未就绪');const f=await response.json();if(id!==requestId)return;selectedCycle=f.cycle;renderCycle(f);}catch(error){if(id===requestId)$('range').textContent=error.message;}
}
function manualCycle(cycle){initialSelectionPending=false;$('follow').checked=false;playing=false;$('play').textContent='播放';selectedCycle=cycle;++requestId;clearTimeout(displayTimer);displayTimer=setTimeout(()=>selectCycle(cycle),30);}
function moveCycle(delta,manual=true){
 if($('busyOnly').checked&&busyPrefix.at(-1)){let position=busyPosition(selectedCycle);const nearest=busyCycleAt(position);if(delta>0&&nearest>selectedCycle)position--;if(delta<0&&nearest<selectedCycle)position++;return selectCycle(busyCycleAt(position+delta),{manual});}
 else return selectCycle(selectedCycle+delta,{manual});
}
$('seek').oninput=e=>manualCycle($('busyOnly').checked&&busyPrefix.at(-1)?busyCycleAt(Number(e.target.value)):Number(e.target.value));
$('prev').onclick=()=>moveCycle(-1);$('next').onclick=()=>moveCycle(1);
$('busyOnly').onchange=()=>{initialSelectionPending=false;setActivity(activity);timeline();selectCycle($('busyOnly').checked&&busyPrefix.at(-1)?nearestBusy(selectedCycle):selectedCycle);};
$('jump').onclick=()=>selectCycle(Number($('cycleInput').value));$('cycleInput').onkeydown=e=>{if(e.key==='Enter')$('jump').click();};
$('active').onclick=()=>{playing=false;$('play').textContent='播放';selectCycle(selectedCycle>=cycleCount?1:selectedCycle+1,{nextActive:true});};
$('follow').onchange=()=>{initialSelectionPending=false;if($('follow').checked){playing=false;$('play').textContent='播放';selectCycle($('busyOnly').checked&&busyPrefix.at(-1)?busyCycleAt(busyPrefix.at(-1)):cycleCount,{manual:false});}};
function togglePlayback(){if(!cycleCount)return;initialSelectionPending=false;playing=!playing;if(!playing)++requestId;$('follow').checked=false;if(playing&&selectedCycle>=($('busyOnly').checked&&busyPrefix.at(-1)?busyCycleAt(busyPrefix.at(-1)):cycleCount))selectedCycle=0;$('play').textContent=playing?'暂停播放':'播放';}
$('play').onclick=togglePlayback;
async function playbackTick(){
 if(!playing||!cycleCount||playbackBusy)return;
 const last=$('busyOnly').checked&&busyPrefix.at(-1)?busyCycleAt(busyPrefix.at(-1)):cycleCount;
 if(selectedCycle>=last){playing=false;$('play').textContent='播放';return;}
 playbackBusy=true;
 try{await moveCycle(Number($('step').value)||1,false);}finally{playbackBusy=false;}
}
function configurePlaybackSpeed(){
 if(playbackTimer!==null)clearInterval(playbackTimer);
 const rate=Number($('speed').value)||1;
 playbackTimer=setInterval(playbackTick,1000/rate);
}
$('speed').onchange=configurePlaybackSpeed;
configurePlaybackSpeed();
$('timeline').onclick=e=>{const c=e.currentTarget,rect=c.getBoundingClientRect(),busyLane=(e.clientY-rect.top)>rect.height/2;$('busyOnly').checked=busyLane;setActivity(activity);selectCycle(timelineTarget((e.clientX-rect.left)/rect.width,busyLane));};
$('timeline').onmousemove=e=>{const c=e.currentTarget,rect=c.getBoundingClientRect(),busyLane=(e.clientY-rect.top)>rect.height/2,cycle=timelineTarget((e.clientX-rect.left)/rect.width,busyLane);c.title=`点击定位${busyLane?'忙周期':'周期（含空闲）'} ${cycle.toLocaleString()}`;};
window.onresize=timeline;
document.addEventListener('keydown',e=>{
 const tag=e.target?.tagName,type=e.target?.type||'text';
 const editing=e.target?.isContentEditable||tag==='TEXTAREA'||(tag==='INPUT'&&!['checkbox','radio','range','button','submit','reset'].includes(type));
 if(e.defaultPrevented||e.isComposing||e.ctrlKey||e.altKey||e.metaKey||editing)return;
 if(e.code==='Space'||e.key===' '){e.preventDefault();e.stopPropagation?.();spacePlaybackKey=true;if(!e.repeat)togglePlayback();return;}
 if(tag==='SELECT')return;
 if(e.key==='ArrowLeft'||e.key==='ArrowRight'){e.preventDefault();e.stopPropagation?.();if(!playing)moveCycle(e.key==='ArrowLeft'?-1:1);}
},true);
document.addEventListener('keyup',e=>{if((e.code==='Space'||e.key===' ')&&spacePlaybackKey){e.preventDefault();e.stopPropagation?.();spacePlaybackKey=false;}},true);
// Mouse clicks should not leave a navigation button looking selected. Keep
// keyboard focus for Tab/Enter users (keyboard click events have detail=0).
document.addEventListener('click',e=>{if(e.detail>0)e.target?.closest?.('button')?.blur();});
async function poll(){let delay=250;try{
 const response=await fetch('/api?after='+after);if(!response.ok)throw Error('HTTP '+response.status);const data=await response.json();
 if(data.meta&&!meta){meta=data.meta;makeGrids();}
 if(data.capacity)capacity=data.capacity;cycleCount=data.cycle_count||0;ended=data.ended;setActivity(data.activity);
 if(data.samples.length){frames.push(...data.samples);after=frames.at(-1).seq;if(frames.length>capacity)frames.splice(0,frames.length-capacity);}
 const target=$('busyOnly').checked&&busyPrefix.at(-1)?busyCycleAt(busyPrefix.at(-1)):cycleCount;
 if(cycleCount&&initialSelectionPending&&(!$('busyOnly').checked||busyPrefix.at(-1))){
 initialSelectionPending=false;await selectCycle($('busyOnly').checked?busyCycleAt(1):selectedCycle,{manual:false});
 }else if(cycleCount&&lastRenderedCycle===0)await selectCycle(selectedCycle,{manual:false});
 else if(cycleCount&&$('follow').checked&&lastRenderedCycle!==target)selectCycle(target,{manual:false});else if(meta&&lastRenderedCycle)renderSPM(lastRenderedCycle);
 timeline();if(after<data.latest)delay=10;
 $('status').textContent=data.error?'轨迹错误':data.offline?`离线观察：${data.exit_code===0?'PASS':data.exit_code===null?'状态未知':'失败，code='+data.exit_code}`:data.replay?(ended?'历史轨迹':'读取轨迹…'):data.exit_code!==null?`仿真退出：${data.exit_code===0?'PASS':'失败，code='+data.exit_code}`:data.meta?'实时采集中':'等待首帧…';
 $('log').textContent=data.error||data.output||[data.replay?'回放模式':'实时模式',data.log?'仿真日志：'+data.log:'',meta&&!cycleCount?'没有逐周期数据：旧版轨迹只能提供窗口统计，请重新运行新观察器。':'',data.first>1?'较早概览窗口已移出缓存；逐周期数据仍可按周期编号跳转。':''].filter(Boolean).join('\n');
 }catch(error){$('status').textContent='连接中断：'+error.message;delay=1000;}setTimeout(poll,delay);}
poll();
