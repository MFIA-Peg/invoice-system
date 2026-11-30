(function(global){
'use strict';
const el=id=>document.getElementById(id);let projects=[],projectLinks=[],current={},action='edit',readOnly=false;
function options(select,rows,placeholder,value,key='name'){
 select.replaceChildren(new Option(placeholder,''));
 for(const r of rows)select.add(new Option(r[key],String(key==='name'?r.name:r.id)));
 select.value=value==null?'':String(value);
}
function departments(){return PEProjectLookups.state.departments.filter(d=>readOnly||PEAccess.can('orders',action,d.name));}
function customers(){const s=PEProjectLookups.state,d=s.departments.find(d=>d.name===el('poe_department').value),ids=new Set(s.links.filter(l=>Number(l.department_id)===Number(d?.id)).map(l=>Number(l.customer_company_id)));return s.customers.filter(c=>ids.has(Number(c.id)));}
function projectChoices(dept,customer){
 if(!eligibleDepartments(customer).some(d=>d.name===dept))return [];
 return projects.filter(p=>(action!=='add'&&String(p.id)===String(current.project_id))||
  /^(active|open|pending)$/i.test(String(p.status||'').trim()))
  .sort((a,b)=>Number(projectLinked(b,dept,customer))-Number(projectLinked(a,dept,customer)));
}
async function loadProjects(){
 const rows=[];
 for(let offset=0;;offset+=1000){
  const result=await supabaseClient.from('projects').select('id,project_name,company,department,status')
   .order('project_name').order('id').range(offset,offset+999);
  if(result.error)throw result.error;
  rows.push(...(result.data||[]));
  if(!result.data||result.data.length<1000)return rows;
 }
}
function customerChoices(){
 const state=PEProjectLookups.state,allowed=new Set(departments().map(d=>String(d.id)));
 const ids=new Set(state.links.filter(l=>allowed.has(String(l.department_id))).map(l=>String(l.customer_company_id)));
 return state.customers.filter(c=>ids.has(String(c.id)));
}
function eligibleDepartments(customer){
 const state=PEProjectLookups.state,c=state.customers.find(row=>row.name===customer);
 const ids=new Set(state.links.filter(l=>c&&String(l.customer_company_id)===String(c.id)).map(l=>String(l.department_id)));
 return departments().filter(d=>ids.has(String(d.id)));
}
function additionalDepartments(){
 const choices=el('poe_extra_departments').querySelectorAll('input');
 const selected=Array.from(choices).filter(input=>input.checked).map(input=>Number(input.value));
 if(action==='edit'&&current.company===el('poe_company').value){
  const available=new Set(Array.from(choices,input=>Number(input.value)));
  const primary=departments().find(d=>d.name===el('poe_department').value)?.id;
  for(const id of current.additional_department_ids||[])if(!available.has(Number(id))&&Number(id)!==Number(primary))selected.push(Number(id));
 }
 return selected;
}
function fillAdditionalDepartments(saved){
 const host=el('poe_extra_departments'),primary=el('poe_department').value;
 const row=host.closest('.invoice-field');
 const selected=new Set((saved??additionalDepartments()).map(String));
 const rows=primary?eligibleDepartments(el('poe_company').value).filter(d=>d.name!==primary):[];
 host.replaceChildren(...rows.map(d=>{
  const label=document.createElement('label'),input=document.createElement('input');
  input.type='checkbox';input.value=String(d.id);input.checked=selected.has(input.value);
  label.append(input,document.createTextNode(d.name));return label;
 }));
 row.hidden=!rows.length;
}
function projectLinked(project,dept,customer){
 return project.department===dept&&project.company===customer||
  projectLinks.some(link=>String(link.project_id)===String(project.id)&&link.department===dept&&link.company===customer);
}
function addDepartments(){
 const select=el('poe_department'),state=PEProjectLookups.state;
 const customer=state.customers.find(c=>c.name===el('poe_company').value);
 const ids=new Set(state.links.filter(l=>customer&&String(l.customer_company_id)===String(customer.id)).map(l=>String(l.department_id)));
 const rows=departments().filter(d=>ids.has(String(d.id)));
 const value=select.value;
 options(select,rows,customer?'Select a department':'Select a customer first',rows.some(d=>d.name===value)?value:rows.length===1?rows[0].name:'');
}
function syncAddSequence(){
 const entered=Boolean(el('poe_no').value.trim());
 el('poe_company').disabled=!entered;
 el('poe_department').disabled=!entered||!el('poe_company').value;
 el('poe_project').disabled=el('poe_department').disabled||!el('poe_department').value;
 global.PESearchableSelects?.refresh();
}
function fillProjects(allowCurrent=false){
 const dept=el('poe_department').value,customer=el('poe_company').value,old=el('poe_project').value||current.project_id;
 let rows=dept&&customer?projectChoices(dept,customer):[];
 if(action!=='add'&&allowCurrent&&!rows.some(p=>Number(p.id)===Number(current.project_id))){const original=projects.find(p=>Number(p.id)===Number(current.project_id));if(original)rows=[...rows,original];}
 const linked=rows.filter(p=>projectLinked(p,dept,customer));
 options(el('poe_project'),rows,'Select a project',rows.some(p=>String(p.id)===String(old))?old:linked.length===1?linked[0].id:rows.length===1?rows[0].id:'','project_name');
 global.PESearchableSelects?.refresh();
}
function departmentChanged(){
 if(action==='add'){fillProjects();fillAdditionalDepartments();syncAddSequence();el('invoiceModalContent').dataset.accessDepartment=el('poe_department').value;return;}
 const old=el('poe_company').value,rows=customers();options(el('poe_company'),rows,'Select an existing customer',rows.some(c=>c.name===old)?old:rows.length===1?rows[0].name:'');fillProjects();fillAdditionalDepartments();
 el('invoiceModalContent').dataset.accessDepartment=el('poe_department').value;
}
async function prepare(record={},operation='edit',viewOnly=false){
 current=record;action=operation;readOnly=viewOnly;const button=el('savePOButton');if(button)button.disabled=true;
 const [,rows,links]=await Promise.all([PEProjectLookups.load(),loadProjects(),supabaseClient.from('purchase_order_project_links').select('project_id,company,department')]);
 if(links.error)throw links.error;
 projects=rows;projectLinks=links.data||[];
 options(el('poe_department'),departments(),'Select a department',record.department||'');options(el('poe_company'),action==='add'?customerChoices():customers(),'Select an existing customer',record.company||'');
 if(action==='add')addDepartments();
 fillProjects(true);fillAdditionalDepartments(record.additional_department_ids||[]);el('poe_department').onchange=departmentChanged;el('poe_company').onchange=()=>{fillProjects();fillAdditionalDepartments();};
 if(action==='add'){
  el('poe_no').oninput=syncAddSequence;
  el('poe_company').onchange=()=>{addDepartments();departmentChanged();};
  syncAddSequence();
 }else for(const id of ['poe_department','poe_company','poe_project'])el(id).disabled=readOnly;
 if(button)button.disabled=readOnly;global.PESearchableSelects?.refresh();
}
function validate(){
 if(action==='add'&&!el('poe_no').value.trim())return 'Enter the purchase order number first.';
 const s=PEProjectLookups.state,c=s.customers.find(c=>c.name===el('poe_company').value),d=s.departments.find(d=>d.name===el('poe_department').value),p=projects.find(p=>String(p.id)===el('poe_project').value);
 if(action==='add'&&p&&!projectChoices(d?.name,c?.name).some(row=>row.id===p.id))return 'Choose an open project available for this purchase order.';
 if(!c||!d||!p)return 'Choose the customer, department and project from their registered lists.';
 if(!s.links.some(l=>Number(l.customer_company_id)===Number(c.id)&&Number(l.department_id)===Number(d.id)))return 'The customer must be linked to the selected department.';
 const moved=current.company!==c.name||current.department!==d.name||Number(current.project_id)!==Number(p.id);
 if(moved&&!projectChoices(d.name,c.name).some(row=>row.id===p.id))return 'Choose an available project.';
 return '';
}
global.PEOrderLookups={prepare,validate,additionalDepartments};
})(window);