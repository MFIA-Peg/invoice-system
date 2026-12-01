(function(global){
'use strict';
const C=global.PEDashboardContext||global.PETrialContext;
let context,error='',initialized=false,selection=null,metric='',financialToken=0,detailRows=[];
const financialMetrics={'Overdue Receivables':'overdue','Collectible Excluding Overdue':'collectible','Actual Cash Collections':'actual','Expected Cash Collections':'expected','Advances Received':'advances',
 'Billing Incl VAT':'billed','Collections':'collections','Net Collectible':'net_collectible',
 'Pending Approval':'pending','Sent to Verification':'verification','Retention':'retention','Draft':'draft'};
const comparisonKinds={'Invoice Status Comparison':'invoice','Due Status Comparison':'due','Collection Status Comparison':'collection'};
try{context=C.readContext();}catch(e){error=e.message;}
const el=id=>document.getElementById(id),text=v=>String(v??''),esc=v=>text(v).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function option(id,value){const select=el(id);if(!select)return;const source=select.dataset.filterSource&&el(select.dataset.filterSource);if(source&&!Array.from(source.querySelectorAll('option')).some(o=>o.value===value))source.append(new Option(value,value));if(!Array.from(select.options||[]).some(o=>o.value===value))select.add(new Option(value,value));select.value=value;}
function mount(){if(!context)return;
 if(!el('fInvoiceStatus')){const field=document.createElement('div');field.className='field';field.innerHTML='<label for="fInvoiceStatus">Invoice Status</label><select id="fInvoiceStatus"><option value="">All invoice statuses</option></select>';document.querySelector('.filters').append(field);for(const status of [...new Set([...PEAnnual.records().invoices.map(i=>PEAnnual.isBadDebt(i)?'Bad Debit':text(i.status).trim()).filter(Boolean),'Bad Debit'])])el('fInvoiceStatus').add(new Option(status,status));el('fInvoiceStatus').oninput=()=>applyFilters();}
 if(!el('returnDashboard')){const row=document.createElement('div');row.className='report-return-row';row.innerHTML='<a id="returnDashboard" class="report-icon-button" title="Return to Dashboard" aria-label="Return to Dashboard">↩</a><span id="dashboardContextSummary" class="muted"></span>';document.querySelector('.top').append(row);}
 el('returnDashboard').href=(C.dashboardUrl||C.trialUrl)(context.returnFilters);el('dashboardContextSummary').hidden=false;}

function filters(){return C.clean({company:el('fCompany').value,department:el('fDepartment').value,project:el('fProject').value,from:el('fFrom').value,to:el('fTo').value,dueFrom:el('fDueFrom').value,dueTo:el('fDueTo').value,invoiceStatus:el('fInvoiceStatus').value,paymentStatus:el('fStatus').value,attention:context.filters.attention,focus:context.filters.focus});}
function renderKpiReport(rows,filters){
 const invoiceIds=new Set(rows.filter(row=>row.id!=null).map(row=>text(row.id)));
 peKpiScope={profile:'reports',periodFrom:filters.from,periodTo:filters.to,retentionPeriodFrom:filters.from,retentionPeriodTo:filters.to,invoiceIds:[...invoiceIds]};
 const orderIds=new Set(rows.filter(row=>row.order_id!=null).map(row=>text(row.order_id)));
 const records=PEAnnual.records();
 fp.invoices=invoices.filter(invoice=>invoiceIds.has(text(invoice.id)));
 fp.pos=records.orders.filter(order=>orderIds.has(text(order.id)));
 const projectIds=new Set([...fp.invoices,...fp.pos].map(row=>text(row.project_id)));
 fp.projects=records.projects.filter(project=>projectIds.has(text(project.id)));
 render();
 const table=el('invoiceTable').querySelector('table');
 if(!table||!rows.length)return;
 const unlinked=rows.filter(row=>row.id==null);
 const contributions=invoiceAmounts();
 const headers=table.tHead.rows[0];
 const poIndex=[...headers.cells].findIndex(cell=>cell.textContent.trim()==='PO No.');
 const head=document.createElement('th');head.textContent='KPI Amount Incl VAT';
 headers.append(head);
 const body=table.tBodies[0];
 body.querySelector('[data-report-empty]')?.remove();
 for(const [index,row] of [...body.rows].entries()){
  const cell=row.insertCell();
  cell.className='num';
  cell.textContent=money(contributions.get(text(fp.invoices[index].id))||0);
 }
 for(const entry of unlinked){
  const row=body.insertRow();
  row.dataset.kpiOrderEntry='true';
  for(let index=0;index<headers.cells.length;index++)row.insertCell();
  const date=document.createElement('small');
  date.textContent=entry.event_date?' · '+entry.event_date:'';
  row.cells[0].append(document.createTextNode(entry.category),date);
  if(poIndex>=0)row.cells[poIndex].innerHTML=PEReportRecord.link('po',fp.pos.find(order=>text(order.id)===text(entry.order_id)),entry.po_no);
  const amount=row.cells[row.cells.length-1];
  amount.className='num';
  amount.textContent=money(entry.amount);
 }
 PEReportTotals.refresh(table);
}

function getFinancialRows(f,name){
 const token=++financialToken;
 detailRows=[];
 for(const id of ['kpis','invoiceTable','collectionTable','poTable','projectTable','customerTable'])el(id)?.replaceChildren();
 el('filterCount').textContent='Loading financial details…';
 PEKPIFilter.clear(false);
 const kind=comparisonKinds[name];
 const parameters=kind?{comparisonKind:kind,comparisonCategory:context.statusCategory,
  comparisonFrom:context.bucketFrom,comparisonTo:context.bucketTo,comparisonUndated:context.undated,comparisonOpening:context.opening,comparisonFutureRetention:context.futureRetention,comparisonIncludeRetention:context.includeRetention,comparisonChartScope:context.chartScope,comparisonChartOutside:context.chartOutside}:
  {financialMeasure:financialMetrics[name]};
 db.rpc('dashboard_summary_trial_v1',{p_filters:{...f,...parameters},p_group_metric:'billed'})
 .then(({data,error})=>{
  if(token!==financialToken)return;
  if(error)throw error;
  const search=el('fSearch').value.trim().toLowerCase(),order=el('fPO').value.trim();
  const source=kind?data.comparison?.rows:data.financial?.rows;
  const records=new Map(PEAnnual.records().invoices.map(invoice=>[text(invoice.id),invoice]));
  detailRows=(source||[]).filter(row=>(!row.id||!records.has(text(row.id))||PEReportState.matches(records.get(text(row.id))))&&(!order||row.po_no===order)&&
   (!search||[row.invoice_no,row.po_no,row.category].join(' ').toLowerCase().includes(search)));
  renderKpiReport(detailRows,f);
  el('filterCount').textContent=detailRows.length+' financial entries';
  const amount=PEAnnual.round(detailRows.reduce((total,row)=>total+Number(row.amount),0));
  el('dashboardContextSummary').textContent=name+(kind?' · '+context.statusCategory+(context.includeRetention?' · Invoices and Retention':'')+(context.opening?' · Opening Balance':context.futureRetention?(context.chartOutside?' · After Period':' · Future Retention'):''):'')+' · '+money(amount)+' · As of '+data.reportDate;
  showError('');
 }).catch(error=>{if(token===financialToken){showError(error.message||String(error));el('filterCount').textContent='Financial details unavailable';}});
}

function apply(){if(!context&&!error)return false;if(error){showError('Dashboard report filters could not be applied: '+error);for(const id of ['kpis','invoiceTable','collectionTable','poTable','projectTable','customerTable'])el(id)?.replaceChildren();return true;}
 mount();if(!initialized){const f=context.filters;for(const [id,key]of [['fCompany','company'],['fDepartment','department'],['fProject','project'],['fStatus','paymentStatus']])option(id,f[key]);for(const [id,key]of [['fFrom','from'],['fTo','to'],['fDueFrom','dueFrom'],['fDueTo','dueTo']])el(id).value=f[key];option('fInvoiceStatus',f.invoiceStatus);global.PEDateFilters?.refresh();PEKPIFilter.set(context.metric,'reports',false);initialized=true;}
 try{const f=filters();
 if(financialMetrics[context.metric]||comparisonKinds[context.metric]){getFinancialRows(f,context.metric);return true;}
 financialToken++;
 const derived=C.derive(PEAnnual.records(),f);
 metric=context.metric||PEKPIFilter.active()?.label||'';selection=C.select(derived,metric,context);global.PEReportState?.chooseContext(selection.invoices);if(global.PEReportState){const S=global.PEReportState,records=PEAnnual.records(),ids=new Set(records.invoices.filter(S.matches).map(i=>text(i.id))),orders=new Set(records.orders.filter(S.orderMatches).map(p=>text(p.id)));selection={...selection,invoices:selection.invoices.filter(S.matches),orders:selection.orders.filter(S.orderMatches),projects:selection.projects.filter(S.projectMatches)};derived.scope={...derived.scope,recordState:S.value,invoiceIds:derived.scope.invoiceIds.filter(id=>ids.has(text(id))),advancePoIds:derived.scope.advancePoIds.filter(id=>orders.has(text(id))),orderScopeIds:derived.scope.orderScopeIds.filter(id=>orders.has(text(id)))};}
 const po=el('fPO').value.trim(),search=(el('fSearch').value||'').trim().toLowerCase(),selected=selection.invoices.filter(i=>{const order=PEAnnual.orderFor(i);return (!po||text(order?.po_no??i.po_no)===po)&&(!search||[i.invoice_no,i.po_no,i.project_name,i.description,i.status,order?.company,order?.department,order?.project_name].join(' ').toLowerCase().includes(search));});
 const orderIds=new Set(selected.map(i=>text(PEAnnual.orderFor(i)?.id)));fp.invoices=selected;fp.pos=selection.orders.filter(p=>(!po||text(p.po_no)===po)&&(!search||orderIds.has(text(p.id))||[p.po_no,p.project_name,p.company,p.department,p.notes].join(' ').toLowerCase().includes(search)));const projects=new Set(fp.pos.map(p=>text(p.project_id)).concat(selected.map(i=>text(PEAnnual.orderFor(i)?.project_id??i.project_id))));fp.projects=selection.projects.filter(p=>projects.has(text(p.id)));peKpiScope=derived.scope;peKpiBase=derived.rows.map(r=>r.i);render();
 el('filterCount').textContent=selected.length+' invoices · '+fp.pos.length+' POs · '+fp.projects.length+' projects';const ids=new Set(selected.map(i=>text(i.id))),receiptAmount=selection.receipts.filter(c=>ids.has(text(c.invoice_id))).reduce((n,c)=>n+Number(c.amount||0),0),posIds=new Set(fp.pos.map(p=>text(p.id)));let shownAmount=selected.reduce((n,i)=>n+(['Net Collectible','Overdue','Current Overdue','Due Invoice Overdue'].includes(metric)?PEAnnual.metrics(i).balance:metric==='Retention'?PEAnnual.metrics(i).retention:metric==='Due Invoice Collected'?PEAnnual.metrics(i).collected:!metric&&!PEAnnual.isIssued(i)?0:['Invoice Status by Issue Date','Payment Status by Issue Date','Billing Incl VAT','Invoiced Incl VAT'].includes(metric)?PEAnnual.billingMetrics(i).total:PEAnnual.metrics(i).total),0);
 if(metric==='Collections'||metric==='Actual Collection'||metric==='Due Invoice Collected')shownAmount=receiptAmount;else if(metric==='Due Invoice Collected'){const table=el('invoiceTable').querySelector('table');if(table){const index=Array.from(table.tHead.rows[0].cells).findIndex(c=>/^(Paid|Cumulative Paid)$/.test(c.textContent.trim()));if(index>=0)table.tHead.rows[0].cells[index].textContent='Collected Against Due Invoices';}}
 if(metric==='Advances Received')shownAmount=selection.advances.filter(a=>posIds.has(text(a.po_id))).reduce((n,a)=>n+Number(a.amount||0),0);else if(metric==='PO Value Incl VAT')shownAmount=fp.pos.reduce((n,p)=>n+PEAnnual.orderGross(p),0);else if(metric==='Open PO Balance Incl VAT')shownAmount=fp.pos.reduce((n,p)=>n+Math.max(0,PEAnnual.orderGross(p)-PEAnnual.records().invoices.filter(i=>text(PEAnnual.orderFor(i)?.id)===text(p.id)&&PEAnnual.isIssued(i)&&i.approval_date&&text(i.approval_date).slice(0,10)<=derived.snapshot.reportDate).reduce((v,i)=>v+PEAnnual.metrics(i).total,0)),0);
 const summary=(metric||'Matching invoices')+(context.statusCategory?' · '+context.statusCategory:'')+' · '+money(shownAmount)+(f.focus?' · Charts: '+C.names[f.focus]:'');el('dashboardContextSummary').textContent=summary+(context.bucketFrom||context.bucketTo?' · '+(context.bucketFrom||'Beginning')+' to '+(context.bucketTo||'No end date'):'');showError('');
 if(metric==='Collections'||metric==='Actual Collection'||metric==='Due Invoice Collected'){const sums=new Map();for(const c of selection.receipts)sums.set(text(c.invoice_id),(sums.get(text(c.invoice_id))||0)+Number(c.amount||0));for(const id of ['invoiceTable','collectionTable']){const table=el(id).querySelector('table');if(!table)continue;const index=Array.from(table.tHead.rows[0].cells).findIndex(c=>/^(Paid|Cumulative Paid)$/.test(c.textContent.trim())),items=id==='invoiceTable'?fp.invoices:fp.invoices.filter(i=>PEAnnual.isIssued(i)&&PEFinancialMetrics.metrics(i).outstanding>.005);if(index<0)throw Error('The collection column could not be identified.');table.tHead.rows[0].cells[index].textContent='Collections in Period';for(const [at,row]of Array.from(table.tBodies[0].rows).entries()){const invoice=items[at];if(invoice)row.cells[index].textContent=money(sums.get(text(invoice.id))||0);}global.PEReportTotals?.refresh(table);}}
 global.PESearchableSelects?.refresh();return true;
 }catch(e){showError(e.message||String(e));for(const id of ['kpis','invoiceTable','collectionTable','poTable','projectTable','customerTable'])el(id)?.replaceChildren();return true;}
}
function reset(){if(!context)return;context.metric='';context.statusCategory='';context.undated=false;context.opening=false;context.futureRetention=false;context.bucketFrom='';context.bucketTo='';context.filters.attention='';context.filters.focus='';el('fInvoiceStatus').value='';PEKPIFilter.clear(false);}
function invoiceAmounts(){
 if(!financialMetrics[context?.metric]&&!comparisonKinds[context?.metric])return null;
 const amounts=new Map();
 for(const row of detailRows){
  if(row.id==null)continue;
  const id=text(row.id);
  amounts.set(id,(amounts.get(id)||0)+Number(row.amount));
 }
 return amounts;
}
function exportCash(kind){
 if(financialMetrics[context?.metric]||comparisonKinds[context?.metric]){
  if(kind==='invoices'&&!detailRows.some(row=>row.id==null)&&!['Advances Received','Actual Cash Collections'].includes(context.metric))return false;
  if(kind!=='invoices'||!PEAccess.can('invoices','view'))return true;
  const byInvoice=new Map();
  const unlinked=[];
  for(const entry of detailRows){
   if(entry.id==null){unlinked.push([entry]);continue;}
   const id=text(entry.id);
   if(!byInvoice.has(id))byInvoice.set(id,[]);
   byInvoice.get(id).push(entry);
  }
  const groups=fp.invoices.map(invoice=>byInvoice.get(text(invoice.id))||[]).concat(unlinked);
  const indexes=global.PEReportColumns?.indexes('invoiceTable');
  const visible=indexes?indexes.map(index=>groups[index]||[]):groups;
  const ordered=[['Invoice No.','PO No.','Entry','Date','Amount Incl VAT'],
   ...visible.flat().map(row=>[row.invoice_no,row.po_no,row.category,row.event_date,row.amount])];
  const safe=value=>'"'+text(value).replace(/^[\s]*[=+@-]/,match=>"'"+match).replace(/"/g,'""')+'"';
  const csv='\uFEFF'+PEReportTotals.withTotals(ordered).map(row=>row.map(safe).join(',')).join('\r\n');
  const url=URL.createObjectURL(new Blob([csv],{type:'text/csv;charset=utf-8;'}));
  const anchor=document.createElement('a');
  anchor.href=url;anchor.download=(financialMetrics[context.metric]||comparisonKinds[context.metric])+'-details.csv';anchor.click();
  setTimeout(()=>URL.revokeObjectURL(url),1000);
  return true;
 }
 if(!context||!['Collections','Actual Collection','Due Invoice Collected'].includes(metric)||!['invoices','collections'].includes(kind))return false;if(!PEAccess.can(kind,'view'))return true;const source=kind==='invoices'?fp.invoices:fp.invoices.filter(i=>PEAnnual.isIssued(i)&&PEFinancialMetrics.metrics(i).outstanding>.005),order=global.PEReportColumns?.indexes(kind==='invoices'?'invoiceTable':'collectionTable'),visible=order?order.map(index=>source[index]).filter(Boolean):source,ids=new Set(visible.map(i=>text(i.id))),rank=new Map(visible.map((i,index)=>[text(i.id),index])),rows=[['Invoice No','Department','ERP Code','Collection Date','Collected Incl VAT','Payment Method','Reference No'],...selection.receipts.filter(c=>ids.has(text(c.invoice_id))).sort((a,b)=>rank.get(text(a.invoice_id))-rank.get(text(b.invoice_id))).map(c=>{const i=PEAnnual.records().invoices.find(i=>text(i.id)===text(c.invoice_id));return[i?.invoice_no,PEAnnual.orderFor(i)?.department||i?.department||'',PEAnnual.orderFor(i)?.erp_code||'',c.collection_date,c.amount,c.payment_method,c.reference_no];})],safe=v=>'"'+text(v).replace(/^[\s]*[=+@-]/,s=>"'"+s).replace(/"/g,'""')+'"',csv='\uFEFF'+PEReportTotals.withTotals(rows).map(r=>r.map(safe).join(',')).join('\r\n'),url=URL.createObjectURL(new Blob([csv],{type:'text/csv;charset=utf-8;'})),a=document.createElement('a');a.href=url;a.download='dashboard-collections.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);return true;}
global.PEDashboardReportContext={apply,reset,exportCash,invoiceAmounts};
})(window);