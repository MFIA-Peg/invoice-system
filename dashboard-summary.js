(function(global){
'use strict';
const db=supabase.createClient('https://hxhfjmtjibwkkbpakopt.supabase.co','sb_publishable_xdtW1wLuLjRUTs5z4MZEQA_H8hTEFi9'),C=PEDashboardContext,el=id=>document.getElementById(id),esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])),money=v=>new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',minimumFractionDigits:2,maximumFractionDigits:2}).format(Number(v||0));
const controls={company:'company',department:'department',project:'project',invoiceStatus:'invoiceStatus',paymentStatus:'paymentStatus',from:'fromDate',to:'toDate',dueFrom:'dueFromDate',dueTo:'dueToDate'};
let snapshot=null,request=0,timer,attention='',focus='',saved=null,ready=false;
function filters(){return C.clean({...Object.fromEntries(Object.entries(controls).map(([k,id])=>[k,el(id).value])),attention,focus});}
function setOptions(id,values,label){const select=el(id),old=select.value,items=[...new Set(values.map(v=>String(v||'').trim()).filter(Boolean).concat(old?[old]:[]))].sort((a,b)=>a.localeCompare(b));select.replaceChildren(new Option('All '+label,''),...items.map(v=>new Option(v,v)));if(items.includes(old))select.value=old;}
function syncOptions(changed){if(!snapshot)return;const choices=snapshot.choices||[];if(changed==='company'&&el('department').value&&!choices.some(r=>(!el('company').value||r.customer===el('company').value)&&r.department===el('department').value))el('department').value='';if(['company','department'].includes(changed)&&el('project').value&&!choices.some(r=>(!el('company').value||r.customer===el('company').value)&&(!el('department').value||r.department===el('department').value)&&r.project===el('project').value))el('project').value='';const company=el('company').value;setOptions('company',choices.map(r=>r.customer),'customers');setOptions('department',choices.filter(r=>!company||r.customer===company).map(r=>r.department),'departments');setOptions('project',choices.filter(r=>(!el('company').value||r.customer===el('company').value)&&(!el('department').value||r.department===el('department').value)).map(r=>r.project),'projects');setOptions('invoiceStatus',[...(snapshot.invoiceStatuses||[]),'Bad Debits'],'invoice statuses');global.PESearchableSelects?.refresh();}
function applySaved(){if(!saved)return;for(const [key,id]of Object.entries(controls)){const value=saved[key]||'';if(el(id).tagName==='SELECT'&&!Array.from(el(id).options).some(o=>o.value===value))el(id).add(new Option(value,value));el(id).value=value;}attention=saved.attention||'';focus=saved.focus||'';saved=null;global.PESearchableSelects?.refresh();}
function link(f,label,text,extra={},className=''){return '<a class="'+className+'" href="'+esc(C.reportUrl(f,label,extra))+'">'+text+'</a>';}
function renderCards(s,f){const t=s.totals,n=s.counts,specs=[['Billing Incl VAT','billed','Approval date'],['Collections','collections','Collection date · excludes advances'],['Advances Received','advances','Payment date'],['Net Collectible','collectible','Due date · excludes retention and allocated advances'],['Pending Approval','pending','Current waiting invoices · all dates'],['Retention','retention','All issued and approved invoices · no financial-period restriction'],['Draft','draft','Invoice date through '+s.asOf]];
 el('kpis').innerHTML=specs.map(([label,key,basis])=>{const detail=key==='billed'?'Ex VAT '+money(t.billedNet)+' · VAT '+money(t.billedVat):key==='retention'?'Overdue '+money(t.overdueRetention):'',hint=label+' · '+money(t[key])+' · '+n[key]+(key==='advances'?' payments':' invoices')+' · '+basis+(detail?' · '+detail:'');const sub=key==='billed'?'<span>Ex VAT '+esc(money(t.billedNet).replace('SAR','').trim())+'</span><span>VAT '+esc(money(t.billedVat).replace('SAR','').trim())+'</span>':key==='retention'?'Overdue '+esc(money(t.overdueRetention).replace('SAR','').trim()):'';
 return '<button type="button" class="kpi summary-card" data-summary-key="'+key+'" aria-pressed="'+(focus===key)+'" title="'+esc(hint)+'" aria-label="'+esc(hint)+'"><span class="label"><span>'+label+'</span><span class="summary-count">'+n[key]+'</span></span><span class="value">'+esc(money(t[key]))+'</span>'+(sub?'<span class="summary-detail">'+sub+'</span>':'')+'</button>';}).join('');
 el('kpis').querySelectorAll('[data-summary-key]').forEach(button=>button.onclick=()=>{focus=focus===button.dataset.summaryKey?'':button.dataset.summaryKey;attention='';loadSummary();});
}
function renderAlerts(s,f){const specs={draftDue:'Overdue drafts',draftToday:'Drafts due today',draftFuture:'Scheduled drafts',waiting:'Awaiting approval',overdue:'Overdue collection'};const draftReports={draftDue:'Overdue Drafts',draftToday:'Drafts Due Today',draftFuture:'Scheduled Drafts'};el('invoiceAlerts').innerHTML=s.alerts.map(a=>draftReports[a.key] ? link(f,draftReports[a.key],'<span class="alert-heading"><strong>'+specs[a.key]+'</strong><span class="alert-count">'+a.count+'</span></span><span class="alert-value">'+esc(money(a.amount))+'</span>',{filters:{attention:'',focus:''}},'invoice-alert') : '<button type="button" class="invoice-alert" data-attention="'+a.key+'" aria-pressed="'+(attention===a.key)+'" title="'+esc(specs[a.key]+' · '+a.count+' invoices · Current unresolved queue')+'"><span class="alert-heading"><strong>'+specs[a.key]+'</strong><span class="alert-count">'+a.count+'</span></span><span class="alert-value">'+esc(money(a.amount))+'</span></button>').join('');el('invoiceAlerts').querySelectorAll('[data-attention]').forEach(button=>button.onclick=()=>{attention=attention===button.dataset.attention?'':button.dataset.attention;focus='';loadSummary();});}
function renderGroups(s,f){const metric=C.names[s.groupMetric],labels={department:'Departments',company:'Customers',project:'Projects'};el('trialGroupNote').textContent='Same upper filters · '+metric+' · Select a group to open its details.';el('trialGroupGrid').innerHTML=Object.entries(labels).map(([key,title])=>{const rows=s.groups.filter(g=>g.dimension===key),max=Math.max(1,...rows.map(g=>Math.abs(g.amount))),total=rows.reduce((n,g)=>n+g.amount,0);return '<article class="trial-group"><h3>'+title+'</h3><p class="muted">'+esc(money(total))+' · '+rows.length+' groups</p><div class="trial-group-list">'+rows.map(g=>link(f,metric,'<span>'+esc(g.label)+'</span><span class="trial-track"><span style="width:'+Math.abs(g.amount)/max*100+'%"></span></span><b>'+esc(money(g.amount))+'</b>',{filters:{[key]:g.label}},'trial-group-row')).join('')+(rows.length?'':'<p class="muted">No matching amounts.</p>')+'</div></article>';}).join('');}
function chart(id,items,f){const max=Math.max(1,...items.map(i=>Math.abs(i[1])));el(id).innerHTML=items.map(([label,value,target,report])=>link(f,target,'<span>'+esc(label)+'</span><span class="trial-track"><span style="width:'+Math.abs(value)/max*100+'%"></span></span><b>'+esc(money(value))+'</b>',{report:report||'invoices'},'trial-chart-row')).join('');}
function renderCashIndicators(snapshot,filters){
 const financial=snapshot.financial;
 const panel=el('financialIndicators');
 if(!financial){panel.replaceChildren();return;}
 const names={overdue:'Overdue Receivables',collectible:'Collectible Excluding Overdue',actual:'Actual Cash Collections',expected:'Expected Cash Collections'};
 panel.innerHTML=Object.entries(names).map(([key,label])=>{
  const value=financial.summary[key]||{amount:0,count:0};
  return link(filters,label,'<span class="label">'+esc(label)+'</span><span class="value">'+esc(money(value.amount))+'</span><span class="summary-detail">'+value.count+' entries</span>',{filters:{focus:''}},'kpi trial-card');
 }).join('');
 el('financialAsOf').textContent=financial.historicalUnavailable?'Historical balances require collection access.':'Balances as of '+snapshot.reportDate+'. Cash totals use dated collections. Historical balances use available dated receipts; undated retention releases are excluded from dated cash reporting.';
}

