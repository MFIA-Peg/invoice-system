(function(global){
'use strict';
const hosts={invoices:'invoiceTable',collections:'collectionTable',pos:'poTable',projects:'projectTable',customers:'customerTable'},states=new Map(),collator=new Intl.Collator('en',{numeric:true,sensitivity:'base'});let observer,queued=false,menu,trigger;
const storageKey='pe.reports.hiddenColumns.v1';
const hiddenColumns=new Map();
try{
 const saved=JSON.parse(global.localStorage.getItem(storageKey)||'{}');
 for(const id of Object.values(hosts)){
  if(Array.isArray(saved?.[id]))hiddenColumns.set(id,new Set(saved[id].filter(name=>typeof name==='string')));
 }
}catch{/* Keep report controls available when storage is unavailable. */}
function saveVisibility(){
 try{
  global.localStorage.setItem(storageKey,JSON.stringify(Object.fromEntries([...hiddenColumns].map(([id,names])=>[id,[...names]]))));
 }catch{/* Preserve the selection for the current page. */}
}
const text=c=>(c?.textContent||'').trim(),number=s=>{const n=String(s).replace(/[^\d.\-]/g,'');return n!==''&&Number.isFinite(Number(n))?Number(n):null;};
function type(h,cells){if(/date/i.test(h))return 'date';if(/code|no\.?$|invoice$|project$|company|customer|department|status|bucket/i.test(h))return 'text';return /%|days|count|amount|value|vat|total|paid|collected|invoiced|outstanding|balance|retention|advance|utilization|projects|pos|invoices/i.test(h)?'number':'text';}
function value(cell,kind){const s=text(cell);if(kind==='number')return number(s);if(kind==='date'){const iso=s.match(/^(\d{4}-\d{2}-\d{2})/);if(iso)return iso[1];const us=s.match(/^(\d{2})\/(\d{2})\/(\d{4})$/);return us?us[3]+'-'+us[1]+'-'+us[2]:null;}return s.toLocaleLowerCase();}
function matches(cell,rule,kind){const raw=text(cell),v=value(cell,kind),a=kind==='number'?number(rule.a):rule.a,b=kind==='number'?number(rule.b):rule.b;if(rule.op==='empty')return !raw||raw==='—';if(rule.op==='notempty')return !!raw&&raw!=='—';if(rule.op==='contains')return raw.toLocaleLowerCase().includes(rule.a.toLocaleLowerCase());if(rule.op==='equals'&&kind==='text')return raw.toLocaleLowerCase()===rule.a.toLocaleLowerCase();if(v==null||a==null)return false;if(rule.op==='equals')return v===a;if(rule.op==='before')return v<a;if(rule.op==='after')return v>a;if(rule.op==='between')return b!=null&&v>=a&&v<=b;return true;}
function state(id){if(!states.has(id))states.set(id,{filters:new Map(),sort:null});return states.get(id);}
function close(){if(menu){menu.remove();menu=null;trigger?.setAttribute('aria-expanded','false');}trigger=null;}
function observe(){observer.observe(document.body,{childList:true,subtree:true,characterData:true});}
function apply(host){const table=host.querySelector('table');if(!table?.tHead||!table.tBodies[0])return;const s=state(host.id),head=[...table.tHead.rows[0].cells],body=table.tBodies[0];const rows=[...body.rows].filter(r=>!r.dataset.reportEmpty&&!r.dataset.reportColumnEmpty);rows.forEach((r,i)=>{if(r.dataset.columnIndex===undefined)r.dataset.columnIndex=i;r.hidden=[...s.filters].some(([i,rule])=>!matches(r.cells[i],rule,type(text(head[i]))));});
rows.sort((a,b)=>{if(!s.sort)return +a.dataset.columnIndex-+b.dataset.columnIndex;const {index,direction}=s.sort,kind=type(text(head[index])),va=value(a.cells[index],kind),vb=value(b.cells[index],kind);if(va==null||vb==null)return va==null?(vb==null?0:1):-1;const n=kind==='number'?va-vb:collator.compare(String(va),String(vb));return n*direction||+a.dataset.columnIndex-+b.dataset.columnIndex;});for(const row of rows)body.append(row);
body.querySelector('[data-report-column-empty]')?.remove();if(rows.length&&!rows.some(r=>!r.hidden)){const r=body.insertRow();r.dataset.reportColumnEmpty='true';const c=r.insertCell();c.colSpan=head.length;c.textContent='No records match the column filters.';c.className='empty';}
head.forEach((h,i)=>{h.setAttribute('aria-sort',s.sort?.index===i?(s.sort.direction===1?'ascending':'descending'):'none');const b=h.querySelector('[data-report-column]');if(b){b.classList.toggle('column-active',s.filters.has(i)||s.sort?.index===i);b.title='Filter and sort '+text(h)+(s.filters.has(i)?' · Filter active':'');}});
global.PEReportTotals.refresh(table);if(global.PEStandaloneReport)table.tFoot?.querySelector('th')?.replaceChildren(document.createTextNode('Page total'));
applyVisibility(host,table,head);
}
function refresh(){queued=false;observer.disconnect();try{for(const id of Object.values(hosts)){const host=document.getElementById(id),table=host?.querySelector('table');if(!table?.tHead)continue;[...table.tHead.rows[0].cells].forEach((h,index)=>{if(h.querySelector('[data-report-column]'))return;const b=document.createElement('button');b.type='button';b.className='report-column-button';b.dataset.reportColumn=index;b.setAttribute('aria-label','Filter and sort '+text(h));b.setAttribute('aria-expanded','false');b.innerHTML='<svg viewBox="0 0 20 20" width="13" height="13" aria-hidden="true"><path d="M3 4h14l-5.5 6v5l-3 1v-6z" fill="none" stroke="currentColor" stroke-width="1.5"/></svg>';b.onclick=e=>{e.stopPropagation();open(host,index,b);};b.addEventListener('pe-floating-column-click',e=>open(host,index,e.detail));const heading=document.createElement('span'),label=document.createElement('span');heading.className='report-column-heading';label.className='report-column-label';label.append(...h.childNodes);heading.append(label,b);h.append(heading);});apply(host);}}finally{observe();}}
function schedule(){if(!queued){queued=true;queueMicrotask(refresh);}}
function open(host,index,b){const same=trigger===b;close();if(same)return;trigger=b;b.setAttribute('aria-expanded','true');const h=host.querySelector('thead tr').cells[index],kind=type(text(h)),s=state(host.id),rule=s.filters.get(index)||{op:kind==='text'?'contains':'equals',a:'',b:''};menu=document.createElement('div');menu.dataset.reportColumnMenu='true';menu.className='report-column-menu';menu.setAttribute('role','dialog');menu.setAttribute('aria-label','Filter and sort '+text(h));
menu.innerHTML='<strong></strong><div class="column-sort"><button type="button" data-order="1" title="Ascending">↑ Ascending</button><button type="button" data-order="-1" title="Descending">↓ Descending</button></div><label>Filter<select aria-label="Column filter condition"></select></label><label class="column-value">Value<input aria-label="Column filter value"></label><label class="column-end">To<input aria-label="Column filter end value"></label><p class="column-error" role="alert"></p><div class="column-sort"><button type="button" data-column-apply>✓ Apply</button><button type="button" data-column-clear>× Clear column</button></div><small>'+ (global.PEStandaloneReport?'Column filters and sorting affect this page, plus all matching records on export.':'Filters affect this table, its total row and export.') +'</small>';
menu.querySelector('strong').textContent=text(h);const op=menu.querySelector('select'),a=menu.querySelector('[aria-label="Column filter value"]'),end=menu.querySelector('[aria-label="Column filter end value"]');
for(const [v,label]of (kind==='text'?[['contains','Contains'],['equals','Equals'],['empty','Blank'],['notempty','Not blank']]:[['equals','Equals'],['before',kind==='date'?'Before':'Less than'],['after',kind==='date'?'After':'Greater than'],['between','Between'],['empty','Blank'],['notempty','Not blank']]))op.add(new Option(label,v));op.value=rule.op;a.type=end.type=kind==='date'?'date':kind==='number'?'number':'text';if(kind==='number')a.step=end.step='any';a.value=rule.a;end.value=rule.b;function inputs(){menu.querySelector('.column-value').hidden=['empty','notempty'].includes(op.value);menu.querySelector('.column-end').hidden=op.value!=='between';}op.onchange=inputs;inputs();
menu.querySelectorAll('[data-order]').forEach(button=>button.onclick=()=>{s.sort={index,direction:Number(button.dataset.order)};close();refresh();b.focus();});
menu.querySelector('[data-column-clear]').onclick=()=>{s.filters.delete(index);if(s.sort?.index===index)s.sort=null;close();refresh();b.focus();};
const submit=()=>{if(!['empty','notempty'].includes(op.value)&&(!a.value||op.value==='between'&&(!end.value||(kind==='number'?Number(a.value)>Number(end.value):a.value>end.value)))){menu.querySelector('.column-error').textContent='Enter a valid value or range.';return;}s.filters.set(index,{op:op.value,a:a.value,b:end.value});close();refresh();b.focus();};menu.querySelector('[data-column-apply]').onclick=submit;menu.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();submit();}if(e.key==='Escape'){e.preventDefault();close();b.focus();}};
document.body.append(menu);const r=b.getBoundingClientRect();menu.style.left=Math.max(8,Math.min(innerWidth-288,r.right-280))+'px';menu.style.top=Math.max(8,Math.min(innerHeight-menu.offsetHeight-8,r.bottom+4))+'px';a.focus();}
function applyVisibility(host,table,headers){
 table.classList.add('report-responsive-columns');
 table.querySelector(':scope > colgroup')?.remove();
 const hidden=hiddenColumns.get(host.id);
 const isHidden=index=>index>0&&hidden?.has(text(headers[index]));
 const weights=headers.map((header,index)=>{
  if(isHidden(index))return 0;
  const name=text(header);
  if(/^(customer( \/ company)?|project|company|department)$/i.test(name))return 1.5;
  if(/date|amount|total|balance|status/i.test(name))return 1.15;
  return 1;
 });
 const total=weights.reduce((sum,weight)=>sum+weight,0);
 headers.forEach((header,index)=>{
  const width=weights[index]/total*100+'%';
  if(header.style.getPropertyValue('--report-column-width')!==width)header.style.setProperty('--report-column-width',width);
 });
 for(const row of table.rows){
  let index=0;
  for(const cell of row.cells){
   const span=Number(cell.dataset.reportOriginalSpan||cell.colSpan);
   cell.dataset.reportOriginalSpan=String(span);
   let visible=0;
   for(let column=index;column<index+span;column++){
    if(!isHidden(column))visible++;
   }
   cell.classList.toggle('report-column-hidden',visible===0);
   if(span>1)cell.colSpan=Math.max(1,visible);
   index+=span;
  }
 }
 global.PEFloatingHeaders?.refresh();
}

