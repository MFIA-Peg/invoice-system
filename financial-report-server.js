/* Scoped standalone reports. Dashboard drill-down remains on its original path
   until contribution/date parity is independently validated. */
(function(){
'use strict';
if(new URLSearchParams(location.search).has('dashboard_context'))return;
window.PEStandaloneReport=true;PEAdvancePayments.setServerMode('reports');
const el=id=>document.getElementById(id);
const fields={fCompany:'company',fDepartment:'department',fProject:'project',fPO:'po',fInvoiceStatus:'state'};
const hosts={invoices:'invoiceTable',collections:'collectionTable',pos:'poTable',projects:'projectTable',customers:'customerTable'};
const moduleOf=k=>k==='pos'?'orders':k;
let active='invoices',ready=false,request=0,summaryRequest=0,timer,page=0,offsets=[0],afters=[null],result=null,summary=null,cashSummary=null;
const read=()=>({...Object.fromEntries(Object.entries(fields).map(([id,k])=>[k,el(id).value.trim()])),payment:el('fStatus').value,search:el('fSearch').value.trim(),from:el('fFrom').value,to:el('fTo').value,dueFrom:el('fDueFrom').value,dueTo:el('fDueTo').value,recordState:PEReportState.value,focus:PEKPIFilter.active()?.label||''});
const aging=globalThis.PECollectionsAging.create({db,host:el('collectionTable'),summaryHost:el('agingKpis'),filterCount:el('filterCount'),showError,onSummary:(s)=>{cashSummary=s;if(active==='collections'&&summary)renderSummary();}});
 const rpc=async(kind,filters,offset=0,limit=50,summary=false,after=null)=>{const {data,error}=await db.rpc('financial_report_page_v1',{p_filters:filters,p_kind:kind,p_offset:offset,p_limit:limit,p_summary:summary,p_after:after});if(error)throw error;return data;};
async function prepareLookups(){
 for(const [id,kind]of Object.entries(fields)){
  const select=el(id);
  // Reuse the original searchable dropdown; only the option source is remote.
  delete select.dataset.filterSource;
  select.peRemoteOptions=async query=>{
   const {data,error}=await db.rpc('financial_report_lookup_v1',{p_kind:kind,p_search:query});
   if(error)throw error;return data||[];
  };
 }
 globalThis.PESearchableSelects?.refresh();
}
const headers={
 invoices:['Invoice No.','Customer','Project','Department','PO No.','ERP Code','Invoice Date','Approval Date','Invoice Due Date','Amount Ex VAT','Advance Amortisation','Net Invoice Amount','VAT','Total Incl VAT','Paid','Open Balance','Retention Balance','Retention Due Date','Due Status','Retention Due Status','Payment Status','Invoice Status'],
 collections:['Invoice','Customer','Project','Department','PO','ERP Code','Invoice Date','Due Date','Days Overdue','Aging Bucket','Invoice Total','Cumulative Paid','Open Balance','Retention'],
 pos:['PO No.','ERP Code','Department','Project','Company','PO Value Incl VAT','Invoiced Incl VAT','Remaining Incl VAT','Advance %','Advance Amount Ex VAT','Advance Amortised Ex VAT','Advance Balance Ex VAT','Utilization','PO Status'],
 projects:['Project','Company','Department','PO Count','PO Value Incl VAT','Invoice Total','Cumulative Paid','Outstanding','Retention','Project Status'],
 customers:['Customer / Company','Projects','POs','Invoices','PO Value Incl VAT','Advance Amortised Ex VAT','Net Invoice Ex VAT (reference)','VAT (reference)','Invoice Total Incl VAT','Cumulative Paid','Outstanding Balance','Retention Balance']
};
const n=v=>Number(v||0);
function rowValues(k,x){
 const day=x.due_date?Math.floor((new Date(today()+'T00:00:00Z')-new Date(x.due_date+'T00:00:00Z'))/86400000):null;
 if(k==='invoices')return [x.invoice_no,x.company,x.display_project,x.department,x.po_no,x.erp_code,dateOnly(x.start_date),dateOnly(x.approval_date),x.due_date,n(x.invoice_amount),n(x.advance_amortisation),n(x.net_invoice_amount),n(x.vat_amount),n(x.invoice_total),n(x.collected),n(x.balance),n(x.report_retention),x.held_due,n(x.report_retention)>.005?'Retention':'',PERetention.dueStatus(n(x.retention_amount)+n(x.retention_vat),n(x.report_retention),x.held_due),x.report_payment,x.is_bad?'Bad Debit':x.status];
 if(k==='collections')return [x.invoice_no,x.company,x.display_project,x.department,x.po_no,x.erp_code,dateOnly(x.start_date),x.due_date,day===null?null:Math.max(0,day),day==null?'No due date':day<0?'Not due':day===0?'Due today':day<=30?'1–30 days':day<=60?'31–60 days':day<=90?'61–90 days':'Over 90 days',n(x.invoice_total),n(x.collected),n(x.balance),n(x.report_retention)];
 if(k==='pos')return [x.po_no,x.erp_code,x.department,x.project_name,x.company,n(x.gross),n(x.billed),n(x.gross)-n(x.billed),n(x.advance_payment_percentage),n(x.advance),n(x.amort),Math.max(0,n(x.advance)-n(x.amort)),n(x.gross)?n(x.billed)/n(x.gross)*100:0,x.status||(x.archive?'Closed':'Open')];
 if(k==='projects')return [x.project_name,x.company,x.department,n(x.po_count),n(x.po_gross),n(x.billed),n(x.collected),n(x.balance),n(x.retention),x.status];
 return [x.customer,n(x.project_count),n(x.po_count),n(x.invoice_count),n(x.po_gross),n(x.amort),n(x.net),n(x.vat),n(x.gross),n(x.paid),n(x.balance),n(x.retention)];
}
function htmlRows(k,rows){return rows.map(x=>{const v=rowValues(k,x);return '<tr>'+v.map((value,j)=>{
 const head=headers[k][j],kind=PEReportTotals.kind(head);let cell=kind==='money'?esc(money(value)):esc(value??'—');
 if(k==='invoices'||k==='collections'){
 if(j===0)cell=PEReportRecord.link('invoice',x,value);
 if(j===2)cell=PEReportRecord.link('project',{id:x.project_id,department:x.department},value);
 if(j===4)cell=PEReportRecord.link('po',{id:x.order_id,department:x.department},value);
 if(k==='invoices'&&j===20)cell=esc(value)+PEReportRecord.payments(x);
 }else if(k==='pos'){
 if(j===0)cell=PEReportRecord.link('po',x,value);if(j===3)cell=PEReportRecord.link('project',{id:x.project_id,department:x.department},value);if(j===4)cell=PEReportRecord.link('customer',{name:value},value);
 if(j===8||j===12)cell=esc(n(value).toFixed(j===8?2:1)+'%');
 }else if(k==='projects'){if(j===0)cell=PEReportRecord.link('project',x,value);if(j===1)cell=PEReportRecord.link('customer',{name:value},value);}
 else if(j===0)cell=PEReportRecord.link('customer',{name:value},value);
 return '<td'+(kind?' class="num"':'')+'>'+cell+'</td>';}).join('')+'</tr>';});}
function renderRows(){const host=el(hosts[active]);host.innerHTML=PEReportTotals.render(headers[active],htmlRows(active,result.records));host.querySelector('tfoot th')?.replaceChildren(document.createTextNode('Page total'));
 let pager=el('financialReportPager');if(!pager){pager=document.createElement('div');pager.id='financialReportPager';}host.after(pager);pager.innerHTML='<button type="button" id="rPrev" '+(page?'':'disabled')+'>Previous</button> Page '+(page+1)+' <button type="button" id="rNext" '+(result.next!=null?'':'disabled')+'>Next</button><span> · Totals under the table are for this page. Column filters/sorting apply to this page and full export. Export includes all matching records.</span>';
 el('rPrev').onclick=()=>{if(page){page--;loadPage();}};el('rNext').onclick=()=>{if(result.next!=null){offsets[++page]=result.next;afters[page]=result.after??null;loadPage();}};
 if(summary)renderSummary();
}
function renderSummary(){const s=summary.summary;if(!s)return;const period=(summary.periodFrom||'Beginning')+' to '+(summary.periodTo||'No end date');const defs=[
 ['Billing Incl VAT','billed',period+' · Approval date','Ex VAT '+money(s.billed[2])+' · VAT '+money(s.billed[3])],
 ['Collections','collections',period+(active==='collections'?' · Actual collection date · includes advances and partial payments':' · Collection date · excludes advances')],['Advances Received','advances',period+(active==='collections'?' · Included in collections':' · Payment date'),active==='collections'?'':(s.advances[2]?s.advances[2]+' undated payments excluded':'')],['Net Collectible','collectible',period+' · Due date · excludes retention and allocated advances'],['Pending Approval','pending','Current waiting invoices · all dates'],['Retention','retention','Open balance as of '+summary.retentionAsOf,'Overdue Retention '+money(s.retention[2])+(s.retention[3]?' · '+s.retention[3]+' missing retention due dates':'')],['Draft','draft','Invoice date through '+summary.today,s.draft[2]?s.draft[2]+' undated draft invoices excluded':'']];
 el('kpis').innerHTML=defs.map(([label,key,base,detail])=>'<article class="kpi" role="button" tabindex="0" aria-pressed="'+(PEKPIFilter.active()?.label===label)+'"><div class="label">'+esc(label)+'</div><div class="value">'+esc(active==='collections'&&['collections','advances'].includes(key)?(cashSummary?money(key==='collections'?cashSummary.collections_period:cashSummary.advances_collected_period):'Calculating…'):money(s[key][0]))+'</div>'+(detail?'<div class="pe-billing-split">'+esc(detail)+'</div>':'')+'<div class="sub">'+esc(base)+' · '+(active==='collections'&&key==='advances'?'Subset of receipts':active==='collections'&&key==='collections'?(cashSummary?cashSummary.receipt_count+' receipts':''):(s[key][1]+(key==='advances'?' payments':' invoices')))+'</div></article>').join('');
 el('kpis').querySelectorAll('.kpi').forEach((card,i)=>{const label=defs[i][0];const click=()=>{if(active==='collections'&&['Collections','Advances Received'].includes(label)){aging.showReceipts();return;}const focus=PEKPIFilter.active()?.label===label?'':label;PEKPIFilter.set(focus,'reports');if(active==='collections'&&focus&&focus!=='Advances Received')document.querySelector('[data-tab="invoices"]')?.click();if(focus==='Advances Received'&&PEAccess.can('collections','view'))PEAdvancePayments.open({registerFilters:read()});};card.onclick=click;card.onkeydown=e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();click();}};});
 if(active==='collections')return;
 const keys={invoices:['invoice_total','collected','balance','report_retention'],collections:['invoice_total','collected','balance','report_retention'],pos:['gross','billed','remaining','advance_balance'],projects:['po_gross','billed','collected','balance','retention'],customers:['po_gross','gross','paid','balance','retention']};
 const labels={invoice_total:'Invoice total',collected:'Collected',balance:'Outstanding',report_retention:'Retention',gross:active==='pos'?'PO gross':'Invoice gross',billed:'Billed',remaining:'Remaining PO value',advance_balance:'Advance balance',po_gross:'PO gross',paid:'Paid',retention:'Retention'};
 let totals=el('reportGlobalTableTotals');if(!totals){totals=document.createElement('p');totals.id='reportGlobalTableTotals';totals.className='muted';el('financialReportPager')?.after(totals);}totals.textContent=summary.tableTotals?'All report-filtered records (before per-column filters): '+keys[active].map(k=>labels[k]+' '+money(summary.tableTotals?.[k]??0)).join(' · '):'';
 el('filterCount').textContent=summary.invoiceCount+' invoices · '+summary.orderCount+' POs · '+summary.projectCount+' projects | '+summary.count+' records in this report';
}
async function loadPage(){const token=++request,filters=read(),key=JSON.stringify(filters),kind=active,host=el(hosts[kind]);showError('');if(kind==='collections'){el('financialReportPager')?.remove();el('reportGlobalTableTotals')?.remove();aging.refresh(filters);const sn=++summaryRequest;rpc('collections',filters,0,1,true).then(v=>{if(sn===summaryRequest&&kind===active&&key===JSON.stringify(read())){summary=v;renderSummary();}}).catch(e=>{if(sn===summaryRequest&&kind===active)el('kpis').textContent='Unable to calculate summary: '+e.message;});return;}aging.deactivate();host.textContent='Loading report rows…';el('financialReportPager')?.remove();el('reportGlobalTableTotals')?.remove();
 try{const data=await rpc(kind,filters,offsets[page],50,false,afters[page]);if(token!==request)return;result=data;renderRows();
 if(!summary){const sn=++summaryRequest;el('kpis').textContent='Calculating financial summary…';rpc(kind,filters,0,1,true).then(v=>{if(sn===summaryRequest&&kind===active&&key===JSON.stringify(read())){summary=v;renderSummary();}}).catch(e=>{if(sn===summaryRequest)el('kpis').textContent='Unable to calculate summary: '+e.message;});}}
 catch(e){if(token===request){host.textContent='Report unavailable';showError(e.message);}}}
