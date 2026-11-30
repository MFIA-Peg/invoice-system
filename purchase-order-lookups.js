(function(global){
'use strict';
const el=id=>document.getElementById(id);
let projects=[],customers=[],allowedDepartments=[],current={},action='edit',request=0;
const open=p=>/^(active|open|pending)$/i.test(String(p.status||'').trim());

function options(select,rows,placeholder,value,key='name'){
 select.replaceChildren(new Option(placeholder,''));
 for(const row of rows)select.add(new Option(row[key],String(key==='name'?row.name:row.id)));
 select.value=value==null?'':String(value);
}

async function list(table,columns,sort){
 const rows=[];
 for(let offset=0;;offset+=1000){
  const result=await supabaseClient.from(table).select(columns).order(sort).order('id').range(offset,offset+999);
  if(result.error)throw result.error;
  rows.push(...(result.data||[]));
  if(!result.data||result.data.length<1000)return rows;
 }
}

function additionalDepartments(){
 const choices=[...el('poe_extra_departments').querySelectorAll('input')];
 const selected=choices.filter(input=>input.checked).map(input=>Number(input.value));
 if(action==='edit'&&current.company===el('poe_company').value){
  const allowed=new Set(allowedDepartments.map(row=>Number(row.id)));
  for(const id of current.additional_department_ids||[])if(!allowed.has(Number(id)))selected.push(Number(id));
 }
 return selected;
}

function fillAdditionalDepartments(selected){
 const host=el('poe_extra_departments'),primary=el('poe_department').value;
 const selectedIds=new Set(selected.map(Number));
 const rows=primary?allowedDepartments.filter(row=>row.name!==primary):[];
 host.replaceChildren(...rows.map(row=>{
  const label=document.createElement('label'),input=document.createElement('input');
  input.type='checkbox';input.value=String(row.id);input.checked=selectedIds.has(Number(row.id));
  label.append(input,document.createTextNode(row.name));return label;
 }));
 host.closest('.invoice-field').hidden=!rows.length;
}

function fillProjects(value){
 const rows=el('poe_department').value?projects.filter(p=>open(p)||(action==='edit'&&String(p.id)===String(current.project_id))):[];
 const chosen=rows.some(p=>String(p.id)===String(value))?value:rows.length===1?rows[0].id:'';
 options(el('poe_project'),rows,'Select a project',chosen,'project_name');
}

function sync(loading=false){
 const entered=action==='edit'||Boolean(el('poe_no').value.trim());
 el('poe_company').disabled=!entered;
 el('poe_department').disabled=loading||!entered||!el('poe_company').value;
 el('poe_project').disabled=el('poe_department').disabled||!el('poe_department').value;
 el('savePOButton').disabled=loading;
 el('invoiceModalContent').dataset.accessDepartment=el('poe_department').value;
 global.PESearchableSelects?.refresh();
}

async function customerChanged(department,project,extras){
 const marker=++request,select=el('poe_company'),customer=select.value;
 allowedDepartments=[];
 options(el('poe_department'),[],customer?'Loading departments…':'Select a customer first');
 fillProjects();fillAdditionalDepartments([]);sync(true);
 if(customer){
  const result=await supabaseClient.rpc('purchase_order_department_choices',{p_customer:customer,p_action:action});
  if(marker!==request||!select.isConnected)return;
  if(result.error){sync();throw result.error;}
  allowedDepartments=result.data||[];
 }
 const chosen=allowedDepartments.some(row=>row.name===department)?department:allowedDepartments.length===1?allowedDepartments[0].name:'';
 options(el('poe_department'),allowedDepartments,customer?'Select a department':'Select a customer first',chosen);
 fillProjects(project);fillAdditionalDepartments(extras);sync();
}

async function prepare(record={},operation='edit'){
 const marker=++request,select=el('poe_company');
 current=record;action=operation;
 el('savePOButton').disabled=true;
 const [customerResult,availableProjects]=await Promise.all([supabaseClient.rpc('purchase_order_customer_choices',{p_action:operation}),list('projects','id,project_name,status','project_name')]);
 if(marker!==request||!select.isConnected)return;
 if(customerResult.error)throw customerResult.error;
 customers=customerResult.data||[];projects=availableProjects;
 options(select,customers,'Select a customer',record.company||'');
 el('poe_no').oninput=()=>sync(el('poe_department').options[0]?.text==='Loading departments…');
 el('poe_department').onchange=()=>{const extras=additionalDepartments();fillProjects(el('poe_project').value);fillAdditionalDepartments(extras);sync();};
 select.onchange=()=>customerChanged(el('poe_department').value,el('poe_project').value,additionalDepartments()).catch(error=>alert('Could not load departments: '+error.message));
 await customerChanged(record.department,record.project_id,record.additional_department_ids||[]);
}

function validate(){
 if(!el('poe_no').value.trim())return 'Enter the purchase order number.';
 const project=projects.find(row=>String(row.id)===el('poe_project').value);
 if(!customers.some(row=>row.name===el('poe_company').value)||!allowedDepartments.some(row=>row.name===el('poe_department').value)||!project)
  return 'Choose an available customer, department and project.';
 if(!(action==='edit'&&String(project.id)===String(current.project_id))&&!open(project))return 'Choose an open project.';
 return '';
}
global.PEOrderLookups={prepare,validate,additionalDepartments};
})(window);
