BEGIN;
CREATE OR REPLACE VIEW public.financial_report_invoice_source_v1 WITH (security_invoker=true) AS
WITH raw AS (
 SELECT i.*, coalesce(pi.id,pn.id) AS order_id,coalesce(pi.project_id,pn.project_id,i.project_id) AS order_project_id,
   coalesce(pi.vat,pn.vat,false) AS vat_applicable,
   coalesce(pi.erp_code,pn.erp_code) AS erp_code,
   coalesce(nullif(pi.company,''),nullif(pn.company,''),nullif(pr.company,''),'Unassigned') AS company,
   coalesce(nullif(pi.department,''),nullif(pn.department,''),nullif(pr.department,''),'Unassigned') AS department,
   coalesce(nullif(pr.project_name,''),nullif(pi.project_name,''),nullif(pn.project_name,''),nullif(i.project_name,'')) AS display_project,
   i.approval_date::date+coalesce(i.payment_terms,0) AS due_date,
   coalesce(i.retention_due_date,CASE WHEN coalesce(pi.retention_applicable,pn.retention_applicable) THEN i.approval_date::date+coalesce(pi.retention_period_days,pn.retention_period_days) END) AS held_due,
   CASE WHEN lower(btrim(coalesce(i.status,''))) IN ('cancelled','canceled','void') THEN 'cancelled'
     WHEN lower(btrim(coalesce(i.status,'')))='draft' THEN 'draft'
     WHEN lower(btrim(coalesce(i.status,'')))='sent to verification' THEN 'verification'
     WHEN lower(btrim(coalesce(i.status,''))) ~ '^(1-|2-)?(submitted|pending|pending approval|awaiting approval|waiting approval|waiting for approval)$' THEN 'waiting'
     ELSE 'issued' END AS workflow,
   lower(btrim(coalesce(i.status,''))) IN ('bad debit','bad debits') AS is_bad,
   round(greatest(coalesce(i.invoice_amount,0),0),2) AS net,
   (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date AS today
 FROM public.invoices i
 LEFT JOIN public.pos pi ON pi.id=i.pos_id
 LEFT JOIN public.pos pn ON pi.id IS NULL AND pn.po_no=i.po_no
 LEFT JOIN public.projects pr ON pr.id=coalesce(i.project_id,pi.project_id,pn.project_id)
 WHERE (SELECT public.can_read_module('invoices')) AND NOT (SELECT coalesce(public.current_user_must_change_password(),true))
), a AS (
 SELECT raw.*,CASE WHEN vat_applicable THEN round(net*.15,2) ELSE 0 END AS vat_amount,
 least(net,greatest(coalesce(advance_amortisation,0),0)) AS advance_ex
 FROM raw
), b AS (
 SELECT a.*, net+vat_amount AS invoice_total,round(net-advance_ex,2) AS net_invoice_amount,
 round(net-advance_ex,2)+CASE WHEN vat_applicable THEN round(round(net-advance_ex,2)*.15,2) ELSE 0 END AS payable_total
 FROM a
), c AS (
 SELECT b.*,round(least(payable_total,greatest(coalesce(paid_amount,0),0)+greatest(coalesce(retention_released_amount,0),0)),2) AS collected
 FROM b
), d AS (
 SELECT c.*,round(greatest(payable_total-collected,0),2) AS remaining
 FROM c
), e AS (
 SELECT d.*,CASE WHEN upper(btrim(coalesce(status,'')))='RETENTION' THEN remaining ELSE least(round(greatest(coalesce(retention_amount,0)+coalesce(retention_vat,0)-greatest(coalesce(retention_released_amount,0),0),0),2),remaining) END AS retention_balance
 FROM d
), f AS (
 SELECT e.*,CASE WHEN is_bad THEN 0 ELSE round(remaining-retention_balance,2) END AS balance
 FROM e
)
SELECT f.*,
  CASE WHEN is_bad THEN 'Bad Debit'
       WHEN payable_total>0 AND remaining<=.005 THEN 'Paid'
       WHEN workflow='issued' AND due_date<today AND balance>.005 THEN 'Overdue'
       WHEN balance>.005 THEN CASE WHEN collected>.005 THEN 'Partially Paid' ELSE 'Unpaid' END
       WHEN retention_balance>.005 THEN 'Retention Only'
       WHEN coalesce(paid_amount,0)<=0 THEN 'Unpaid'
       WHEN invoice_total-coalesce(paid_amount,0)<=0 THEN 'Paid' ELSE 'Partially Paid' END AS register_status,
  (workflow='cancelled' OR is_bad OR (invoice_total>0 AND coalesce(paid_amount,0)+coalesce(retention_released_amount,0)+.005>=payable_total AND retention_balance<=.005)) AS is_closed,
  (workflow='issued' AND nullif(btrim(invoice_no),'') IS NOT NULL AND lower(btrim(coalesce(status,''))) IN ('approved','3-approved','partially paid','completed','paid','retention','bad debit','bad debits')) AS retained_invoice,
  CASE WHEN advance_invoice_id IS NULL THEN net ELSE net-advance_ex END AS billing_net,
  CASE WHEN advance_invoice_id IS NULL THEN vat_amount ELSE payable_total-(net-advance_ex) END AS billing_vat,
  CASE WHEN advance_invoice_id IS NULL THEN invoice_total ELSE payable_total END AS billing_total
FROM f;
REVOKE ALL ON public.financial_report_invoice_source_v1 FROM PUBLIC,anon;
GRANT SELECT ON public.financial_report_invoice_source_v1 TO authenticated;

-- Standalone Financial Reports. RLS remains authoritative. All rows and totals
-- are calculated before the final bounded cursor/offset page is returned.
CREATE OR REPLACE FUNCTION public.financial_report_page_v1(
 p_filters jsonb DEFAULT '{}'::jsonb,p_kind text DEFAULT 'invoices',p_offset integer DEFAULT 0,p_limit integer DEFAULT 50,p_summary boolean DEFAULT false,p_after bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project','')));po text:=lower(btrim(coalesce(p_filters->>'po','')));
 invstatus text:=lower(btrim(coalesce(p_filters->>'state','')));payment text:=lower(btrim(coalesce(p_filters->>'payment','')));
 q text:=lower(btrim(coalesce(p_filters->>'search','')));recordstate text:=coalesce(p_filters->>'recordState','all');focus text:=coalesce(p_filters->>'focus','');
 f date:=nullif(p_filters->>'from','')::date;t date:=nullif(p_filters->>'to','')::date;df date:=nullif(p_filters->>'dueFrom','')::date;dt date:=nullif(p_filters->>'dueTo','')::date;
 v_today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;v_start date;v_end date;v_asof date;v_report_date date;
 narrowed boolean;result jsonb;v_cursor bigint:=p_after;v_rows jsonb:='[]'::jsonb;v_chunk jsonb;v_size integer;v_skip integer:=CASE WHEN p_after IS NULL THEN p_offset ELSE 0 END;v_last bigint;
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN('invoices','collections','pos','projects','customers') OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_offset IS NULL OR p_offset<0 OR p_summary IS NULL OR length(q)>200 OR f>t OR df>dt OR recordstate NOT IN('all','open','closed') OR focus NOT IN('','Billing Incl VAT','Collections','Advances Received','Net Collectible','Pending Approval','Retention','Draft') THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module(CASE WHEN p_kind='pos' THEN 'orders' ELSE p_kind END,'view'),false) THEN RAISE insufficient_privilege; END IF;
 IF invstatus='bad debits' THEN invstatus:='bad debit';END IF;
 v_start:=coalesce(f,df);v_end:=coalesce(t,dt);v_report_date:=coalesce(v_end,v_today);v_asof:=coalesce(t,v_today);
 IF v_start IS NULL AND v_end IS NULL THEN v_start:=date_trunc('year',v_today)::date;v_end:=(date_trunc('year',v_today)+interval '1 year - 1 day')::date;END IF;
 narrowed:=f IS NOT NULL OR t IS NOT NULL OR df IS NOT NULL OR dt IS NOT NULL OR q<>'' OR payment<>'' OR invstatus<>'';
 IF NOT p_summary AND focus='' AND p_kind IN('invoices','collections') THEN
 LOOP
 WITH candidate AS MATERIALIZED (
 SELECT i.id FROM public.invoices i WHERE(v_cursor IS NULL OR i.id>v_cursor)
 AND(po='' OR lower(i.po_no)=po)
 AND(f IS NULL OR coalesce(i.approval_date,i.start_date)::date>=f) AND(t IS NULL OR coalesce(i.approval_date,i.start_date)::date<=t)
 AND(df IS NULL OR i.approval_date::date+coalesce(i.payment_terms,0)>=df) AND(dt IS NULL OR i.approval_date::date+coalesce(i.payment_terms,0)<=dt)
 ORDER BY i.id LIMIT 128
 ), candidates AS MATERIALIZED(
 SELECT i.*,lower(btrim(coalesce(i.status,''))) IN('completed','competed','complete','paid','fully paid','bad debit','bad debits') report_closed,
 CASE WHEN i.is_bad THEN 'Bad Debit' WHEN i.workflow='cancelled' THEN 'Canceled' WHEN i.workflow<>'issued' THEN 'Not Issued'
 WHEN i.retention_balance>.005 AND upper(btrim(coalesce(i.status,'')))='RETENTION' THEN 'Retention Only'
 WHEN i.balance<=.005 THEN 'Paid' WHEN i.due_date<v_today THEN 'Overdue'
 WHEN i.collected>.005 THEN 'Partially Paid' ELSE 'Unpaid' END report_payment,
 CASE WHEN i.retained_invoice THEN i.retention_balance ELSE 0 END report_retention
 FROM candidate c CROSS JOIN LATERAL(SELECT * FROM public.financial_report_invoice_source_v1 i WHERE i.id=c.id LIMIT 1)i
 ), matches AS MATERIALIZED(
 SELECT * FROM candidates i WHERE(recordstate='all' OR i.report_closed=(recordstate='closed'))
 AND(co='' OR lower(i.company)=co) AND(dept='' OR lower(i.department)=dept) AND(pr='' OR lower(i.display_project)=pr)
 AND(payment='' OR lower(i.report_payment)=payment) AND(invstatus='' OR lower(CASE WHEN i.is_bad THEN 'Bad Debit' ELSE i.status END)=invstatus)
 AND(q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.description,i.company,i.department,i.status,i.report_payment)),q)>0)
 AND(p_kind='invoices' OR(i.workflow='issued' AND i.balance>.005))
 )
 SELECT coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id) FROM(SELECT * FROM matches ORDER BY id OFFSET v_skip LIMIT p_limit+1-jsonb_array_length(v_rows))x),'[]'::jsonb),
 (SELECT count(*) FROM candidate),(SELECT max(id) FROM candidate),greatest(v_skip-(SELECT count(*) FROM matches),0)
 INTO v_chunk,v_size,v_last,v_skip;
 v_rows:=v_rows||v_chunk;
 EXIT WHEN jsonb_array_length(v_rows)>p_limit OR v_size<128;
 v_cursor:=v_last;
 END LOOP;
 RETURN jsonb_build_object('records',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN v_rows-p_limit ELSE v_rows END,'next',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN p_offset+p_limit END,'after',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN (v_rows->(p_limit-1)->>'id')::bigint END);
 END IF;
 WITH raw AS MATERIALIZED (
 SELECT i.*,lower(btrim(coalesce(i.status,''))) IN('completed','competed','complete','paid','fully paid','bad debit','bad debits') report_closed,
 CASE WHEN i.is_bad THEN 'Bad Debit' WHEN i.workflow='cancelled' THEN 'Canceled' WHEN i.workflow<>'issued' THEN 'Not Issued'
 WHEN i.retention_balance>.005 AND upper(btrim(coalesce(i.status,'')))='RETENTION' THEN 'Retention Only'
 WHEN i.balance<=.005 THEN 'Paid' WHEN i.due_date<v_today THEN 'Overdue'
 WHEN i.collected>.005 THEN 'Partially Paid' ELSE 'Unpaid' END report_payment,
 CASE WHEN i.retained_invoice THEN i.retention_balance ELSE 0 END report_retention
 FROM public.financial_report_invoice_source_v1 i
 ), base AS MATERIALIZED (
 SELECT * FROM raw i WHERE (recordstate='all' OR i.report_closed=(recordstate='closed'))
 AND(co='' OR lower(i.company)=co) AND(dept='' OR lower(i.department)=dept) AND(pr='' OR lower(i.display_project)=pr) AND(po='' OR lower(i.po_no)=po)
 AND(payment='' OR lower(i.report_payment)=payment) AND(invstatus='' OR lower(CASE WHEN i.is_bad THEN 'Bad Debit' ELSE i.status END)=invstatus)
 AND(q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.description,i.company,i.department,i.status,i.report_payment)),q)>0)
 ), orders AS MATERIALIZED(
 SELECT p.*,round(coalesce(p.po_value_ex_vat,0)*CASE WHEN p.vat THEN 1.15 ELSE 1 END,2) gross
 FROM public.pos p WHERE(co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr) AND(po='' OR lower(p.po_no)=po)
 AND(recordstate='all' OR EXISTS(SELECT 1 FROM raw i WHERE i.order_id=p.id AND i.report_closed=(recordstate='closed')) OR(recordstate='open' AND NOT EXISTS(SELECT 1 FROM raw i WHERE i.order_id=p.id)))
 AND((payment='' AND invstatus='') OR EXISTS(SELECT 1 FROM base i WHERE i.order_id=p.id))
 AND(q='' OR EXISTS(SELECT 1 FROM base i WHERE i.order_id=p.id) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),q)>0)
 ), live AS MATERIALIZED(SELECT * FROM base WHERE workflow<>'cancelled'),
 billed AS MATERIALIZED(SELECT * FROM live WHERE workflow='issued' AND approval_date IS NOT NULL AND(v_start IS NULL OR approval_date::date>=v_start) AND(v_end IS NULL OR approval_date::date<=v_end)),
 receipts AS MATERIALIZED(SELECT c.* FROM public.invoice_collections c JOIN live i ON i.id=c.invoice_id WHERE(SELECT public.can_read_module('collections')) AND(v_start IS NULL OR c.collection_date>=v_start) AND(v_end IS NULL OR c.collection_date<=v_end)),
 advances_scope AS MATERIALIZED(SELECT a.* FROM public.po_advance_payments a JOIN orders p ON p.id=a.po_id WHERE (SELECT public.can_read_module('collections'))),
 advances AS MATERIALIZED(SELECT * FROM advances_scope WHERE payment_date IS NOT NULL AND(v_start IS NULL OR payment_date>=v_start) AND(v_end IS NULL OR payment_date<=v_end)),
 collectible AS MATERIALIZED(SELECT * FROM live WHERE workflow='issued' AND due_date IS NOT NULL AND(v_start IS NULL OR due_date>=v_start) AND(v_end IS NULL OR due_date<=v_end)),
 history AS MATERIALIZED(SELECT c.invoice_id,sum(c.amount) total,coalesce(sum(c.amount) FILTER(WHERE c.collection_kind='retention'),0) released FROM public.invoice_collections c JOIN live i ON i.id=c.invoice_id WHERE v_asof<v_today AND c.collection_date<=v_asof GROUP BY c.invoice_id),
 retained AS MATERIALIZED(SELECT i.*,CASE WHEN v_asof<v_today THEN round(least(i.retention_balance,greatest(coalesce(i.retention_amount,0)+coalesce(i.retention_vat,0)-coalesce(h.released,0),0),greatest(i.payable_total-coalesce(h.total,0),0)),2) ELSE i.retention_balance END held
 FROM live i LEFT JOIN history h ON h.invoice_id=i.id WHERE i.retained_invoice AND NOT i.is_bad AND i.approval_date::date<=v_asof AND((f IS NULL AND t IS NULL) OR i.held_due IS NOT NULL) AND(df IS NULL OR i.due_date>=df) AND(dt IS NULL OR i.due_date<=dt)),
 picked AS MATERIALIZED (
 SELECT i.* FROM base i WHERE CASE focus
 WHEN 'Billing Incl VAT' THEN i.id IN(SELECT id FROM billed)
 WHEN 'Collections' THEN i.id IN(SELECT invoice_id FROM receipts)
 WHEN 'Advances Received' THEN i.workflow<>'cancelled' AND i.order_id IN(SELECT po_id FROM advances)
 WHEN 'Net Collectible' THEN i.id IN(SELECT id FROM collectible WHERE balance>.005)
 WHEN 'Pending Approval' THEN i.workflow='waiting'
 WHEN 'Retention' THEN i.id IN(SELECT id FROM retained WHERE held>.005)
 WHEN 'Draft' THEN i.workflow='draft' AND i.start_date::date<=v_today
 ELSE (f IS NULL OR coalesce(i.approval_date,i.start_date)::date>=f) AND(t IS NULL OR coalesce(i.approval_date,i.start_date)::date<=t) AND(df IS NULL OR i.due_date>=df) AND(dt IS NULL OR i.due_date<=dt) END
 ), picked_orders AS MATERIALIZED(
 SELECT p.* FROM orders p WHERE CASE WHEN focus<>'' THEN p.id IN(SELECT order_id FROM picked) OR(focus='Advances Received' AND p.id IN(SELECT po_id FROM advances)) ELSE NOT narrowed OR p.po_no IN(SELECT po_no FROM picked) END
 ), picked_projects AS MATERIALIZED(
 SELECT p.* FROM public.projects p WHERE(co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr)
 AND(recordstate='all' OR EXISTS(SELECT 1 FROM raw i WHERE i.order_project_id=p.id AND i.report_closed=(recordstate='closed')) OR(recordstate='open' AND NOT EXISTS(SELECT 1 FROM raw i WHERE i.order_project_id=p.id)))
 AND CASE WHEN focus<>'' THEN p.id IN(SELECT order_project_id FROM picked UNION SELECT project_id FROM picked_orders) ELSE (po='' OR p.id IN(SELECT project_id FROM picked_orders)) AND(NOT narrowed OR p.id IN(SELECT project_id FROM picked)) END
 ), order_billing AS MATERIALIZED(SELECT order_id,sum(invoice_total) billed,sum(coalesce(advance_amortisation,0)) amort FROM picked WHERE workflow='issued' GROUP BY order_id),
 project_billing AS MATERIALIZED(SELECT order_project_id project_id,sum(invoice_total) billed,sum(collected) collected,sum(balance) balance,sum(report_retention) retention FROM picked WHERE workflow='issued' GROUP BY order_project_id),
 project_orders AS MATERIALIZED(SELECT project_id,count(*) qty,sum(gross) gross FROM picked_orders GROUP BY project_id),
 customer_keys AS MATERIALIZED(SELECT coalesce(nullif(btrim(company),''),'Unassigned') name FROM picked_projects UNION SELECT coalesce(nullif(btrim(company),''),'Unassigned') FROM picked_orders UNION SELECT coalesce(nullif(btrim(company),''),'Unassigned') FROM picked WHERE workflow='issued'),
 customer_projects AS MATERIALIZED(SELECT name,count(DISTINCT project_id) qty FROM(SELECT coalesce(nullif(btrim(company),''),'Unassigned') name,id project_id FROM picked_projects UNION ALL SELECT company,project_id FROM picked WHERE workflow='issued') c GROUP BY name),
 customer_pos AS MATERIALIZED(SELECT name,count(DISTINCT po_no) qty FROM(SELECT coalesce(nullif(btrim(company),''),'Unassigned') name,po_no FROM picked_orders UNION ALL SELECT company,po_no FROM picked WHERE workflow='issued' AND nullif(btrim(po_no),'') IS NOT NULL) c GROUP BY name),
 customer_order_values AS MATERIALIZED(SELECT coalesce(nullif(btrim(company),''),'Unassigned') name,sum(gross) gross FROM picked_orders GROUP BY 1),
 customer_inv AS MATERIALIZED(SELECT company name,count(*) qty,sum(coalesce(advance_amortisation,0)) amort,sum(net_invoice_amount) net,sum(vat_amount) vat,sum(invoice_total) gross,sum(collected) paid,sum(balance) balance,sum(report_retention) retention FROM picked WHERE workflow='issued' GROUP BY company),
 output AS MATERIALIZED (
 SELECT i.id::text key,to_jsonb(i) data FROM picked i WHERE p_kind='invoices' OR(p_kind='collections' AND i.workflow='issued' AND i.balance>.005)
 UNION ALL SELECT p.id::text,to_jsonb(p)||jsonb_build_object('billed',coalesce(b.billed,0),'amort',coalesce(b.amort,0),'advance',coalesce(p.po_value_ex_vat,0)*coalesce(p.advance_payment_percentage,0)/100,'remaining',p.gross-coalesce(b.billed,0),'advance_balance',greatest(0,coalesce(p.po_value_ex_vat,0)*coalesce(p.advance_payment_percentage,0)/100-coalesce(b.amort,0))) FROM picked_orders p LEFT JOIN order_billing b ON b.order_id=p.id WHERE p_kind='pos'
 UNION ALL SELECT p.id::text,to_jsonb(p)||jsonb_build_object('po_count',coalesce(o.qty,0),'po_gross',coalesce(o.gross,0),'billed',coalesce(b.billed,0),'collected',coalesce(b.collected,0),'balance',coalesce(b.balance,0),'retention',coalesce(b.retention,0)) FROM picked_projects p LEFT JOIN project_orders o ON o.project_id=p.id LEFT JOIN project_billing b ON b.project_id=p.id WHERE p_kind='projects'
 UNION ALL SELECT k.name,jsonb_build_object('customer',k.name,'project_count',coalesce(pr.qty,0),'po_count',coalesce(po.qty,0),'invoice_count',coalesce(i.qty,0),'po_gross',coalesce(o.gross,0),'amort',coalesce(i.amort,0),'net',coalesce(i.net,0),'vat',coalesce(i.vat,0),'gross',coalesce(i.gross,0),'paid',coalesce(i.paid,0),'balance',coalesce(i.balance,0),'retention',coalesce(i.retention,0)) FROM customer_keys k LEFT JOIN customer_projects pr ON pr.name=k.name LEFT JOIN customer_pos po ON po.name=k.name LEFT JOIN customer_order_values o ON o.name=k.name LEFT JOIN customer_inv i ON i.name=k.name WHERE p_kind='customers'
 ), page AS MATERIALIZED(SELECT * FROM output ORDER BY CASE WHEN p_kind<>'customers' THEN key::bigint END,key OFFSET p_offset LIMIT p_limit+1)
 SELECT jsonb_build_object('records',CASE WHEN p_summary THEN '[]'::jsonb ELSE coalesce((SELECT jsonb_agg(data ORDER BY CASE WHEN p_kind<>'customers' THEN key::bigint END,key) FROM(SELECT * FROM page ORDER BY CASE WHEN p_kind<>'customers' THEN key::bigint END,key LIMIT p_limit)x),'[]'::jsonb) END,'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN p_offset+p_limit END,
 'count',CASE WHEN p_summary THEN(SELECT count(*) FROM output) END,'invoiceCount',CASE WHEN p_summary THEN(SELECT count(*) FROM picked) END,'orderCount',CASE WHEN p_summary THEN(SELECT count(*) FROM picked_orders) END,'projectCount',CASE WHEN p_summary THEN(SELECT count(*) FROM picked_projects) END,
 'tableTotals',CASE WHEN p_summary THEN(SELECT CASE p_kind WHEN 'invoices' THEN jsonb_build_object('invoice_amount',coalesce(sum(round((data->>'invoice_amount')::numeric,2)),0),'advance_amortisation',coalesce(sum(round((data->>'advance_amortisation')::numeric,2)),0),'net_invoice_amount',coalesce(sum(round((data->>'net_invoice_amount')::numeric,2)),0),'vat_amount',coalesce(sum(round((data->>'vat_amount')::numeric,2)),0),'invoice_total',coalesce(sum(round((data->>'invoice_total')::numeric,2)),0),'collected',coalesce(sum(round((data->>'collected')::numeric,2)),0),'balance',coalesce(sum(round((data->>'balance')::numeric,2)),0),'report_retention',coalesce(sum(round((data->>'report_retention')::numeric,2)),0)) WHEN 'collections' THEN jsonb_build_object('invoice_total',coalesce(sum(round((data->>'invoice_total')::numeric,2)),0),'collected',coalesce(sum(round((data->>'collected')::numeric,2)),0),'balance',coalesce(sum(round((data->>'balance')::numeric,2)),0),'report_retention',coalesce(sum(round((data->>'report_retention')::numeric,2)),0)) WHEN 'pos' THEN jsonb_build_object('gross',coalesce(sum(round((data->>'gross')::numeric,2)),0),'billed',coalesce(sum(round((data->>'billed')::numeric,2)),0),'remaining',coalesce(sum(round((data->>'remaining')::numeric,2)),0),'advance',coalesce(sum(round((data->>'advance')::numeric,2)),0),'amort',coalesce(sum(round((data->>'amort')::numeric,2)),0),'advance_balance',coalesce(sum(round((data->>'advance_balance')::numeric,2)),0)) WHEN 'projects' THEN jsonb_build_object('po_count',coalesce(sum(round((data->>'po_count')::numeric,2)),0),'po_gross',coalesce(sum(round((data->>'po_gross')::numeric,2)),0),'billed',coalesce(sum(round((data->>'billed')::numeric,2)),0),'collected',coalesce(sum(round((data->>'collected')::numeric,2)),0),'balance',coalesce(sum(round((data->>'balance')::numeric,2)),0),'retention',coalesce(sum(round((data->>'retention')::numeric,2)),0)) WHEN 'customers' THEN jsonb_build_object('project_count',coalesce(sum(round((data->>'project_count')::numeric,2)),0),'po_count',coalesce(sum(round((data->>'po_count')::numeric,2)),0),'invoice_count',coalesce(sum(round((data->>'invoice_count')::numeric,2)),0),'po_gross',coalesce(sum(round((data->>'po_gross')::numeric,2)),0),'amort',coalesce(sum(round((data->>'amort')::numeric,2)),0),'net',coalesce(sum(round((data->>'net')::numeric,2)),0),'vat',coalesce(sum(round((data->>'vat')::numeric,2)),0),'gross',coalesce(sum(round((data->>'gross')::numeric,2)),0),'paid',coalesce(sum(round((data->>'paid')::numeric,2)),0),'balance',coalesce(sum(round((data->>'balance')::numeric,2)),0),'retention',coalesce(sum(round((data->>'retention')::numeric,2)),0)) END FROM output) END,
 'summary',CASE WHEN p_summary THEN jsonb_build_object(
 'billed',(SELECT jsonb_build_array(coalesce(sum(billing_total),0),count(*),coalesce(sum(billing_net),0),coalesce(sum(billing_vat),0)) FROM billed),
 'collections',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(DISTINCT invoice_id)) FROM receipts),
 'advances',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(*),(SELECT count(*) FROM advances_scope WHERE payment_date IS NULL)) FROM advances),
 'collectible',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM collectible),
 'pending',(SELECT jsonb_build_array(coalesce(sum(invoice_total),0),count(*)) FROM live WHERE workflow='waiting'),
 'retention',(SELECT jsonb_build_array(coalesce(sum(held),0),count(*) FILTER(WHERE held>.005),coalesce(sum(held) FILTER(WHERE held_due<v_asof),0),count(*) FILTER(WHERE held_due IS NULL AND held>.005)) FROM retained),
 'draft',(SELECT jsonb_build_array(coalesce(sum(invoice_total) FILTER(WHERE start_date::date<=v_today),0),count(*) FILTER(WHERE start_date::date<=v_today),count(*) FILTER(WHERE start_date IS NULL)) FROM live WHERE workflow='draft')) END,
 'periodFrom',v_start,'periodTo',v_end,'today',v_today,'retentionAsOf',v_asof) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.financial_report_page_v1(jsonb,text,integer,integer,boolean,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.financial_report_page_v1(jsonb,text,integer,integer,boolean,bigint) TO authenticated;

CREATE OR REPLACE FUNCTION public.financial_report_lookup_v1(p_kind text,p_search text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,'')));result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT (coalesce(public.can_module('invoices','view'),false) OR coalesce(public.can_module('collections','view'),false) OR coalesce(public.can_module('orders','view'),false) OR coalesce(public.can_module('projects','view'),false) OR coalesce(public.can_module('customers','view'),false)) THEN RAISE insufficient_privilege;END IF;
 IF p_kind IS NULL OR p_kind NOT IN('company','department','project','po','state') OR length(q)>200 THEN RAISE invalid_parameter_value;END IF;
 SELECT coalesce(jsonb_agg(value ORDER BY value),'[]'::jsonb) INTO result FROM (
 SELECT DISTINCT value FROM (
 SELECT CASE p_kind WHEN 'company' THEN company WHEN 'department' THEN department WHEN 'project' THEN project_name END value FROM public.projects WHERE p_kind IN('company','department','project')
 UNION ALL SELECT CASE p_kind WHEN 'company' THEN company WHEN 'department' THEN department WHEN 'project' THEN project_name WHEN 'po' THEN po_no END FROM public.pos WHERE p_kind<>'state'
 UNION ALL SELECT CASE WHEN lower(btrim(status)) IN('bad debit','bad debits') THEN 'Bad Debit' ELSE status END FROM public.invoices WHERE p_kind='state'
 ) src WHERE nullif(btrim(value),'') IS NOT NULL AND(q='' OR strpos(lower(value),q)>0) ORDER BY value LIMIT 100
 ) t;RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.financial_report_lookup_v1(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.financial_report_lookup_v1(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.financial_report_advance_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before bigint DEFAULT NULL,p_po bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_period boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));pr text:=lower(btrim(coalesce(p_filters->>'project','')));po text:=lower(btrim(coalesce(p_filters->>'po','')));
 invstatus text:=lower(btrim(coalesce(p_filters->>'state','')));payment text:=lower(btrim(coalesce(p_filters->>'payment','')));q text:=lower(btrim(coalesce(p_filters->>'search','')));recordstate text:=coalesce(p_filters->>'recordState','all');
 f date:=coalesce(nullif(p_filters->>'from','')::date,nullif(p_filters->>'dueFrom','')::date);t date:=coalesce(nullif(p_filters->>'to','')::date,nullif(p_filters->>'dueTo','')::date);
 v_today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege;END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_period IS NULL OR length(q)>200 OR f>t OR recordstate NOT IN('all','open','closed') THEN RAISE invalid_parameter_value;END IF;
 IF invstatus='bad debits' THEN invstatus:='bad debit';END IF;
 IF p_period AND f IS NULL AND t IS NULL THEN f:=date_trunc('year',v_today)::date;t:=(date_trunc('year',v_today)+interval '1 year - 1 day')::date;END IF;
 WITH raw AS MATERIALIZED(
 SELECT i.*,lower(btrim(coalesce(i.status,''))) IN('completed','competed','complete','paid','fully paid','bad debit','bad debits') report_closed,
 CASE WHEN is_bad THEN 'Bad Debit' WHEN workflow='cancelled' THEN 'Canceled' WHEN workflow<>'issued' THEN 'Not Issued'
 WHEN retention_balance>.005 AND upper(btrim(coalesce(status,'')))='RETENTION' THEN 'Retention Only' WHEN balance<=.005 THEN 'Paid'
 WHEN due_date<v_today THEN 'Overdue' WHEN collected>.005 THEN 'Partially Paid' ELSE 'Unpaid' END report_payment
 FROM public.financial_report_invoice_source_v1 i WHERE p_period
 ), linked AS MATERIALIZED(
 SELECT DISTINCT order_id FROM raw i WHERE (recordstate='all' OR report_closed=(recordstate='closed')) AND(co='' OR lower(company)=co) AND(dept='' OR lower(department)=dept) AND(pr='' OR lower(display_project)=pr) AND(po='' OR lower(po_no)=po)
 AND(payment='' OR lower(report_payment)=payment) AND(invstatus='' OR lower(CASE WHEN is_bad THEN 'Bad Debit' ELSE status END)=invstatus)
 AND(q='' OR strpos(lower(concat_ws(' ',invoice_no,po_no,project_name,description,company,department,status,report_payment)),q)>0)
 ), page AS MATERIALIZED(
 SELECT a.*,jsonb_build_object('id',p.id,'po_no',p.po_no,'company',p.company,'department',p.department,'project_name',p.project_name) order_info
 FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
 WHERE(p_before IS NULL OR a.id<p_before) AND(p_po IS NULL OR p.id=p_po)
 AND(NOT p_period OR((co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr) AND(po='' OR lower(p.po_no)=po)
 AND(recordstate='all' OR EXISTS(SELECT 1 FROM raw i WHERE i.order_id=p.id AND i.report_closed=(recordstate='closed')) OR(recordstate='open' AND NOT EXISTS(SELECT 1 FROM raw i WHERE i.order_id=p.id)))
 AND((payment='' AND invstatus='') OR p.id IN(SELECT order_id FROM linked)) AND(q='' OR p.id IN(SELECT order_id FROM linked) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),q)>0)
 AND a.payment_date IS NOT NULL AND(f IS NULL OR a.payment_date>=f) AND(t IS NULL OR a.payment_date<=t)))
 ORDER BY a.id DESC LIMIT p_limit+1
 )
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id DESC) FROM(SELECT * FROM page ORDER BY id DESC LIMIT p_limit)x),'[]'::jsonb),'next',CASE WHEN(SELECT count(*) FROM page)>p_limit THEN(SELECT min(id) FROM(SELECT id FROM page ORDER BY id DESC LIMIT p_limit)x) END) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.financial_report_advance_page_v1(jsonb,bigint,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.financial_report_advance_page_v1(jsonb,bigint,bigint,integer,boolean) TO authenticated;
COMMIT;
