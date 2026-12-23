/* Customers: global SQL totals, 50-row register and lazy, scoped nested records. */
(function(){
'use strict';
const $=id=>document.getElementById(id),money=v=>customerMoney.format(Number(v||0)),el=(tag,value,cls)=>{const n=document.createElement(tag);if(value!==undefined)n.textContent=value;if(cls)n.className=cls;return n;};
let page=0,next=null,request=0,drillRequest=0,timer,latest=null,initialQuery=false;
const ids=['cmSearch','companySearch','customerDepartment','customerProject','customerStatus'],keys=['search','company','department','project','status'];
const filters=()=>Object.assign(Object.fromEntries(ids.map((id,i)=>[keys[i],$(id).value.trim()])),{closed:PEWorkspace.closedView,focus:PEKPIFilter.active()?.label||''});
async function rpc(name,args){const r=await supabaseClient.rpc(name,args);if(r.error)throw r.error;return r.data;}
function button(label,handler){const b=el('button',label);b.type='button';b.onclick=handler;return b;}
function dataValues(r){return [r.name,(r.departments||[]).join(', ')||'Not assigned',r.projects,r.orders,r.po,r.po_balance,r.billed,r.collected,r.pending,r.overdue,r.not_due,r.retention];}
function table(host,headers,rows,actions){const t=el('table');t.className='cm-table';if(host.id==='cmList'){const group=el('colgroup');for(const c of [...customerRegisterColumns,{width:250}]){const col=el('col');col.style.width=c.width+'px';group.append(col);}t.append(group);}const head=el('thead'),hr=el('tr');for(const h of [...headers,'Actions'])hr.append(el('th',h));head.append(hr);t.append(head);const body=el('tbody');for(const row of rows){const tr=el('tr');for(const [i,value] of row.values.entries()){const td=el('td',String(value??'—'));if(host.id==='cmList'&&(customerRegisterColumns[i].money||customerRegisterColumns[i].count))td.className='num';tr.append(td);}const a=el('td');actions(a,row.record);tr.append(a);body.append(tr);}t.append(body);host.append(t);if(!rows.length)host.append(el('p','No matching records.'));}
function renderRegister(data){
 cmState.customers=data.records.filter(r=>!r.financial_only);cmState.loaded=true;
 const host=$('cmList');host.replaceChildren();
 table(host,customerRegisterColumns.map(c=>c.label),data.records.map(r=>({record:r,values:dataValues(r).map((v,i)=>customerRegisterColumns[i].money?money(v):v)})),(td,r)=>{
 const bar=el('div',undefined,'cm-actions');td.append(bar);bar.append(button('Open',()=>openCustomer(r.name)));
 if(r.financial_only){bar.append(el('small','Financial history · not registered','customer-unregistered'));return;}
 if(cmCanLink())bar.append(button('Departments',()=>cmOpenLinks(r.id)));
 if(cmCanEdit(r.id))bar.append(button('Edit',()=>cmOpenRename(r.id)));
 if(cmCanDelete(r.id))bar.append(button('Delete',()=>cmDelete(r.id)));
 });
 $('cmStatus').textContent=data.count+' customers · '+data.registered+' registered'+(data.count>data.registered?' · '+(data.count-data.registered)+' financial history records requiring registration':'');
 const nav=el('div',undefined,'cm-actions');const back=button('Previous',()=>load(Math.max(0,page-50))),forward=button('Next',()=>load(next));back.id='customerPrevious';forward.id='customerNext';back.disabled=page===0;forward.disabled=next===null;nav.append(back,el('span',data.count?(page+1)+'–'+Math.min(page+data.records.length,data.count)+' of '+data.count:'0 records'),forward);host.append(nav);
}
function renderSummary(data){
 const host=$('customerTotalsGrid');host.replaceChildren();const active=PEKPIFilter.active()?.label;
 const labels=[['billed','Billing Incl VAT','Approval date'],['collections','Collections','Collection date · excludes advances'],['advances','Advances Received','Payment date'],['collectible','Net Collectible','Due date · excludes retention and allocated advances'],['pending','Pending Approval','Current waiting invoices · all dates'],['retention','Retention','Open balance as of '+data.today],['draft','Draft','Invoice date through '+data.today]];
 for(const [key,title,basis] of labels){const v=data.summary[key]||[0,0],card=el('article',undefined,'kpi'+(active===title?' pe-kpi-selected':''));card.append(el('div',title,'label'),el('div',money(v[0])+' SAR','value'),el('div',basis+' · '+v[1]+' '+(key==='advances'?'payments':'invoices'),'sub'));if(key==='billed')card.append(el('div','Ex VAT '+money(v[2])+' · VAT '+money(v[3]),'pe-billing-split'));if(key==='retention')card.append(el('div','Overdue retention '+money(v[2])+(v[3]?' · '+v[3]+' undated':''),'pe-billing-split'));if(['draft','advances'].includes(key)&&v[2])card.append(el('div',v[2]+' undated records excluded','sub'));
 card.setAttribute('role','button');card.setAttribute('aria-pressed',String(active===title));card.tabIndex=0;card.style.cursor='pointer';const go=()=>{PEKPIFilter.set(active===title?'':title,'customers');if(active!==title&&key==='advances'&&PEAccess.can('collections','view'))PEAdvancePayments.open({registerFilters:filters()});};card.onclick=go;card.onkeydown=e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();go();}};host.append(card);}
 if(active){const b=button('Clear total filter: '+active,()=>PEKPIFilter.clear());host.append(b);}
 const note='Totals include open and closed records. Pending Approval ignores the period; Draft includes invoice dates through today.';
 $('customerTotalsNote').textContent=note;$('customerFinancialCount').textContent=note;
}
async function load(offset=0){
 const ticket=++request,params=filters();$('cmStatus').textContent='Loading customers…';$('customerExport').disabled=true;
 const needSummary=offset===0||!$('customerTotalsGrid').children.length||JSON.stringify(params)!==JSON.stringify(latest?.params);
 if(needSummary){$('customerTotalsGrid').replaceChildren();$('customerTotalsNote').textContent='Loading financial totals…';}
 try{const data=await rpc('customer_register_page_v1',{p_filters:params,p_offset:offset,p_limit:50,p_mode:'page'});if(ticket!==request)return;page=offset;next=data.next??null;latest={data,params};renderRegister(data);$('customerExport').disabled=!data.count;if(needSummary){rpc('customer_register_page_v1',{p_filters:params,p_offset:0,p_limit:50,p_mode:'summary'}).then(summary=>{if(ticket===request)renderSummary(summary);}).catch(e=>{if(ticket===request)$('customerTotalsNote').textContent='Financial totals unavailable: '+e.message;});}}
 catch(e){if(ticket!==request)return;$('cmList').replaceChildren();$('cmStatus').textContent='Customer records: '+e.message;$('customerTotalsGrid').replaceChildren();$('customerTotalsNote').textContent='Financial totals unavailable.';}
}
function schedule(){clearTimeout(timer);timer=setTimeout(()=>load(0),250);}
function initLookups(){
 for(let i=1;i<ids.length;i++){
 const old=$(ids[i]),input=el('input');input.id=old.id;input.type='search';input.placeholder=old.options[0]?.textContent||'All';input.setAttribute('list',old.id+'Choices');input.autocomplete='off';input.setAttribute('aria-label',old.previousElementSibling?.textContent||old.id);
 const list=el('datalist');list.id=old.id+'Choices';old.replaceWith(input);input.after(list);let token=0,delay;
 async function lookup(){let t=++token;try{const v=await rpc('customer_register_lookup_v1',{p_field:keys[i],p_search:input.value});if(t!==token)return;list.replaceChildren(...v.map(x=>{const o=el('option');o.value=x;return o;}));}catch(e){if(t===token)list.replaceChildren();}}
 input.addEventListener('focus',lookup);input.addEventListener('input',()=>{clearTimeout(delay);delay=setTimeout(lookup,200);});
 }
}
async function findCustomer(id,name){
 let r;if(id&&/^\d+$/.test(id))r=await supabaseClient.from('customer_companies').select('id,name').eq('id',id).limit(2);
 else if(!id&&name)r=await supabaseClient.from('customer_companies').select('id,name').ilike('name',name.replace(/[\\%_]/g,'\\$&')).limit(2);
 else return [];
 if(r.error)throw r.error;const rows=r.data||[];cmState.customers=rows;cmState.loaded=true;cmState.profile={role:sessionStorage.getItem('pe_user_role')};return rows;
}
async function loadDepartments(id){
 const [deps,links]=await Promise.all([supabaseClient.from('departments').select('id,name').order('name').limit(100),id?supabaseClient.from('department_customer_companies').select('id,department_id,customer_company_id').eq('customer_company_id',id).limit(100):Promise.resolve({data:[]})]);if(deps.error||links.error)throw deps.error||links.error;cmState.departments=deps.data||[];cmState.links=links.data||[];
 if(cmState.departments.length===100||cmState.links.length===100)throw Error('Department list exceeds this editor’s limit. Open Departments to manage assignments.');
}
const originalCreate=cmOpenCreate,originalLinks=cmOpenLinks;
cmOpenCreate=async function(){try{await loadDepartments();cmState.loaded=true;originalCreate();}catch(e){alert(e.message);}};
cmOpenLinks=async function(id){try{await loadDepartments(id);originalLinks(id);}catch(e){alert(e.message);}};
cmLoad=async function(){cmState.profile={role:sessionStorage.getItem('pe_user_role')};cmState.loaded=true;$('cmAdd').style.display=cmCanCreate()?'':'none';$('cmAdd').onclick=cmOpenCreate;await load(0);};
loadExecutiveDashboard=async function(){};
loadCompanies=()=>load(0);
renderCustomerFinancials=schedule;
refreshDashboard=async function(){const b=$('refreshButton');b.disabled=true;try{await PEAccess.load(supabaseClient);await cmLoad();refreshDrill();}catch(e){alert(e.message);}finally{b.disabled=false;}};
async function doExport(){if(!latest?.data.count)return;const {params}=latest;const b=$('customerExport');b.disabled=true;try{let rows=[],offset=0,data,count=null,seen=new Set();do{data=await rpc('customer_register_page_v1',{p_filters:params,p_offset:offset,p_limit:100});if(count===null)count=data.count;if(data.count!==count)throw Error('Records changed during export. Refresh and try again.');for(const r of data.records){const key=r.id==null?'history:'+r.k:'master:'+r.id;if(seen.has(key))throw Error('Records changed during export. Refresh and try again.');seen.add(key);rows.push(dataValues(r));}offset=data.next??null;}while(offset!==null);if(rows.length!==count||['po','po_balance','billed','collected','pending','overdue','not_due','retention'].some((key,i)=>Math.abs(rows.reduce((sum,row)=>sum+Number(row[i+4]||0),0)-Number(data.totals[key]||0))>.005))throw Error('Records changed during export. Refresh and try again.');const xlsx=await import('https://cdn.sheetjs.com/xlsx-0.20.3/package/xlsx.mjs'),book=xlsx.utils.book_new();xlsx.utils.book_append_sheet(book,xlsx.utils.aoa_to_sheet([customerRegisterColumns.map(c=>c.label),...rows]),'Customers');const labels=[['Purchase Order Value','po'],['Purchase Order Balance','po_balance'],['Billing Incl VAT','billed'],['Collected Incl VAT','collected'],['Pending Approval','pending'],['Overdue Balance','overdue'],['Not Yet Due','not_due'],['Retention','retention']];xlsx.utils.book_append_sheet(book,xlsx.utils.aoa_to_sheet([['Metric','Amount (SAR)'],...labels.map(([l,k])=>[l,data.totals[k]])]),'Financial Summary');xlsx.writeFileXLSX(book,'Customers.xlsx');}catch(e){alert('Excel export failed: '+e.message);}finally{b.disabled=!latest?.data.count;}}
let drill={company:null,project:null,order:null,cursor:null,history:[]};
function drillHost(){let host=$('customerWorkspace');if(!host){host=el('section',undefined,'pe-drill');host.id='customerWorkspace';$('customerOverview').parentElement.append(host);}host.hidden=false;return host;}
function openCustomer(name){drill={company:name,project:null,order:null,cursor:null,history:[]};renderDrill();drillHost().scrollIntoView({behavior:'smooth',block:'start'});}
function resetDrill(project,order){drill.project=project;drill.order=order;drill.cursor=null;drill.history=[];renderDrill();}
function openFromQuery(){const p=new URLSearchParams(location.search),name=p.get('customer');if(initialQuery||!name)return;initialQuery=true;drill={company:name,project:p.get('project_id')||null,order:p.get('po_id')||null,cursor:null,history:[]};renderDrill();}
function refreshDrill(){if(drill.company&&$('customerWorkspace')&&!$('customerWorkspace').hidden)renderDrill();}
async function renderDrill(){
 const ticket=++drillRequest,state={...drill},host=drillHost();host.replaceChildren(el('p','Loading records…'));
 try{const data=await rpc('customer_register_drill_v1',{p_company:state.company,p_project:state.project,p_order:state.order,p_closed:PEWorkspace.closedView,p_after:state.cursor,p_limit:50});if(ticket!==drillRequest)return;
 host.replaceChildren();const nav=el('div',undefined,'pe-breadcrumb');nav.append(button('Customers',()=>{++drillRequest;host.hidden=true;}),button(state.company,()=>resetDrill(null,null)));if(data.project)nav.append(button(data.project.project_name,()=>resetDrill(data.project.id,null)));if(data.order)nav.append(button(data.order.po_no,()=>resetDrill(state.project,data.order.id)));const query=new URLSearchParams({customer:state.company});if(!PEWorkspace.closedView)query.set('view','closed');if(state.project)query.set('project_id',state.project);if(state.order)query.set('po_id',state.order);const link=el('a',PEWorkspace.closedView?'Open records in this group':'Closed records in this group');link.href='companies.html?'+query;nav.append(link);host.append(nav);
 host.append(el('h2',data.order?'Invoices · '+data.order.po_no:data.project?'Purchase Orders · '+data.project.project_name:'Projects · '+state.company));
 host.append(el('p','Open invoice balance '+money(data.summary.balance)+' · Overdue '+money(data.summary.overdue)+' · Retention '+money(data.summary.retention)+' · Overdue retention '+money(data.summary.retentionOverdue),'muted'));
 const manager=cmManager();
 if(!state.project){
 if(manager&&data.customer){if(!cmState.customers.some(c=>c.id===data.customer.id))cmState.customers.push(data.customer);host.append(button('Edit Customer',()=>cmOpenRename(data.customer.id)),button('Departments',()=>cmOpenLinks(data.customer.id)));}if(manager&&!PEWorkspace.closedView)host.append(button('Add Project',()=>addProjectForCompany(state.company)));
 table(host,['Project','Department','Status'],data.records.map(r=>({record:r,values:[r.project_name,r.department,r.status]})),(td,r)=>{td.append(button('Open Purchase Orders',()=>resetDrill(r.id,null)));if(manager)td.append(button('Edit',()=>editProject(r.id)),button('Delete',()=>deleteProject(r.id)));});
 }else if(!state.order){
 if(manager){host.append(button('Edit Project',()=>editProject(state.project)));if(!PEWorkspace.closedView)host.append(button('Add Purchase Order',()=>directAddPO(state.project,data.project.project_name)));}
 table(host,['PO Number','PO Value','Status'],data.records.map(r=>({record:r,values:[r.po_no,money(r.gross),r.status]})),(td,r)=>{td.append(button('Open Invoices',()=>resetDrill(state.project,r.id)));if(manager)td.append(button('Edit',()=>editPO(r.id)));td.append(button('Attachments',()=>manageAttachments('po',r.id)));});
 }else{
 if(manager&&!PEWorkspace.closedView)host.append(button('Add Invoice',()=>addInvoice(data.order.po_no,state.project)));
 table(host,['Invoice','Status','Total Incl. VAT','Paid','Retention Balance'],data.records.map(r=>({record:r,values:[r.invoice_no,r.status,money(r.invoice_total),money(r.collected),money(r.retention_balance)]})),(td,r)=>{td.append(button('Open / Edit',()=>showInvoiceDetails(r.id)),button('Attachments',()=>manageAttachments('invoice',r.id)));});
 }
 const p=button('Previous',()=>{drill.cursor=drill.history.pop()??null;renderDrill();}),n=button('Next',()=>{drill.history.push(drill.cursor);drill.cursor=data.next;renderDrill();});p.disabled=!drill.history.length;n.disabled=data.next==null;host.append(p,n);
 }catch(e){if(ticket!==drillRequest)return;host.replaceChildren(el('p','Could not open records: '+e.message));host.append(button('Customers',()=>{host.hidden=true;}));}
}
initLookups();$('customerFilters').addEventListener('input',schedule);$('customerClear').addEventListener('click',()=>{ids.forEach(id=>$(id).value='');PEKPIFilter.clear(false);load(0);$('cmSearch').focus();});$('customerExport').addEventListener('click',doExport);document.addEventListener('pe-kpi-filter',()=>load(0));
PEWorkspace.openCustomer=openCustomer;PEWorkspace.openFromQuery=openFromQuery;PEWorkspace.refreshDrill=refreshDrill;
window.PECustomerServer={openFromQuery,findCustomer};
})();
