// Temporary live check with an emulated Mac (System 7.5.5) in the browser, loopback and asset host only.
import fs from 'node:fs'; import path from 'node:path';
import { launchHeadlessChrome, openTab, sleep, startIsolatedServer } from './verify-harness.mjs';
const lines = []; const say = (...a) => { const l = a.map((x) => (typeof x === 'string' ? x : JSON.stringify(x))).join(' ').slice(0, 1500); lines.push(l); console.log(l); };
const { server, port } = await startIsolatedServer(path.resolve(process.argv[2]));
const br = await launchHeadlessChrome({ width: 1440, height: 900, swiftshaderWebgl: true, backgroundThrottlingDisabled: true, userDataDir: fs.mkdtempSync('/tmp/mac-') });
try {
  const { cdp: c } = await openTab(br.cdpPort, `http://127.0.0.1:${port}/?noautoboot=1&ephemeral=1&wisp=off&nonostr=1&noice=1&profile=mac`);
  const until = async (e, ms, what) => { for (const end = Date.now() + ms; Date.now() < end; await sleep(500)) { const v = await c.eval(e); if (v) return v; } throw new Error('timeout: ' + what); };
  await until(`!!window.afterTalkDemo?.getAfterTalkStatus?.()?.dsiTCPRunning`, 60000, 'demo');
  await c.eval(`void window.afterTalkDemo.launchMachine('system-7.5.5')`);
  await until(`window.afterTalkDemo.getAfterTalkStatus().discoveredServers?.some(s=>s.object==='Quadra 650')`, 240000, 'Quadra 650'); say('Mac found'); await sleep(5000);
  const r = await c.eval(`(async()=>{ const o={}; const b=window.afterTalkDemo.getWebMCP(); const T=async(n,a)=>{ const x=await b.callTool(n,a); const t=x.content?.[0]?.text; if(x.isError) return {ERR:t}; try{return JSON.parse(t);}catch{return t;} };
    const V={volume:'Macintosh HD'}; let cred=[{mode:'password',username:'Eric',password:'classic'},{mode:'guest'}], s, used; for(const k of cred){ const x=await T('afp_connect',{server:'Quadra 650',...V,credentials:k}); if(x.session_id){s=x.session_id; used=k; o.c=x; break;} o.err=x; } if(!s) return o; const S={session_id:s,...V};
    const fi=btoa('TEXTttxt'+String.fromCharCode(0,0)+'\\0'.repeat(22)); o.mk=await T('afp_manage_entry',{...S,action:'mkdir',path:'Claude A'});
    o.w=await T('afp_write_file',{...S,path:'Mac file',content:'data part',encoding:'utf8',resource_fork:btoa('RSRC-part'),finder_info:fi});
    o.mv=await T('afp_manage_entry',{...S,action:'move',path:'Mac file',destination:'Claude A/Moved file'}); o.st=await T('afp_stat',{...S,path:'Claude A/Moved file'});
    o.r=await T('afp_read_file',{...S,path:'Claude A/Moved file',fork:'resource',encoding:'base64'}); o.d=await T('afp_read_file',{...S,path:'Claude A/Moved file',encoding:'utf8'});
    const y=window.afterTalkDemo.yorefs; try { const m=await window.afterTalkDemo.mountAFPVolume({server:'Quadra 650',volume:'Macintosh HD',isGuest:used.mode==='guest',username:used.username,password:used.password}); const p=m.mountPath||m.path; const step=async(n,f)=>{try{o[n]=await f()??'ok'}catch(e){o[n]='ERR '+e.message}};
      await step('mv',()=>y.mv(p+'/Claude A/Moved file',p+'/Back')); await step('cp',()=>y.cp(p+'/Back',p+'/Claude A/Copy')); await step('w2',()=>y.writeFile(p+'/other','other')); await step('over',()=>y.mv(p+'/Claude A/Copy',p+'/other')); await step('t',()=>y.readText(p+'/other'));
      o.r1=await T('afp_read_file',{...S,path:'Back',fork:'resource',encoding:'base64'}); o.r2=await T('afp_read_file',{...S,path:'other',fork:'resource',encoding:'base64'}); o.ls=(await y.readdir(p)).map(e=>e.name); o.lsA=(await y.readdir(p+'/Claude A')).map(e=>e.name);
    } catch(e) { o.mountErr=String(e); } return o; })()`);
  for (const [k, v] of Object.entries(r)) say(k, v);
  const b64 = Buffer.from('RSRC-part').toString('base64'); const has = (x) => JSON.stringify(x ?? '').includes(b64);
  say(has(r.r) && has(r.r1) && has(r.r2) && r.t === 'data part' && r.lsA?.length === 0 && !r.ls.some((n) => /AfterTalk old/.test(n)) ? 'RESULT PASS' : 'RESULT FAIL');
} catch (e) { say('RESULT FAIL', String(e)); }
console.log('::notice title=live-mac::' + lines.join('%0A').replaceAll('\n', '%0A')); br.chrome.kill('SIGTERM'); server.close(); process.exit(0);
