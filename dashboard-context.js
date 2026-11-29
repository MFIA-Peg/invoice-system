(function(global){
'use strict';
const fields=['company','department','project','invoiceStatus','paymentStatus','from','to','dueFrom','dueTo','attention','focus'],date=v=>String(v||'').slice(0,10),text=v=>String(v??''),norm=v=>text(v).trim().toLowerCase();
const names={billed:'Billing Incl VAT',collections:'Collections',advances:'Advances Received',collectible:'Net Collectible',pending:'Pending Approval',retention:'Retention',draft:'Draft',overdue:'Overdue',unissued:'Draft and Pending Approval'};
const allowed=new Set(Object.values(names).concat(['Monthly Invoiced','Expected Collection','Actual Collection','Current Overdue','PO Value Incl VAT','Invoiced Incl VAT','Open PO Balance Incl VAT','Due Invoice Collected','Due Invoice Overdue','Approved Invoice Value','Pending Approval Value','Issued Invoice Value','Due Draft Value','Invoice Status by Issue Date','Payment Status by Issue Date','Overdue Drafts','Drafts Due Today','Scheduled Drafts','Overdue Receivables','Collectible Excluding Overdue','Actual Cash Collections','Expected Cash Collections','Invoice Status Comparison','Due Status Comparison','Collection Status Comparison']));
function clean(filters={}){const f={};for(const key of fields){const value=text(filters[key]);if(value.length>1500)throw Error('A filter is too long.');if(['from','to','dueFrom','dueTo'].includes(key)&&value&&!/^\d{4}-\d{2}-\d{2}$/.test(value))throw Error('Invalid date filter.');f[key]=value;}if(f.from&&f.to&&f.from>f.to||f.dueFrom&&f.dueTo&&f.dueFrom>f.dueTo)throw Error('The start date must be on or before the end date.');if(f.focus&&!['billed','collections','advances','collectible','pending','retention','draft'].includes(f.focus))throw Error('Unknown chart selection.');return f;}
function metricFor(f){if(f.focus&&names[f.focus])return f.focus;const status=norm(f.invoiceStatus);if(f.attention==='overdue')return 'overdue';if(f.attention==='draftDue'||f.attention==='draft'||status==='draft')return 'draft';if(f.attention==='waiting'||/^(?:[12]-)?(?:submitted|pending|pending approval|awaiting approval|waiting approval|waiting for approval)$/.test(status))return 'pending';if(status==='retention'||f.paymentStatus==='Retention Only')return 'retention';if(f.paymentStatus==='Not Issued')return 'unissued';if(f.paymentStatus==='Overdue')return 'overdue';return 'billed';}
function readContext(){const raw=new URLSearchParams(location.search).get('dashboard_context');if(raw===null)return null;const input=JSON.parse(raw),filters=clean(input.filters);if(input.metric&&!allowed.has(input.metric))throw Error('Unknown dashboard report.');for(const k of ['bucketFrom','bucketTo'])if(input[k]&&!/^\d{4}-\d{2}-\d{2}$/.test(input[k]))throw Error('Invalid report month.');if(input.statusCategory!==undefined&&(typeof input.statusCategory!=='string'||input.statusCategory.length>1500))throw Error('Invalid chart status.');return {filters,metric:input.metric||'',statusCategory:input.statusCategory||'',undated:input.undated===true,bucketFrom:input.bucketFrom||'',bucketTo:input.bucketTo||'',returnFilters:clean(input.returnFilters||filters)};}
function reportUrl(filters,metric='',extra={}){const original=clean(filters),f=clean({...original,...extra.filters});if(metric&&!allowed.has(metric))throw Error('Unknown dashboard report.');const ctx={filters:f,metric,returnFilters:original};if(extra.statusCategory)ctx.statusCategory=extra.statusCategory;if(extra.undated)ctx.undated=true;for(const k of ['bucketFrom','bucketTo'])if(extra[k])ctx[k]=extra[k];const params=new URLSearchParams({dashboard_context:JSON.stringify(ctx),report:extra.report||'invoices',record_state:'all'});return 'reports.html?'+params;}
function dashboardUrl(filters){return 'dashboard.html?'+new URLSearchParams({state:JSON.stringify(clean(filters))});}
function dimensionValue(...values){return values.map(v=>text(v).trim()).find(Boolean)||'Unassigned';}
function derive(records,filters){const f=clean(filters),A=global.PEAnnual,today=new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date()),projects=new Map(records.projects.map(p=>[text(p.id),p]));
 const orderRows=new Map(records.orders.map(po=>{const p=projects.get(text(po.project_id));return [text(po.id),{po,customer:dimensionValue(po.company,p?.company),department:dimensionValue(po.department,p?.department),project:dimensionValue(p?.project_name,po.project_name)}];}));
 const rows=records.invoices.map(i=>{const po=A.orderFor(i),p=projects.get(text(po?.project_id??i.project_id)),m=A.metrics(i),workflow=A.workflow(i),due=A.due(i);const payment=workflow==='cancelled'?'Cancelled':workflow!=='issued'?'Not Issued':A.isBadDebt(i)?'Bad Debits':m.balance<=.005?(m.retention>.005?'Retention Only':'Paid'):m.collected>0?'Partially Paid':'Unpaid';return {i,po,m,workflow,due,payment,customer:dimensionValue(po?.company,p?.company,i.company),department:dimensionValue(po?.department,p?.department,i.department),project:dimensionValue(p?.project_name,po?.project_name,i.project_name),overdue:workflow==='issued'&&due&&due<today&&m.balance>.005,draftDue:workflow==='draft'&&date(i.start_date)&&date(i.start_date)<=today};});
 const dimensions=r=>(!f.company||r.customer===f.company)&&(!f.department||r.department===f.department)&&(!f.project||r.project===f.project);
 const filteredRows=(applyPeriod=true)=>rows.filter(r=>dimensions(r)&&(!f.invoiceStatus||(A.isBadDebt(r.i)?'bad debits':norm(r.i.status))===(/^bad debits?$/.test(norm(f.invoiceStatus))?'bad debits':norm(f.invoiceStatus)))&&(!f.paymentStatus||(f.paymentStatus==='Overdue'?r.overdue:r.payment===f.paymentStatus))&&(!(f.dueFrom||f.dueTo)||(r.due&&(!f.dueFrom||r.due>=f.dueFrom)&&(!f.dueTo||r.due<=f.dueTo)))&&(!applyPeriod||!(f.paymentStatus==='Overdue'||f.attention==='overdue')||(!f.from||r.due>=f.from)&&(!f.to||r.due<=f.to))&&(!f.attention||(f.attention==='overdue'?r.overdue:f.attention==='waiting'?r.workflow==='waiting':f.attention==='draft'?r.workflow==='draft':f.attention==='draftDue'?r.draftDue:false)));
 const selected=filteredRows(),collectionRows=filteredRows(false);
 const related=new Set(selected.filter(r=>r.workflow!=='cancelled'&&r.po).map(r=>text(r.po.id))),criteria=!!(f.invoiceStatus||f.paymentStatus||f.attention||f.dueFrom||f.dueTo),orders=records.orders.filter(po=>dimensions(orderRows.get(text(po.id)))&&(!criteria||related.has(text(po.id))));
 const scope={profile:'reports',singleInvoiceReport:true,invoiceIds:selected.map(r=>r.i.id),periodFrom:f.from,periodTo:f.to,allPeriods:!!((f.dueFrom||f.dueTo||f.paymentStatus==='Overdue'||f.attention==='overdue')&&!f.from&&!f.to),orderScopeIds:orders.map(p=>p.id),advancePoIds:orders.map(p=>p.id),advanceScopeIndependent:true};
 const base={filters:f,rows:selected,collectionRows,orders,scope,snapshot:A.snapshot(scope),today};
 if(!f.focus)return base;
 const chosen=select(base,names[f.focus]),ids=new Set(chosen.invoices.map(i=>text(i.id))),focusedScope={...scope,invoiceIds:chosen.invoices.map(i=>i.id),orderScopeIds:chosen.orders.map(p=>p.id),advancePoIds:chosen.orders.map(p=>p.id)};
 return {...base,baseSnapshot:base.snapshot,rows:selected.filter(r=>ids.has(text(r.i.id))),collectionRows:collectionRows.filter(r=>ids.has(text(r.i.id))),orders:chosen.orders,scope:focusedScope,snapshot:A.snapshot(focusedScope)};
}
function select(derived,metric,context={}){const {snapshot:s,rows,scope,filters:f,today}=derived,A=global.PEAnnual,records=A.records(),within=(d,from,to)=>d&&(!from||d>=from)&&(!to||d<=to),inPeriod=d=>d&&((scope.periodFrom||scope.periodTo)?within(d,scope.periodFrom,scope.periodTo):scope.allPeriods||A.inYear(d)),bucket=d=>within(d,context.bucketFrom,context.bucketTo);let invoices=[],orders=[],receipts=[],advances=[],amount=0;
 const pick=(list,field)=>{invoices=list;amount=list.reduce((n,i)=>n+(field==='billing'?A.billingMetrics(i).total:field==='total'?A.metrics(i).total:field==='balance'?A.metrics(i).balance:field==='collected'?A.metrics(i).collected:A.metrics(i).retention),0);};
 if(metric==='Invoice Status by Issue Date'||metric==='Payment Status by Issue Date'){
  const invoiceStatus=metric==='Invoice Status by Issue Date';
  const matching=rows.filter(row=>{
   const d=date(row.i.start_date);
   const label=invoiceStatus?(A.isBadDebt(row.i)?'Bad Debits':text(row.i.status).trim()||'Unspecified'):(row.overdue?'Overdue':row.payment);
   const matchesWorkflow=invoiceStatus?row.workflow!=='cancelled':row.workflow==='issued';
   return matchesWorkflow&&label===context.statusCategory&&inPeriod(d)&&bucket(d);
  });
  pick(matching.map(row=>row.i),'billing');
 }
 else if(['Overdue Drafts','Drafts Due Today','Scheduled Drafts'].includes(metric)){
  const matching=rows.filter(row=>{
   const d=date(row.i.start_date);
   if(row.workflow!=='draft'||!d)return false;
   if(metric==='Overdue Drafts')return d<today;
   return metric==='Drafts Due Today'?d===today:d>today;
  });
  pick(matching.map(row=>row.i),'total');
 }
 else if(metric==='Due Invoice Collected'){const cohort=(derived.collectionRows||rows).filter(r=>r.workflow==='issued'&&!A.isBadDebt(r.i)&&r.due&&r.due<today),ids=new Set(cohort.map(r=>text(r.i.id)));receipts=records.collections.filter(c=>ids.has(text(c.invoice_id))&&(f.from||f.to?within(date(c.collection_date),f.from,f.to):A.inYear(date(c.collection_date))));const paidIds=new Set(receipts.filter(c=>Number(c.amount)>.005).map(c=>text(c.invoice_id)));invoices=cohort.filter(r=>paidIds.has(text(r.i.id))).map(r=>r.i);amount=receipts.reduce((n,c)=>n+Number(c.amount||0),0);}
 else if(metric==='Due Invoice Overdue'){pick(s.scoped.filter(i=>A.isIssued(i)&&!A.isBadDebt(i)&&A.due(i)&&A.due(i)<today&&within(A.due(i),f.from,f.to)&&A.metrics(i).balance>.005),'balance');}
 else if(metric==='Approved Invoice Value'||metric==='Pending Approval Value'){const expected=metric==='Approved Invoice Value'?'issued':'waiting';pick(s.scoped.filter(i=>A.workflow(i)===expected&&date(i.start_date)&&date(i.start_date)<=today&&inPeriod(date(i.start_date))&&A.metrics(i).total>.005),'total');}
 else if(metric==='Issued Invoice Value'||metric==='Due Draft Value'){const draft=metric==='Due Draft Value';pick(s.scoped.filter(i=>(draft?A.workflow(i)==='draft':['issued','waiting'].includes(A.workflow(i)))&&date(i.start_date)&&date(i.start_date)<=today&&inPeriod(date(i.start_date))&&A.metrics(i).total>.005),'total');}
 else if(metric==='Billing Incl VAT'||metric==='Invoiced Incl VAT')pick(s.billed,'billing');
 else if(metric==='Collections'||metric==='Actual Collection'){receipts=s.collections.filter(c=>metric!=='Actual Collection'||bucket(date(c.collection_date)));const ids=new Set(receipts.map(c=>text(c.invoice_id)));invoices=s.scoped.filter(i=>ids.has(text(i.id)));amount=receipts.reduce((n,c)=>n+Number(c.amount||0),0);}
 else if(metric==='Advances Received'){advances=s.advances;const ids=new Set(advances.map(a=>text(a.po_id)));orders=records.orders.filter(p=>ids.has(text(p.id)));invoices=s.scoped.filter(i=>ids.has(text(A.orderFor(i)?.id)));amount=advances.reduce((n,a)=>n+Number(a.amount||0),0);}
 else if(metric==='Net Collectible')pick(s.collectibleInvoices.filter(i=>A.metrics(i).balance>.005),'balance');
 else if(metric==='Pending Approval')pick(s.waiting,'total');
 else if(metric==='Retention')pick(s.retentionInvoices.filter(i=>A.metrics(i).retention>.005),'retention');
 else if(metric==='Draft')pick(s.draft,'total');
 else if(metric==='Draft and Pending Approval')pick(s.draft.concat(s.waiting),'total');
 else if(metric==='Overdue')pick(rows.filter(r=>r.overdue&&within(r.due,f.from,f.to)).map(r=>r.i),'balance');
 else if(metric==='Monthly Invoiced')pick(s.scoped.filter(i=>A.isIssued(i)&&inPeriod(date(i.start_date))&&bucket(date(i.start_date))),'total');
 else if(metric==='Expected Collection')pick(s.scoped.filter(i=>A.isIssued(i)&&!A.isBadDebt(i)&&inPeriod(A.due(i))&&bucket(A.due(i))),'total');
 else if(metric==='Current Overdue')pick(s.scoped.filter(i=>A.isIssued(i)&&A.metrics(i).balance>.005&&A.due(i)<today&&bucket(A.due(i))&&(!(f.from||f.to)||inPeriod(A.due(i)))),'balance');
 else if(metric==='PO Value Incl VAT'||metric==='Open PO Balance Incl VAT'){orders=s.periodOrders;let ids=new Set(orders.map(p=>text(p.id)));invoices=records.invoices.filter(i=>ids.has(text(A.orderFor(i)?.id))&&A.isIssued(i)&&date(i.approval_date)&&date(i.approval_date)<=s.reportDate);if(metric==='Open PO Balance Incl VAT'){const billed=new Map();for(const i of invoices){const id=text(A.orderFor(i)?.id);billed.set(id,(billed.get(id)||0)+A.billingMetrics(i).total);}orders=orders.filter(p=>A.orderGross(p)-(billed.get(text(p.id))||0)>.005);ids=new Set(orders.map(p=>text(p.id)));invoices=invoices.filter(i=>ids.has(text(A.orderFor(i)?.id)));}amount=metric==='PO Value Incl VAT'?s.periodPoValue:s.periodPoRemaining;}
 else {invoices=rows.filter(r=>f.attention||r.workflow==='waiting'||r.workflow==='cancelled'||(r.workflow==='draft'?r.draftDue:inPeriod(date(r.i.approval_date)))).map(r=>r.i);amount=invoices.filter(A.isIssued).reduce((n,i)=>n+A.metrics(i).total,0);}
 if(!orders.length){const ids=new Set(invoices.map(i=>text(A.orderFor(i)?.id)));orders=derived.orders.filter(p=>ids.has(text(p.id)));}
 const projects=new Set(orders.map(p=>text(p.project_id)).concat(invoices.map(i=>text(A.orderFor(i)?.project_id??i.project_id))));
 return {invoices,orders,projects:records.projects.filter(p=>projects.has(text(p.id))),receipts,advances,amount:A.round(amount)};
}
global.PEDashboardContext={fields,names,clean,metricFor,readContext,reportUrl,dashboardUrl,trialUrl:dashboardUrl,derive,select};global.PETrialContext=global.PEDashboardContext;
})(window);