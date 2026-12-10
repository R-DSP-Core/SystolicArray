// Exercise the actual UI renderer and busy-cycle navigation without browser dependencies.
const fs=require('fs'),vm=require('vm'),assert=require('node:assert/strict');
class Element {
 constructor(tag='div'){this.tagName=tag.toUpperCase();this.children=[];this.style={};this.dataset={};this.className='';this.textContent='';this.checked=false;this.clientWidth=800;this.scrollTop=0;this.offsetTop=0;this.offsetHeight=22;this.clientHeight=300;}
 append(...nodes){this.children.push(...nodes);}
 replaceChildren(...nodes){this.children=nodes;}
 setAttribute(name,value){this[name]=value;}
 closest(tag){return this.tagName===tag.toUpperCase()?this:null;}
 blur(){this.blurred=true;}
 addEventListener(name,fn){(this.events??={})[name]=fn;}
 querySelector(tag){return this.children.find(x=>x.tagName===tag.toUpperCase());}
 get classList(){return {contains:name=>this.className.split(' ').includes(name)};}
 getContext(){return {clearRect(){},fillRect(){}};}
 getBoundingClientRect(){return {left:0,top:0,width:800,height:84};}
}
const elements=new Map(),get=id=>{if(!elements.has(id))elements.set(id,new Element());return elements.get(id);};
const listeners={},captureFlags={};
const document={getElementById:get,createElement:tag=>new Element(tag),createTextNode:text=>({textContent:text}),addEventListener(type,fn,capture){listeners[type]=fn;captureFlags[type]=capture;}};
const intervals=new Map();let intervalId=0;
const context=vm.createContext({document,window:{addEventListener(type,fn){listeners['window:'+type]=fn;}},devicePixelRatio:1,console,setTimeout(){},clearTimeout(){},setInterval(fn,delay){const id=++intervalId;intervals.set(id,{fn,delay});return id;},clearInterval(id){intervals.delete(id);},fetch:()=>new Promise(()=>{})});
const run=code=>vm.runInContext(code,context);
get('follow').checked=true; // Simulate a browser restoring old form state.
run(fs.readFileSync(__dirname+'/app.js','utf8'));
assert.equal(get('follow').checked,false);assert.equal(run('playing'),false);
run('meta={dim:8,depth:256,bins:16,rows_per_bin:16,word_bytes:[1,4,4]};cycleCount=100;makeGrids();');
const cells=get('pe').children.filter(x=>x.className==='cell');
assert.equal(cells.length,64);assert.equal(get('pe').children.length,81);
assert.equal(get('pe').children[1].textContent,0);assert.equal(get('pe').children[8].textContent,7);
assert.equal(get('pe').children[9].textContent,0);assert.equal(get('pe').children[72].textContent,7);
assert.ok(cells.every(x=>x.textContent===''&&x.children.length===0));
const frame={cycle:7,pe:Array(64).fill(0),dma:true,controller:true,acc:false,array:true,ws:true,state:5,pc:0x2cec,wb_valid:true,retired:false,
 code:{available:true,current:{pc:0x2cec,file:'lenet5.c',line:12,function:'npu_compute'},assembly:[{pc:0x2cec,asm:'npu_compute x12, x23, x24'},{pc:0x2cf0,asm:'ret'}],source:[{number:12,text:'npu_compute(a, b);'},{number:13,text:'return 0;'}],message:''}};
