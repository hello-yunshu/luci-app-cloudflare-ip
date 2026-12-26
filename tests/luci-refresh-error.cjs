'use strict';
// Execute the actual refresh click handler with an isolated DOM/RPC fixture.
const fs=require('node:fs');
const path=require('node:path');
const assert=require('node:assert/strict');
String.prototype.format=function(...args){let i=0;return this.replace(/%s/g,()=>args[i++]);};
function E(tag,attrs={},children=[]){
 const n={tag,attrs,children:[],addEventListener(){},appendChild(c){this.children.push(c);if(c&&typeof c==='object')c.parentNode=this;return c;},insertBefore(c,reference){const index=reference==null?this.children.length:this.children.indexOf(reference);this.children.splice(index<0?this.children.length:index,0,c);if(c&&typeof c==='object')c.parentNode=this;return c;},removeChild(c){this.children.splice(this.children.indexOf(c),1);return c;},replaceChild(c,old){this.children[this.children.indexOf(old)]=c;c.parentNode=this;},get childNodes(){return this.children;},get firstChild(){return this.children[0];},getBoundingClientRect(){return {top:1000,bottom:1200};}};
 for(const c of Array.isArray(children)?children:[children])n.appendChild(c);
 return n;
}
function flatten(n){return typeof n==='string'?n:!n?'':(n.attrs.class||'')+' '+n.children.map(flatten).join(' ');}
function find(n,p){if(n&&typeof n==='object'){if(p(n))return n;for(const c of n.children){const result=find(c,p);if(result)return result;}}}
const source=fs.readFileSync(path.join(__dirname,'../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/overview.js'),'utf8');
(async()=>{
 for(const response of [{success:false,error:'controlled refresh failure'},{success:false},null,{success:true,tar:true,cfst_installed:true}]){
  const notices=[];let busy=0,reset=0;
  const utils={loadSharedCSS(){},waitForServiceReady:()=>new Promise(()=>{}),appendFooter:x=>x,FOOTER_OPTIONS:{},setBusy(){busy++;},resetBusy(){reset++;},
   noticeError(title,message,error){notices.push({text:title+' '+String((error&&error.message)||error||''),kind:'error'});}};
  const view=new Function('view','ui','rpc','uci','form','utils','E','_','setTimeout',source)({extend:x=>x},{addNotification:(a,b,c)=>notices.push({text:flatten(b),kind:c})},{declare:()=>()=>Promise.resolve(response)},{get:()=>undefined},{},utils,E,x=>x,()=>{});
  const root=view.render({running:false,env:{tar:true,cfst_installed:true}});
  const button=find(root,n=>n.tag==='button'&&flatten(n).includes('Refresh Environment'));
  assert.ok(button);
  const before=flatten(root);
  await button.attrs.click.call(button);
  assert.equal(busy,1);assert.equal(reset,1);assert.equal(notices.length,1);
  if(response&&response.success===true)assert.equal(notices[0].kind,'info');
  else{assert.equal(notices[0].kind,'error');assert.equal(flatten(root),before,'failure replaced last known environment badges');}
 }
 const diagnosticsSource=fs.readFileSync(path.join(__dirname,'../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/diagnostics.js'),'utf8');
 for(const response of [{success:false,error:'controlled diagnostics failure',runtime:{state:'stale-payload'}},{success:false},{},null,{success:true,runtime:{state:'ready'}}]) {
  const observers=[],timers=[];let diagnosticsCalls=0;
  const history={success:true,ips:['192.0.2.99'],runs:[
   {time:1797739922.366,result:'success',bestIps:['192.0.2.1','2001:db8::1']},
   {time:1797739950,result:'error',bestIps:['192.0.2.77']},
   ...Array.from({length:11},(_,i)=>({time:1700000000+i,result:'success',bestIps:['198.51.100.'+(i+10)]}))
  ]};
  const utils={loadSharedCSS(){},appendFooter:x=>x,FOOTER_OPTIONS:{},callStatus:()=>Promise.resolve({}),
   formatTimestamp:value=>value,setBusy(){},resetBusy(){},
   errorPanel:(title,message,error)=>E('div',{},[title,message||'',String(error||'')]),
   technicalDetails:text=>E('details',{},[E('summary',{},'Technical details'),E('div',{class:'cfi-tech-panel'},[E('pre',{},String(text)),E('button',{},'Copy')])]),
   errorText:error=>String(error==null?'':error),
   copyButton:()=>E('button',{}),
   noticeError(){}};
  const window={innerHeight:600,setTimeout(fn){timers.push(fn);},addEventListener(){},removeEventListener(){},IntersectionObserver:class{constructor(callback){this.callback=callback;observers.push(this);}observe(target){this.target=target;}disconnect(){this.disconnected=true;}}};
  const view=new Function('view','ui','rpc','utils','E','_','window','L',diagnosticsSource)({extend:x=>x},{},{declare:({method})=>()=>{if(method==='rill-diagnostics'){diagnosticsCalls++;return Promise.resolve(response);}if(method==='ip-history')return Promise.resolve(history);return Promise.resolve({success:true,logs:''});}},utils,E,x=>x,window,{url:p=>'/cgi-bin/luci/'+p});
  const root=view.render(await view.load());
  assert.equal(diagnosticsCalls,0,'diagnostics RPC ran before its section was reached');
  while(timers.length){timers.shift()();await new Promise(resolve=>setImmediate(resolve));}
  const ipObserver=observers.find(o=>o.target&&flatten(o.target).includes('IP History'));
  ipObserver.callback([{isIntersecting:true}]);
  await new Promise(resolve=>setImmediate(resolve));
  const body=find(ipObserver.target,n=>n.tag==='tbody');
  assert.equal(body.children.length,10);
  assert.match(flatten(body.children[0]),/2026-12-20T04:12:02.*192\.0\.2\.1 .*2001:db8::1/);
  assert.match(flatten(body.children[1]),/198\.51\.100\.20/);
  assert.doesNotMatch(flatten(body),/192\.0\.2\.(77|99)/);
  const refresh=find(ipObserver.target,n=>n.tag==='button');
  history.runs=[{result:'error'}];
  await refresh.attrs.click.call(refresh);
  assert.match(flatten(body),/No IP history available/);
  history.runs=[];
  await refresh.attrs.click.call(refresh);
  assert.match(flatten(body),/Not reported.*192\.0\.2\.99/);
  const observer=observers.find(item=>item.target&&item.target.attrs.id==='cfi-rill-diagnostics');
  assert.ok(observer,'lazy diagnostics section was not observed');
  observer.callback([{target:observer.target,isIntersecting:true}]);
  await new Promise(resolve=>setImmediate(resolve));
  const text=flatten(root);
  const alert=find(observer.target,n=>n.attrs.role==='alert');
  assert.equal(diagnosticsCalls,1,'diagnostics RPC did not run after section activation');
  if(response&&response.success===true){
   assert.ok(text.includes('ready'));assert.ok(!alert);
  }else{
   assert.ok(alert,'failed diagnostics must display an alert');
   assert.ok(flatten(alert).includes('Could not load Rill diagnostics'));
   assert.ok(!text.includes('stale-payload'),'failed response data was rendered as a valid snapshot');
   if(response&&response.error)assert.ok(flatten(alert).includes(response.error));
   const retry=find(alert,n=>n.tag==='button'&&flatten(n).includes('Retry'));
   assert.ok(retry,'failed diagnostics did not provide a retry action');
   await retry.attrs.click.call(retry);
   assert.equal(diagnosticsCalls,2,'retry did not invoke the diagnostics RPC');
  }
 }
 console.log('PASS actual diagnostics view distinguishes successful snapshots from failed/missing RPC replies');
 console.log('PASS actual refresh handler rejects failed/missing results, preserves badges and resets busy; successful refresh still works');
})().catch(e=>{console.error(e);process.exitCode=1;});