function chooseVisibility(){
 const tab=document.querySelector('[data-tab].active')?.dataset.tab;
 const host=document.getElementById(hosts[tab]);
 const table=host?.querySelector('table');
 const headers=table?.tHead?.rows[0]?.cells;
 if(!headers?.length)return;
 const dialog=document.createElement('dialog');
 dialog.className='report-visibility-dialog';
 dialog.setAttribute('aria-label','Choose report columns');
 const heading=document.createElement('h2');
 heading.textContent='Visible columns';
 dialog.append(heading);
 const hidden=hiddenColumns.get(host.id)||new Set();
 const inputs=Array.from(headers,(header,index)=>{
  const label=document.createElement('label');
  const input=document.createElement('input');
  const name=text(header);
  input.type='checkbox';
  input.checked=index===0||!hidden.has(name);
  input.disabled=index===0;
  label.append(input,document.createTextNode(name));
  dialog.append(label);
  return {input,name};
 });
 const actions=document.createElement('div');
 actions.className='report-visibility-actions';
 const reset=document.createElement('button');
 reset.type='button';
 reset.textContent='Show all';
 reset.onclick=()=>inputs.forEach(({input})=>{input.checked=true;});
 const cancel=document.createElement('button');
 cancel.type='button';
 cancel.textContent='Cancel';
 cancel.onclick=()=>dialog.close();
 const save=document.createElement('button');
 save.type='button';
 save.textContent='Apply';
 save.onclick=()=>{
  hiddenColumns.set(host.id,new Set(inputs.filter(({input})=>!input.checked).map(({name})=>name)));
  saveVisibility();
  dialog.close();
  refresh();
 };
 actions.append(reset,cancel,save);
 dialog.append(actions);
 dialog.addEventListener('close',()=>dialog.remove(),{once:true});
 document.body.append(dialog);
 dialog.showModal();
}

