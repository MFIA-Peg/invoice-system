(function(global){
 'use strict';
 const basis=po=>po?.retention_basis==='before_vat'?'before_vat':'after_vat';
 const label=po=>basis(po)==='before_vat'?'Before VAT':'After VAT';
 const round=v=>Math.round((v+Number.EPSILON)*100)/100;
 function calculate(amount,po){
  const base=po?.retention_applicable?Math.max(0,Number(amount)||0)*Math.max(0,Math.min(100,Number(po.retention_percentage)||0))/100:0;
  const retentionAmount=round(base);
  const retentionVat=basis(po)==='after_vat'&&po?.vat===true?round(base*.15):0;
  return {amount:retentionAmount,vat:retentionVat,total:round(retentionAmount+retentionVat)};
 }
 function dueStatus(total,open,dueDate,asOf){
  if(Number(total||0)<=.005)return '';
  if(Number(open||0)<=.005)return 'Paid';
  const due=String(dueDate||'').slice(0,10);
  if(!due)return '';
  const today=asOf||new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Riyadh',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
  return due<today?'Overdue':due===today?'Due':'Not Due';
 }
 global.PERetention={basis,label,calculate,dueStatus};
})(window);
