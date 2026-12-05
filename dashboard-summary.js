(function(global){
'use strict';
const db=supabase.createClient('https://hxhfjmtjibwkkbpakopt.supabase.co','sb_publishable_xdtW1wLuLjRUTs5z4MZEQA_H8hTEFi9'),C=PEDashboardContext,el=id=>document.getElementById(id),esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])),money=v=>new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',minimumFractionDigits:2,maximumFractionDigits:2}).format(Number(v||0));
const controls={company:'company',department:'department',project:'project',invoiceStatus:'invoiceStatus',paymentStatus:'paymentStatus',from:'fromDate',to:'toDate',dueFrom:'dueFromDate',dueTo:'dueToDate'};
let snapshot=null,request=0,timer,saved=null,ready=false;
function filters(){return C.clean({...Object.fromEntries(Object.entries(controls).map(([k,id])=>[k,el(id).value]))});}
function setOptions(id,values,label){const select=el(id),old=select.value,items=[...new Set(values.map(v=>String(v||'').trim()).filter(Boolean).concat(old?[old]:[]))].sort((a,b)=>a.localeCompare(b));select.replaceChildren(new Option('All '+label,''),...items.map(v=>new Option(v,v)));if(items.includes(old))select.value=old;}
function syncOptions(changed){if(!snapshot)return;const choices=snapshot.choices||[];if(changed==='company'&&el('department').value&&!choices.some(r=>(!el('company').value||r.customer===el('company').value)&&r.department===el('department').value))el('department').value='';if(['company','department'].includes(changed)&&el('project').value&&!choices.some(r=>(!el('company').value||r.customer===el('company').value)&&(!el('department').value||r.department===el('department').value)&&r.project===el('project').value))el('project').value='';const company=el('company').value;setOptions('company',choices.map(r=>r.customer),'customers');setOptions('department',choices.filter(r=>!company||r.customer===company).map(r=>r.department),'departments');setOptions('project',choices.filter(r=>(!el('company').value||r.customer===el('company').value)&&(!el('department').value||r.department===el('department').value)).map(r=>r.project),'projects');setOptions('invoiceStatus',[...(snapshot.invoiceStatuses||[]),'Bad Debit'],'invoice statuses');global.PESearchableSelects?.refresh();}
function applySaved(){if(!saved)return;for(const [key,id]of Object.entries(controls)){const value=saved[key]||'';if(el(id).tagName==='SELECT'&&!Array.from(el(id).options).some(o=>o.value===value))el(id).add(new Option(value,value));el(id).value=value;}saved=null;global.PESearchableSelects?.refresh();}
function link(f,label,text,extra={},className=''){return '<a class="'+className+'" href="'+esc(C.reportUrl(f,label,extra))+'">'+text+'</a>';}
function renderCards(snapshot,filters){
 const series=snapshot.comparison?.series||[];
 el('kpis').innerHTML=comparisonFamilies.map(family=>{
  const amounts=comparisonTotals(series,family.kind);
  const cards=family.labels.map(label=>{
   const invoices=amounts.get(label)||0,retention=family.kind==='due'?(amounts.get('Retention '+label)||0):0;
   const metric=family.name+' Status Comparison';
   const href=C.reportUrl(filters,metric,{statusCategory:label,includeRetention:family.kind==='due'});
   const card='<a class="kpi trial-card comparison-kpi" href="'+esc(href)+'"><span class="label"><span class="status-key" style="--series-color:'+statusColors[label]+'"></span>'
    +esc(label)+'</span><span class="value">'+esc(money((invoices+retention)/100))+'</span></a>';
   if(family.kind!=='due')return card;
   const breakdown=(name,amount,category)=>link(filters,metric,'<span class="label">'+name+'</span><span class="value">'+esc(money(amount/100))+'</span>',{statusCategory:category},'comparison-kpi retention-subset');
   const future=label==='Not Due'?series.filter(item=>item.kind==='due'&&item.month==='future_retention'&&item.label==='Retention '+label).reduce((sum,item)=>sum+Math.round(Number(item.amount)*100),0):0;
   return card+breakdown('Invoices',invoices,label)+breakdown('Retention',retention,'Retention '+label)
    +(future?link(filters,metric,'<span class="label">Of which: Future Retention</span><span class="value">'+esc(money(future/100))+'</span>',{statusCategory:'Retention '+label,futureRetention:true},'comparison-kpi retention-subset retention-future'):'');
  }).join('');
  const retentionTotal=family.kind==='due'?['Retention Not Due','Retention Due','Retention Overdue'].reduce((total,label)=>total+(amounts.get(label)||0),0):0;
  const retentionCard=family.kind==='due'?link(filters,'Due Status Comparison','<span class="label">Retention</span><span class="value">'+esc(money(retentionTotal/100))+'</span>',{statusCategory:'Retained'},'kpi trial-card comparison-kpi'):'';
  const opening=family.kind==='due'?series.filter(item=>item.kind==='due'&&item.month==='opening'&&item.label.startsWith('Retention ')).reduce((sum,item)=>sum+Math.round(Number(item.amount)*100),0):0;
  const retentionCards=opening?link(filters,'Due Status Comparison','<span class="label">Opening Retention</span><span class="value">'+esc(money(opening/100))+'</span>',{statusCategory:'Retained',opening:true},'kpi trial-card comparison-kpi'):'';
  return '<section class="comparison-kpi-family"><h3>'+esc(family.name)+' status</h3><div class="comparison-kpi-cards">' +cards+retentionCard+retentionCards+'</div></section>';
 }).join('');
}
function renderAlerts(s,f){
 const reports={draftDue:'Overdue Drafts',verification:'Sent to Verification',draftFuture:'Scheduled Drafts',waiting:'Pending Approval',overdue:'Overdue'};
 el('invoiceAlerts').innerHTML=s.alerts.filter(a=>reports[a.key]).map(a=>link(f,reports[a.key],
  '<span class="alert-heading"><strong>'+esc(a.key==='overdue'?'Overdue collection':reports[a.key])+'</strong><span class="alert-count">'+a.count+'</span></span><span class="alert-value">'+esc(money(a.amount))+'</span>',
  {},'invoice-alert')).join('');
}
const chartNumber=new Intl.NumberFormat('en',{notation:'compact',maximumFractionDigits:2});
const chartMonth=new Intl.DateTimeFormat('en',{month:'short',timeZone:'UTC'});
const chartDay=new Intl.DateTimeFormat('en',{day:'numeric',month:'short',timeZone:'UTC'});
const statusColors={'Not Issued':'#475569','Sent to Verification':'#7e22ce','Not Approved':'#c2410c','Approved':'#1d4ed8',
 'Not Due':'#1d4ed8','Due':'#b77907','Overdue':'#b91c1c','Retained':'#7c3aed','Retention Not Due':'#7c3aed','Retention Due':'#a16207','Retention Overdue':'#9f1239',
 'Collected':'#047857','Not Collected':'#334155'};
