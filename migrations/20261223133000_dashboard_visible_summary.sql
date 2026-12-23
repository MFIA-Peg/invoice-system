BEGIN;
-- Bounded dashboard presentation contract. The legacy dashboard_summary_trial_v1 remains unchanged for report contributions.
CREATE OR REPLACE FUNCTION public.dashboard_visible_summary_v1(p_filters jsonb DEFAULT '{}'::jsonb, p_group_metric text DEFAULT 'billed'::text, p_mode text DEFAULT 'summary')
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY INVOKER
 SET search_path TO ''
 SET enable_nestloop TO off
 SET jit TO off
AS $function$
declare
  v_today date := (current_timestamp at time zone 'Asia/Riyadh')::date;
  v_from date := nullif(p_filters->>'from','')::date;
  v_to date := nullif(p_filters->>'to','')::date;
  v_due_from date := nullif(p_filters->>'dueFrom','')::date;
  v_due_to date := nullif(p_filters->>'dueTo','')::date;
  v_company text := coalesce(p_filters->>'company','');
  v_department text := coalesce(p_filters->>'department','');
  v_project text := coalesce(p_filters->>'project','');
  v_status text := lower(btrim(coalesce(p_filters->>'invoiceStatus','')));
  v_payment text := coalesce(p_filters->>'paymentStatus','');
  v_attention text := coalesce(p_filters->>'attention','');
  v_focus text := coalesce(p_filters->>'focus','');
  v_all_dates boolean;
  v_start date;
  v_end date;
  v_granularity text;
  v_chart_mode text := coalesce(p_filters->>'comparisonMode','');
  v_chart_scope boolean := p_filters->>'comparisonChartScope'='true';
  v_chart_outside boolean := p_filters->>'comparisonChartOutside'='true';
  v_selected_start date;
  v_selected_end date;
  v_chart_start date;
  v_chart_end date;
  v_report_date date;
  v_invoice_criteria boolean;
  v_result jsonb;