window.applyFilters=function(){if(!ready)return;aging.deactivate();clearTimeout(timer);request++;summaryRequest++;page=0;offsets=[0];afters=[null];summary=null;cashSummary=null;el('kpis').textContent='Calculating financial summary…';el('filterCount').textContent='Searching reports…';el(hosts[active]).textContent='Searching report rows…';el('financialReportPager')?.remove();el('reportGlobalTableTotals')?.remove();timer=setTimeout(loadPage,200);};
window.loadAll=async function(){try{await PEAccess.load(db);if(!ready){await prepareLookups();const requested=new URLSearchParams(location.search).get('report');active=requested&&PEAccess.can(moduleOf(requested),'view')?requested:Object.keys(hosts).find(k=>PEAccess.can(moduleOf(k),'view'));if(!active)throw Error('You do not have View permission for Financial Reports.');document.querySelectorAll('[data-tab]').forEach(b=>{b.addEventListener('click',()=>{if(!PEAccess.can(moduleOf(b.dataset.tab),'view'))return;const previous=active;active=b.dataset.tab;if(active==='collections'&&previous!=='collections')aging.showReceipts();applyFilters();});});document.querySelector('[data-tab="'+active+'"]')?.click();const requestedPO=new URLSearchParams(location.search).get('po_no');if(requestedPO){const select=el('fPO');if(!Array.from(select.options).some(o=>o.value===requestedPO))select.add(new Option(requestedPO,requestedPO));select.value=requestedPO;globalThis.PESearchableSelects?.refresh();}ready=true;}applyFilters();el('lastUpdated').textContent='Data refreshed: '+new Date().toLocaleString();}catch(e){showError(e.message);}};
async function allRows(kind,filters){const out=[];let offset=0,after=null;for(;;){const data=await rpc(kind,filters,offset,100,false,after);out.push(...data.records);if(data.next==null)return out;offset=data.next;after=data.after??null;}}
window.exportCSV=async function(kind){if(!PEAccess.can(moduleOf(kind),'view'))return;if(kind==='collections')return aging.exportCSV();try{const records=await allRows(kind,read());let vals=PEReportColumns.applyAllRows(kind,headers[kind],records.map(x=>rowValues(kind,x))),head=headers[kind];if(kind==='collections'){head=['Invoice','Customer','Project','Department','PO','ERP Code','Invoice Date','Due Date','Days Overdue','Open Balance','Retention Balance','Paid Amount'];vals=vals.map(row=>[...row.slice(0,9),row[12],row[13],row[11]]);}const rows=PEReportTotals.withTotals([head,...vals]);const csv='\ufeff'+rows.map(r=>r.map(v=>'"'+String(v??'').replace(/"/g,'""')+'"').join(',')).join('\r\n');const url=URL.createObjectURL(new Blob([csv],{type:'text/csv;charset=utf-8;'})),a=document.createElement('a');a.href=url;a.download=kind+'-report-'+today()+'.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);}catch(e){showError('Export failed: '+e.message);}};
const printButton=document.querySelector('[onclick="window.print()"]');if(printButton){printButton.onclick=async()=>{const kind=active,token=request;if(kind==='collections')return aging.print();try{const rows=await allRows(kind,read());if(token!==request)return;el(hosts[kind]).innerHTML=PEReportTotals.render(headers[kind],htmlRows(kind,rows));window.print();if(token===request)renderRows();}catch(e){showError('Print failed: '+e.message);}};}
})();