const comparisonFamilies=[
 {kind:'invoice',name:'Invoice',labels:['Not Issued','Sent to Verification','Not Approved','Approved']},
 {kind:'due',name:'Due',labels:['Not Due','Due','Overdue']},
 {kind:'collection',name:'Collection',labels:['Collected','Not Collected','Overdue']}
];
function comparisonTotals(series,kind){
 const amounts=new Map();
 for(const row of series)if(row.kind===kind){
  amounts.set(row.label,(amounts.get(row.label)||0)+Math.round(Number(row.amount)*100));
 }
 return amounts;
}
function chartStatus(kind,label){
 return kind==='due'&&label.startsWith('Retention ')?label.slice('Retention '.length):label;
}
function chartTotals(series,kind){
 return comparisonTotals(series.map(row=>({...row,label:chartStatus(row.kind,row.label)})),kind);
}
function renderTotalsRing(panel,family,amounts,filters){
 const total=family.labels.reduce((sum,label)=>sum+(amounts.get(label)||0),0);
 const radius=42,track=2*Math.PI*radius;
 let offset=0;
 const route=label=>C.reportUrl(filters,family.name+' Status Comparison',{statusCategory:label,includeRetention:family.kind==='due'});
 const segments=family.labels.map(label=>{
  const amount=amounts.get(label)||0;
  if(amount<=0||!total)return '';
  const length=track*amount/total,start=offset;
  offset+=length;
  const detail=label+' · '+money(amount/100);
  return '<a href="'+esc(route(label))+'" aria-label="'+esc(detail)+'"><title>'+esc(detail)+'</title>'
   +'<circle cx="60" cy="60" r="'+radius+'" stroke="'+statusColors[label]+'" stroke-dasharray="'+length+' '+(track-length)
   +'" stroke-dashoffset="'+(-start)+'" transform="rotate(-90 60 60)"/></a>';
 }).join('');
 const legend=family.labels.map(label=>{
  const amount=amounts.get(label)||0;
  const content='<span class="status-key" style="--series-color:'+statusColors[label]+'"></span><span>'+esc(label)+'</span><b>'+esc(chartNumber.format(amount/100))+'</b>';
  return '<li>'+(amount?'<a href="'+esc(route(label))+'" title="'+esc(money(amount/100))+'">'+content+'</a>':'<span class="ring-zero">'+content+'</span>')+'</li>';
 }).join('');
 panel.innerHTML='<div class="total-ring"><svg viewBox="0 0 120 120" aria-label="'+esc(family.name+' total '+money(total/100))+'">'
  +'<circle cx="60" cy="60" r="'+radius+'" stroke="#e2e8f0"/>'+segments
  +'<a class="total-ring-drill" href="'+esc(C.reportUrl(filters,family.name+' Status Comparison',{statusCategory:'All statuses'}))+'" aria-label="'+esc('View '+family.name.toLowerCase()+' total details: '+money(total/100))+'">'
  +'<circle class="total-ring-hit" cx="60" cy="60" r="32" fill="transparent" stroke="none"/>'
  +'<text x="60" y="60" class="total-ring-center">'+esc(chartNumber.format(total/100))+'</text>'
  +'<text x="60" y="72" class="total-ring-unit">SAR</text></a></svg><ul class="total-ring-legend">'+legend+'</ul></div>';
}
function renderStatusCharts(snapshot,filters,options={}){
 const comparison=snapshot.comparison||{},series=comparison.series||[], daily=comparison.granularity==='day',weekly=comparison.granularity==='week',yearly=comparison.granularity==='year',compare=comparison.granularity==='compare',shortRange=daily||weekly;
 el('comparisonHeading').textContent=daily?'Daily comparison':weekly?'Weekly comparison':yearly?'Yearly comparison':compare?'Same period by year':'Monthly comparison';
 const chartTypes=comparisonFamilies.flatMap(family=>[true,false].map(monthly=>({
  ...family,monthly,id:(monthly?'monthly':'total')+family.name+'Status',metric:family.name+' Status Comparison'
 })));
 for(const {id,kind,monthly,metric,labels} of chartTypes){
  const panel=el(id),groups=new Map();
  if(!monthly){renderTotalsRing(panel,{kind,name:metric.split(' ')[0],labels},chartTotals(options.original?.series||series,kind),filters);continue;}
  for(const row of series){
   if(row.kind!==kind)continue;
   const key=row.month;
   if(!groups.has(key))groups.set(key,new Map());
   const amounts=groups.get(key);
   const label=chartStatus(kind,row.label);
   amounts.set(label,(amounts.get(label)||0)+Math.round(Number(row.amount)*100));
  }
  if(!compare&&comparison.start&&comparison.end){
   let point=shortRange?comparison.start:yearly?comparison.start.slice(0,4)+'-01-01':comparison.start.slice(0,7)+'-01';
   for(;point<=comparison.end;point=shortRange?stepChartDate(point,weekly?7:1):shiftChartDate(point,yearly?12:1)){
    const key=shortRange?point:point.slice(0,yearly?4:7);
    if(!groups.has(key))groups.set(key,new Map());
   }
   const rank=key=>key==='opening'?0:key==='undated'?2:key==='future_retention'||key==='future_open'?3:1;
   const sorted=[...groups].sort(([a],[b])=>rank(a)-rank(b)||a.localeCompare(b));
   groups.clear();for(const [key,amounts]of sorted)groups.set(key,amounts);
  }
  if(compare)for(let i=0;i<comparison.periods.length;i++)if(!groups.has('period:'+i))groups.set('period:'+i,new Map());
  if(compare){const sorted=[...groups].sort(([a],[b])=>a.localeCompare(b));groups.clear();for(const [key,amounts]of sorted)groups.set(key,amounts);}
  if(!groups.size){panel.innerHTML='<p class="status-chart-note">No matching invoices in this period.</p>';continue;}
  const color=label=>statusColors[label];
  const maxValue=Math.max(1,...[...groups.values()].flatMap(amounts=>[...amounts.values()]));
  const step=Math.pow(10,Math.floor(Math.log10(maxValue/4)));
  const axisStep=Math.max(1,([1,2,2.5,5,10].find(value=>value*step>=maxValue/4)||10)*step);
  const legend='<ul class="status-legend" aria-label="Status legend">'+labels.map(label=>
   '<li><span class="status-key" style="--series-color:'+color(label)+'"></span>'+esc(label)+'</li>').join('')+'</ul>';
  const axis='<div class="status-axis" aria-label="Value in SAR">'+[4,3,2,1,0].map((n,index)=>'<span style="--tick:'+index+'">'+chartNumber.format(n*axisStep/100)+'</span>').join('')+'</div>';
  const spansYears=monthly&&new Set([...groups.keys()].filter(month=>month!=='undated'&&month!=='opening'&&month!=='future_retention').map(month=>month.slice(0,4))).size>1;
  const groupsHtml=[...groups.entries()].map(([month,amounts],index)=>{
   const period=compare?comparison.periods[Number(month.split(':')[1])]:comparison.periods?.[0];
   const annual=yearly&&/^\d{4}$/.test(month);
   const dateKey=/^\d{4}-\d{2}(?:-\d{2})?$/.test(month),bucketFrom=annual?month+'-01-01':dateKey?(shortRange?month:month+'-01'):'';
   const start=bucketFrom?new Date(bucketFrom+'T00:00:00Z'):null;
   const weekEnd=weekly&&start?new Date(start.getTime()+6*86400000).toISOString().slice(0,10):'';
   const monthEnd=annual?month+'-12-31':weekly?(weekEnd>comparison.end?comparison.end:weekEnd):daily?bucketFrom:start?new Date(Date.UTC(start.getUTCFullYear(),start.getUTCMonth()+1,0)).toISOString().slice(0,10):'';
   const bars=labels.map(label=>{
    if(!amounts.has(label))return '<span class="status-empty-slot" aria-hidden="true"></span>';
    const cents=amounts.get(label),height=Math.max(0,Math.min(100,25*cents/axisStep));
    const href=C.reportUrl(filters,metric,{statusCategory:label,includeRetention:kind==='due',filters:period,chartScope:true,chartOutside:options.outside,bucketFrom:compare?period?.from:bucketFrom,bucketTo:compare?period?.to:monthEnd,undated:month==='undated',opening:month==='opening',futureRetention:month==='future_retention'||month==='future_open'});
    const detail=(compare?period.from+' to '+period.to+' · ':month==='opening'?'Before Period · ':month==='future_open'?'After Period · ':month==='future_retention'?'Future Retention · ':month?month+' · ':'')+label+' · '+money(cents/100);
    return '<a class="status-column" href="'+esc(href)+'" title="'+esc(detail)+'" aria-label="'+esc(detail)+'">'
     +'<span class="status-bar" style="--bar-height:'+height+'%;--series-color:'+color(label)+'"></span></a>';
   }).join('');
   return '<div class="status-group"><div class="status-bars">'+bars+'</div>'
    +(compare?'<span class="status-month" title="'+esc(period.from+' to '+period.to)+'">'+esc(period.from.slice(0,4))+'</span>':start?'<span class="status-month" title="'+esc(month)+'">'+esc(annual?month:shortRange?chartDay.format(start):chartMonth.format(start)+(spansYears&&(index===0||start.getUTCMonth()===0)?' '+month.slice(2,4):''))+'</span>':month==='opening'?'<span class="status-month" title="Opening Balance">Opening</span>':month==='future_open'?'<span class="status-month" title="After Period">After</span>':month==='future_retention'?'<span class="status-month" title="Future Retention">Future</span>':month==='undated'?'<span class="status-month">Undated</span>':'')+'</div>';
  }).join('');
  panel.innerHTML=legend+'<div class="status-chart-body">'+axis+'<div class="status-groups'+(daily?' status-groups-daily':'')+'" style="--group-count:'+groups.size+'">'
   +groupsHtml+'</div></div><p class="status-chart-value">SAR · Select a column for details</p>';
  const value=panel.querySelector('.status-chart-value');
  const show=event=>{const column=event.target.closest('.status-column');if(column)value.textContent=column.title;};
  panel.onmouseover=show;
  panel.querySelectorAll('.status-column').forEach(column=>{column.onfocus=show;});
 }
}
function shiftChartDate(day,months){
 const [year,month,date]=day.split('-').map(Number), target=new Date(Date.UTC(year,month-1+months,1));
 const max=new Date(Date.UTC(target.getUTCFullYear(),target.getUTCMonth()+1,0)).getUTCDate();
 target.setUTCDate(Math.min(date,max));
 return target.toISOString().slice(0,10);
}
function stepChartDate(day,days){
 return new Date(Date.parse(day+'T00:00:00Z')+days*86400000).toISOString().slice(0,10);
}
function chartRange(f,today){
 const from=f.from||(f.to?'':f.dueFrom),to=f.to||(f.from?'':f.dueTo);
 const first=from||(to?stepChartDate(shiftChartDate(to,-3),1):today);
 return {from:first,to:to||stepChartDate(shiftChartDate(first,3),-1)};
}
let chartRequest=0;
async function loadCharts(base,filters){
 const token=++chartRequest,summaryRequest=request,mode=el('comparisonMode').value;
 const today=base.asOf||new Intl.DateTimeFormat('en-CA',{year:'numeric',month:'2-digit',day:'2-digit',timeZone:'Asia/Riyadh'}).format(new Date());
 const interval=chartRange(filters,today),compare=mode==='compare',outside=!Object.values(filters).some(Boolean);
 const periods=compare?[0,-12,-24].map(shift=>({from:shiftChartDate(interval.from,shift),to:shiftChartDate(interval.to,shift)})):[interval];
 el('comparisonRange').textContent='Loading chart data…';
 try{
  const summaries=await Promise.all(periods.map(period=>db.rpc('dashboard_summary_trial_v1',{p_filters:{...filters,...period,comparisonChartScope:true,comparisonChartOutside:outside&&!compare,comparisonMode:compare?'period':mode},p_group_metric:C.metricFor(filters)})));
  if(token!==chartRequest||summaryRequest!==request)return;
  for(const summary of summaries)if(summary.error)throw summary.error;
  const first=summaries[0].data.comparison;
  const comparison=compare?{granularity:'compare',periods,series:summaries.flatMap((summary,index)=>(summary.data.comparison.series||[]).filter(r=>r.month==='period').map(r=>({...r,month:'period:'+index})))}:{...first,periods};
  el('comparisonRange').textContent=interval.from+' to '+interval.to;
  renderStatusCharts({comparison},filters,{outside:outside&&!compare,original:base.comparison});
 }catch(error){
  if(token===chartRequest&&summaryRequest===request){
   el('comparisonRange').textContent='Unable to load charts: '+(error.message||error);
   for(const id of ['monthlyInvoiceStatus','monthlyDueStatus','monthlyCollectionStatus'])el(id).replaceChildren();
  }
 }
}
function setBusy(busy){el('refreshButton').disabled=busy;for(const panel of document.querySelectorAll('.trial-results')){panel.hidden=busy;panel.setAttribute('aria-busy',String(busy));}if(busy)el('kpis').textContent='Loading financial summary...';el('dashboardExport').disabled=busy;}
async function loadSummary(){clearTimeout(timer);const token=++request,start=performance.now();let f;try{f=filters();el('dashboardFilterError').textContent='';}catch(e){setBusy(true);el('refreshButton').disabled=false;el('dashboardFilterError').textContent=e.message;return;}setBusy(true);el('status').textContent='Loading summary...';try{const {data,error}=await db.rpc('dashboard_summary_trial_v1',{p_filters:f,p_group_metric:C.metricFor(f)});if(token!==request)return;if(error)throw error;snapshot=data;syncOptions();renderCards(data,f);renderAlerts(data,f);void loadCharts(data,f);sessionStorage.setItem('peDashboardFiltersV2',JSON.stringify(f));history.replaceState(null,'',C.dashboardUrl(f));setBusy(false);el('status').textContent='Loaded in '+((performance.now()-start)/1000).toFixed(2)+' s · '+(data.allPeriods?'All activity dates for matching due dates':f.from||f.to?(f.from||'Beginning')+' to '+(f.to||'No end date'):data.year)+' · Select a KPI or column for report details.';global.PESearchableSelects?.refresh();}catch(e){if(token!==request)return;setBusy(true);el('refreshButton').disabled=false;el('dashboardFilterError').textContent='Unable to load the summary: '+(e.message||e)+'. Refresh the page or open Reports.';el('status').textContent='No stale results are displayed.';}}
function schedule(e){if(!ready)return;syncOptions(e.target.id);clearTimeout(timer);request++;setBusy(true);timer=setTimeout(loadSummary,160);}
global.clearFilters=function(){for(const id of Object.values(controls))el(id).value='';syncOptions();loadSummary();};global.openReport=function(){try{location.href=C.reportUrl(filters());}catch(e){el('dashboardFilterError').textContent=e.message;}};global.loadSummary=loadSummary;global.logoutUser=async()=>{const {error}=await db.auth.signOut();if(error){el('dashboardFilterError').textContent=error.message;return;}sessionStorage.clear();location.replace('login.html');};
for(const id of Object.values(controls))for(const event of ['input','change'])el(id).addEventListener(event,schedule);;
async function initialize(){try{const raw=new URLSearchParams(location.search).get('state')||sessionStorage.getItem('peDashboardFiltersV2')||sessionStorage.getItem('peSummaryTrialFiltersV1')||sessionStorage.getItem('peDashboardBeforeTrialFiltersV1');if(raw)saved=C.clean(JSON.parse(raw));applySaved();const {data:{session},error}=await db.auth.getSession();if(error||!session){location.replace('login.html');return;}const access=await PEAccess.load(db);sessionStorage.setItem('pe_login_verified','true');el('usersLink').hidden=!access.manager;el('signedInUser').textContent='Signed in: '+(sessionStorage.getItem('pe_full_name')||sessionStorage.getItem('pe_username')||'User');ready=true;await loadSummary();}catch(e){el('dashboardFilterError').textContent=e.message;}}
el('comparisonMode').addEventListener('change',()=>{if(snapshot)void loadCharts(snapshot,filters());});
global.PEDashboardSummary={filters,load:loadSummary,get snapshot(){return snapshot;}};initialize();
})(window);