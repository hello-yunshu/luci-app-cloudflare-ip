'use strict';
const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
String.prototype.format=function(...args){let i=0;return this.replace(/%s/g,()=>args[i++]);};
function E(tag,attrs={},children=[]){
 const node={tag,attrs,children:[],appendChild(child){this.children.push(child);if(child&&typeof child==='object')child.parentNode=this;return child;},insertBefore(child,reference){const index=reference==null?this.children.length:this.children.indexOf(reference);this.children.splice(index<0?this.children.length:index,0,child);if(child&&typeof child==='object')child.parentNode=this;return child;},replaceChild(child,previous){const index=this.children.indexOf(previous);this.children[index]=child;if(child&&typeof child==='object')child.parentNode=this;return previous;},removeChild(child){this.children.splice(this.children.indexOf(child),1);},get childNodes(){return this.children;},get firstChild(){return this.children[0];}};
 for(const child of Array.isArray(children)?children:[children])node.appendChild(child);
 return node;
}
function text(node){return typeof node==='string'?node:!node?'':node.children.map(text).join(' ');}
function find(node,predicate){if(node&&typeof node==='object'){if(predicate(node))return node;for(const child of node.children){const result=find(child,predicate);if(result)return result;}}}
const source=fs.readFileSync(process.env.CFIP_TEST_OVERVIEW || path.join(__dirname,'../package/luci-app-cloudflare-ip/htdocs/luci-static/resources/view/cloudflare-ip/overview.js'),'utf8');
function makeView(status,hostsEnabled, response={success:true,env:{tar:true,passwall_installed:false,passwall2_installed:false,homeproxy_installed:false,openclash_installed:false,cfst_installed:null}}, options={}){
 const rpcCalls=options.rpcCalls=options.rpcCalls||[];
 const notifications=options.notifications=options.notifications||[];
 const noticeErrors=options.noticeErrors=options.noticeErrors||[];
 const utils={
  callStatus:()=>Promise.resolve(status),
  loadSharedCSS(){},
  waitForServiceReady:()=>options.resolveReady?Promise.resolve(status):new Promise(()=>{}),
  reloadSoon(){options.reloaded=(options.reloaded||0)+1;},
  appendFooter:x=>x,
  FOOTER_OPTIONS:{},
  setBusy(button,label){if(button){button.disabled=true;button.busyLabel=label;}},
  resetBusy(button){if(button)button.disabled=false;},
  noticeError(title,message,error){noticeErrors.push({title,message,error});}
 };
 const rpc={declare:definition=>(()=>{
  rpcCalls.push(definition.method);
  const custom=options.rpcResults&&options.rpcResults[definition.method];
  return Promise.resolve(custom!==undefined?custom:response);
 })};
 const onboarding={BASIC_GUIDE_ID:'basic',readState:()=>Promise.resolve({seen:['basic'],replay:false}),isSeen:(seen,id)=>Array.isArray(seen)&&seen.indexOf(id)>=0,canPersistGuide:()=>true,validationSetup:()=>({domains:1,targets:false,configured:true}),createDismissButton:()=>E('button',{},'Hide guide')};
 return new Function('view','ui','rpc','uci','form','utils','onboarding','E','_','setTimeout','L',source)(
  {extend:x=>x},{addNotification:(type,node,level)=>notifications.push({type,node,level})},rpc,{load:()=>Promise.resolve(),get:(c,s,k)=>s==='hosts'&&k==='enabled'?hostsEnabled:undefined},{},utils,onboarding,E,x=>x,()=>{},{url:x=>x});
}
function row(root,label){const found=find(root,node=>node.tag==='tr'&&node.children[0]&&node.children[0].tag==='th'&&text(node.children[0])===label);assert(found,label+' row missing');return text(found);}
(async()=>{
 for(const bad of [null,{},[],{success:false,error:'controlled status failure',running:false},{running:'false'}]){
  const result=await makeView(bad).load();
  assert(result&&result._loadError instanceof Error,'invalid status must return a renderable load-error state');
  assert.match(result._loadError.message,/Unable to load status:/);
 }
 const status={running:false,env:{}};
 for(const [probeGuard,expected] of [['off','Proxy bypass is disabled'],['standard','Route checks passed'],['exempt','Route checks passed'],['mark','Route checks passed'],['openclash','OpenClash bypass ready'],['blocked','Proxy bypass unavailable']]){
  const data={...status,probeGuard};
  assert.ok(row(makeView(data).render(data),'Measurement path').includes(expected),`legacy ${probeGuard} label`);
 }
 for(const [measurementPath,expected] of [
  [{mode:'native',proven:true,reason:'direct_egress'},'Direct conditions passed'],
  [{mode:'identity',proven:true,reason:'identity_exempt',identity:{uid:0,gid:65534}},/Process identity exemption matched.*Socket group exemption 0:65534/],
  [{mode:'mark',proven:true,reason:'socket_mark_exempt',socketMark:{value:354,mask:4294967295}},'Traffic mark exemption matched'],
  [{mode:'unsupported',proven:false,reason:'socket_mark_not_enforceable'},'No trustworthy direct path yet'],
  [{mode:'disabled',proven:false,reason:'bypass_disabled'},'Proxy bypass is disabled'],
  [{mode:'native',proven:false,reason:'candidate_scope_pending'},'Checking measurement path'],
  [{mode:'native',proven:true,state:'suspected',reason:'measurement_path_changed'},'Measurement path blocked']
 ]){
  const data={...status,measurementPath};
  const rendered=makeView(data).render(data);
  const text=row(rendered,'Measurement path');
  if(expected instanceof RegExp) assert.match(text,expected,JSON.stringify(measurementPath));
  else assert.ok(text.includes(expected),`${JSON.stringify(measurementPath)} => ${text}`);
 }
 assert.match(text(makeView(status).render({...status,measurementPath:{mode:'identity',proven:true,identity:{uid:0,gid:65534},families:{ipv4:{state:'direct'},ipv6:{state:'blocked'}}}})),/IPv4: ready · IPv6: unavailable/);
 const unsupported={mode:'unsupported',proven:false,reason:'socket_mark_not_enforceable'};
 const rendered = text(makeView(status).render({...status,measurementPath:unsupported}));
 assert.match(rendered,/required CFI Mark executables \(`cloudflare-ip-mark-exec`\) are not installed or failed preflight/);
 assert.doesNotMatch(rendered,/optional CFI Mark/);
 const healthLabel='Current Hosts & DNS Health';
 const previous={...status,hostsHealth:{dnsState:'verified'}};
 assert.doesNotMatch(text(makeView(previous,'0').render(previous)),/Current Hosts & DNS Health|Open Hosts diagnostics/);
 assert.match(row(makeView(status,'1').render(status),healthLabel),/Current DNS not verified/);
 assert.match(row(makeView(previous,'1').render(previous),healthLabel),/Current mapping sample verified.*Open Hosts diagnostics/);
 for(const [dnsState,label] of [['mismatch','Current DNS mismatch'],['failed','Current DNS reload failed']]){
  const data={...status,hostsHealth:{dnsState}};
  assert.ok(row(makeView(data,'1').render(data),healthLabel).includes(label));
 }
 assert.equal(await makeView(status).load(),status);
 const retiredRow='j'+'q';
 let root=makeView(status).render(status);
 for(const label of ['tar','CFST']){
  assert.match(row(root,label),/Unknown/);assert.doesNotMatch(row(root,label),/Missing|Not Installed|Stopped/);
 }
 assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===retiredRow),undefined);
 for(const label of ['PassWall','PassWall2','HomeProxy','OpenClash','Proxy Software'])assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===label),undefined);
 const malformed={running:false,env:{tar:'false',passwall_installed:'false',openclash_installed:true,cfst_installed:'false'}};
 root=makeView(malformed).render(malformed);
 for(const label of ['tar','CFST'])assert.match(row(root,label),/Unknown/);
 assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===retiredRow),undefined);
 for(const label of ['PassWall','PassWall2','HomeProxy','OpenClash','Proxy Software'])assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===label),undefined);
 const known={running:false,env:{tar:true,passwall_installed:true,passwall_running:false,openclash_installed:true,openclash_running:true,cfst_installed:false}};
 root=makeView(known).render(known);
 assert.match(row(root,'tar'),/Installed/);
 assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===retiredRow),undefined);
 assert.match(row(root,'CFST'),/Not Installed/);
 for(const label of ['PassWall','PassWall2','HomeProxy','OpenClash','Proxy Software'])assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===label),undefined);
 const button=find(root,node=>node.tag==='button'&&text(node).includes('Refresh Environment'));
 await button.attrs.click.call(button);
 assert.match(row(root,'tar'),/Installed/);
 for(const label of ['CFST'])assert.match(row(root,label),/Unknown/);
 for(const label of ['PassWall','PassWall2','HomeProxy','OpenClash','Proxy Software'])assert.equal(find(root,node=>node.tag==='tr'&&node.children[0]&&text(node.children[0])===label),undefined);
 for (const [patch, expected] of [
  [{enabled:true,scheduleState:'scheduled',schedulingHealthy:true,running:false},'Service Enabled'],
  [{enabled:true,scheduleState:'missing',schedulingHealthy:false,running:false},'Schedule Needs Attention'],
  [{enabled:true,scheduleState:'invalid',schedulingHealthy:false,running:false},'Schedule Needs Attention'],
  [{enabled:true,scheduleState:'unknown',schedulingHealthy:true,running:true},'Service Status Unknown'],
  [{enabled:false,scheduleState:'disabled',schedulingHealthy:true,running:false},'Service Stopped'],
  [{enabled:true,scheduleState:'missing',schedulingHealthy:false,active_run:true},'Speed Test Running']
 ]) {
  const data=Object.assign({running:false,env:{}},patch);
  const rendered=makeView(data).render(data);
  const banner=find(rendered,node=>node.tag==='div'&&String(node.attrs&&node.attrs.class||'').includes('alert-message')&&node.children.some(child=>child.tag==='h3'));
  assert(banner,'status banner missing');
  assert.match(text(banner),new RegExp(expected),`wrong banner for ${JSON.stringify(patch)}`);
  const runButton=find(rendered,node=>node.tag==='button'&&(text(node).includes('Run Speed Test')||text(node).includes('Running...')));
  assert(runButton,`manual speed test action must remain available for ${JSON.stringify(patch)}`);
  const startButton=find(rendered,node=>node.tag==='button'&&text(node).includes('Start'));
  const stopButton=find(rendered,node=>node.tag==='button'&&text(node).includes('Stop'));
  if (patch.scheduleState==='scheduled'||patch.active_run===true) {
   assert(stopButton,'scheduled/active service must keep Stop action');
   assert.equal(startButton,undefined,'scheduled/active service must not show Start');
  } else {
   assert(startButton,'stopped/unscheduled service must keep Start action');
   assert.equal(stopButton,undefined,'stopped/unscheduled service must not show Stop');
  }
  if (patch.scheduleState==='scheduled') assert.doesNotMatch(text(banner),/Speed Test Running/);
 }
 // The schedule repair action appears only for an enabled, valid configuration
 // whose managed cron entry needs attention, and calls the dedicated RPC.
 const repairData={running:false,env:{},enabled:true,configValid:true,scheduleState:'missing',schedulingHealthy:false};
 const repairOptions={resolveReady:true};
 let repairRoot=makeView(repairData,undefined,undefined,repairOptions).render(repairData);
 const repairBanner=find(repairRoot,node=>node.tag==='div'&&String(node.attrs&&node.attrs.class||'').includes('alert-message')&&node.children.some(child=>child.tag==='h3'));
 assert(repairBanner,'repair banner missing');
 assert.match(text(repairBanner),/managed cron entry is missing.*Repair Schedule/i);
 const repairButton=find(repairBanner,node=>node.tag==='button'&&text(node).includes('Repair Schedule'));
 assert(repairButton,'repair schedule button missing for valid configuration with missing cron');
 await repairButton.attrs.click.call(repairButton);
 assert.deepEqual(repairOptions.rpcCalls,['repair-schedule'],'repair button must call repair-schedule RPC');
 assert.equal(repairOptions.notifications.length,1,'repair success must notify the user');
 assert.match(text(repairOptions.notifications[0].node),/Schedule repaired/);
 assert.equal(repairOptions.reloaded,1,'repair success must refresh the overview');
 const invalidData={...repairData,configValid:false,configError:'invalid schedule'};
 repairRoot=makeView(invalidData).render(invalidData);
 assert.equal(find(repairRoot,node=>node.tag==='button'&&text(node).includes('Repair Schedule')),undefined,
  'invalid configuration must not offer direct crontab repair');
 const activeData={...repairData,active_run:true};
 repairRoot=makeView(activeData).render(activeData);
 assert.equal(find(repairRoot,node=>node.tag==='button'&&text(node).includes('Repair Schedule')),undefined,
  'active run must not offer schedule repair');
 const scheduledData={...repairData,scheduleState:'scheduled',schedulingHealthy:true};
 repairRoot=makeView(scheduledData).render(scheduledData);
 assert.equal(find(repairRoot,node=>node.tag==='button'&&text(node).includes('Repair Schedule')),undefined,
  'healthy scheduled state must not offer schedule repair');
 const failureOptions={resolveReady:true,rpcResults:{'repair-schedule':{success:false,error:'invalid_configuration',configError:'bad config'}}};
 repairRoot=makeView(repairData,undefined,undefined,failureOptions).render(repairData);
 const failingButton=find(repairRoot,node=>node.tag==='button'&&text(node).includes('Repair Schedule'));
 await failingButton.attrs.click.call(failingButton);
 assert.equal(failureOptions.noticeErrors.length,1,'repair failure must show an error notice');
 assert.match(failureOptions.noticeErrors[0].message,/configuration did not pass validation/i);
 assert.equal(failureOptions.reloaded||0,0,'failed repair must not refresh as success');
 assert.equal(failingButton.disabled,false,'failed repair must re-enable the button');
 console.log('PASS actual Overview load preserves unknown dependency state, ignores retired proxy fields and renders current schedule/run states');
})().catch(error=>{console.error(error);process.exitCode=1;});
