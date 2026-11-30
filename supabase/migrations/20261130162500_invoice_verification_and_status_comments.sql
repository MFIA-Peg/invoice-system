SET LOCAL lock_timeout='7s';

ALTER TABLE public.invoices DROP CONSTRAINT invoices_workflow_stage_check;
ALTER TABLE public.invoices ADD CONSTRAINT invoices_workflow_stage_check
 CHECK (status IS NOT NULL AND status IN ('Draft','Sent to Verification','Waiting For Approval','Approved','Completed','Bad Debit','Canceled'));

CREATE TABLE public.invoice_draft_sequences (
 suffix text PRIMARY KEY,
 last_number bigint NOT NULL CHECK (last_number>0)
);
ALTER TABLE public.invoice_draft_sequences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.invoice_draft_sequences FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.canonical_invoice_status(p_status text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN coalesce(lower(btrim(p_status)),'') IN ('','draft','not issued') THEN 'Draft'
    WHEN lower(btrim(p_status))='sent to verification' THEN 'Sent to Verification'
    WHEN lower(btrim(p_status)) IN ('approved','3-approved','partially paid','retention') THEN 'Approved'
    WHEN lower(btrim(p_status)) IN ('paid','complete','completed','competed','fully paid') THEN 'Completed'
    WHEN lower(btrim(p_status)) IN ('canceled','cancelled','void') THEN 'Canceled'
    WHEN lower(btrim(p_status)) IN ('bad debit','bad debits') THEN 'Bad Debit'
    ELSE 'Waiting For Approval'
  END
$function$;

CREATE FUNCTION public.assign_invoice_draft_number() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $draft$
DECLARE po_suffix text; sequence_key text; seq bigint; candidate text;
BEGIN
 IF public.canonical_invoice_status(NEW.status)<>'Draft' OR nullif(btrim(NEW.invoice_no),'') IS NOT NULL THEN
  RETURN NEW;
 END IF;
 po_suffix:=right(btrim(NEW.po_no),6);
 IF nullif(po_suffix,'') IS NULL THEN RAISE EXCEPTION 'Select a purchase order before generating a draft number';END IF;
 sequence_key:=lower(po_suffix);
 LOOP
  INSERT INTO public.invoice_draft_sequences AS counters(suffix,last_number)
  VALUES(sequence_key,1)
  ON CONFLICT(suffix) DO UPDATE SET last_number=counters.last_number+1
  RETURNING last_number INTO seq;
  candidate:='Draft -'||po_suffix||' -'||lpad(seq::text,greatest(3,length(seq::text)),'0');
  EXIT WHEN NOT EXISTS(SELECT 1 FROM public.invoices WHERE lower(btrim(invoice_no))=lower(candidate));
 END LOOP;
 NEW.invoice_no:=candidate;
 RETURN NEW;
END;
$draft$;
REVOKE ALL ON FUNCTION public.assign_invoice_draft_number() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER trg_00_assign_invoice_draft_number BEFORE INSERT ON public.invoices
 FOR EACH ROW EXECUTE FUNCTION public.assign_invoice_draft_number();

CREATE FUNCTION public.log_invoice_status_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $followup$
DECLARE actor text; old_stage text; new_stage text;
BEGIN
 IF nullif(btrim(NEW.invoice_no),'') IS NULL THEN RETURN NEW;END IF;
 IF NEW.invoice_no IS DISTINCT FROM OLD.invoice_no AND nullif(btrim(OLD.invoice_no),'') IS NOT NULL THEN
  UPDATE public.invoice_followups SET invoice_no=NEW.invoice_no WHERE invoice_no=OLD.invoice_no;
 END IF;

 old_stage:=public.canonical_invoice_status(OLD.status);
 new_stage:=public.canonical_invoice_status(NEW.status);
 IF old_stage IS NOT DISTINCT FROM new_stage THEN RETURN NEW; END IF;

 SELECT coalesce(nullif(btrim(p.full_name),''),nullif(btrim(p.username),''))
 INTO actor FROM public.users_profile p WHERE p.auth_user_id=auth.uid();
 INSERT INTO public.invoice_followups(invoice_no,followup_date,followup_note,followup_by)
 VALUES(NEW.invoice_no,current_timestamp AT TIME ZONE 'UTC',
        'Invoice status changed from '||old_stage||' to '||new_stage||'.',
        coalesce(actor,CASE WHEN auth.uid() IS NULL THEN 'System' ELSE auth.uid()::text END));
 RETURN NEW;
END;
$followup$;
REVOKE ALL ON FUNCTION public.log_invoice_status_change() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER trg_log_invoice_status_change AFTER UPDATE OF status,invoice_no,paid_amount,retention_released_amount ON public.invoices
 FOR EACH ROW EXECUTE FUNCTION public.log_invoice_status_change();

CREATE OR REPLACE FUNCTION public.append_purchase_order_invoice_drafts(p_po_id bigint, p_drafts jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  purchase_order public.pos%ROWTYPE;
  draft record;
  draft_count integer;
BEGIN
  IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true)
     OR jsonb_typeof(p_drafts) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Invalid invoice draft request';
  END IF;
  SELECT * INTO purchase_order FROM public.pos WHERE id=p_po_id;
  IF NOT FOUND OR purchase_order.status IS DISTINCT FROM 'Open' OR coalesce(purchase_order.archive,false) THEN
    RAISE EXCEPTION 'Select an open purchase order for invoice drafts';
  END IF;
  draft_count := jsonb_array_length(p_drafts);
  IF draft_count NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Enter between 1 and 100 invoice drafts';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_drafts) AS item(value)
    WHERE jsonb_typeof(item.value) <> 'object'
       OR jsonb_typeof(item.value->'amount') IS DISTINCT FROM 'number'
       OR jsonb_typeof(item.value->'issue_date') IS DISTINCT FROM 'string'
       OR item.value->>'issue_date' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  ) THEN
    RAISE EXCEPTION 'Enter a valid amount and planned issue date for every invoice draft';
  END IF;

  FOR draft IN SELECT * FROM jsonb_to_recordset(p_drafts)
    AS item(issue_date date, amount numeric, description text)
  LOOP
    IF draft.issue_date IS NULL OR draft.amount IS NULL OR draft.amount < 0
       OR draft.amount <> round(draft.amount, 2) THEN
      RAISE EXCEPTION 'Drafts need a planned date and a nonnegative amount with up to two decimals';
    END IF;
    INSERT INTO public.invoices (
      invoice_no, pos_id, po_no, project_id, project_name, status, start_date,
      invoice_amount, description, payment_terms, paid_amount, advance_amortisation,
      retention_amount, retention_vat, retention_released_amount, erp
    ) VALUES (
      NULL, purchase_order.id, purchase_order.po_no,
      purchase_order.project_id, purchase_order.project_name, 'Draft', draft.issue_date,
      draft.amount, coalesce(draft.description, ''), 60, 0, 0, 0, 0, 0, false
    );
  END LOOP;
  RETURN draft_count;
