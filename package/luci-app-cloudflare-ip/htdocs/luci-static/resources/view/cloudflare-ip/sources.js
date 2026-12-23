'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require ui';
'require cloudflare-ip/utils as utils';

var callRegistry = rpc.declare({object:'cf_ip', method:'source-registry', expect:{'':{}}});
var callStatus = rpc.declare({object:'cf_ip', method:'source-status', expect:{'':{}}});
var callRefresh = rpc.declare({object:'cf_ip', method:'source-refresh', expect:{'':{}}});

function rpcFailure(error) {
  return { _rpcError: true, error: (error && (error.message || error)) || _('Unknown') };
}

function statusMap(rows) {
  var out={}; (rows||[]).forEach(function(x){ out[x.id]=x; }); return out;
}

function sourceDisplayName(entry) {
  var names = {
    'cloudflare-official-v4': _('Cloudflare Official IPv4'),
    'cloudflare-official-v6': _('Cloudflare Official IPv6'),
    'lancelotrar-best-cf-ipv4': _('LancelotRar best-cf-ips'),
    'dustinwin-bestcf-cmcc': _('DustinWin BestCF CMCC'),
    'dustinwin-bestcf-cucc': _('DustinWin BestCF CUCC'),
    'dustinwin-bestcf-ctcc': _('DustinWin BestCF CTCC'),
    'svips-best-ips': _('svip-s measured seed IPs')
  };
  return (entry && names[entry.id]) || (entry && entry.name) || '';
}

function stateTone(entry) {
  if (entry && entry.success === true)
    return entry.stale ? 'orange' : 'green';
  if (entry && entry.lastError)
    return 'red';
  return 'gray';
}

function stateBadge(entry, label) {
  var tone = ({ green:'success', red:'important', orange:'warning', gray:'' })[stateTone(entry)] || '';
  return E('span',{ 'class':('label ' + tone).trim() },label);
}