const chartNumber=new Intl.NumberFormat('en',{notation:'compact',maximumFractionDigits:2});
const chartMonth=new Intl.DateTimeFormat('en',{month:'short',timeZone:'UTC'});
const statusColors={
 'Approved':'#2563eb','Completed':'#0f766e','Draft':'#64748b','Waiting For Approval':'#b45309',
 'Overdue':'#bc2546','Paid':'#0f766e','Partially Paid':'#2563eb','Unpaid':'#b45309','Retention':'#7c3aed',
 'Retention Only':'#7c3aed','Bad Debits':'#be123c','Unspecified':'#475569'
};
function renderStatusCharts(snapshot,filters){
 const series=snapshot.statusSeries||[];
 const chartTypes=[
  {id:'monthlyInvoiceStatus',kind:'invoice',monthly:true,metric:'Invoice Status by Issue Date'},
  {id:'monthlyPaymentStatus',kind:'payment',monthly:true,metric:'Payment Status by Issue Date'},
  {id:'totalInvoiceStatus',kind:'invoice',monthly:false,metric:'Invoice Status by Issue Date'},
  {id:'totalPaymentStatus',kind:'payment',monthly:false,metric:'Payment Status by Issue Date'}
 ];
 for(const {id,kind,monthly,metric} of chartTypes){
  const panel=el(id),groups=new Map();
  for(const row of series){
   if(row.kind!==kind)continue;
   const key=monthly?row.month:'';
   if(!groups.has(key))groups.set(key,new Map());
   const amounts=groups.get(key);
   amounts.set(row.label,(amounts.get(row.label)||0)+Math.round(Number(row.amount)*100));
  }
  if(!groups.size){panel.innerHTML='<p class="status-chart-note">No matching invoices in this period.</p>';continue;}
  const labels=[...new Set([...groups.values()].flatMap(amounts=>[...amounts.keys()]))].sort();
  const palette=['#0369a1','#4d7c0f','#a21caf','#0e7490','#334155'];
  const color=label=>Object.hasOwn(statusColors,label)?statusColors[label]:palette[labels.indexOf(label)%palette.length];
  const maxValue=Math.max(1,...[...groups.values()].flatMap(amounts=>[...amounts.values()]));
  const step=Math.pow(10,Math.floor(Math.log10(maxValue/4)));
  const axisStep=Math.max(1,([1,2,2.5,5,10].find(value=>value*step>=maxValue/4)||10)*step);
  const legend='<ul class="status-legend" aria-label="Status legend">'+labels.map(label=>
   '<li><span class="status-key" style="--series-color:'+color(label)+'"></span>'+esc(label)+'</li>').join('')+'</ul>';
  const axis='<div class="status-axis" aria-label="Value in SAR">'+[4,3,2,1,0].map((n,index)=>'<span style="--tick:'+index+'">'+chartNumber.format(n*axisStep/100)+'</span>').join('')+'</div>';
  const spansYears=monthly&&new Set([...groups.keys()].map(month=>month.slice(0,4))).size>1;
  const groupsHtml=[...groups.entries()].map(([month,amounts],index)=>{
   const start=month?new Date(month+'-01T00:00:00Z'):null;
   const monthEnd=start?new Date(Date.UTC(start.getUTCFullYear(),start.getUTCMonth()+1,0)).toISOString().slice(0,10):'';
   const bars=labels.map(label=>{
    if(!amounts.has(label))return '<span class="status-empty-slot" aria-hidden="true"></span>';
    const cents=amounts.get(label),height=Math.max(0,Math.min(100,25*cents/axisStep));
    const href=C.reportUrl(filters,metric,{statusCategory:label,bucketFrom:month?month+'-01':'',bucketTo:monthEnd});
    const detail=(month?month+' · ':'')+label+' · '+money(cents/100);
    return '<a class="status-column" href="'+esc(href)+'" title="'+esc(detail)+'" aria-label="'+esc(detail)+'">'
     +'<span class="status-bar" style="--bar-height:'+height+'%;--series-color:'+color(label)+'"></span></a>';
   }).join('');
   const totals=!monthly?'<div class="status-totals">'+labels.map(label=>'<span title="'+esc(label)+'">'+chartNumber.format(amounts.get(label)/100)+'</span>').join('')+'</div>':'';
   return '<div class="status-group"><div class="status-bars">'+bars+'</div>'
    +(start?'<span class="status-month" title="'+esc(month)+'">'+esc(chartMonth.format(start)+(spansYears&&(index===0||start.getUTCMonth()===0)?' '+month.slice(2,4):''))+'</span>':totals)+'</div>';
  }).join('');
  panel.innerHTML=legend+'<div class="status-chart-body '+(monthly?'':'status-total')+'">'+axis+'<div class="status-groups" style="--group-count:'+groups.size+'">'
   +groupsHtml+'</div></div><p class="status-chart-value">SAR · Select a column for details</p>';
  const value=panel.querySelector('.status-chart-value');
  const show=event=>{const column=event.target.closest('.status-column');if(column)value.textContent=column.title;};
  panel.onmouseover=show;
  panel.querySelectorAll('.status-column').forEach(column=>{column.onfocus=show;});
 }
}
function setBusy(busy){el('refreshButton').disabled=busy;for(const panel of document.querySelectorAll('.trial-results')){panel.hidden=busy;panel.setAttribute('aria-busy',String(busy));}if(busy)el('kpis').textContent='Loading financial summary...';el('dashboardExport').disabled=busy;}
async function loadSummary(){clearTimeout(timer);const token=++request,start=performance.now();let f;try{f=filters();el('dashboardFilterError').textContent='';}catch(e){setBusy(true);el('refreshButton').disabled=false;el('dashboardFilterError').textContent=e.message;return;}setBusy(true);el('status').textContent='Loading summary...';try{const {data,error}=await db.rpc('dashboard_summary_trial_v1',{p_filters:f,p_group_metric:C.metricFor(f)});if(token!==request)return;if(error)throw error;snapshot=data;syncOptions();renderCards(data,f);renderCashIndicators(data,f);renderAlerts(data,f);global.PEInvoiceDonuts?.render(data,f);renderGroups(data,f);renderStatusCharts(data,f);const chartValues=data.chartTotals||data.totals;chart('collectionChart',[['Collections',chartValues.collections,'Collections'],['Advances Received',chartValues.advances,'Advances Received']],f);chart('overdueChart',[['Net Collectible',chartValues.collectible,'Net Collectible'],['Retention',chartValues.retention,'Retention']],f);chart('poChart',[['PO Value Incl VAT · PO date',chartValues.periodPoValue,'PO Value Incl VAT','pos'],['Invoiced Incl VAT · approval date',chartValues.periodPoInvoiced,'Invoiced Incl VAT','pos'],['Open PO Balance Incl VAT',chartValues.periodPoRemaining,'Open PO Balance Incl VAT','pos']],f);sessionStorage.setItem('peDashboardFiltersV2',JSON.stringify(f));history.replaceState(null,'',C.dashboardUrl(f));setBusy(false);el('clearAttention').hidden=!(attention||focus);el('clearAttention').title='Clear Chart Selection';el('clearAttention').setAttribute('aria-label','Clear Chart Selection');el('status').textContent='Loaded in '+((performance.now()-start)/1000).toFixed(2)+' s · '+(data.allPeriods?'All activity dates for matching due dates':f.from||f.to?(f.from||'Beginning')+' to '+(f.to||'No end date'):data.year)+(focus?' · Charts: '+C.names[focus]:attention?' · Alert: '+attention:'')+' · Select a chart for report details.';global.PESearchableSelects?.refresh();}catch(e){if(token!==request)return;setBusy(true);el('refreshButton').disabled=false;el('dashboardFilterError').textContent='Unable to load the summary: '+(e.message||e)+'. Refresh the page or open Reports.';el('status').textContent='No stale results are displayed.';}}
function schedule(e){if(!ready)return;syncOptions(e.target.id);clearTimeout(timer);request++;setBusy(true);timer=setTimeout(loadSummary,160);}
global.clearFilters=function(){attention='';focus='';for(const id of Object.values(controls))el(id).value='';syncOptions();loadSummary();};global.openReport=function(){try{const f=filters();location.href=C.reportUrl(f,f.focus?C.names[f.focus]:f.attention==='waiting'?'Pending Approval':f.attention==='overdue'?'Overdue':f.attention?'Draft':'');}catch(e){el('dashboardFilterError').textContent=e.message;}};global.loadSummary=loadSummary;global.logoutUser=async()=>{const {error}=await db.auth.signOut();if(error){el('dashboardFilterError').textContent=error.message;return;}sessionStorage.clear();location.replace('login.html');};
for(const id of Object.values(controls))for(const event of ['input','change'])el(id).addEventListener(event,schedule);el('clearAttention').addEventListener('click',()=>{attention='';focus='';loadSummary();});
async function initialize(){try{const raw=new URLSearchParams(location.search).get('state')||sessionStorage.getItem('peDashboardFiltersV2')||sessionStorage.getItem('peSummaryTrialFiltersV1')||sessionStorage.getItem('peDashboardBeforeTrialFiltersV1');if(raw)saved=C.clean(JSON.parse(raw));applySaved();const {data:{session},error}=await db.auth.getSession();if(error||!session){location.replace('login.html');return;}const access=await PEAccess.load(db);sessionStorage.setItem('pe_login_verified','true');el('usersLink').hidden=!access.manager;el('signedInUser').textContent='Signed in: '+(sessionStorage.getItem('pe_full_name')||sessionStorage.getItem('pe_username')||'User');ready=true;await loadSummary();}catch(e){el('dashboardFilterError').textContent=e.message;}}
global.PEDashboardSummary={filters,load:loadSummary,get snapshot(){return snapshot;}};initialize();
})(window);