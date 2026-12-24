/* Standalone Collections & Receivables Aging; no client-side full-register load. */
(function(global){
'use strict';
const money=new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',maximumFractionDigits:2});
const str=x=>String(x??''),esc=x=>str(x).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const n=x=>Number(x||0),num=x=>money.format(n(x));
const schemas={
 customers:[
 ['Customer','customer'],['Invoices','open_invoices','count'],['Not due balance','not_due','money'],['Due today balance','due_today','money'],['1–30 balance','overdue_1_30','money'],['31–60 balance','overdue_31_60','money'],['61–90 balance','overdue_61_90','money'],['90+ balance','overdue_90_plus','money'],['Unknown due balance','no_due_date','money'],['Overdue total','overdue_total','money'],['Outstanding','outstanding','money'],['Retention total','retention_total','money'],['Overdue retention','retention_overdue','money'],['Collected in period','collections_period','money'],['Advances collected in period','advances_collected_period','money'],['Partial receipts in period','partial_collected_period','money'],['Retention collected in period','retention_collected_period','money']],
 invoices:[
 ['Invoice','invoice_no'],['Customer','company'],['Project','display_project'],['Department','department'],['PO','po_no'],['ERP Code','erp_code'],['Due Date','due_date'],['Days Overdue','days_overdue'],['Aging Bucket','aging_bucket'],['Open Balance','open_balance','money'],['Retention','retention','money'],['Retention Due Date','held_due'],['Retention Status','retention_status']],
 receipts:[
 ['Invoice','invoice_no'],['Collection Date','collection_date'],['Customer','company'],['Project','display_project'],['Department','department'],['PO','po_no'],['ERP Code','erp_code'],['Receipt Type','receipt_type'],['Payment Extent','payment_extent'],['Amount','amount','money'],['Payment Method','payment_method'],['Reference No','reference_no']]
};
const views={receipts:'Receipt Transactions',customers:'Customer Aging',invoices:'Open Invoices'};
function create({db,host,summaryHost,filterCount,showError,onSummary}){
 let view='receipts',filters={},baseFilters={},customer='',page=0,cursors=[null],result=null,summary=null,sequence=0,active=false,control;
 const title=()=>views[view],schema=()=>schemas[view],heads=()=>schema().map(x=>x[0]);
 const valueRows=rows=>rows.map(r=>schema().map(([,k,t])=>t?n(r[k]):r[k]??''));
 async function rpc({offset=0,after=null,limit=50,includeSummary=false}={}){
  const {data,error}=await db.rpc('collections_aging_page_v3',{p_filters:filters,p_view:view,p_offset:offset,p_limit:limit,p_summary:includeSummary,p_after:after});
  if(error)throw error;return data;
 }
 function clearUi(){control?.remove();control=null;host.replaceChildren();}
 function setScope(x){filters={...baseFilters,...(customer?{company:customer}:{})};}
 function controls(){
  control?.remove();control=document.createElement('div');control.className='aging-controls';
  const nav=document.createElement('div');nav.className='aging-tabs';nav.setAttribute('role','group');nav.setAttribute('aria-label','Collections report views');
  for(const [key,label]of Object.entries(views)){const b=document.createElement('button');b.type='button';b.textContent=label;b.className=key===view?'active':'';b.setAttribute('aria-pressed',String(key===view));b.onclick=()=>{if(view!==key){view=key;page=0;cursors=[null];global.PEReportColumns?.clear?.('collections');load(false);}};nav.append(b);}
  control.append(nav);
  if(customer){const clear=document.createElement('button');clear.type='button';clear.textContent='Clear customer: '+customer;clear.className='aging-customer-filter';clear.onclick=()=>{customer='';setScope();page=0;cursors=[null];summary=null;load(true);};control.append(clear);}
  const note=document.createElement('div');note.className='aging-note';
  note.textContent=result?'Aging as of '+result.asOf+' · Collections '+(result.periodFrom||'Beginning')+' to '+result.periodTo+' · SAR. Period filters affect receipts only. Actual cash includes advances, installments and retention; advance deductions are not new receipts. Invoice status, payment status and due-date filters affect aging only, not cash receipts.':'Aging reflects current outstanding; collection period affects receipt dates only.';
  control.append(note);host.before(control);
 }
 function renderSummary(){
  if(!summary)return;summaryHost.parentElement.hidden=false;const s=summary,tiles=[
   ['Outstanding (excl. retention)',s.outstanding,'Ordinary receivables'],
   ['Overdue',s.overdue_total,'Past invoice due date'],
   ['Due today',s.due_today,'Due today, not overdue'],
   ['Retention balance',s.retention_total,'Separate from outstanding'],
   ['Overdue retention',s.retention_overdue,'Past retention due date'],
   ['Retention due today',s.retention_due_today,'Due today'],
   ['Actual collections',s.collections_period,'All dated receipts, regardless of invoice status'],
   ['Advances collected',s.advances_collected_period,'Included in actual collections'],
   ['Partial receipts',s.partial_collected_period,'Included in actual collections'],
   ['Retention collected',s.retention_collected_period,'Included in actual collections'],
   ['Missing due dates',n(s.no_due_date)+n(s.retention_undated),'Ordinary and retention balances']
  ];
  if(view==='receipts')tiles.sort((a,b)=>Number(['Actual collections','Advances collected','Partial receipts','Retention collected'].includes(b[0]))-Number(['Actual collections','Advances collected','Partial receipts','Retention collected'].includes(a[0])));
  summaryHost.innerHTML=tiles.map(([name,amount,note])=>'<article class="kpi"><div class="label">'+esc(name)+'</div><div class="value">'+esc(num(amount))+'</div><div class="sub">'+esc(note)+'</div></article>').join('');
  if(n(s.ambiguous_invoice_count)>0){const warning=document.createElement('p');warning.className='aging-warning';warning.textContent=s.ambiguous_invoice_count+' invoice(s) with ambiguous source mappings are excluded from this report; reconcile their purchase orders.';summaryHost.append(warning);}
  onSummary?.(s,result);
  filterCount.textContent=s.customers+' customers · '+s.open_invoices+' open invoices · '+s.receipt_count+' recorded receipts in period';
 }
 function renderRows(records){
  const headers=heads(),values=valueRows(records);
  const rows=values.map((v,i)=>'<tr>'+v.map((x,j)=>{
   const [, ,t]=schema()[j];let content=t==='money'?esc(num(x)):esc(x===''?'—':x);
   if(view==='customers'&&j===0)content='<button type="button" data-aging-customer="'+i+'" class="aging-customer-link">'+esc(x)+'</button>';
   if(view!=='customers'&&j===0&&!(view==='receipts'&&records[i].receipt_source==='po_advance'))content=global.PEReportRecord?.link('invoice',view==='receipts'?{...records[i],id:records[i].invoice_id}:records[i],x)||content;
   if(view==='receipts'&&j===5)content=global.PEReportRecord?.link('po',{id:records[i].order_id,department:records[i].department},x)||content;
   return '<td'+(t?' class="num"':'')+'>'+content+'</td>';
  }).join('')+'</tr>');
  host.innerHTML=global.PEReportTotals.render(headers,rows);
  host.querySelector('tfoot th')?.replaceChildren(document.createTextNode('Page total'));
  host.querySelectorAll('[data-aging-customer]').forEach(b=>b.onclick=()=>{customer=records[Number(b.dataset.agingCustomer)].customer;view='invoices';setScope();page=0;cursors=[null];summary=null;global.PEReportColumns?.clear?.('collections');load(true);});
 }
 function pager(){
  const nav=document.createElement('nav');nav.className='aging-pager';nav.setAttribute('aria-label','Collections report pages');
  const b=(name,disabled,fn)=>{const button=document.createElement('button');button.type='button';button.textContent=name;button.disabled=disabled;button.onclick=fn;return button;};
  nav.append(b('Previous',page===0,()=>{page--;load(false);}),document.createTextNode(' Page '+(page+1)+' '),b('Next',result.next==null,()=>{cursors[++page]=result.after??null;load(false);}));
  const hint=document.createElement('span');hint.textContent=' · Page totals apply to the visible page. CSV and Print include all matching rows.';nav.append(hint);host.append(nav);
 }
 async function load(includeSummary){
  if(!active)return;const token=++sequence;host.textContent='Loading '+title()+'…';showError('');
  controls();const want=includeSummary||!summary;
  try{
   const data=await rpc({offset:page*50,after:cursors[page],includeSummary:want});if(!active||token!==sequence)return;
   result=data;if(data.summary)summary=data.summary;controls();renderRows(data.records||[]);pager();renderSummary();
  }catch(e){if(active&&token===sequence){host.textContent='Collections report unavailable.';showError(e.message||String(e));}}
 }
 async function allRows(){
  const current=sequence;let offset=0,after=null,out=[];
  for(;;){
   const r=await rpc({offset,after,limit:100});if(!active||sequence!==current)throw Error('Report changed. Please try again.');
   out.push(...(r.records||[]));if(r.next==null)return out;offset=r.next;after=r.after??null;
  }
 }
 async function exportCSV(){
  const current=sequence;
  try{const records=await allRows();if(!active||sequence!==current)return;let rows=valueRows(records);rows=global.PEReportColumns?.applyAllRows('collections',heads(),rows)||rows;
   const csv='﻿'+global.PEReportTotals.withTotals([heads(),...rows]).map(row=>row.map(x=>'"'+(typeof x==='number'?String(x):str(x).replace(/^[\s]*[=+@-]/,s=>"'"+s)).replace(/"/g,'""')+'"').join(',')).join('\r\n');
   const url=URL.createObjectURL(new Blob([csv],{type:'text/csv;charset=utf-8;'})),a=document.createElement('a');a.href=url;a.download='collections-'+view+'-'+(result?.asOf||'report')+'.csv';a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);
  }catch(e){showError('Export failed: '+e.message);}
 }
 async function print(){
  const current=sequence;try{const rows=await allRows();if(!active||sequence!==current)return;renderRows(rows);global.print();if(active&&sequence===current){renderRows(result.records||[]);pager();}}catch(e){showError('Print failed: '+e.message);}
 }
 return {showReceipts(){if(active&&view==='receipts'&&!customer)return;view='receipts';customer='';setScope();page=0;cursors=[null];summary=null;global.PEReportColumns?.clear?.('collections');if(active)load(true);},refresh(next){active=true;summaryHost.parentElement.hidden=true;summaryHost.replaceChildren();baseFilters={...next};customer='';setScope();page=0;cursors=[null];summary=null;load(true);},deactivate(){active=false;summaryHost.parentElement.hidden=true;sequence++;control?.remove();control=null;},exportCSV,print};
}
global.PECollectionsAging={create};
})(window);