frame.pe[0]=1;context.frame=frame;run('renderCycle(frame)');
assert.equal(get('util').textContent,'1.56%');assert.equal(get('dma').textContent,'忙');
assert.equal(cells[0].className,'cell busy');assert.equal(cells[1].className,'cell');assert.equal(cells[0].textContent,'');
assert.equal(get('source').children[0].className,'line current');assert.equal(get('assembly').children[0].className,'line current');
assert.match(get('cpuState').textContent,/未退休/);
const sourceNode=get('source').children[0],asmNode=get('assembly').children[0];
frame.pe[0]=0;frame.pe[63]=1;frame.retired=true;run('renderCycle(frame)');
assert.equal(cells[0].className,'cell');assert.equal(cells[63].className,'cell busy');
assert.equal(get('cpuState').textContent,'本拍退休');assert.equal(get('source').children[0],sourceNode);
// WB bubbles must preserve context and scroll position, but remove stale highlights.
get('source').scrollTop=40;frame.wb_valid=false;run('renderCycle(frame)');
assert.equal(get('pc').textContent,'—');assert.equal(get('source').children[0],sourceNode);
assert.equal(get('source').children[0].className,'line');assert.equal(get('source').scrollTop,40);
assert.match(get('source').className,/stale/);assert.match(get('codeInfo').textContent,/保留/);
frame.wb_valid=true;frame.pc=0x2cf0;frame.code.current.pc=0x2cf0;frame.code.current.line=13;run('renderCycle(frame)');
assert.equal(get('source').children[0],sourceNode);assert.equal(get('assembly').children[0],asmNode);
assert.equal(get('source').children[1].className,'line current');assert.equal(get('assembly').children[1].className,'line current');
// Three exact busy intervals with long idle gaps. Both compressed progress and
// the compressed lane selects busy cycles; the full lane also selects idle.
get('busyOnly').checked=true;
run('setActivity({indexed_cycles:100,busy_cycles:6,macs:96,utilization:0.25,ranges:[[10,12],[50,51],[90,90]]});');
assert.equal(get('totalUtil').textContent,'25.00%');assert.equal(get('seek').max,6);
for(let i=1;i<=6;i++){context.i=i;assert.equal(run('busyCycleAt(i)'),[10,11,12,50,51,90][i-1]);assert.equal(run('busyPosition(busyCycleAt(i))'),i);}
assert.equal(run('nearestBusy(30)'),12);assert.equal(run('nearestBusy(40)'),50);
for(let i=0;i<=100;i++){context.fraction=i/100;const a=run('timelineTarget(fraction,false)'),b=run('timelineTarget(fraction,true)');assert.equal(a,1+Math.round(i/100*99));assert.ok([10,11,12,50,51,90].includes(b));}
// Busy navigation skips the gap instead of selecting an idle cycle.
run('let capturedCycle=null;selectCycle=async cycle=>{capturedCycle=cycle;};selectedCycle=12;moveCycle(1);');assert.equal(run('capturedCycle'),50);
run('selectedCycle=50;moveCycle(-1)');assert.equal(run('capturedCycle'),12);
run('selectedCycle=30;moveCycle(1)');assert.equal(run('capturedCycle'),50);
run('selectedCycle=30;moveCycle(-1)');assert.equal(run('capturedCycle'),12);
get('busyOnly').checked=false;run('selectedCycle=12;moveCycle(1)');assert.equal(run('capturedCycle'),13);
// Clicking a blank point on the full track must select that idle cycle and
// disable busy filtering, so subsequent playback cannot jump over it.
get('busyOnly').checked=true;
get('timeline').onclick({currentTarget:get('timeline'),clientX:29/99*800,clientY:20});
assert.equal(run('capturedCycle'),30);assert.equal(get('busyOnly').checked,false);
run('selectedCycle=30;moveCycle(1)');assert.equal(run('capturedCycle'),31);
get('timeline').onclick({currentTarget:get('timeline'),clientX:0,clientY:65});
assert.equal(run('capturedCycle'),10);assert.equal(get('busyOnly').checked,true);
const html=fs.readFileSync(__dirname+'/index.html','utf8');assert.ok(html.includes('阵列实时利用率'));assert.match(html,/height:300px;min-height:300px/);
// Compact SPM maps include separate read/write indicators aligned to each bank.
run(`frames=[{cycle:10,span:10,spm:Array.from({length:3},()=>({used:Array(128).fill(0),read:[0,3,0,2,0,0,0,0],write:[0,0,4,5,0,0,0,0]}))}];renderSPM(10);`);
assert.equal(run('spmReads[0].length'),8);assert.equal(run('spmWrites[0].length'),8);
assert.equal(run('spmReads[0][1].className'),'io read active');
assert.equal(run('spmWrites[0][1].className'),'io write');
assert.equal(run('spmReads[0][2].className'),'io read');
assert.equal(run('spmWrites[0][2].className'),'io write active');
assert.equal(run('spmReads[0][3].className'),'io read active');
assert.equal(run('spmWrites[0][3].className'),'io write active');
assert.match(run('spmWrites[0][2].title'),/写 4 次/);
assert.ok(get('map0').children.includes(run('spmReads[0][1]')));
run('renderSPM(1)');assert.equal(run('spmReads[0][1].className'),'io read');
assert.ok(!fs.readFileSync(__dirname+'/app.js','utf8').includes("$('rw'+s)"));
// Display the whole file, keep its DOM across line changes, and do not pull
// the viewport away while the user reads manually.
frame.code.source=Array.from({length:100},(_,i)=>({number:i+1,text:'source line '+(i+1)}));
frame.code.current.line=75;context.frame=frame;get('sourceFollow').checked=true;run('renderCode(frame)');
assert.equal(get('source').children.length,100);
assert.equal(get('source').children[0].dataset.position,1);assert.equal(get('source').children[99].dataset.position,100);
assert.equal(get('source').children[74].className,'line current');
const wholeFileNode=get('source').children[0];
get('source').scrollTop=180;get('source').events.wheel();assert.equal(get('sourceFollow').checked,false);
get('source').children[89].offsetTop=900;frame.code.current.line=90;run('renderCode(frame)');
assert.equal(get('source').children[0],wholeFileNode);assert.equal(get('source').scrollTop,180);
assert.equal(get('source').children[89].className,'line current');
get('sourceFollow').checked=true;get('sourceFollow').onchange();assert.equal(get('source').scrollTop,750);
// A selected SPM snapshot must not replay partial history batches on refresh.
frame.cycle=50;frame.spm_snapshot={cycle:40,span:10,spm:Array.from({length:3},()=>({used:Array(128).fill(1),read:[7,0,0,0,0,0,0,0],write:Array(8).fill(0)}))};
context.frame=frame;run('renderCycle(frame)');
assert.match(get('spmCycle').textContent,/cycle 40/);
const stableCoverage=get('used0').textContent;
run('frames=[{cycle:49,span:10,spm:Array.from({length:3},()=>({used:Array(128).fill(9),read:Array(8).fill(9),write:Array(8).fill(9)}))}];renderSPM(50);');
assert.match(get('spmCycle').textContent,/cycle 40/);assert.equal(get('used0').textContent,stableCoverage);
assert.match(run('spmReads[0][0].title'),/读 7 次/);
delete frame.spm_snapshot;run('selectedSpmCycle=null;');
// Mouse clicks release focus; keyboard clicks preserve their focus indicator.
const mouseButton=get('next');mouseButton.tagName='BUTTON';mouseButton.blurred=false;
listeners.click({detail:1,target:mouseButton});assert.equal(mouseButton.blurred,true);
mouseButton.blurred=false;listeners.click({detail:0,target:mouseButton});assert.equal(mouseButton.blurred,false);
run('playing=true;');get('follow').checked=true;listeners['window:pageshow']();
assert.equal(run('playing'),false);assert.equal(get('follow').checked,false);
// Space toggles playback once per press, including focused buttons, never while editing.
run('playing=false;selectedCycle=10;');
let prevented=0;
const space=(extra={})=>{const event={key:' ',code:'Space',target:{tagName:'BODY'},defaultPrevented:false,preventDefault(){prevented++;this.defaultPrevented=true;},...extra};listeners.keydown(event);return event;};
space();assert.equal(run('playing'),true);assert.equal(get('play').textContent,'暂停播放');
space({repeat:true});assert.equal(run('playing'),true);
space();assert.equal(run('playing'),false);assert.equal(get('play').textContent,'播放');assert.equal(prevented,3);
for(const tagName of ['INPUT','TEXTAREA'])space({target:{tagName}});
space({target:{tagName:'SPAN',isContentEditable:true}});space({ctrlKey:true});
assert.equal(run('playing'),false);assert.equal(prevented,3);
get('play').onclick();assert.equal(run('playing'),true);space();assert.equal(run('playing'),false);
// Focusing navigation buttons must not give their native Space activation
// priority over playback. Check both keydown and keyup cancellation.
for(const id of ['prev','next','active','jump','play']){
 run('playing=false;capturedCycle=null;');const button=get(id);button.tagName='BUTTON';
 const down=space({target:button});assert.equal(down.defaultPrevented,true);assert.equal(run('playing'),true);
 const up={key:' ',code:'Space',target:button,defaultPrevented:false,preventDefault(){this.defaultPrevented=true;}};
 listeners.keyup(up);assert.equal(up.defaultPrevented,true);
 assert.equal(run('capturedCycle'),null);assert.equal(run('playing'),true);
 space({target:button});assert.equal(run('playing'),false);listeners.keyup(up);
}
// Space must not toggle a checkbox/range/select or activate its native focus action.
for(const target of [{tagName:'INPUT',type:'checkbox'},{tagName:'INPUT',type:'range'},{tagName:'SELECT'},{tagName:'A'}]){
 run('playing=false;');const down=space({target});assert.equal(down.defaultPrevented,true);assert.equal(run('playing'),true);
 const up={key:' ',code:'Space',target,preventDefault(){this.defaultPrevented=true;}};listeners.keyup(up);assert.equal(up.defaultPrevented,true);
 space({target});assert.equal(run('playing'),false);listeners.keyup(up);
}
assert.equal(captureFlags.keydown,true);assert.equal(captureFlags.keyup,true);
// Arrows work while paused, including focused navigation buttons, but never
// pause or advance the simulation during playback.
const arrow=(key,target={tagName:'BODY'})=>{const e={key,target,preventDefault(){this.defaultPrevented=true;}};listeners.keydown(e);return e;};
get('busyOnly').checked=false;
run('playing=true;selectedCycle=30;capturedCycle=null;');arrow('ArrowRight');arrow('ArrowLeft',{tagName:'BUTTON'});
assert.equal(run('playing'),true);assert.equal(run('capturedCycle'),null);
run('playing=false;');arrow('ArrowRight',{tagName:'BUTTON'});assert.equal(run('capturedCycle'),31);
arrow('ArrowLeft');assert.equal(run('capturedCycle'),29);
// Missing DWARF line information must not remove the assembly highlight.
frame.wb_valid=true;frame.code.current.line=0;run('renderCode(frame)');
assert.equal(get('assembly').children.filter(e=>e.className==='line current').length,1);
assert.equal(get('source').children.filter(e=>e.className==='line current').length,0);
assert.match(get('sourceMappingState').textContent,/没有有效源码行号/);
frame.wb_valid=false;run('renderCode(frame)');
assert.equal(get('assembly').children.filter(e=>e.className==='line current').length,0);
assert.match(get('asmMappingState').textContent,/WB 空泡/);
frame.wb_valid=true;frame.code.current.line=90;run('renderCode(frame)');
// A positioned scroll container must center relative line offsets even when
// the panel is far down the page.
get('source').offsetTop=500;get('source').scrollTop=0;run('markCode("source",90)');assert.equal(get('source').scrollTop,750);
assert.ok(html.includes('grid-template-columns:repeat(2,minmax(0,1fr))'));
assert.ok(html.includes('.code-column{min-width:0;max-width:100%;overflow:hidden}'));
assert.ok(html.includes('.code{position:relative;width:100%;max-width:100%;min-width:0;'));
assert.ok(html.includes('class="source-follow"'));
assert.ok(html.includes('.array-panel{align-self:stretch}'));
assert.ok(html.includes('.spm-panel{align-self:stretch;display:flex;flex-direction:column;'));
assert.ok(html.includes('.slot{height:auto;min-height:14px;'));
assert.ok(html.includes('grid-template-columns:repeat(3,minmax(0,1fr))'));
assert.match(get('map0').style.gridTemplateColumns,/repeat\(16,minmax\(0,1fr\)\)/);
assert.match(get('map0').style.gridTemplateRows,/repeat\(8,minmax\(14px,1fr\)\)/);
// Speed controls wall-clock update rate, independently of the cycle step.
assert.equal(intervals.size,1);assert.equal([...intervals.values()][0].delay,1000);
get('speed').value='0.5';get('speed').onchange();
assert.equal(intervals.size,1);assert.equal([...intervals.values()][0].delay,2000);
get('speed').value='20';get('speed').onchange();
assert.equal(intervals.size,1);assert.equal([...intervals.values()][0].delay,50);
(async()=>{
 get('busyOnly').checked=false;get('step').value='1';
 run('playing=true;selectedCycle=30;');await run('playbackTick()');assert.equal(run('capturedCycle'),31);
 run('playing=false;capturedCycle=null;');await run('playbackTick()');assert.equal(run('capturedCycle'),null);
 // Slow HTTP responses must never create overlapping playback requests.
 run('let pendingResolve=null,playbackCalls=0;selectCycle=cycle=>{playbackCalls++;return new Promise(resolve=>{pendingResolve=resolve;});};playing=true;');
 const first=run('playbackTick()');await run('playbackTick()');assert.equal(run('playbackCalls'),1);
 run('pendingResolve();');await first;assert.equal(run('playbackBusy'),false);
 console.log('UI navigation/shortcuts, fluid SPM dimensions, selectable playback rates, pause and request serialization: PASS');
})().catch(error=>{console.error(error);process.exitCode=1;});