function mountVisibility(){
 const tabs=document.querySelector('.report-control-dock .tabs');
 if(!tabs)return;
 const button=document.createElement('button');
 button.type='button';
 button.className='report-visible-columns';
 button.textContent='Columns';
 button.setAttribute('aria-haspopup','dialog');
 button.onclick=chooseVisibility;
 tabs.append(button);
}

function indexes(id){refresh();const table=document.getElementById(id)?.querySelector('table');return table?[...table.tBodies[0].rows].filter(r=>!r.hidden&&r.dataset.columnIndex!==undefined).map(r=>+r.dataset.columnIndex):null;}
function exportRows(kind,rows){const order=indexes(hosts[kind]);return order?[rows[0],...order.map(i=>rows[i+1]).filter(Boolean)]:rows;}
function applyAllRows(kind,headers,rows){const s=state(hosts[kind]);const cell=(v,i)=>({textContent:PEReportTotals.kind(headers[i])==='money'?new Intl.NumberFormat('en-SA',{style:'currency',currency:'SAR',maximumFractionDigits:2}).format(Number(v||0)):String(v??'—')});return rows.map((row,index)=>({row,index})).filter(({row})=>![...s.filters].some(([i,rule])=>!matches(cell(row[i],i),rule,type(headers[i])))).sort((a,b)=>{if(!s.sort)return a.index-b.index;const {index,direction}=s.sort,k=type(headers[index]),av=value(cell(a.row[index],index),k),bv=value(cell(b.row[index],index),k);if(av==null||bv==null)return av==null?(bv==null?0:1):-1;return(k==='number'?av-bv:collator.compare(String(av),String(bv)))*direction||a.index-b.index;}).map(x=>x.row);}
function clear(kind){if(kind&&hosts[kind])states.delete(hosts[kind]);else states.clear();close();refresh();}
function start(){mountVisibility();observer=new MutationObserver(mutations=>{if(mutations.some(m=>!m.target.parentElement?.closest('[data-report-column-menu]')&&!(m.target.nodeType===1?m.target:m.target.parentElement)?.closest('tfoot,thead')&&Object.values(hosts).some(id=>document.getElementById(id)?.contains(m.target))))schedule();});refresh();document.addEventListener('pointerdown',e=>{if(menu&&!menu.contains(e.target)&&!trigger?.contains(e.target))close();});global.addEventListener('resize',close);document.addEventListener('scroll',close,true);}
global.PEReportColumns={refresh:schedule,exportRows,indexes,clear,applyAllRows};if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',start);else start();
})(window);