END;
$function$;

CREATE OR REPLACE FUNCTION public.validate_invoice_advance()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  source public.invoices%ROWTYPE;
  purchase_order public.pos%ROWTYPE;
  collected numeric;
  allocated numeric;
  rate numeric;
BEGIN
  -- The sync trigger resolves the effective PO before this trigger runs.
  SELECT * INTO purchase_order FROM public.pos WHERE id=NEW.pos_id;
  IF TG_OP='UPDATE' AND OLD.invoice_type IS DISTINCT FROM NEW.invoice_type THEN
    IF public.canonical_invoice_status(OLD.status) NOT IN ('Draft','Sent to Verification','Waiting For Approval')
       OR OLD.approval_date IS NOT NULL OR coalesce(OLD.paid_amount,0)<>0
       OR coalesce(OLD.retention_released_amount,0)<>0 OR coalesce(OLD.advance_amortisation,0)<>0
       OR OLD.advance_invoice_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM public.invoice_collections WHERE invoice_id=OLD.id)
       OR EXISTS (SELECT 1 FROM public.invoices WHERE advance_invoice_id=OLD.id) THEN
      RAISE EXCEPTION 'Only an unapproved invoice without financial activity can change type';
    END IF;
  END IF;

  IF NEW.invoice_type='advance_payment' THEN
    IF NEW.pos_id IS NULL OR coalesce(NEW.invoice_amount,0)<=0
       OR NEW.advance_invoice_id IS NOT NULL OR coalesce(NEW.advance_amortisation,0)<>0
       OR coalesce(NEW.retention_amount,0)<>0 OR coalesce(NEW.retention_vat,0)<>0
       OR coalesce(NEW.retention_released_amount,0)<>0 THEN
      RAISE EXCEPTION 'An advance invoice needs a purchase order and a positive amount, with no retention or advance deduction';
    END IF;
    IF TG_OP='INSERT' THEN
      IF coalesce(NEW.paid_amount,0)<>0 THEN
        RAISE EXCEPTION 'Record cash against the advance using a dated collection';
      END IF;
    ELSIF NEW.paid_amount IS DISTINCT FROM OLD.paid_amount AND coalesce(NEW.paid_amount,0)<>(
      SELECT coalesce(sum(amount),0) FROM public.invoice_collections WHERE invoice_id=NEW.id
    ) THEN
      RAISE EXCEPTION 'Record cash against the advance using a dated collection';
    END IF;
    IF TG_OP='INSERT' OR NEW.pos_id IS DISTINCT FROM OLD.pos_id THEN
      IF coalesce(purchase_order.advance_received_amount,0)>0 OR EXISTS (
        SELECT 1 FROM public.invoices i
        WHERE i.pos_id=NEW.pos_id AND i.advance_invoice_id IS NULL AND coalesce(i.advance_amortisation,0)>0
      ) THEN
        RAISE EXCEPTION 'This purchase order already uses the existing advance ledger';
      END IF;
    END IF;
    IF TG_OP='UPDATE' AND EXISTS (SELECT 1 FROM public.invoices WHERE advance_invoice_id=OLD.id)
       AND (NEW.pos_id IS DISTINCT FROM OLD.pos_id OR NEW.invoice_amount IS DISTINCT FROM OLD.invoice_amount
         OR NEW.approval_date IS NULL OR public.canonical_invoice_status(NEW.status) NOT IN ('Approved','Completed')) THEN
      RAISE EXCEPTION 'Remove advance allocations before changing this source invoice';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.advance_invoice_id IS NULL THEN
    IF coalesce(NEW.advance_amortisation,0)<>0 AND EXISTS (
      SELECT 1 FROM public.invoices i WHERE i.pos_id=NEW.pos_id AND i.invoice_type='advance_payment'
    ) THEN
      RAISE EXCEPTION 'Choose a received advance invoice for this deduction';
    END IF;
    RETURN NEW;
  END IF;
  IF coalesce(NEW.advance_amortisation,0)<=0 OR NEW.advance_amortisation>coalesce(NEW.invoice_amount,0)
     OR NEW.advance_amortisation<>round(NEW.advance_amortisation,2)
     OR public.canonical_invoice_status(NEW.status) NOT IN ('Approved','Completed') THEN
    RAISE EXCEPTION 'An issued invoice needs a valid advance deduction within its invoice amount';
  END IF;

  SELECT * INTO source FROM public.invoices WHERE id=NEW.advance_invoice_id;
  IF NOT FOUND OR source.id=NEW.id OR source.invoice_type<>'advance_payment'
     OR source.pos_id IS DISTINCT FROM NEW.pos_id OR source.approval_date IS NULL
     OR public.canonical_invoice_status(source.status) NOT IN ('Approved','Completed') THEN
    RAISE EXCEPTION 'Choose an approved advance invoice from the same purchase order';
  END IF;
  IF auth.uid() IS NOT NULL AND NOT coalesce(public.invoice_scope(source.id),false) THEN
    RAISE EXCEPTION 'The advance invoice is outside your access scope';
  END IF;

  rate:=CASE WHEN purchase_order.vat THEN .15 ELSE 0 END;
  SELECT coalesce(sum(c.amount),0) INTO collected FROM public.invoice_collections c
    WHERE c.invoice_id=source.id AND c.collection_date<=(current_timestamp AT TIME ZONE 'Asia/Riyadh')::date;
  collected:=least(collected, source.invoice_amount + round(source.invoice_amount*rate,2));

  -- Use the exact VAT difference on each invoice to match the displayed balance.
  SELECT coalesce(sum(i.advance_amortisation + round(i.invoice_amount*rate,2)
      - round((i.invoice_amount-i.advance_amortisation)*rate,2)),0) INTO allocated
    FROM public.invoices i WHERE i.advance_invoice_id=source.id AND i.id IS DISTINCT FROM NEW.id;
  allocated:=allocated + NEW.advance_amortisation + round(NEW.invoice_amount*rate,2)
    - round((NEW.invoice_amount-NEW.advance_amortisation)*rate,2);
  IF allocated>collected THEN
    RAISE EXCEPTION 'The deduction exceeds the collected advance balance';
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.dashboard_summary_trial_v1(p_filters jsonb DEFAULT '{}'::jsonb, p_group_metric text DEFAULT 'billed'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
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
  v_report_date date;
  v_invoice_criteria boolean;
  v_result jsonb;
begin
  if auth.uid() is null or public.current_user_role() is null or public.current_user_must_change_password() then
    raise insufficient_privilege using message='An active signed-in account with a completed password change is required.';
  end if;
  if v_from > v_to or v_due_from > v_due_to then raise invalid_parameter_value using message='The start date must be on or before the end date.'; end if;
  if p_group_metric not in ('billed','collections','advances','collectible','pending','retention','draft','overdue','unissued') then
    raise invalid_parameter_value using message='Unsupported grouped total.';
  end if;
  if v_focus not in ('','billed','collections','advances','collectible','pending','retention','draft') then raise invalid_parameter_value using message='Unsupported chart selection.'; end if;
  if v_focus<>'' then p_group_metric:=v_focus; end if;
  v_all_dates := v_from is null and v_to is null and (v_due_from is not null or v_due_to is not null or v_payment='Overdue' or v_attention='overdue');
  v_start := case when v_from is null and v_to is null and not v_all_dates then date_trunc('year',v_today)::date else v_from end;
  v_end := case when v_from is null and v_to is null and not v_all_dates then (date_trunc('year',v_today)+interval '1 year - 1 day')::date else v_to end;
  v_report_date := coalesce(v_to,v_today);
  v_invoice_criteria := v_status<>'' or v_payment<>'' or v_attention<>'' or v_due_from is not null or v_due_to is not null;
  with
  pr as materialized (select id,project_name,company,department from public.projects where (select public.can_read_module('projects'))),
  po as materialized (select p.*,coalesce(nullif(btrim(p.company),''),nullif(btrim(pr.company),''),'Unassigned') as customer_label,
    coalesce(nullif(btrim(p.department),''),nullif(btrim(pr.department),''),'Unassigned') as department_label,
    coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(p.project_name),''),'Unassigned') as project_label
    from public.pos p left join pr on pr.id=p.project_id where (select public.can_read_module('orders'))),
  po_no as materialized (select distinct on (po_no) po_no,id from po order by po_no,id desc),
  invoice_raw as materialized (
    select i.id,i.invoice_no,i.po_no,i.status,i.project_id,i.invoice_type,i.advance_invoice_id,i.start_date::date as invoice_date,i.approval_date::date as approval_date,
      case when i.approval_date is not null and i.payment_terms is not null then i.approval_date::date+i.payment_terms end as due_date,
      coalesce(i.retention_due_date,case when p.retention_applicable and p.retention_period_days is not null and i.approval_date is not null then i.approval_date::date+p.retention_period_days end) as retention_due,
      p.id as order_id,coalesce(p.project_id,i.project_id) as related_project_id,
      coalesce(nullif(btrim(p.company),''),nullif(btrim(pr.company),''),'Unassigned') as customer,
      coalesce(nullif(btrim(p.department),''),nullif(btrim(pr.department),''),'Unassigned') as department,
      coalesce(nullif(btrim(pr.project_name),''),nullif(btrim(p.project_name),''),nullif(btrim(i.project_name),''),'Unassigned') as project,
      case when lower(btrim(coalesce(i.status,''))) in ('canceled','cancelled','void') then 'cancelled'
        when lower(btrim(coalesce(i.status,'')))='draft' then 'draft'
        when i.status='Sent to Verification' then 'verification'
        when i.status='Waiting For Approval' then 'waiting' else 'issued' end as workflow,
      (pg_catalog.floor(((coalesce((greatest(0,coalesce(i.invoice_amount,0))),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as net,
      coalesce(p.vat,false) as taxable,
      greatest(0,coalesce(i.advance_amortisation,0)::double precision) as advance_ex_raw,
      greatest(0,coalesce(i.paid_amount,0)::double precision) as paid,
      greatest(0,coalesce(i.retention_released_amount,0)::double precision) as released,
      coalesce(i.retention_amount,0)::double precision+coalesce(i.retention_vat,0)::double precision as held_raw
    from public.invoices i left join po pi on pi.id=i.pos_id left join po_no pn on pi.id is null and pn.po_no=i.po_no
    left join po p on p.id=coalesce(pi.id,pn.id) left join pr on pr.id=coalesce(p.project_id,i.project_id)
    where (select public.can_read_module('invoices'))
  ),
  metric_a as (select r.*,(pg_catalog.floor(((coalesce((case when taxable then net*.15::double precision else 0 end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as vat,least(net,advance_ex_raw) as advance_ex from invoice_raw r),
  metric_b as (select a.*,(pg_catalog.floor(((coalesce((net+vat),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as total,(pg_catalog.floor(((coalesce((net-advance_ex+case when taxable then (pg_catalog.floor(((coalesce(((net-advance_ex)*.15::double precision),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) else 0 end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as payable_total from metric_a a),
  metric_c as (select b.*,(pg_catalog.floor(((coalesce((least(payable_total,paid+released)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as collected from metric_b b),
  metric_d as (select c.*,(pg_catalog.floor(((coalesce((greatest(0,payable_total-collected)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as remaining from metric_c c),
  metric_e as (select d.*,case when upper(btrim(coalesce(status,'')))='RETENTION' then remaining else least((pg_catalog.floor(((coalesce((greatest(0,held_raw-released)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),remaining) end as retention from metric_d d),
  metric_f as (select e.*,(pg_catalog.floor(((coalesce((case when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 0 else remaining-retention end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as balance,(pg_catalog.floor(((coalesce((total-payable_total),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as advance_applied from metric_e e),
  invoices as materialized (select f.*,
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
  retained as materialized (select * from live where eligible_retention),
  drafts as materialized (select * from live where draft_due),
  waiting as materialized (select * from live where workflow='waiting'),
  order_scope as materialized (select p.* from po p where (v_company='' or p.customer_label=v_company) and (v_department='' or p.department_label=v_department) and (v_project='' or p.project_label=v_project)
    and (not v_invoice_criteria or exists(select 1 from live i where i.order_id=p.id))),
  orders as materialized (select p.*,(pg_catalog.floor(((coalesce((coalesce(po_value_ex_vat,0)::double precision*case when vat then 1.15::double precision else 1::double precision end),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as gross from order_scope p where po_date is null or po_date::date<=v_report_date),
  period_orders as materialized (select * from orders where po_date is not null and (v_start is null or po_date::date>=v_start) and (v_end is null or po_date::date<=v_end)),
  order_billing as materialized (select order_id,sum(billing_total) as billed from invoices where workflow='issued' and approval_date<=v_report_date group by order_id),
  receipts as materialized (select c.id,c.invoice_id,c.collection_date,c.amount,c.collection_kind,i.customer,i.department,i.project,i.order_id from public.invoice_collections c join live i on i.id=c.invoice_id
    where (select public.can_read_module('collections')) and (v_start is null or c.collection_date>=v_start) and (v_end is null or c.collection_date<=v_end)),
  advances as materialized (select a.id,a.po_id,a.payment_date,a.amount,p.customer_label as customer,p.department_label as department,p.project_label as project from public.po_advance_payments a join order_scope p on p.id=a.po_id
    where (select public.can_read_module('collections')) and a.payment_date is not null and (v_start is null or a.payment_date>=v_start) and (v_end is null or a.payment_date<=v_end)),
  operational as materialized (select * from invoices where workflow<>'cancelled' and (v_company='' or customer=v_company) and (v_department='' or department=v_department) and (v_project='' or project=v_project)
    and (v_status='' or (case when lower(btrim(coalesce(status,''))) in ('bad debit','bad debits') then 'bad debits' else lower(btrim(coalesce(status,''))) end)=(case when v_status in ('bad debit','bad debits') then 'bad debits' else v_status end)) and (v_payment='' or case when v_payment='Overdue' then overdue else payment=v_payment end)
    and (v_due_from is null or due_date>=v_due_from) and (v_due_to is null or due_date<=v_due_to)),
  focus_invoices as materialized (select i.id from live i where
    (v_focus='billed' and exists(select 1 from billed b where b.id=i.id))
    or (v_focus='collections' and exists(select 1 from receipts r where r.invoice_id=i.id))
    or (v_focus='advances' and exists(select 1 from advances a where a.po_id=i.order_id))
    or (v_focus='collectible' and exists(select 1 from collectible c where c.id=i.id and c.balance>.005))
    or (v_focus='pending' and i.workflow='waiting')
    or (v_focus='retention' and i.eligible_retention and i.retention>.005)
    or (v_focus='draft' and i.draft_due)),
  chart_live as materialized (select * from live where v_focus='' or id in (select id from focus_invoices)),
  chart_orders as materialized (select * from order_scope p where v_focus='' or exists(select 1 from chart_live i where i.order_id=p.id) or (v_focus='advances' and exists(select 1 from advances a where a.po_id=p.id))),
  chart_receipts as materialized (select r.* from receipts r join chart_live i on i.id=r.invoice_id),
  chart_advances as materialized (select a.* from advances a join chart_orders p on p.id=a.po_id),
  chart_period_orders as materialized (select p.* from period_orders p join chart_orders c on c.id=p.id),
  chart_totals as (select jsonb_build_object(
    'collections',coalesce((select (pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_receipts),0),
    'advances',coalesce((select (pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_advances),0),
    'collectible',coalesce((select (pg_catalog.floor(((coalesce((sum(balance)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_live where workflow='issued' and due_date is not null and (v_start is null or due_date>=v_start) and (v_end is null or due_date<=v_end)),0),
    'retention',coalesce((select (pg_catalog.floor(((coalesce((sum(retention)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_live where eligible_retention),0),
    'periodPoValue',coalesce((select (pg_catalog.floor(((coalesce((sum(gross)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_period_orders),0),
    'periodPoInvoiced',coalesce((select (pg_catalog.floor(((coalesce((sum(billing_total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_live where workflow='issued' and approval_date is not null and (v_start is null or approval_date>=v_start) and (v_end is null or approval_date<=v_end)),0),
    'periodPoRemaining',coalesce((select (pg_catalog.floor(((coalesce((sum(greatest(0,p.gross-coalesce(b.billed,0)))),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from chart_period_orders p left join order_billing b on b.order_id=p.id),0)) as value),
  progress_due as materialized (select * from chart_live where workflow='issued' and lower(btrim(coalesce(status,''))) not in ('bad debit','bad debits') and due_date<v_today and (v_from is null or due_date>=v_from) and (v_to is null or due_date<=v_to)),
  progress_receipts as materialized (select c.* from public.invoice_collections c join operational i on i.id=c.invoice_id where (select public.can_read_module('collections')) and i.workflow='issued' and lower(btrim(coalesce(i.status,''))) not in ('bad debit','bad debits') and i.due_date<v_today and (v_focus='' or i.id in (select id from focus_invoices)) and c.collection_date>=coalesce(v_from,case when v_to is null then date_trunc('year',v_today)::date end,'-infinity'::date) and c.collection_date<=coalesce(v_to,case when v_from is null then (date_trunc('year',v_today)+interval '1 year - 1 day')::date end,'infinity'::date)),
  progress_approval as materialized (select * from chart_live where workflow in ('issued','waiting') and invoice_date<=v_today and (v_start is null or invoice_date>=v_start) and (v_end is null or invoice_date<=v_end)),
  progress_issuance as materialized (select * from chart_live where invoice_date<=v_today and (v_start is null or invoice_date>=v_start) and (v_end is null or invoice_date<=v_end)),
  progress_json as (select jsonb_build_object(
    'collection',jsonb_build_object('positive',coalesce((select (pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_receipts),0),'negative',coalesce((select (pg_catalog.floor(((coalesce((sum(balance)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_due),0),
      'positiveCount',(select count(distinct invoice_id) from progress_receipts where amount>.005),'negativeCount',(select count(*) from progress_due where balance>.005),
      'missingDateCount',(select count(*) from chart_live where workflow='issued' and due_date is null)),
    'approval',jsonb_build_object('positive',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_approval where workflow='issued'),0),'negative',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_approval where workflow='waiting'),0),
      'positiveCount',(select count(*) from progress_approval where workflow='issued' and total>.005),'negativeCount',(select count(*) from progress_approval where workflow='waiting' and total>.005),
      'missingDateCount',(select count(*) from chart_live where workflow in ('issued','waiting') and invoice_date is null)),
    'issuance',jsonb_build_object('positive',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_issuance where workflow in ('issued','waiting')),0),'negative',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from progress_issuance where workflow='draft'),0),
      'positiveCount',(select count(*) from progress_issuance where workflow in ('issued','waiting') and total>.005),'negativeCount',(select count(*) from progress_issuance where workflow='draft' and total>.005),
      'missingDateCount',(select count(*) from chart_live where invoice_date is null))) as value),
  totals as (select jsonb_build_object(
    'billed',coalesce((select (pg_catalog.floor(((coalesce((sum(billing_total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from billed),0),'billedNet',coalesce((select (pg_catalog.floor(((coalesce((sum(billing_net)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from billed),0),'billedVat',coalesce((select (pg_catalog.floor(((coalesce((sum(billing_vat)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from billed),0),
    'collections',coalesce((select (pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from receipts),0),'advances',coalesce((select (pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from advances),0),
    'collectible',coalesce((select (pg_catalog.floor(((coalesce((sum(balance)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from collectible),0),'pending',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from waiting),0),'draft',coalesce((select (pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from drafts),0),
    'retention',coalesce((select (pg_catalog.floor(((coalesce((sum(retention)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from retained),0),'overdueRetention',coalesce((select (pg_catalog.floor(((coalesce((sum(retention)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from retained where retention_due<v_report_date and retention>.005),0),
    'periodPoValue',coalesce((select (pg_catalog.floor(((coalesce((sum(gross)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from period_orders),0),'periodPoInvoiced',coalesce((select (pg_catalog.floor(((coalesce((sum(billing_total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from billed),0),
    'periodPoRemaining',coalesce((select (pg_catalog.floor(((coalesce((sum(greatest(0,p.gross-coalesce(b.billed,0)))),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) from period_orders p left join order_billing b on b.order_id=p.id),0)) as value),
  counts as (select jsonb_build_object('billed',(select count(*) from billed),'collections',(select count(distinct invoice_id) from receipts),'advances',(select count(*) from advances),
    'collectible',(select count(*) from collectible where balance>.005),'pending',(select count(*) from waiting),'draft',(select count(*) from drafts),'retention',(select count(*) from retained where retention>.005),
    'undatedDraft',(select count(*) from live where workflow='draft' and invoice_date is null),'undatedRetention',(select count(*) from retained where retention>.005 and retention_due is null)) as value),
  alerts as (select jsonb_agg(jsonb_build_object('key',key,'count',n,'amount',amount) order by key) as value from (
    select 'draftDue' as key,count(*) as n,coalesce((pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) as amount from operational where workflow='draft' and invoice_date<v_today
    union all select 'draftToday',count(*),coalesce(round(sum(total)::numeric,2),0) from operational where workflow='draft' and invoice_date=v_today
    union all select 'draftFuture',count(*),coalesce(round(sum(total)::numeric,2),0) from operational where workflow='draft' and invoice_date>v_today
    union all select 'waiting',count(*),coalesce((pg_catalog.floor(((coalesce((sum(total)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) from operational where workflow='waiting'
    union all select 'overdue',count(*),coalesce((pg_catalog.floor(((coalesce((sum(balance)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100),0) from operational where overdue and (v_from is null or due_date>=v_from) and (v_to is null or due_date<=v_to)) a),
  group_entries as (
    select customer,department,project,billing_total as amount from billed where p_group_metric='billed'
    union all select customer,department,project,amount from receipts where p_group_metric='collections'
    union all select customer,department,project,amount from advances where p_group_metric='advances'
    union all select customer,department,project,balance from collectible where p_group_metric='collectible'
    union all select customer,department,project,total from waiting where p_group_metric in ('pending','unissued')
    union all select customer,department,project,total from drafts where p_group_metric in ('draft','unissued')
    union all select customer,department,project,retention from retained where p_group_metric='retention'
    union all select customer,department,project,balance from live where p_group_metric='overdue' and overdue and (v_from is null or due_date>=v_from) and (v_to is null or due_date<=v_to)),
  grouped as (select dimension,label,(pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as amount,count(*) as n from group_entries cross join lateral (values ('company',customer),('department',department),('project',project)) dims(dimension,label) group by dimension,label having abs((pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100))>.005),
  group_json as (select coalesce(jsonb_agg(jsonb_build_object('dimension',dimension,'label',label,'amount',amount,'count',n) order by dimension,amount desc,label),'[]'::jsonb) as value from grouped),
  month_events as (
    select to_char(invoice_date,'YYYY-MM') as month,'invoiced' as series,total as amount from chart_live where workflow='issued' and invoice_date is not null and (v_start is null or invoice_date>=v_start) and (v_end is null or invoice_date<=v_end)
    union all select to_char(due_date,'YYYY-MM'),'expected',total from chart_live where workflow='issued' and lower(btrim(coalesce(status,''))) not in ('bad debit','bad debits') and due_date is not null and (v_start is null or due_date>=v_start) and (v_end is null or due_date<=v_end)
    union all select to_char(collection_date,'YYYY-MM'),'actual',amount from chart_receipts
    union all select case when v_from is null and v_to is null and not v_all_dates and due_date<date_trunc('year',v_today)::date then 'earlier' else to_char(due_date,'YYYY-MM') end,'overdue',balance from chart_live where overdue
      and ((v_from is null and v_to is null and not v_all_dates) or ((v_start is null or due_date>=v_start) and (v_end is null or due_date<=v_end)))),
  month_sums as (select month,series,(pg_catalog.floor(((coalesce((sum(amount)),0)::double precision+2.220446049250313e-16::double precision)*100)+0.5)/100) as amount from month_events group by month,series),
  month_json as (select coalesce(jsonb_agg(jsonb_build_object('month',month,'series',series,'amount',amount) order by month,series),'[]'::jsonb) as value from month_sums),
  cutoff_receipts as materialized (
    select c.invoice_id, sum(c.amount)::double precision as paid_through_cutoff,
      sum(c.amount) filter(where c.collection_kind='retention') as retention_through_cutoff
    from public.invoice_collections c join live i on i.id=c.invoice_id
    where c.collection_date::date<=v_report_date and (select public.can_read_module('collections'))
    group by c.invoice_id
  ),
  cutoff_balances as (
    select i.*,
      greatest(0,i.payable_total-case when v_report_date>=v_today then i.paid+i.released
        else coalesce(c.paid_through_cutoff,0) end) as remaining_cutoff,
      greatest(0,i.held_raw-case when v_report_date>=v_today then i.released else coalesce(c.retention_through_cutoff,0) end) as held_cutoff
    from live i left join cutoff_receipts c on c.invoice_id=i.id
    where i.workflow='issued' and i.approval_date<=v_report_date
      and (v_report_date>=v_today or (select public.can_read_module('collections')))
      and lower(btrim(coalesce(i.status,''))) not in ('bad debit','bad debits')
  ),
  obligations as (
    select id, invoice_no, po_no, order_id, due_date as event_date,
      case when invoice_type='advance_payment' then 'Advance invoice' else 'Invoice' end as category,
      least(balance,greatest(0,remaining_cutoff-least(held_cutoff,remaining_cutoff))) as amount
    from cutoff_balances
    union all
    select id, invoice_no, po_no, order_id, retention_due, 'Retention',
      least(retention,held_cutoff,remaining_cutoff) from cutoff_balances
  ),
  financial_rows as materialized (
    select 'overdue' as measure, id, invoice_no, po_no, order_id, event_date, category, amount::numeric
      from obligations where event_date<v_report_date and amount>.005
    union all
    select 'collectible', id, invoice_no, po_no, order_id, event_date, category, amount::numeric
      from obligations where (event_date is null or event_date>=v_report_date) and amount>.005
    union all
    select 'expected', id, invoice_no, po_no, order_id, event_date, category, amount::numeric
      from obligations where event_date is not null and (v_start is null or event_date>=v_start)
        and (v_end is null or event_date<=v_end) and amount>.005
    union all
    select 'actual', i.id, i.invoice_no, i.po_no, i.order_id, r.collection_date::date,
      case when i.invoice_type='advance_payment' then 'Advance collection' else 'Invoice collection' end,
      r.amount::numeric
    from receipts r join live i on i.id=r.invoice_id where i.workflow<>'draft' and r.collection_date::date<=least(v_report_date,v_today)
    union all
    select measures.key, null, null, p.po_no, p.id, a.payment_date::date, 'Legacy advance collection', a.amount::numeric
    from advances a join order_scope p on p.id=a.po_id
    cross join (values ('actual'),('advances')) measures(key)
  ),
  kpi_rows as materialized (
    select * from financial_rows
    union all
    select 'billed',id,invoice_no,po_no,order_id,approval_date,'Billing',billing_total::numeric from billed
    union all
    select 'collections',i.id,i.invoice_no,i.po_no,i.order_id,r.collection_date::date,'Collection',r.amount::numeric
      from receipts r join live i on i.id=r.invoice_id
    union all
    select 'net_collectible',id,invoice_no,po_no,order_id,due_date,'Net collectible',balance::numeric
      from collectible where balance>.005
    union all
    select 'pending',id,invoice_no,po_no,order_id,invoice_date,'Pending Approval',total::numeric from waiting
    union all
    select 'retention',id,invoice_no,po_no,order_id,event_date,'Retention',amount::numeric
      from obligations where category='Retention' and amount>.005
        and (event_date is not null or (v_from is null and v_to is null))
    union all
    select 'draft',id,invoice_no,po_no,order_id,invoice_date,'Draft',total::numeric from drafts
  ),
  financial_summary as (
    select measure,round(sum(round(amount,2)),2) as amount,count(*) as count
    from financial_rows group by measure
  ),
  financial_json as (
    select jsonb_build_object(
      'summary',coalesce((select jsonb_object_agg(measure,jsonb_build_object('amount',amount,'count',count)) from financial_summary),'{}'::jsonb),
      'rows',coalesce((select jsonb_agg(to_jsonb(r) order by event_date nulls last, invoice_no, category)
        from (select measure,id,invoice_no,po_no,order_id,event_date,category,round(amount,2) as amount
          from kpi_rows where measure=p_filters->>'financialMeasure') r),'[]'::jsonb),
      'undatedRetentionReleases',(select count(*) from live i where i.released>coalesce((select sum(c.amount) from public.invoice_collections c where c.invoice_id=i.id and c.collection_kind='retention'),0)+.005),
      'historicalUnavailable',v_report_date<v_today and NOT coalesce((select public.can_read_module('collections')),false)
    ) as value
  ),
  comparison_unfiltered as (
    select 'invoice' as kind, i.id, i.invoice_no, i.po_no, i.order_id,
      i.invoice_date as event_date,
      case i.workflow when 'draft' then 'Not Issued' when 'verification' then 'Sent to Verification' when 'waiting' then 'Not Approved' else 'Approved' end as category,
      i.billing_total::numeric as amount, false as is_retention
    from live i
    union all
    select 'due', o.id, o.invoice_no, o.po_no, o.order_id, o.event_date,
      concat(case when o.category='Retention' then 'Retention ' else '' end,
        case when o.event_date<v_report_date then 'Overdue' when o.event_date=v_report_date then 'Due' else 'Not Due' end),
      o.amount::numeric, o.category='Retention'
    from obligations o where o.amount>.005
    union all
    select 'collection', r.id, r.invoice_no, r.po_no, r.order_id, r.event_date, 'Collected', r.amount, false
    from financial_rows r where r.measure='actual' and r.event_date<=least(v_today,v_report_date)
    union all
    select 'collection', o.id, o.invoice_no, o.po_no, o.order_id, o.event_date,
      case when o.event_date<v_report_date then 'Overdue' else 'Not Collected' end, o.amount::numeric, o.category='Retention'
    from obligations o where o.amount>.005
  ),
  comparison_dated as (
    select r.*,(r.event_date<v_start and (
      (r.kind='invoice' and r.category in ('Not Issued','Sent to Verification','Not Approved'))
      or (r.kind in ('due','collection') and r.category='Overdue')
      or (r.kind='due' and r.is_retention)
    )) is true as is_opening,
    (r.kind='due' and r.is_retention and r.event_date>v_end) is true as is_future_retention
    from comparison_unfiltered r
  ),
  comparison_rows as materialized (
    select r.*,round(r.amount,2) as rounded_amount
    from comparison_dated r
    where r.is_future_retention
      or (r.is_opening and (v_end is null or v_start<=v_end))
      or (r.event_date is not null and (v_start is null or r.event_date>=v_start) and (v_end is null or r.event_date<=v_end))
      or (r.event_date is null and v_from is null and v_to is null)
  ),
  comparison_sums as (
    select case when is_opening then 'opening' when is_future_retention then 'future_retention' else coalesce(to_char(event_date,'YYYY-MM'),'undated') end as month,kind,category as label,
      sum(rounded_amount) as amount
    from comparison_rows group by 1,2,3
  ),
  comparison_data as (
    select jsonb_build_object(
      'series',coalesce((select jsonb_agg(to_jsonb(s) order by case month when 'opening' then 0 when 'undated' then 2 when 'future_retention' then 3 else 1 end,month,kind,label) from comparison_sums s),'[]'::jsonb),
      'rows',coalesce((select jsonb_agg(to_jsonb(r) order by event_date nulls last,invoice_no,category)
        from (
          select id,invoice_no,po_no,order_id,event_date,category,rounded_amount as amount
          from comparison_rows where kind=p_filters->>'comparisonKind' and (category=p_filters->>'comparisonCategory'
            or (kind='due' and is_retention and p_filters->>'comparisonCategory'='Retained'))
            and (case
              when p_filters->>'comparisonOpening'='true' then is_opening
              when p_filters->>'comparisonFutureRetention'='true' then is_future_retention
              when p_filters->>'comparisonUndated'='true' then event_date is null
              when nullif(p_filters->>'comparisonFrom','') is not null or nullif(p_filters->>'comparisonTo','') is not null then
                not is_opening and not is_future_retention
                and (nullif(p_filters->>'comparisonFrom','') is null or event_date>=nullif(p_filters->>'comparisonFrom','')::date)
                and (nullif(p_filters->>'comparisonTo','') is null or event_date<=nullif(p_filters->>'comparisonTo','')::date)
              else true end)
        ) r),'[]'::jsonb)
    ) as value
  ),
  choices as (select distinct customer,department,project from invoices union select customer_label,department_label,project_label from po union select coalesce(nullif(btrim(company),''),'Unassigned'),coalesce(nullif(btrim(department),''),'Unassigned'),coalesce(nullif(btrim(project_name),''),'Unassigned') from pr where not exists(select 1 from po where po.project_id=pr.id)),
  choice_json as (select coalesce(jsonb_agg(to_jsonb(c) order by customer,department,project),'[]'::jsonb) as value from choices c),
  status_json as (select coalesce(jsonb_agg(s order by s),'[]'::jsonb) as value from (select distinct case when lower(btrim(status)) in ('bad debit','bad debits') then 'Bad Debit' else btrim(status) end as s from invoices where nullif(btrim(status),'') is not null) st)
  select jsonb_build_object('version',1,'asOf',v_today,'reportDate',v_report_date,'year',extract(year from v_today)::integer,'allPeriods',v_all_dates,'groupMetric',p_group_metric,
    'chartFocus',v_focus,'chartTotals',chart_totals.value,'progress',progress_json.value,'totals',totals.value,'counts',counts.value,'alerts',alerts.value,'groups',group_json.value,'monthly',month_json.value,'comparison',comparison_data.value,'financial',financial_json.value,'choices',choice_json.value,'invoiceStatuses',status_json.value)
    into v_result from totals,counts,alerts,group_json,month_json,choice_json,status_json,progress_json,chart_totals,comparison_data,financial_json;
  return v_result;
end;
$function$;
NOTIFY pgrst,'reload schema';