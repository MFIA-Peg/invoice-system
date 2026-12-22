/* Open existing report records without losing the report's filters or position. */
(function(global){
  'use strict';
  const esc=value=>String(value??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
  function link(kind,row,label){
    if(!row||!label)return esc(label||'—');
    const module={invoice:'invoices',po:'orders',project:'projects',customer:'customers'}[kind];
    if(!module||!global.PEAccess?.can(module,'view'))return esc(label);
    const edit=global.PEAccess.can(module,'edit',row.department),params=new URLSearchParams({embedded:'1'});
    if(kind==='project'){if(row.id==null)return esc(label);params.set('project_action',edit?'edit':'open');params.set('project_id',row.id);}
    else{params.set('record',kind);params.set('edit',['invoice','po'].includes(kind)?'0':edit?'1':'0');if(kind==='customer')params.set('customer_name',row.name||label);else if(row.id!=null)params.set('id',row.id);else return esc(label);}
    const href='companies.html?'+esc(params.toString());
    if(['invoice','po'].includes(kind)){
      const comments='<button type="button" class="report-history-link" data-report-comments="'+kind+'" data-record-id="'+esc(row.id)+'" data-record-label="'+esc(label)+'" title="'+esc((kind==='po'?'Linked invoices: ':'Historical comments: ')+label)+'">'+esc(label)+'</button>';
      const details='<svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M2 12s4-7 10-7 10 7 10 7-4 7-10 7-10-7-10-7z"/><circle cx="12" cy="12" r="3"/></svg>';
      return '<span class="report-record-actions">'+comments+'<a class="report-record-link report-detail-link" data-report-record="'+kind+'" href="'+href+'" title="'+esc('View Details — '+label)+'" aria-label="'+esc('View Details — '+label)+'">'+details+'</a></span>';
    }
    return '<a class="report-record-link" data-report-record="'+kind+'" href="'+href+'" title="'+esc((edit?'Edit ':'View ')+label)+'">'+esc(label)+'</a>';
  }
  function payments(invoice){
    if(invoice?.id==null||!global.PEAccess?.can('collections','view'))return '';
    return '<button type="button" class="report-payment-button" data-report-payments="'+esc(invoice.id)+'" title="Received Payments" aria-label="'+esc('Received Payments — '+(invoice.invoice_no||''))+'"><svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.8"><path d="m4 16 12-12 4 4L8 20H4zM14 6l4 4"/></svg></button>';
  }
  document.addEventListener('click',event=>{
    const payment=event.target.closest('button[data-report-payments]');
    if(payment){const invoice=global.PEAnnual.records().invoices.find(i=>String(i.id)===payment.dataset.reportPayments)||(global.PEStandaloneReport?{id:payment.dataset.reportPayments,invoice_no:payment.getAttribute('aria-label')?.replace('Received Payments — ','')}:null);if(invoice&&global.PEAccess.can('collections','view'))global.PEEntry?.payments(invoice);return;}
    const a=event.target.closest('a.report-record-link');if(!a||event.button!==0||event.ctrlKey||event.metaKey||event.shiftKey||event.altKey||!global.PEEntry?.edit)return;
    event.preventDefault();global.PEEntry.edit(new URL(a.href,location.href));
  });
  global.PEReportRecord={link,payments};
})(window);
