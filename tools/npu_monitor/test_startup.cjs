// Exercise the real asynchronous poll/selection path, including delayed indexes.
const fs=require('fs'),vm=require('vm'),assert=require('node:assert/strict');
class Element {
 constructor(){this.children=[];this.style={};this.dataset={};this.checked=false;this.textContent='';this.clientWidth=800;this.clientHeight=300;this.scrollTop=0;}
 append(...items){this.children.push(...items);}replaceChildren(){this.children=[];}
 setAttribute(){}addEventListener(){}
 get classList(){return {contains:name=>(this.className||'').split(' ').includes(name)};}
 getContext(){return {clearRect(){},fillRect(){}};}
}
const meta={dim:8,depth:256,bins:16,rows_per_bin:16,word_bytes:[1,4,4]};
const activity=ranges=>({indexed_cycles:100,busy_cycles:ranges.reduce((n,[a,b])=>n+b-a+1,0),utilization:0.25,ranges});
function setup({busy=true,ranges=[[10,12],[50,51]],cycles=100}={}){
 const elements=new Map(),get=id=>{if(!elements.has(id))elements.set(id,new Element());return elements.get(id);};
 get('busyOnly').checked=busy;get('step').value='1';get('speed').value='1';
 const requests=[],timeouts=new Map();let timer=0;
 const state={ranges,cycles};
 const context=vm.createContext({document:{getElementById:get,createElement:()=>new Element(),createTextNode:text=>({textContent:text}),addEventListener(){}},
 window:{addEventListener(){}},devicePixelRatio:1,console,URL,
 setTimeout(fn){const id=++timer;timeouts.set(id,fn);return id;},clearTimeout(id){timeouts.delete(id);},setInterval(){},clearInterval(){},
 fetch:async url=>{requests.push(url);const query=new URL(url,'http://test');
  if(query.pathname==='/api')return {ok:true,json:async()=>({meta,samples:[],latest:0,first:0,cycle_count:state.cycles,activity:activity(state.ranges),ended:true,replay:true})};
  const cycle=Number(query.searchParams.get('cycle'));
  return {ok:true,json:async()=>({cycle,pe:Array(64).fill(state.ranges.some(([a,b])=>cycle>=a&&cycle<=b)?1:0),pc:0,wb_valid:false,state:0,spm_snapshot:null})};
 }});
 const run=code=>vm.runInContext(code,context);
 run(fs.readFileSync(__dirname+'/app.js','utf8'));
 return {get,run,state,requests,timeouts};
}
const settle=()=>new Promise(resolve=>setImmediate(resolve));
(async()=>{
 let ui=setup();await settle();
 assert.equal(ui.get('cycleInput').value,10);assert.equal(ui.run('selectedCycle'),10);
 assert.equal(ui.get('seek').value,1);assert.equal(ui.get('seek').max,5);
 assert.equal(ui.get('busyOnly').checked,true);assert.equal(ui.run('playing'),false);
 await ui.run('poll()');assert.equal(ui.run('selectedCycle'),10);
 // Live index can arrive after the first frame, without requiring checkbox toggles.
 ui=setup({ranges:[]});await settle();assert.equal(ui.run('selectedCycle'),1);
 ui.state.ranges=[[10,12]];await ui.run('poll()');assert.equal(ui.run('selectedCycle'),10);
 await ui.run('poll()');assert.equal(ui.run('selectedCycle'),10);
 // Delayed data must never take control back after explicit navigation.
 ui=setup({ranges:[]});await settle();await ui.run('selectCycle(30)');
 ui.state.ranges=[[10,12]];await ui.run('poll()');assert.equal(ui.run('selectedCycle'),30);
 // Empty capture, then cycles, then activity.
 ui=setup({cycles:0,ranges:[]});await settle();assert.equal(ui.get('cycle').textContent,'');
 ui.state.cycles=100;await ui.run('poll()');assert.equal(ui.run('selectedCycle'),1);
 ui.state.ranges=[[50,51]];await ui.run('poll()');assert.equal(ui.run('selectedCycle'),50);
 // Entirely idle runs stay usable with busy filtering checked.
 ui=setup({ranges:[]});await settle();await ui.run('moveCycle(1)');
 assert.equal(ui.run('selectedCycle'),2);assert.equal(ui.get('seek').max,100);
 // Initial full-cycle mode starts at the beginning; toggles repaint all labels.
 ui=setup({busy:false});await settle();assert.equal(ui.run('selectedCycle'),1);
 ui.get('busyOnly').checked=true;ui.get('busyOnly').onchange();await settle();
 assert.equal(ui.run('selectedCycle'),10);assert.match(ui.get('range').textContent,/仅忙周期模式/);
 ui.get('busyOnly').checked=false;ui.get('busyOnly').onchange();await settle();
 assert.equal(ui.run('selectedCycle'),10);assert.match(ui.get('range').textContent,/完整周期模式/);
 // A pending debounced slider request cannot overwrite a later button click.
 ui.run('manualCycle(40)');await ui.run('selectCycle(60)');
 assert.equal(ui.run('selectedCycle'),60);assert.ok(![...ui.timeouts.values()].some(fn=>String(fn).includes('selectCycle(cycle)')));
 console.log('Startup, delayed activity, idle-only runs, manual navigation, mode labels and slider cancellation: PASS');
})().catch(error=>{console.error(error);process.exitCode=1;});
