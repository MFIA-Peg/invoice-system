-- Collections & Receivables Aging: all recorded dated receipts, including advances and installments.
-- Read-only, same invoker/RLS and module guards as existing Financial Reports.
begin;
create or replace function public.collections_aging_page_v3(
 p_filters jsonb default '{}'::jsonb,p_view text default 'customers',
 p_offset integer default 0,p_limit integer default 50,p_summary boolean default false,p_after bigint default null
) returns jsonb language plpgsql stable security invoker set search_path='' as $function$
declare
 co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project','')));po text:=lower(btrim(coalesce(p_filters->>'po','')));
 invstatus text:=lower(btrim(coalesce(p_filters->>'state','')));payment text:=lower(btrim(coalesce(p_filters->>'payment','')));
 q text:=lower(btrim(coalesce(p_filters->>'search','')));recordstate text:=coalesce(p_filters->>'recordState','all');
 f date:=nullif(p_filters->>'from','')::date;t date:=nullif(p_filters->>'to','')::date;
 df date:=nullif(p_filters->>'dueFrom','')::date;dt date:=nullif(p_filters->>'dueTo','')::date;
 v_today date:=(current_timestamp at time zone 'Asia/Riyadh')::date;
 receipt_from date;receipt_to date;answer jsonb;
begin
 if p_view is null or p_view not in ('customers','invoices','receipts') or p_offset is null or p_offset<0 or p_limit is null or p_limit not between 1 and 100 or p_summary is null
   or (p_after is not null and p_after<0) or length(q)>200 or f>t or df>dt or recordstate not in('all','open','closed') then raise invalid_parameter_value;end if;
 if auth.uid() is null or coalesce(public.current_user_must_change_password(),true) or not coalesce(public.can_module('collections','view'),false) then raise insufficient_privilege;end if;
 if invstatus='bad debits' then invstatus:='bad debit';end if;
 -- Period is receipt date only. Aging always reflects today's outstanding values.
 receipt_from:=case when f is null and t is null then date_trunc('year',v_today)::date else f end;
 receipt_to:=least(coalesce(t,v_today),v_today);
 with raw_distinct as materialized(
  select distinct i.id,i.invoice_no,i.status,i.po_no,i.description,i.start_date,i.approval_date,i.project_id,i.order_id,
   i.company,i.department,i.display_project,i.erp_code,i.due_date,i.held_due,i.workflow,i.is_bad,i.invoice_total,i.payable_total,i.invoice_type,i.collected,i.balance,
   greatest(i.payable_total-least(i.payable_total,greatest(coalesce(i.retention_amount,0)+coalesce(i.retention_vat,0),0)),0) ordinary_payable,
   case when i.retained_invoice and not i.is_bad then greatest(i.retention_balance,0) else 0 end retention,
   lower(btrim(coalesce(i.status,''))) in('completed','competed','complete','paid','fully paid','bad debit','bad debits') report_closed,
   case when i.is_bad then 'Bad Debit' when i.workflow='cancelled' then 'Canceled' when i.workflow<>'issued' then 'Not Issued'
        when i.retention_balance>.005 and upper(btrim(coalesce(i.status,'')))='RETENTION' then 'Retention Only'
        when i.balance<=.005 then 'Paid' when i.due_date<v_today then 'Overdue' when i.collected>.005 then 'Partially Paid' else 'Unpaid' end report_payment
  from public.financial_report_invoice_source_v1 i
  where p_summary or p_view<>'invoices' or p_after is null or i.id>p_after
 ), distinct_scope as materialized(
  select i.*,count(*) over(partition by id) mapping_count from raw_distinct i
 ), matched as materialized(
  select i.* from distinct_scope i where (recordstate='all' or i.report_closed=(recordstate='closed'))
   and (co='' or lower(i.company)=co) and (dept='' or lower(i.department)=dept) and (pr='' or lower(i.display_project)=pr) and (po='' or lower(i.po_no)=po)
   and (payment='' or lower(i.report_payment)=payment) and (invstatus='' or lower(case when i.is_bad then 'Bad Debit' else i.status end)=invstatus)
   and (q='' or strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.display_project,i.description,i.company,i.department,i.status,i.report_payment)),q)>0)
   and (df is null or i.due_date>=df) and (dt is null or i.due_date<=dt)
 ), base as materialized(
  select i.* from matched i where mapping_count=1 and workflow<>'cancelled'
 ), cash_scope as materialized(
  -- Cash concerns the recorded receipt, not the present status or due date of the invoice.
  -- Keep the invoker's existing invoice/receipt access scope, and dimensional filters.
  select i.* from distinct_scope i where (co='' or lower(i.company)=co)
    and (dept='' or lower(i.department)=dept) and (pr='' or lower(i.display_project)=pr) and (po='' or lower(i.po_no)=po)
 ), debt as materialized(
  select i.id,i.invoice_no,i.company,i.display_project,i.department,i.po_no,i.erp_code,i.project_id,i.order_id,i.due_date,i.held_due,
   round(greatest(i.balance,0),2) open_balance,round(i.retention,2) retention,
   case when i.due_date is null then null else greatest(v_today-i.due_date,0) end days_overdue,
   case when i.balance<=.005 then 'Retention only' when i.due_date is null then 'No due date' when i.due_date>v_today then 'Not due'
        when i.due_date=v_today then 'Due today' when v_today-i.due_date<=30 then '1–30 days' when v_today-i.due_date<=60 then '31–60 days'
        when v_today-i.due_date<=90 then '61–90 days' else 'Over 90 days' end aging_bucket,
   case when i.retention<=.005 then '—' when i.held_due is null then 'No due date' when i.held_due<v_today then 'Overdue'
        when i.held_due=v_today then 'Due today' else 'Not due' end retention_status
  from base i where workflow='issued' and not is_bad and (i.balance>.005 or i.retention>.005)
 ), invoice_receipts as materialized(
  select c.id,c.id*2 as sort_id,c.invoice_id,i.invoice_no,i.company,i.display_project,i.department,i.po_no,i.erp_code,i.project_id,i.order_id,
   c.collection_date,c.amount,c.payment_method,c.reference_no,c.collection_kind,
   case when c.collection_kind='retention' then 'Retention receipt'
        when i.invoice_type='advance_payment' then 'Advance invoice receipt'
        else 'Invoice receipt' end receipt_type,
   case when c.collection_kind='retention' then '—'
        when i.ordinary_payable>.005 and c.amount<i.ordinary_payable-.005 then 'Partial'
        else 'Full' end payment_extent,
   i.invoice_type='advance_payment' is_advance,
   'invoice'::text receipt_source
  from public.invoice_collections c join cash_scope i on i.id=c.invoice_id and i.mapping_count=1
  where (select public.can_read_module('collections')) and (receipt_from is null or c.collection_date>=receipt_from) and c.collection_date<=receipt_to
  and (p_summary or p_view<>'receipts' or p_after is null or c.id*2>p_after)
   and (q='' or strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.display_project,i.description,i.company,i.department,i.erp_code,c.reference_no)),q)>0)
 ), po_receipts as materialized(
  -- Existing RLS checks the PO via po_advance_operation; no elevated access.
  -- The advance-invoice and legacy PO ledger are mutually exclusive under existing write guards.
  select a.id,a.id*2+1 sort_id,null::bigint invoice_id,null::text invoice_no,
    coalesce(nullif(p.company,''),'Unassigned') company,p.project_name display_project,
    coalesce(nullif(p.department,''),'Unassigned') department,p.po_no,p.erp_code,p.project_id,p.id order_id,
    a.payment_date collection_date,a.amount,null::text payment_method,a.reference_no,'advance'::text collection_kind,
    'PO advance receipt'::text receipt_type,'—'::text payment_extent,true is_advance,'po_advance'::text receipt_source
  from public.po_advance_payments a join public.pos p on p.id=a.po_id
  where (select public.can_read_module('collections')) and (receipt_from is null or a.payment_date>=receipt_from) and a.payment_date<=receipt_to
   and (p_summary or p_view<>'receipts' or p_after is null or a.id*2+1>p_after)
   and (co='' or lower(p.company)=co) and (dept='' or lower(p.department)=dept) and (pr='' or lower(p.project_name)=pr) and (po='' or lower(p.po_no)=po)
   and (q='' or strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.erp_code,a.reference_no)),q)>0
       or exists(select 1 from cash_scope i where i.order_id=p.id and strpos(lower(concat_ws(' ',i.invoice_no,i.description)),q)>0))
 ), receipts as materialized(
   select * from invoice_receipts union all select * from po_receipts
 ), debt_agg as materialized(
  select company,count(*) open_invoices,
   coalesce(sum(open_balance) filter(where aging_bucket='Not due'),0) not_due,
   coalesce(sum(open_balance) filter(where aging_bucket='Due today'),0) due_today,
   coalesce(sum(open_balance) filter(where aging_bucket='1–30 days'),0) overdue_1_30,
   coalesce(sum(open_balance) filter(where aging_bucket='31–60 days'),0) overdue_31_60,
   coalesce(sum(open_balance) filter(where aging_bucket='61–90 days'),0) overdue_61_90,
   coalesce(sum(open_balance) filter(where aging_bucket='Over 90 days'),0) overdue_90_plus,
   coalesce(sum(open_balance) filter(where aging_bucket='No due date'),0) no_due_date,
   coalesce(sum(open_balance) filter(where days_overdue>0),0) overdue_total,
   coalesce(sum(open_balance),0) outstanding,
   coalesce(sum(retention) filter(where held_due<v_today),0) retention_overdue,
   coalesce(sum(retention) filter(where held_due=v_today),0) retention_due_today,
   coalesce(sum(retention) filter(where held_due>v_today),0) retention_not_due,
   coalesce(sum(retention) filter(where held_due is null),0) retention_undated,
   coalesce(sum(retention),0) retention_total
  from debt group by company
 ), receipts_agg as materialized(
  select company,coalesce(sum(amount),0) collections_period,count(*) receipt_count,
    coalesce(sum(amount) filter(where collection_kind='retention'),0) retention_collected_period,
    coalesce(sum(amount) filter(where is_advance),0) advances_collected_period,
    coalesce(sum(amount) filter(where payment_extent='Partial'),0) partial_collected_period
  from receipts group by company
 ), customers as materialized(
  select coalesce(d.company,r.company) customer,coalesce(d.open_invoices,0) open_invoices,
   coalesce(d.not_due,0) not_due,coalesce(d.due_today,0) due_today,coalesce(d.overdue_1_30,0) overdue_1_30,
   coalesce(d.overdue_31_60,0) overdue_31_60,coalesce(d.overdue_61_90,0) overdue_61_90,coalesce(d.overdue_90_plus,0) overdue_90_plus,
   coalesce(d.no_due_date,0) no_due_date,coalesce(d.overdue_total,0) overdue_total,coalesce(d.outstanding,0) outstanding,
   coalesce(d.retention_overdue,0) retention_overdue,coalesce(d.retention_due_today,0) retention_due_today,
   coalesce(d.retention_not_due,0) retention_not_due,coalesce(d.retention_undated,0) retention_undated,coalesce(d.retention_total,0) retention_total,
   coalesce(r.collections_period,0) collections_period,coalesce(r.retention_collected_period,0) retention_collected_period,coalesce(r.receipt_count,0) receipt_count,
   coalesce(r.advances_collected_period,0) advances_collected_period,coalesce(r.partial_collected_period,0) partial_collected_period
  from debt_agg d full join receipts_agg r using(company)
 ), output as materialized(
  select customer as text_key,null::bigint as id_key,overdue_total priority,to_jsonb(c) data from customers c where p_view='customers'
  union all select null::text,id,0::numeric,to_jsonb(d) from debt d where p_view='invoices'
  union all select null::text,sort_id,0::numeric,to_jsonb(r) from receipts r where p_view='receipts'
 ), page as materialized(
  select * from output order by priority desc,text_key,id_key offset(case when p_after is null then p_offset else 0 end) limit(p_limit+1)
 ), shown as materialized(select * from page order by priority desc,text_key,id_key limit p_limit)
 select jsonb_build_object(
  'records',coalesce((select jsonb_agg(data order by priority desc,text_key,id_key) from shown),'[]'::jsonb),
  'next',case when (select count(*) from page)>p_limit then p_offset+p_limit end,
  'after',case when p_view<>'customers' and (select count(*) from page)>p_limit then(select max(id_key) from shown) end,
  'asOf',v_today,'periodFrom',receipt_from,'periodTo',receipt_to,
  'summary',case when p_summary then(
   select jsonb_build_object(
    'customers',count(*),'open_invoices',coalesce(sum(open_invoices),0),'not_due',coalesce(sum(not_due),0),'due_today',coalesce(sum(due_today),0),
    'overdue_1_30',coalesce(sum(overdue_1_30),0),'overdue_31_60',coalesce(sum(overdue_31_60),0),'overdue_61_90',coalesce(sum(overdue_61_90),0),
    'overdue_90_plus',coalesce(sum(overdue_90_plus),0),'no_due_date',coalesce(sum(no_due_date),0),'overdue_total',coalesce(sum(overdue_total),0),
    'outstanding',coalesce(sum(outstanding),0),'retention_overdue',coalesce(sum(retention_overdue),0),'retention_due_today',coalesce(sum(retention_due_today),0),
    'retention_not_due',coalesce(sum(retention_not_due),0),'retention_undated',coalesce(sum(retention_undated),0),'retention_total',coalesce(sum(retention_total),0),
    'collections_period',coalesce(sum(collections_period),0),'retention_collected_period',coalesce(sum(retention_collected_period),0),
    'receipt_count',coalesce(sum(receipt_count),0),
    'advances_collected_period',coalesce(sum(advances_collected_period),0),'partial_collected_period',coalesce(sum(partial_collected_period),0),
    'ambiguous_invoice_count',(select count(distinct id) from (select id from matched where mapping_count>1 union all select id from cash_scope where mapping_count>1) a)
   ) from customers) end
 ) into answer;
 return answer;
end;
$function$;
revoke all on function public.collections_aging_page_v3(jsonb,text,integer,integer,boolean,bigint) from public,anon,authenticated;
grant execute on function public.collections_aging_page_v3(jsonb,text,integer,integer,boolean,bigint) to authenticated;
commit;
