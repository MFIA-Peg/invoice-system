(function (global) {
 'use strict';
 const stages=['Draft','Sent to Verification','Waiting For Approval','Approved','Completed','Bad Debit','Canceled'];
 const types=[['standard','Standard Invoice'],['advance_payment','Advanced Payment Invoice'],['draft','Draft Invoice']];
 function canonical(value){
  const stage=String(value??'').trim().toLowerCase();
  if(!stage||stage==='draft'||stage==='not issued')return 'Draft';
  if(stage==='sent to verification')return 'Sent to Verification';
  if(/^(approved|3-approved|partially paid|retention)$/.test(stage))return 'Approved';
  if(/^(paid|complete|completed|competed|fully paid)$/.test(stage))return 'Completed';
  if(/^(canceled|cancelled|void)$/.test(stage))return 'Canceled';
  if(/^bad debits?$/.test(stage))return 'Bad Debit';
  return 'Waiting For Approval';
 }
 function selectedType(invoiceType,stage){
  return invoiceType==='advance_payment'?'advance_payment':canonical(stage)==='Draft'?'draft':'standard';
 }
 function init(type,status,update){
  let issuedType=type.value==='advance_payment'?'advance_payment':'standard';
  type.addEventListener('change',()=>{
   if(type.value==='draft')status.value='Draft';
   else{issuedType=type.value;if(status.value==='Draft')status.value='Sent to Verification';}
   update();
  });
  status.addEventListener('change',()=>{
   if(status.value==='Draft'&&type.value!=='advance_payment')type.value='draft';
   else if(status.value!=='Draft'&&type.value==='draft')type.value=issuedType;
   update();
  });
 }
 global.PEInvoiceWorkflow={stages,types,canonical,selectedType,init};
})(window);
