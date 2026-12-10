"""Firefox WebDriver regression of offline and HTTP UI; requires Firefox/geckodriver.
Usage: python3 tools/npu_monitor/test_browser.py build/observations/lenet5/<run>
"""
import base64,json,socket,subprocess,time,urllib.request,urllib.error
from pathlib import Path

import argparse,sys,threading,shutil
from http.server import ThreadingHTTPServer

def main():
    parser=argparse.ArgumentParser();parser.add_argument('capture',type=Path);args=parser.parse_args()
    root=Path(__file__).resolve().parents[2];out=root/'build/npu_monitor';out.mkdir(parents=True,exist_ok=True)
    sys.path.insert(0,str(Path(__file__).resolve().parent))
    from monitor import TraceStore,CycleTrace,ActivityIndex,handler_for
    from code_map import CodeMap
    capture=args.capture.resolve();store=TraceStore(capture/'trace.jsonl')
    for line in (capture/'trace.jsonl').read_text().splitlines():store.ingest(line)
    activity=ActivityIndex(capture/'cycles.bin')
    while activity.update():pass
    server=ThreadingHTTPServer(('127.0.0.1',0),handler_for(store,None,None,CycleTrace(capture/'cycles.bin'),CodeMap.load(capture/'code.json'),activity))
    threading.Thread(target=server.serve_forever,daemon=True).start()
    mapping=CodeMap.load(capture/'code.json')
    first_busy=activity.ranges[0][0]
    mapped_cycle=None
    for candidate in range(first_busy,min(first_busy+2000,activity.indexed)+1):
        frame=CycleTrace(capture/'cycles.bin').read(candidate)
        code=mapping.lookup(frame['pc']) if frame['wb_valid'] else {}
        current=code.get('current',{})
        if current.get('file','').endswith('/lenet5.c') and current.get('line',0)>0:
            mapped_cycle=candidate
            break
    if mapped_cycle is None:
        raise RuntimeError('No mapped LeNet instruction near first busy cycle')
    report=[]
    profile=out/'webdriver_profiles';profile.mkdir(exist_ok=True)
    http=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
    base=f'http://127.0.0.1:{port}';session=None
    
    def request(method,path,data=None):
     req=urllib.request.Request(base+path,data=json.dumps(data).encode() if data is not None else None,
       headers={'Content-Type':'application/json'},method=method)
     try:
      with http.open(req,timeout=45) as response:result=json.load(response)
     except urllib.error.HTTPError as error:raise RuntimeError(error.read().decode()[:3000]) from error
     if isinstance(result.get('value'),dict) and 'error' in result['value']:raise RuntimeError(result['value'])
     return result.get('value')
    
    def command(method,path,data=None):return request(method,'/session/'+session+path,data)
    def js(script):return command('POST','/execute/sync',{'script':script,'args':[]})
    def wait(script):
     deadline=time.monotonic()+15
     while time.monotonic()<deadline:
      if js('return '+script):return
      time.sleep(.05)
     raise RuntimeError('Timed out: '+script)
    def jump(cycle):
     js(f"document.getElementById('cycleInput').value={cycle};document.getElementById('jump').click();")
     wait(f"document.getElementById('cycleInput').value==='{cycle}' && document.getElementById('cycle').textContent.replaceAll(',','')==='{cycle}'")
    def key(value):command('POST','/actions',{'actions':[{'type':'key','id':'keyboard','actions':[{'type':'keyDown','value':value},{'type':'keyUp','value':value}]}]})
    
    log=(out/'webdriver_check.log').open('w')
    driver=subprocess.Popen(['geckodriver','--host','127.0.0.1','--port',str(port),'--profile-root',str(profile)],stdout=log,stderr=subprocess.STDOUT)
    try:
     deadline=time.monotonic()+10
     while time.monotonic()<deadline:
      try:request('GET','/status');break
      except OSError:time.sleep(.1)
     result=request('POST','/session',{'capabilities':{'alwaysMatch':{'browserName':'firefox','moz:firefoxOptions':{'binary':('/snap/firefox/current/usr/lib/firefox/firefox' if Path('/snap/firefox/current/usr/lib/firefox/firefox').exists() else shutil.which('firefox')),'args':['-headless']}}}})
     session=result['sessionId']
     command('POST','/window/rect',{'width':1360,'height':1800})
    
     for mode,url in [('offline',(capture/'observation.html').as_uri()),('http',f'http://127.0.0.1:{server.server_port}/')]:
      command('POST','/url',{'url':url})
      first=activity.ranges[0][0];last=activity.ranges[-1][1]
      wait(f"document.getElementById('cycleInput').value==='{first}'")
      assert js("return document.getElementById('busyOnly').checked")
      assert js("return document.getElementById('seek').value")=='1'
      assert js("return document.querySelectorAll('#pe .busy').length")>0
      command('POST','/refresh',{})
      wait(f"document.getElementById('cycleInput').value==='{first}'")
      time.sleep(.6)
      assert js("return document.getElementById('cycleInput').value")==str(first)
      assert js("return document.getElementById('play').textContent")=='播放'
      # Buttons and compressed slider boundaries, including idle gaps.
      js("document.getElementById('prev').click()")
      time.sleep(.1);assert js("return document.getElementById('cycleInput').value")==str(first)
      js("document.getElementById('next').click()")
      wait(f"document.getElementById('cycleInput').value==='{first+1}'")
      ordinal=activity.ranges[0][1]-first+2
      js(f"document.getElementById('seek').value={ordinal};document.getElementById('seek').dispatchEvent(new Event('input'))")
      wait(f"document.getElementById('cycleInput').value==='{activity.ranges[1][0]}'")
      # Both timeline lanes and idle playback must remain available.
      js("const t=document.getElementById('timeline'),r=t.getBoundingClientRect();t.dispatchEvent(new MouseEvent('click',{clientX:r.left,clientY:r.top+r.height*.2,bubbles:true,detail:1}));")
      wait("document.getElementById('cycleInput').value==='1'")
      assert not js("return document.getElementById('busyOnly').checked")
      assert '完整周期模式' in js("return document.getElementById('range').textContent")
      js("const t=document.getElementById('timeline'),r=t.getBoundingClientRect();t.dispatchEvent(new MouseEvent('mousemove',{clientX:r.left,clientY:r.top+r.height*.8}));t.dispatchEvent(new MouseEvent('click',{clientX:r.left,clientY:r.top+r.height*.8,bubbles:true,detail:1}));")
      wait(f"document.getElementById('cycleInput').value==='{first}'")
      assert js("return document.getElementById('busyOnly').checked")
      assert '忙周期' in js("return document.getElementById('timeline').title")
      js("document.getElementById('busyOnly').click()")
      wait("document.getElementById('range').textContent.includes('完整周期模式')")
      # Explicit numeric navigation via button and Enter.
      jump(1000)
      assert js("return document.querySelectorAll('#pe .busy').length")==0
      js("document.getElementById('cycleInput').value=1001;document.getElementById('cycleInput').focus();")
      key('\ue007');wait("document.getElementById('cycleInput').value==='1001' && document.getElementById('cycle').textContent==='1,001'")
      # Space is global on every non-editing control, including keyup cancellation.
      for control in ['prev','next','active','jump','play','busyOnly','follow','sourceFollow','step','speed','seek']:
       js(f"document.getElementById('speed').value='0.5';document.getElementById('speed').dispatchEvent(new Event('change'));document.getElementById('{control}').focus();")
       before=js(f"return document.getElementById('{control}').checked") if control in ['busyOnly','follow','sourceFollow'] else None
       key(' ');assert js("return document.getElementById('play').textContent")=='暂停播放',control
       key('\ue014');assert js("return document.getElementById('play').textContent")=='暂停播放'
       key(' ');assert js("return document.getElementById('play').textContent")=='播放',control
       if before is not None:assert js(f"return document.getElementById('{control}').checked")==before
      js("document.getElementById('next').focus()")
      key('\ue014');wait("document.getElementById('cycleInput').value==='1002'")
      key('\ue012');wait("document.getElementById('cycleInput').value==='1001'")
      js("document.getElementById('cycleInput').focus()")
      key(' ');assert js("return document.getElementById('play').textContent")=='播放'
      # All rate/step options are selectable; check actual playback and pause stability.
      for rate in ['0.5','1','2','5','10','20']:
       js(f"document.getElementById('speed').value='{rate}';document.getElementById('speed').dispatchEvent(new Event('change'));")
       assert js("return document.getElementById('speed').value")==rate
      for step in ['1','10','100','1000']:
       jump(1000)
       js(f"document.getElementById('step').value='{step}';document.getElementById('play').click()")
       wait(f"Number(document.getElementById('cycleInput').value)>={1000+int(step)}")
       js("document.getElementById('play').click()")
       stopped=js("return document.getElementById('cycleInput').value")
       time.sleep(.15);assert js("return document.getElementById('cycleInput').value")==stopped
      js("document.getElementById('step').value='1'")
      # Follow selects latest; manual navigation disables it.
      js("document.getElementById('follow').click()")
      wait(f"document.getElementById('cycleInput').value==='{activity.indexed}'")
      js("document.getElementById('busyOnly').click()")
      wait(f"document.getElementById('cycleInput').value==='{last}'")
      assert not js("return document.getElementById('follow').checked")
      js("document.getElementById('follow').click()")
      wait(f"document.getElementById('cycleInput').value==='{last}'")
      js("document.getElementById('prev').click()")
      wait(f"document.getElementById('cycleInput').value==='{last-1}'")
      assert not js("return document.getElementById('follow').checked")
      # PE/DMA, code and SPM are read from exactly the selected capture record.
      js("document.getElementById('busyOnly').click()")
      jump(first)
      expected=CycleTrace(capture/'cycles.bin').read(first)
      assert js("return document.querySelectorAll('#pe .busy').length")==sum(expected['pe'])
      assert js("return document.getElementById('dma').textContent")==('忙' if expected['dma'] else '闲')
      first_code=mapping.lookup(expected['pc']) if expected['wb_valid'] else {}
      assert js("return document.querySelectorAll('#assembly .current').length")==int(first_code.get('available',False))
      first_line=first_code.get('current',{}).get('line',0)
      assert js("return document.querySelectorAll('#source .current').length")==int(any(row['number']==first_line for row in first_code.get('source',[])))
      # Asynchronous submission may leave the CPU WB slot empty at first MAC.
      jump(mapped_cycle)
      assert js("return document.querySelectorAll('#assembly .current').length")==1
      assert js("return document.querySelectorAll('#source .current').length")==1
      assert js("return document.getElementById('source').children.length")==len((root/'test_program/src/lenet5.c').read_text().splitlines())
      assert js("return document.getElementById('pe').children.length")==81
      assert js("return [...document.querySelectorAll('#pe .cell')].every(x=>!x.textContent)")
      assert js("return document.getElementById('totalUtil').textContent")==f'{activity.snapshot()["utilization"]*100:.2f}%'
      stable=js("return document.getElementById('spms').textContent+document.getElementById('spmCycle').textContent")
      time.sleep(.7)
      assert js("return document.getElementById('spms').textContent+document.getElementById('spmCycle').textContent")==stable
      for bank in ['0','1','2']:
       assert js(f"return document.querySelectorAll('#map{bank} .io.read').length")==8
       assert js(f"return document.querySelectorAll('#map{bank} .io.write').length")==8
      # Next-active lookup, endpoint limits and automatic playback stop/restart.
      jump(1000)
      js("document.getElementById('active').click()")
      wait(f"document.getElementById('cycleInput').value==='{first}'")
      jump(activity.indexed)
      js("document.getElementById('next').click()")
      time.sleep(.1);assert js("return document.getElementById('cycleInput').value")==str(activity.indexed)
      js("document.getElementById('active').click()")
      wait(f"document.getElementById('cycleInput').value==='{first}'")
      jump(activity.indexed-1)
      js("document.getElementById('play').click()")
      wait("document.getElementById('play').textContent==='播放'")
      assert js("return document.getElementById('cycleInput').value")==str(activity.indexed)
      js("document.getElementById('play').click()")
      wait("Number(document.getElementById('cycleInput').value)<100")
      js("document.getElementById('play').click()")
      # Actual mouse clicks release button focus (not only synthetic onclick calls).
      element=command('POST','/element',{'using':'css selector','value':'#next'})
      element_id=element['element-6066-11e4-a52e-4f735466cecf']
      command('POST','/element/'+element_id+'/click',{})
      assert js("return document.activeElement.id")!='next'
      # WB bubbles remove highlights while preserving code context and pane height.
      jump(mapped_cycle)
      source_count=js("return document.getElementById('source').children.length")
      jump(1)
      assert js("return document.querySelectorAll('#assembly .current').length")==0
      assert js("return document.querySelectorAll('#source .current').length")==0
      assert js("return document.getElementById('source').children.length")==source_count
      jump(mapped_cycle)
      # Whole source and independent manual scrolling, then resume follow.
      js("document.getElementById('source').dispatchEvent(new WheelEvent('wheel'));document.getElementById('source').scrollTop=100;")
      assert not js("return document.getElementById('sourceFollow').checked")
      js("document.getElementById('next').click()")
      wait(f"document.getElementById('cycleInput').value==='{mapped_cycle+1}'")
      assert js("return document.getElementById('source').scrollTop")==100
      js("document.getElementById('sourceFollow').click()")
      assert js("return document.getElementById('sourceFollow').checked")
      # Responsive layout, local scrollbars and no growing/collapsing code pane.
      for width in [1360,900,500]:
       command('POST','/window/rect',{'width':width,'height':1800})
       assert js("return document.documentElement.scrollWidth<=innerWidth"),f'overflow at {width}'
       assert js("return Math.round(document.getElementById('source').getBoundingClientRect().height)")==300
       assert js("return document.getElementById('source').getBoundingClientRect().right<=document.querySelector('.code-panel').getBoundingClientRect().right")
      command('POST','/window/rect',{'width':1360,'height':1800})
      (out/f'ui_regression_{mode}.png').write_bytes(base64.b64decode(command('GET','/screenshot')))
      report.append(dict(mode=mode,status='PASS',first_busy=first))
      print(mode+': controls, refresh, busy/full timelines, keyboard, playback, follow, SPM, source and layout PASS',flush=True)
     (out/'ui_regression.json').write_text(json.dumps(report,indent=2)+'\n')
    finally:
     if session:
      try:command('DELETE','')
      except Exception:pass
     driver.terminate();driver.wait(timeout=10);log.close()
     server.shutdown();server.server_close()


if __name__ == "__main__":
    main()