return view.extend({
  load:function(){ return Promise.all([uci.load('cf_ip'),callRegistry().catch(rpcFailure),callStatus().catch(rpcFailure)]); },
  render:function(data){
    utils.loadSharedCSS();
    var regData=data[1]||{}, stData=data[2]||{}, reg=regData.presets||[], m=new form.Map('cf_ip',_('Candidate Sources')),s,o;
    if (regData._rpcError) {
      this.handleSave = this.handleSaveApply = this.handleReset = null;
      return utils.renderWithFooter(E('div',{'class':'cfi-form-map cfi-rpc-error'},[
        E('h2',{'name':'content'},_('Candidate Sources')),
        E('div',{'class':'cbi-section'},[
          E('h3',{},_('Unable to load source registry')),
          E('p',{},_('Retry the source registry check. If it keeps failing, open Logs & Records.')),
          utils.technicalDetails(regData.error),
          E('button',{'class':'btn cbi-button','click':function(){location.reload();}},_('Retry'))
        ])
      ]), utils.FOOTER_OPTIONS);
    }
    s=m.section(form.TypedSection,'service',_('Candidate Budget'));
    s.anonymous=true;
    o=s.option(form.Value,'candidate_budget',_('CFST Candidate IP Count'),_('Maximum unique IPs supplied to one CFST run. Allocation is automatic: a small local-history share, a majority community share, and the remainder official-range exploration; unused quota flows to the other pools.'));
    o.datatype='range(100,512)'; o.default='128'; o.rmempty=false;
    o=s.option(form.MultiValue,'builtin_sources',_('Built-in Sources'),_('Official sources are authoritative ranges. Community sources are untrusted seed IPs and are always re-tested locally.'));
    reg.forEach(function(x){
      var group=x.group==='official'?_('Official'):x.group==='carrier'?_('Carrier-specific'):x.group==='measured'?_('Measured Seeds'):_('Recommended Community');
      o.value(x.id, x.group==='official' ? sourceDisplayName(x) : group+' · '+sourceDisplayName(x));
    });
    o.rmempty=false;
    // Native multiple-select shows at most three chips and hard-clips long
    // labels (no ellipsis), so 5 or 10 picks look the same as 3. Keep the
    // native chips while they fit; otherwise show one readable count line and
    // leave the full checked list in the dropdown.
    var renderMultiValue=o.renderWidget;
    o.renderWidget=function(section_id,option_index,cfgvalue){
      var el=renderMultiValue.call(this,section_id,option_index,cfgvalue);
      var summary=E('span',{'class':'cfi-sel-summary'},'');
      el.classList.add('cfi-source-picker');
      // Keep the native arrow on the right of the summary line.
      var more=el.querySelector('.more');
      if (more) el.insertBefore(summary,more); else el.appendChild(summary);

      function sync(){
        var list=el.querySelector('ul');
        var names=[].map.call(list?list.querySelectorAll('li[selected]'):[],function(li){return li.textContent.trim();});
        el.removeAttribute('data-cfi-fold');
        var shown=list?list.querySelectorAll('li[display]'):[], clipped=false;
        for(var i=0;i<shown.length;i++)
          if(shown[i].scrollWidth>shown[i].clientWidth+1){clipped=true;break;}
        if(names.length>3||clipped)
          el.setAttribute('data-cfi-fold','');
        summary.textContent=_('Selected: %d').format(names.length);
        summary.title=names.join(', ');
        summary.setAttribute('aria-label',summary.title);
      }

      el.addEventListener('cbi-dropdown-change',sync);
      el.addEventListener('cbi-dropdown-close',sync);
      requestAnimationFrame(function(){sync();if(!el.isConnected)requestAnimationFrame(sync);});
      return el;
    };

    s=m.section(form.GridSection,'source',_('Custom Sources'),_('Custom sources accept HTTPS text lists containing IP, IP:port, IPv6, bracketed IPv6:port, or CIDR. Only the IP/CIDR is retained; domains are rejected.'));
    s.addremove=true; s.anonymous=true;
    o=s.option(form.Flag,'enabled',_('Enabled')); o.default='1'; o.rmempty=false;
    o=s.option(form.Value,'name',_('Name')); o.rmempty=false;
    o=s.option(form.ListValue,'kind',_('Kind')); o.value('url',_('HTTPS URL')); o.value('manual',_('Manual IP list')); o.default='url';
    o=s.option(form.Value,'url',_('URL')); o.depends('kind','url'); o.placeholder='https://example.com/ip.txt';
    o=s.option(form.DynamicList,'ip',_('Manual IP / CIDR')); o.depends('kind','manual');
    o=s.option(form.ListValue,'family',_('Family')); o.value('auto',_('Auto')); o.value('ipv4','IPv4'); o.value('ipv6','IPv6'); o.default='auto';

    var tableBody=E('tbody');
    function displayTime(seconds) {
      return seconds > 0 ? utils.formatTimestamp(new Date(seconds * 1000).toISOString()) : '—';
    }
    var schedule=E('p',{'class':'cbi-value-description'});
    var box=E('div',{'class':'cbi-section'},[
      E('h3',{},_('Runtime Source Status')),
      schedule,
      E('p',{},_('Each run allocates roughly 1/8 to fresh history champions, 5/8 to community seeds, and 1/4 to Cloudflare official range exploration. Missing pools flow to other sources. All candidates are deduplicated and measured locally in one CFST run; community ports are never reused.')),
      E('div',{'class':'cfi-table-scroll cfi-source-status-table-wrap'},E('table',{'class':'table cfi-source-status-table'},[
        E('thead',{},E('tr',{'class':'cbi-section-table-titles'},[
          E('th',{},_('Source')),
          E('th',{},_('State')),
          E('th',{},_('Candidates')),
          E('th',{},_('Last successful refresh')),
          E('th',{},_('Last Error'))
        ])),
        tableBody
      ]))
    ]);
    if (stData._rpcError)
      box.appendChild(utils.errorPanel(_('Unable to load source status.'), _('Retry the page; the source rows below are unavailable until the RPC succeeds.'), stData.error));
    function renderSources(data) {
      var seen={}, rows=statusMap(data.sources);
      schedule.textContent = _('Next automatic refresh') + ' · ' + displayTime(data.nextRefreshAt);
      while (tableBody.firstChild) tableBody.removeChild(tableBody.firstChild);
      function appendRow(name, q) {
        var state = !q ? _('Not fetched') : q.fromCache && !q.stale ? _('Fresh cache') : utils.sourceStateLabel(q);
        q = q || {};
        tableBody.appendChild(E('tr',{'class':'tr'},[
          E('td',{'class':'td','data-title':_('Source')},name),
          E('td',{'class':'td','data-title':_('State')},stateBadge(q,state)),
          E('td',{'class':'td','data-title':_('Candidates')},String(q.parsedCount||0)),
          E('td',{'class':'td','data-title':_('Last successful refresh')},displayTime(q.lastSuccessAt)),
          E('td',{'class':'td','data-title':_('Last Error')},utils.sourceErrorNode(q.lastError))
        ]));
      }
      reg.forEach(function(x){ seen[x.id]=true; appendRow(sourceDisplayName(x),rows[x.id]); });
      Object.keys(rows).filter(function(id){return !seen[id];}).sort().forEach(function(id){appendRow(id,rows[id]);});
    }
    if (!stData._rpcError) renderSources(stData);
    var refreshButton = E('button',{'type':'button','class':'btn cbi-button-action','click':function(){
      var btn=this;
      utils.setBusy(btn,_('Refreshing...'));
      return callRefresh().then(function(r){
        if (!r || r.success!==true) throw new Error((r && r.error) || _('Unknown'));
        return callStatus();
      }).then(function(data){
        renderSources(data);
        var partial=(data.sources||[]).some(function(q){return !q.success || q.stale;});
        ui.addNotification(null,E('p',{},partial ? _('Some sources could not be updated. Check the source status below.') :
          _('Sources refreshed; candidate pool prepared. Unsaved edits were kept.')),partial ? 'warning' : 'info');
      }).catch(function(e){
        utils.noticeError(_('Unable to refresh sources.'), _('The previous candidate pool is unchanged; unsaved edits are still kept.'), e);
      }).finally(function(){utils.resetBusy(btn);});
    }},_('Refresh Sources'));
    box.appendChild(E('div', { 'class': 'cbi-section-create' }, refreshButton));
    utils.createHandleSave(m, this);
    utils.createHandleSaveApply(m, this);
    // Map.save() renders again before validation. Keep runtime controls on that render too.
    var renderMap=m.renderContents.bind(m);
    m.renderContents=function(){ return utils.renderWithFooter(renderMap().then(function(node){
      node.appendChild(box);
      /* 空表的占位行由 form.GridSection 生成，只有一个没有 data-title 的 td；
       * 补上标签，窄屏堆叠时才不会出现无标题的空单元格。 */
      node.querySelectorAll('.cbi-section-table-row.placeholder > td.td').forEach(function(td){
        if (!td.getAttribute('data-title')) td.setAttribute('data-title', _('Status'));
      });
      /* 主题的 GridSection 只给除首列/操作列外的单元格加 data-title，
       * 首列（来源名）与操作列在窄屏堆叠时缺标签，这里按表头补齐。 */
      node.querySelectorAll('table.cbi-section-table').forEach(function(table){
        var isCustomSources = !!table.closest('#cbi-cf_ip-source');
        if (isCustomSources) table.classList.add('cfi-custom-sources-table');
        var tableWrap = table.parentNode;
        /* 8 列的来源表在 360/600 下宽约 590px，裸放会把文档撑开；
         * 套一层滚动容器，窄屏可横向滑动而不影响页面宽度。 */
        if (!tableWrap || !tableWrap.classList.contains('cfi-table-scroll')) {
          tableWrap = E('div', { 'class': 'cfi-table-scroll' });
          table.parentNode.insertBefore(tableWrap, table);
          tableWrap.appendChild(table);
        }
        var heads = Array.prototype.map.call(table.querySelectorAll('thead th'), function(th){
          return (th.textContent || '').trim();
        });
        if (isCustomSources) {
          /* LuCI themes may lay table rows out as grids/flex rows, where
           * colspan and grid-column do not span the rendered columns. Render
           * the native section description after the table instead. */
          var emptyRow = table.querySelector('tbody > tr.placeholder');
          var emptyCell = emptyRow && emptyRow.querySelector(':scope > td');
          if (emptyCell) {
            var emptyState = E('div', {
              'id': 'cfi-custom-sources-empty',
              'class': 'cbi-section-descr',
              'role': 'status'
            }, E('em', {}, emptyCell.textContent.trim()));
            emptyRow.remove();
            tableWrap.parentNode.insertBefore(emptyState, tableWrap.nextSibling);
          }
        }
        table.querySelectorAll('tbody tr').forEach(function(tr){
          if (isCustomSources && tr.classList.contains('placeholder')) return;
          Array.prototype.forEach.call(tr.children, function(td, i){
            if (!td.classList.contains('td') || td.getAttribute('data-title')) return;
            td.setAttribute('data-title', heads[i] || (i === heads.length - 1 ? _('Actions') : _('Value')));
          });
        });
      });
      return node;
    }), utils.FOOTER_OPTIONS); };
    return m.render();
  }
});