begin
  if auth.uid() is null or public.current_user_role() is null or coalesce(public.current_user_must_change_password(),true) then
    raise insufficient_privilege using message='An active signed-in account with a completed password change is required.';
  end if;
  if p_mode is null or p_mode not in ('summary','chart') or greatest(length(v_company),length(v_department),length(v_project),length(v_status),length(v_payment))>300 then raise invalid_parameter_value; end if;
  if v_from > v_to or v_due_from > v_due_to then raise invalid_parameter_value using message='The start date must be on or before the end date.'; end if;
  if p_group_metric not in ('billed','collections','advances','collectible','pending','retention','draft','overdue','unissued') then
    raise invalid_parameter_value using message='Unsupported grouped total.';
  end if;
  if v_focus not in ('','billed','collections','advances','collectible','pending','retention','draft') then raise invalid_parameter_value using message='Unsupported chart selection.'; end if;
  if v_focus<>'' then p_group_metric:=v_focus; end if;
  v_all_dates := v_from is null and v_to is null and (v_due_from is not null or v_due_to is not null or v_payment='Overdue' or v_attention='overdue');
  v_start := case when v_from is null and v_to is null and not v_all_dates then date_trunc('year',v_today)::date else v_from end;
  v_end := case when v_from is null and v_to is null and not v_all_dates then (date_trunc('year',v_today)+interval '1 year - 1 day')::date else v_to end;
  v_selected_start := coalesce(v_from,case when v_to is null then v_due_from end);
  v_selected_end := coalesce(v_to,case when v_from is null then v_due_to end);
  v_granularity := case when v_selected_end-v_selected_start+1 between 1 and 31 then 'day'
    when v_selected_end-v_selected_start+1 between 32 and 92 then 'week' else 'month' end;
  v_chart_start := case when v_granularity<>'month' then v_selected_start else v_start end;
  v_chart_end := case when v_granularity<>'month' then v_selected_end else v_end end;
  if v_chart_scope and v_chart_mode in ('day','month','year','period') then v_granularity:=v_chart_mode; end if;
  v_report_date := case when v_chart_scope then least(coalesce(v_to,v_today),v_today) else coalesce(v_to,v_today) end;
  v_invoice_criteria := v_status<>'' or v_payment<>'' or v_attention<>'' or v_due_from is not null or v_due_to is not null;
  with
  pr as materialized (select id,project_name,company,department from public.projects where (select public.can_read_module('projects'))),
  po as materialized (select p.id,p.po_no,p.project_id,p.company,p.department,p.project_name,p.retention_applicable,p.retention_period_days,p.vat,coalesce(nullif(btrim(p.company),''),nullif(btrim(pr.company),''),'Unassigned') as customer_label,
    coalesce(nullif(btrim(p.department),''),nullif(btrim(pr.department),''),'Unassigned') as department_label,
    coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(p.project_name),''),'Unassigned') as project_label
    from public.pos p left join pr on pr.id=p.project_id where (select public.can_read_module('orders'))),
  po_no as materialized (select distinct on (po_no) * from po where po_no in(select i.po_no from public.invoices i where (select public.can_read_module('invoices')) and (i.pos_id is null or i.pos_id not in(select id from po))) order by po_no,id desc),
  invoice_raw as materialized (
    select i.id,i.invoice_no,i.po_no,i.status,i.project_id,i.invoice_type,i.advance_invoice_id,i.start_date::date as invoice_date,i.approval_date::date as approval_date,
      case when i.approval_date is not null and i.payment_terms is not null then i.approval_date::date+i.payment_terms end as due_date,
      coalesce(i.retention_due_date,case when coalesce(pi.retention_applicable,pn.retention_applicable) and coalesce(pi.retention_period_days,pn.retention_period_days) is not null and i.approval_date is not null then i.approval_date::date+coalesce(pi.retention_period_days,pn.retention_period_days) end) as retention_due,
      coalesce(pi.id,pn.id) as order_id,
      coalesce(nullif(btrim(coalesce(pi.company,pn.company)),''),nullif(btrim(pr.company),''),'Unassigned') as customer,
      coalesce(nullif(btrim(coalesce(pi.department,pn.department)),''),nullif(btrim(pr.department),''),'Unassigned') as department,
      coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(coalesce(pi.project_name,pn.project_name)),''),nullif(btrim(i.project_name),''),'Unassigned') as project,
      case when lower(btrim(coalesce(i.status,''))) in ('canceled','cancelled','void') then 'cancelled'
        when lower(btrim(coalesce(i.status,'')))='draft' then 'draft'
        when i.status='Sent to Verification' then 'verification'
        when i.status='Waiting For Approval' then 'waiting' else 'issued' end as workflow,
      (pg_catalog.floor(((coalesce((greatest(0,coalesce(i.invoice_amount,0))),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as net,
      coalesce(coalesce(pi.vat,pn.vat),false) as taxable,
      greatest(0,coalesce(i.advance_amortisation,0)::double precision) as advance_ex_raw,
      greatest(0,coalesce(i.paid_amount,0)::double precision) as paid,
      greatest(0,coalesce(i.retention_released_amount,0)::double precision) as released,
      coalesce(i.retention_amount,0)::double precision+coalesce(i.retention_vat,0)::double precision as held_raw
    from public.invoices i left join po pi on pi.id=i.pos_id left join po_no pn on pi.id is null and pn.po_no=i.po_no
    left join pr on pr.id=coalesce(pi.project_id,pn.project_id,i.project_id)
    where (select public.can_read_module('invoices'))
    and (v_company='' or coalesce(nullif(btrim(coalesce(pi.company,pn.company)),''),nullif(btrim(pr.company),''),'Unassigned')=v_company)
    and (v_department='' or coalesce(nullif(btrim(coalesce(pi.department,pn.department)),''),nullif(btrim(pr.department),''),'Unassigned')=v_department)
    and (v_project='' or coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(coalesce(pi.project_name,pn.project_name)),''),nullif(btrim(i.project_name),''),'Unassigned')=v_project)
  ),
  metric_a as (select r.*,(pg_catalog.floor(((coalesce((case when taxable then net*.15::double precision else 0 end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as vat,least(net,advance_ex_raw) as advance_ex from invoice_raw r),
  metric_b as (select a.*,(pg_catalog.floor(((coalesce((net+vat),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as total,(pg_catalog.floor(((coalesce((net-advance_ex+case when taxable then (pg_catalog.floor(((coalesce(((net-advance_ex)*.15::double precision),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) else 0 end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as payable_total from metric_a a),
  metric_c as (select b.*,(pg_catalog.floor(((coalesce((least(payable_total,paid+released)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as collected from metric_b b),
  metric_d as (select c.*,(pg_catalog.floor(((coalesce((greatest(0,payable_total-collected)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as remaining from metric_c c),
  metric_e as (select d.*,case when upper(btrim(coalesce(status,'')))='RETENTION' then remaining else least((pg_catalog.floor(((coalesce((greatest(0,held_raw-released)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),remaining) end as retention from metric_d d),
  metric_f as (select e.*,(pg_catalog.floor(((coalesce((case when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 0 else remaining-retention end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as balance,(pg_catalog.floor(((coalesce((total-payable_total),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as advance_applied from metric_e e),
  invoices as materialized (select id,invoice_no,po_no,order_id,invoice_type,invoice_date,approval_date,due_date,retention_due,customer,department,project,status,workflow,total,payable_total,paid,released,held_raw,balance,retention,
    case when advance_invoice_id is null then net else net-advance_ex end as billing_net,
    case when advance_invoice_id is null then vat else payable_total-(net-advance_ex) end as billing_vat,
    case when advance_invoice_id is null then total else payable_total end as billing_total,
    case when workflow='cancelled' then 'Canceled' when workflow<>'issued' then 'Not Issued' when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 'Bad Debit' when balance<=.005 then case when retention>.005 then 'Retention Only' else 'Paid' end when collected>0 then 'Partially Paid' else 'Unpaid' end as payment,
    (workflow='issued' and due_date<v_today and balance>.005) as overdue,
    (workflow='draft' and invoice_date<=v_today) as draft_due,
    (workflow='issued' and nullif(btrim(invoice_no),'') is not null and lower(btrim(coalesce(status,''))) in ('approved','3-approved','partially paid','completed','paid','retention','bad debit','bad debits')) as eligible_retention
    from metric_f f),
  scoped as materialized (select * from invoices where
    (v_company='' or customer=v_company) and (v_department='' or department=v_department) and (v_project='' or project=v_project)
    and (v_status='' or (case when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 'bad debits' else lower(btrim(coalesce(status,''))) end)=(case when v_status in ('bad debit','bad debits') then 'bad debits' else v_status end))
    and (v_payment='' or case when v_payment='Overdue' then overdue else payment=v_payment end)
    and (v_due_from is null or due_date>=v_due_from) and (v_due_to is null or due_date<=v_due_to)
    and (v_attention='' or case v_attention when 'overdue' then overdue when 'draftDue' then draft_due when 'draft' then workflow='draft' when 'waiting' then workflow='waiting' else false end)
    and (not (v_payment='Overdue' or v_attention='overdue') or v_to is null or due_date<=v_to)),
  live as materialized (select * from scoped where workflow<>'cancelled'),
  billed as materialized (select * from live where workflow='issued' and approval_date is not null and (v_start is null or approval_date>=v_start) and (v_end is null or approval_date<=v_end)),
  collectible as materialized (select * from live where workflow='issued' and due_date is not null and (v_start is null or due_date>=v_start) and (v_end is null or due_date<=v_end)),
  order_scope as materialized (select p.* from po p where (v_company='' or p.customer_label=v_company) and (v_department='' or p.department_label=v_department) and (v_project='' or p.project_label=v_project)
    and (not v_invoice_criteria or p.id in(select order_id from live))),
  receipts as (select c.collection_date as event_date,c.amount::numeric amount from public.invoice_collections c join live i on i.id=c.invoice_id
    where (select public.can_read_module('collections')) and i.workflow<>'draft' and c.collection_date<=least(v_report_date,v_today)
      and (v_start is null or c.collection_date>=v_start) and (v_end is null or c.collection_date<=v_end)),
  advances as materialized (select a.payment_date,a.amount from public.po_advance_payments a join order_scope p on p.id=a.po_id
    where (select public.can_read_module('collections')) and a.payment_date is not null and (v_start is null or a.payment_date>=v_start) and (v_end is null or a.payment_date<=v_end)),
  operational as materialized (select * from invoices where workflow<>'cancelled' and (v_company='' or customer=v_company) and (v_department='' or department=v_department) and (v_project='' or project=v_project)
    and (v_status='' or (case when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 'bad debits' else lower(btrim(coalesce(status,''))) end)=(case when v_status in ('bad debit','bad debits') then 'bad debits' else v_status end)) and (v_payment='' or case when v_payment='Overdue' then overdue else payment=v_payment end)
    and (v_due_from is null or due_date>=v_due_from) and (v_due_to is null or due_date<=v_due_to)),
  alerts as (select jsonb_agg(jsonb_build_object('key',key,'count',n,'amount',amount) order by key) as value from (
    select 'draftDue' as key,count(*) as n,coalesce((pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) as amount from operational where workflow='draft' and invoice_date<v_today
    union all select 'verification',count(*),coalesce(sum(round(total::numeric,2)),0) from operational where workflow='verification'
    union all select 'draftFuture',count(*),coalesce(round(sum(total)::numeric,2),0) from operational where workflow='draft' and invoice_date>v_today
    union all select 'waiting',count(*),coalesce((pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) from operational where workflow='waiting'
    union all select 'overdue',count(*),coalesce((pg_catalog.floor(((coalesce((sum(balance)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) from operational where overdue and (v_from is null or due_date>=v_from) and (v_to is null or due_date<=v_to)) a),
  cutoff_receipts as materialized (
    select c.invoice_id, sum(c.amount)::double precision as paid_through_cutoff,
      sum(c.amount) filter(where c.collection_kind='retention') as retention_through_cutoff
    from public.invoice_collections c join live i on i.id=c.invoice_id
    where v_report_date<v_today and c.collection_date::date<=v_report_date and (select public.can_read_module('collections'))
    group by c.invoice_id
  ),
  cutoff_balances as (
    select i.due_date,i.retention_due,i.invoice_type,i.balance,i.retention,
      greatest(0,i.payable_total-case when v_report_date>=v_today then i.paid+i.released
        else coalesce(c.paid_through_cutoff,0) end) as remaining_cutoff,
      greatest(0,i.held_raw-case when v_report_date>=v_today then i.released else coalesce(c.retention_through_cutoff,0) end) as held_cutoff
    from live i left join cutoff_receipts c on c.invoice_id=i.id
    where i.workflow='issued' and i.approval_date<=v_report_date
      and (v_report_date>=v_today or (select public.can_read_module('collections')))
      and lower(btrim(coalesce(i.status,''))) not in ('bad debit','bad debits')
  ),
  obligations as (
    select due_date as event_date,
      case when invoice_type='advance_payment' then 'Advance invoice' else 'Invoice' end as category,
      least(balance,greatest(0,remaining_cutoff-least(held_cutoff,remaining_cutoff))) as amount
    from cutoff_balances
    union all
    select retention_due, 'Retention',
      least(retention,held_cutoff,remaining_cutoff) from cutoff_balances
  ),
  actual_rows as (
    select event_date,amount from receipts
    union all
    select a.payment_date::date,a.amount::numeric from advances a
  ),
  comparison_unfiltered as (
    select 'invoice' as kind,i.invoice_date as event_date,
      case i.workflow when 'draft' then 'Not Issued' when 'verification' then 'Sent to Verification' when 'waiting' then 'Not Approved' else 'Approved' end as category,
      i.billing_total::numeric as amount,false as is_retention,
      case when i.workflow in ('draft','verification','waiting') then i.billing_total
        when lower(btrim(i.status)) not in ('bad debit','bad debits') then i.balance+i.retention else 0 end::numeric as outside_amount
    from live i
    union all
    select 'due',o.event_date,concat(case when o.category='Retention' then 'Retention ' else '' end,
        case when o.event_date<v_report_date then 'Overdue' when o.event_date=v_report_date then 'Due' else 'Not Due' end),o.amount::numeric,o.category='Retention',o.amount::numeric
    from obligations o where o.amount>.005
    union all
    select 'collection',r.event_date,'Collected',r.amount,false,0::numeric
    from actual_rows r where r.event_date<=least(v_today,v_report_date)
    union all
    select 'collection',o.event_date,case when o.event_date<v_report_date then 'Overdue' else 'Not Collected' end,o.amount::numeric,o.category='Retention',o.amount::numeric
    from obligations o where o.amount>.005
  ),
  comparison_dated as (
    select r.*,(r.event_date<v_chart_start and (
      (v_chart_scope and v_chart_outside and r.outside_amount>.005)
      or (not coalesce(v_chart_scope,false) and ((r.kind='invoice' and r.category in ('Not Issued','Sent to Verification','Not Approved'))
      or (r.kind in ('due','collection') and r.category='Overdue')
      or (r.kind='due' and r.is_retention)))
    )) is true as is_opening,
    (r.event_date>v_chart_end and ((v_chart_scope and v_chart_outside and r.outside_amount>.005)
      or (not coalesce(v_chart_scope,false) and r.kind='due' and r.is_retention))) is true as is_future_retention
    from comparison_unfiltered r
  ),
  comparison_rows as (
    select r.kind,r.event_date,r.category,r.is_opening,r.is_future_retention,round(case when v_chart_scope and (r.is_opening or r.is_future_retention) then r.outside_amount else r.amount end,2) as rounded_amount
    from comparison_dated r
    where r.is_future_retention
      or (r.is_opening and (v_chart_end is null or v_chart_start<=v_chart_end))
      or (r.event_date is not null and (v_chart_start is null or r.event_date>=v_chart_start) and (v_chart_end is null or r.event_date<=v_chart_end))
      or (r.event_date is null and v_from is null and v_to is null)
  ),
  comparison_sums as (
    select case when is_opening then 'opening' when is_future_retention then case when v_chart_scope then 'future_open' else 'future_retention' end else coalesce(case v_granularity when 'day' then to_char(event_date,'YYYY-MM-DD') when 'year' then to_char(event_date,'YYYY') when 'period' then 'period' when 'week' then to_char(v_chart_start+((event_date-v_chart_start)/7)*7,'YYYY-MM-DD') else to_char(event_date,'YYYY-MM') end,'undated') end as month,kind,category as label,
      sum(rounded_amount) as amount
    from comparison_rows group by 1,2,3
  ),
  comparison_data as (
    select jsonb_build_object(
      'granularity',v_granularity,'start',v_chart_start,'end',v_chart_end,
      'series',coalesce((select jsonb_agg(to_jsonb(s) order by case month when 'opening' then 0 when 'undated' then 2 when 'future_retention' then 3 when 'future_open' then 3 else 1 end,month,kind,label) from comparison_sums s),'[]'::jsonb)
    ) as value
  )
  select jsonb_build_object('version',1,'asOf',v_today,'reportDate',v_report_date,'year',extract(year from v_today)::integer,'allPeriods',v_all_dates,
    'comparison',(select value from comparison_data),'alerts',case when p_mode='summary' then (select value from alerts) else '[]'::jsonb end)
    into v_result;
  return v_result;
end;
$function$;
REVOKE ALL ON FUNCTION public.dashboard_visible_summary_v1(jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.dashboard_visible_summary_v1(jsonb,text,text) TO authenticated;

-- Visible dimension choices, searched on demand. The same labels/joins as the
-- old aggregate choice array are retained; only at most 50 distinct values leave SQL.
CREATE OR REPLACE FUNCTION public.dashboard_dimension_lookup_v1(
 p_field text,p_search text DEFAULT '',p_company text DEFAULT '',p_department text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' SET enable_nestloop=off AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,''))); c text:=coalesce(p_company,''); d text:=coalesce(p_department,''); out jsonb;
BEGIN
 IF p_field IS NULL OR p_field NOT IN('company','department','project','invoiceStatus') OR greatest(length(q),length(c),length(d))>300 THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR public.current_user_role() IS NULL OR coalesce(public.current_user_must_change_password(),true) THEN RAISE insufficient_privilege; END IF;
 IF p_field='invoiceStatus' THEN
 SELECT coalesce(jsonb_agg(v ORDER BY v),'[]'::jsonb) INTO out FROM (
 SELECT v FROM (SELECT DISTINCT CASE WHEN lower(btrim(status)) IN('bad debit','bad debits') THEN 'Bad Debit' ELSE btrim(status) END v FROM public.invoices WHERE (SELECT public.can_read_module('invoices')) AND nullif(btrim(status),'') IS NOT NULL UNION SELECT 'Bad Debit') x
 WHERE q='' OR strpos(lower(v),q)>0 ORDER BY v LIMIT 50)y;
 RETURN out;END IF;
 WITH pr AS MATERIALIZED(SELECT id,project_name,company,department FROM public.projects WHERE(SELECT public.can_read_module('projects'))),
 po AS MATERIALIZED(SELECT p.id,p.po_no,p.project_id,p.company raw_company,p.department raw_department,p.project_name raw_project,
 coalesce(nullif(btrim(p.company),''),nullif(btrim(pr.company),''),'Unassigned') customer,
 coalesce(nullif(btrim(p.department),''),nullif(btrim(pr.department),''),'Unassigned') department,
 coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(p.project_name),''),'Unassigned') project
 FROM public.pos p LEFT JOIN pr ON pr.id=p.project_id WHERE(SELECT public.can_read_module('orders'))),
 po_no AS MATERIALIZED(SELECT DISTINCT ON(po_no) * FROM po ORDER BY po_no,id DESC),
 choices AS (
 SELECT customer,department,project FROM po
 UNION ALL SELECT coalesce(nullif(btrim(p.company),''),'Unassigned'),coalesce(nullif(btrim(p.department),''),'Unassigned'),coalesce(nullif(btrim(p.project_name),''),'Unassigned') FROM pr p WHERE NOT EXISTS(SELECT 1 FROM po WHERE po.project_id=p.id)
 UNION ALL SELECT coalesce(nullif(btrim(coalesce(pi.raw_company,pn.raw_company)),''),nullif(btrim(p.company),''),'Unassigned'),
 coalesce(nullif(btrim(coalesce(pi.raw_department,pn.raw_department)),''),nullif(btrim(p.department),''),'Unassigned'),
 coalesce(nullif(btrim(p.project_name),''),nullif(btrim(coalesce(pi.raw_project,pn.raw_project)),''),nullif(btrim(i.project_name),''),'Unassigned')
 FROM public.invoices i LEFT JOIN po pi ON pi.id=i.pos_id LEFT JOIN po_no pn ON pi.id IS NULL AND pn.po_no=i.po_no LEFT JOIN pr p ON p.id=coalesce(pi.project_id,pn.project_id,i.project_id)
 WHERE(SELECT public.can_read_module('invoices'))),
 candidates AS (SELECT DISTINCT CASE p_field WHEN 'company' THEN customer WHEN 'department' THEN department ELSE project END v FROM choices WHERE(p_field='company' OR c='' OR customer=c) AND(p_field<>'project' OR d='' OR department=d))
 SELECT coalesce(jsonb_agg(v ORDER BY v),'[]'::jsonb) INTO out FROM(SELECT v FROM candidates WHERE q='' OR strpos(lower(v),q)>0 ORDER BY v LIMIT 50)x;
 RETURN out;
END $$;
REVOKE ALL ON FUNCTION public.dashboard_dimension_lookup_v1(text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.dashboard_dimension_lookup_v1(text,text,text,text) TO authenticated;
COMMIT;
