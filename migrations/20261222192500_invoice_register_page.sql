-- Invoice register: bounded server reads and summaries computed in one RLS-enforced statement.
-- The register never relies on invoice_details_with_retention's view-owner rights.
BEGIN;
CREATE OR REPLACE VIEW public.invoice_register_source_v1 WITH (security_invoker=true) AS
WITH raw AS (
 SELECT i.*, coalesce(pi.id,pn.id) AS order_id,
   coalesce(pi.vat,pn.vat,false) AS vat_applicable,
   coalesce(pi.erp_code,pn.erp_code) AS erp_code,
   coalesce(nullif(pi.company,''),nullif(pn.company,''),nullif(pr.company,''),'Unassigned') AS company,
   coalesce(nullif(pi.department,''),nullif(pn.department,''),nullif(pr.department,''),'Unassigned') AS department,
   coalesce(nullif(pr.project_name,''),nullif(pi.project_name,''),nullif(pn.project_name,''),nullif(i.project_name,'')) AS display_project,
   i.approval_date::date+i.payment_terms AS due_date,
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
 WHERE (SELECT public.can_module('invoices','view'))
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
REVOKE ALL ON public.invoice_register_source_v1 FROM PUBLIC,anon;
GRANT SELECT ON public.invoice_register_source_v1 TO authenticated;

CREATE OR REPLACE FUNCTION public.invoice_register_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_after bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_summary boolean DEFAULT true,p_summary_only boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 v_today date := (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 v_from date := nullif(p_filters->>'from','')::date; v_to date := nullif(p_filters->>'to','')::date;
 v_due_from date := nullif(p_filters->>'dueFrom','')::date; v_due_to date := nullif(p_filters->>'dueTo','')::date;
 v_start date := coalesce(v_from,v_due_from); v_end date := coalesce(v_to,v_due_to);
 v_report_date date := coalesce(v_end,v_today); v_retention_asof date := coalesce(v_to,v_today);
 v_company text := lower(btrim(coalesce(p_filters->>'company',''))); v_dept text := lower(btrim(coalesce(p_filters->>'department','')));
 v_project text := lower(btrim(coalesce(p_filters->>'project',''))); v_po text := lower(btrim(coalesce(p_filters->>'po','')));
 v_payment text := lower(btrim(coalesce(p_filters->>'payment',''))); v_state text := lower(btrim(coalesce(p_filters->>'state','')));
 v_q text := lower(btrim(coalesce(p_filters->>'search',''))); v_focus text := coalesce(p_filters->>'focus',''); v_closed boolean := coalesce((p_filters->>'closed')::boolean,false);
 v_result jsonb;
 v_cursor bigint:=p_after;v_batch_ids bigint[];v_batch_last bigint;v_chunk jsonb;v_rows jsonb:='[]'::jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('invoices','view'),false) THEN RAISE insufficient_privilege USING MESSAGE='Active Invoice View permission required.'; END IF;
 IF p_limit IS NULL OR p_summary IS NULL OR p_summary_only IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR length(v_q)>200 OR v_from>v_to OR v_due_from>v_due_to THEN RAISE invalid_parameter_value USING MESSAGE='Invalid register search or date range.'; END IF;
 IF v_focus NOT IN ('','Billing Incl VAT','Collections','Advances Received','Net Collectible','Pending Approval','Retention','Draft','Overdue to Report Date') THEN RAISE invalid_parameter_value USING MESSAGE='Invalid financial selection.'; END IF;
 IF v_start IS NULL AND v_end IS NULL THEN v_start:=date_trunc('year',v_today)::date;v_end:=(date_trunc('year',v_today)+interval '1 year - 1 day')::date;END IF;
 -- Following pages and explicit exports reuse the first response's aggregate.
 -- For an ordinary register page, push the cursor into the indexed base query;
 -- never scan all matching rows merely to obtain a second-page count.
 IF NOT p_summary AND NOT p_summary_only AND v_focus='' AND v_q='' THEN
  -- Candidate IDs are read via the invoice primary key in small batches. A
  -- lateral lookup prevents a join+sort from materializing 50k financial rows
  -- just to display 50. Sparse filters remain exact: continue server-side
  -- until 51 matches or the authorised ID range ends.
  LOOP
   SELECT array_agg(id ORDER BY id),max(id) INTO v_batch_ids,v_batch_last FROM (
    SELECT i.id FROM public.invoices i WHERE (v_cursor IS NULL OR i.id>v_cursor)
    AND (v_po='' OR lower(i.po_no)=v_po)
    AND (v_from IS NULL OR coalesce(i.approval_date,i.start_date)::date>=v_from)
    AND (v_to IS NULL OR coalesce(i.approval_date,i.start_date)::date<=v_to)
    AND (v_due_from IS NULL OR i.approval_date::date+i.payment_terms>=v_due_from)
    AND (v_due_to IS NULL OR i.approval_date::date+i.payment_terms<=v_due_to)
    ORDER BY i.id LIMIT 128
   ) candidate;
   EXIT WHEN v_batch_last IS NULL;
   SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.id),'[]'::jsonb) INTO v_chunk FROM (
    SELECT x.* FROM unnest(v_batch_ids) candidate(id)
    CROSS JOIN LATERAL (SELECT z.* FROM public.invoice_register_source_v1 z WHERE z.id=candidate.id LIMIT 1) x
    WHERE x.is_closed=v_closed
    AND (v_company='' OR lower(x.company)=v_company) AND (v_dept='' OR lower(x.department)=v_dept)
    AND (v_project='' OR lower(x.display_project)=v_project)
    AND (v_payment='' OR lower(x.register_status)=v_payment)
    AND (v_state='' OR lower(CASE WHEN x.is_bad THEN 'Bad Debit' ELSE x.status END)=v_state)
    ORDER BY x.id LIMIT p_limit+1-jsonb_array_length(v_rows)
   ) x;
   v_rows:=v_rows||v_chunk;
   EXIT WHEN jsonb_array_length(v_rows)>p_limit OR cardinality(v_batch_ids)<128;
   v_cursor:=v_batch_last;
  END LOOP;
  RETURN jsonb_build_object('records',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN v_rows-p_limit ELSE v_rows END,
   'next',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN (v_rows->(p_limit-1)->>'id')::bigint END,'count',NULL,'summary',NULL);
 END IF;
 IF NOT p_summary AND NOT p_summary_only AND v_focus='' THEN
  WITH page AS MATERIALIZED (
   SELECT * FROM public.invoice_register_source_v1 x
   WHERE (p_after IS NULL OR x.id>p_after) AND x.is_closed=v_closed
   AND (v_company='' OR lower(x.company)=v_company) AND (v_dept='' OR lower(x.department)=v_dept)
   AND (v_project='' OR lower(x.display_project)=v_project) AND (v_po='' OR lower(x.po_no)=v_po)
   AND (v_payment='' OR lower(x.register_status)=v_payment)
   AND (v_state='' OR lower(CASE WHEN x.is_bad THEN 'Bad Debit' ELSE x.status END)=v_state)
   AND (v_q='' OR strpos(lower(concat_ws(' ',x.invoice_no,x.po_no,x.display_project,x.description,x.status,x.register_status,x.company,x.department,x.erp_code)),v_q)>0)
   AND (v_from IS NULL OR coalesce(x.approval_date,x.start_date)::date>=v_from)
   AND (v_to IS NULL OR coalesce(x.approval_date,x.start_date)::date<=v_to)
   AND (v_due_from IS NULL OR x.due_date>=v_due_from) AND (v_due_to IS NULL OR x.due_date<=v_due_to)
   ORDER BY x.id LIMIT p_limit+1
  )
  SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM (SELECT * FROM page ORDER BY id LIMIT p_limit) p),'[]'::jsonb),'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN (SELECT max(id) FROM (SELECT id FROM page ORDER BY id LIMIT p_limit) p) END,'count',NULL,'summary',NULL) INTO v_result;
  RETURN v_result;
 END IF;
 WITH base AS MATERIALIZED (
  SELECT * FROM public.invoice_register_source_v1 x
  WHERE (v_company='' OR lower(x.company)=v_company)
  AND (v_dept='' OR lower(x.department)=v_dept)
  AND (v_project='' OR lower(x.display_project)=v_project)
  AND (v_po='' OR lower(x.po_no)=v_po)
  AND (v_payment='' OR lower(x.register_status)=v_payment)
  AND (v_state='' OR lower(CASE WHEN x.is_bad THEN 'Bad Debit' ELSE x.status END)=v_state)
  AND (v_q='' OR strpos(lower(concat_ws(' ',x.invoice_no,x.po_no,x.display_project,x.description,x.status,x.register_status,x.company,x.department,x.erp_code)),v_q)>0)
 ), live AS MATERIALIZED (SELECT * FROM base WHERE workflow<>'cancelled'),
 billed AS MATERIALIZED (SELECT * FROM live WHERE workflow='issued' AND approval_date IS NOT NULL AND (v_start IS NULL OR approval_date::date>=v_start) AND (v_end IS NULL OR approval_date::date<=v_end)),
 collectible AS MATERIALIZED (SELECT * FROM live WHERE workflow='issued' AND due_date IS NOT NULL AND (v_start IS NULL OR due_date>=v_start) AND (v_end IS NULL OR due_date<=v_end)),
 receipts AS MATERIALIZED (
   SELECT c.invoice_id,c.amount FROM public.invoice_collections c JOIN live i ON i.id=c.invoice_id
   WHERE (SELECT public.can_read_module('collections')) AND c.collection_date IS NOT NULL AND (v_start IS NULL OR c.collection_date>=v_start) AND (v_end IS NULL OR c.collection_date<=v_end)
 ), history AS MATERIALIZED (
   SELECT c.invoice_id,sum(c.amount) total,coalesce(sum(c.amount) FILTER(WHERE c.collection_kind='retention'),0) released FROM public.invoice_collections c JOIN live i ON i.id=c.invoice_id
   WHERE v_retention_asof<v_today AND c.collection_date<=v_retention_asof GROUP BY c.invoice_id
 ), retained AS MATERIALIZED (
   SELECT i.*, CASE WHEN v_retention_asof<v_today THEN round(least(i.retention_balance,greatest(coalesce(i.retention_amount,0)+coalesce(i.retention_vat,0)-coalesce(h.released,0),0),greatest(i.payable_total-coalesce(h.total,0),0)),2) ELSE i.retention_balance END AS held_asof
   FROM live i LEFT JOIN history h ON h.invoice_id=i.id
   WHERE i.retained_invoice AND NOT i.is_bad AND i.approval_date::date<=v_retention_asof
   AND ((v_from IS NULL AND v_to IS NULL) OR i.held_due IS NOT NULL)
   AND (v_due_from IS NULL OR i.due_date>=v_due_from) AND (v_due_to IS NULL OR i.due_date<=v_due_to)
 ), advance_scope AS MATERIALIZED (
   SELECT a.* FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
   WHERE (SELECT public.can_read_module('collections'))
   AND (v_company='' OR lower(p.company)=v_company) AND (v_dept='' OR lower(p.department)=v_dept)
   AND (v_project='' OR lower(p.project_name)=v_project) AND (v_po='' OR lower(p.po_no)=v_po)
   AND ((v_payment='' AND v_state='') OR EXISTS(SELECT 1 FROM base i WHERE i.order_id=p.id))
   AND (v_q='' OR EXISTS(SELECT 1 FROM base i WHERE i.order_id=p.id) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),v_q)>0)
 ), advances AS MATERIALIZED (
   SELECT * FROM advance_scope WHERE payment_date IS NOT NULL AND (v_start IS NULL OR payment_date>=v_start) AND (v_end IS NULL OR payment_date<=v_end)
 ), overdue AS MATERIALIZED (
   SELECT * FROM live WHERE workflow='issued' AND due_date<v_report_date AND (coalesce(v_from,v_due_from) IS NULL OR due_date>=coalesce(v_from,v_due_from)) AND (coalesce(v_to,v_due_to) IS NULL OR due_date<=coalesce(v_to,v_due_to)) AND (approval_date IS NULL OR approval_date::date<=v_report_date)
 ), result AS MATERIALIZED (
   SELECT i.* FROM base i WHERE
    CASE v_focus
      WHEN 'Billing Incl VAT' THEN EXISTS(SELECT 1 FROM billed b WHERE b.id=i.id)
      WHEN 'Collections' THEN EXISTS(SELECT 1 FROM receipts r WHERE r.invoice_id=i.id)
      WHEN 'Advances Received' THEN EXISTS(SELECT 1 FROM advances a WHERE a.po_id=i.order_id) AND i.workflow<>'cancelled'
      WHEN 'Net Collectible' THEN EXISTS(SELECT 1 FROM collectible c WHERE c.id=i.id AND c.balance>.005)
      WHEN 'Pending Approval' THEN i.workflow='waiting'
      WHEN 'Retention' THEN EXISTS(SELECT 1 FROM retained r WHERE r.id=i.id AND r.held_asof>.005)
      WHEN 'Draft' THEN i.workflow='draft' AND i.start_date::date<=v_today
      WHEN 'Overdue to Report Date' THEN EXISTS(SELECT 1 FROM overdue o WHERE o.id=i.id AND o.balance>.005)
      ELSE i.is_closed=v_closed AND (v_from IS NULL OR coalesce(i.approval_date,i.start_date)::date>=v_from)
        AND (v_to IS NULL OR coalesce(i.approval_date,i.start_date)::date<=v_to) AND (v_due_from IS NULL OR i.due_date>=v_due_from) AND (v_due_to IS NULL OR i.due_date<=v_due_to)
     END
 ), page AS MATERIALIZED (
  SELECT * FROM result WHERE p_after IS NULL OR id>p_after ORDER BY id LIMIT p_limit+1
 )
 SELECT jsonb_build_object(
   'records',CASE WHEN p_summary_only THEN '[]'::jsonb ELSE coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM (SELECT * FROM page ORDER BY id LIMIT p_limit) p),'[]'::jsonb) END,
   'next',CASE WHEN NOT p_summary_only AND (SELECT count(*) FROM page)>p_limit THEN (SELECT max(id) FROM (SELECT id FROM page ORDER BY id LIMIT p_limit) p) END,
   'count',(SELECT count(*) FROM result),
   'summary',CASE WHEN p_summary THEN jsonb_build_object(
     'billed',(SELECT jsonb_build_array(coalesce(sum(billing_total),0),count(*),coalesce(sum(billing_net),0),coalesce(sum(billing_vat),0)) FROM billed),
     'collections',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(DISTINCT invoice_id)) FROM receipts),
     'advances',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(*),(SELECT count(*) FROM advance_scope WHERE payment_date IS NULL)) FROM advances),
     'collectible',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM collectible),
     'pending',(SELECT jsonb_build_array(coalesce(sum(invoice_total),0),count(*)) FROM live WHERE workflow='waiting'),
     'retention',(SELECT jsonb_build_array(coalesce(sum(held_asof),0),count(*) FILTER(WHERE held_asof>.005),coalesce(sum(held_asof) FILTER(WHERE held_due<v_retention_asof),0),count(*) FILTER(WHERE held_due IS NULL AND held_asof>.005)) FROM retained),
     'draft',(SELECT jsonb_build_array(coalesce(sum(invoice_total) FILTER(WHERE start_date::date<=v_today),0),count(*) FILTER(WHERE start_date::date<=v_today),count(*) FILTER(WHERE start_date IS NULL)) FROM live WHERE workflow='draft'),
     'overdue',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM overdue)
   ) END,
   'periodFrom',v_start,'periodTo',v_end,'reportDate',v_report_date,'retentionAsOf',v_retention_asof,'today',v_today
 ) INTO v_result;
 RETURN v_result;
END
$$;
REVOKE ALL ON FUNCTION public.invoice_register_page_v1(jsonb,bigint,integer,boolean,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.invoice_register_page_v1(jsonb,bigint,integer,boolean,boolean) TO authenticated;

-- Search lookup values are bounded and RLS-filtered; no server record is loaded client-side for filtering.
CREATE OR REPLACE FUNCTION public.invoice_register_lookup_v1(p_kind text,p_search text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE v_q text:=lower(btrim(coalesce(p_search,'')));v_out jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('invoices','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF p_kind IS NULL OR p_kind NOT IN ('company','department','project','po','state') OR length(v_q)>200 THEN RAISE invalid_parameter_value; END IF;
 SELECT coalesce(jsonb_agg(value ORDER BY value),'[]'::jsonb) INTO v_out FROM (
 SELECT DISTINCT value FROM (
   SELECT CASE p_kind WHEN 'company' THEN p.company WHEN 'department' THEN p.department WHEN 'project' THEN p.project_name WHEN 'po' THEN p.po_no END value FROM public.pos p WHERE p_kind<>'state'
   UNION ALL SELECT CASE p_kind WHEN 'company' THEN p.company WHEN 'department' THEN p.department WHEN 'project' THEN p.project_name END FROM public.projects p WHERE p_kind IN ('company','department','project')
   UNION ALL SELECT CASE p_kind WHEN 'state' THEN CASE WHEN lower(btrim(coalesce(i.status,''))) IN ('bad debit','bad debits') THEN 'Bad Debit' ELSE i.status END WHEN 'project' THEN i.project_name WHEN 'po' THEN i.po_no END FROM public.invoices i WHERE p_kind IN ('state','project','po')
 ) values_source WHERE nullif(btrim(value),'') IS NOT NULL AND (v_q='' OR strpos(lower(value),v_q)>0) ORDER BY value LIMIT 100
 ) options;
 RETURN v_out;
END $$;
REVOKE ALL ON FUNCTION public.invoice_register_lookup_v1(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.invoice_register_lookup_v1(text,text) TO authenticated;
CREATE INDEX IF NOT EXISTS invoice_register_approval_id_idx ON public.invoices(approval_date,id);
CREATE INDEX IF NOT EXISTS invoice_register_start_id_idx ON public.invoices(start_date,id);
CREATE INDEX IF NOT EXISTS invoice_register_status_id_idx ON public.invoices(lower(btrim(status)),id);
CREATE INDEX IF NOT EXISTS invoice_register_po_id_idx ON public.invoices(lower(po_no),id);
CREATE INDEX IF NOT EXISTS invoice_register_due_idx ON public.invoices((approval_date::date+payment_terms),id);
CREATE INDEX IF NOT EXISTS invoice_followups_no_date_idx ON public.invoice_followups(invoice_no,followup_date DESC NULLS LAST,id DESC);
CREATE INDEX IF NOT EXISTS po_advance_payment_po_date_idx ON public.po_advance_payments(po_id,payment_date,id);

-- Bounded advance-payment drill-down; scope follows the same register filters.
CREATE OR REPLACE FUNCTION public.invoice_register_advance_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before bigint DEFAULT NULL,p_po bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_period boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 v_today date := (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 v_start date := coalesce(nullif(p_filters->>'from','')::date,nullif(p_filters->>'dueFrom','')::date);
 v_end date := coalesce(nullif(p_filters->>'to','')::date,nullif(p_filters->>'dueTo','')::date);
 v_company text:=lower(btrim(coalesce(p_filters->>'company','')));v_dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 v_project text:=lower(btrim(coalesce(p_filters->>'project','')));v_po text:=lower(btrim(coalesce(p_filters->>'po','')));
 v_payment text:=lower(btrim(coalesce(p_filters->>'payment','')));v_state text:=lower(btrim(coalesce(p_filters->>'state','')));v_q text:=lower(btrim(coalesce(p_filters->>'search','')));
 v_result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF p_limit IS NULL OR p_period IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR length(v_q)>200 OR v_start>v_end THEN RAISE invalid_parameter_value; END IF;
 IF p_period AND v_start IS NULL AND v_end IS NULL THEN v_start:=date_trunc('year',v_today)::date;v_end:=(date_trunc('year',v_today)+interval '1 year - 1 day')::date;END IF;
 WITH linked AS MATERIALIZED (
  SELECT DISTINCT i.order_id FROM public.invoice_register_source_v1 i
  WHERE p_period AND (v_payment<>'' OR v_state<>'' OR v_q<>'') 
  AND (v_company='' OR lower(i.company)=v_company) AND (v_dept='' OR lower(i.department)=v_dept)
  AND (v_project='' OR lower(i.display_project)=v_project) AND (v_po='' OR lower(i.po_no)=v_po)
  AND (v_payment='' OR lower(i.register_status)=v_payment) AND (v_state='' OR lower(CASE WHEN i.is_bad THEN 'Bad Debit' ELSE i.status END)=v_state)
  AND (v_q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.display_project,i.description,i.status,i.register_status,i.company,i.department,i.erp_code)),v_q)>0)
 ), page AS MATERIALIZED (
  SELECT a.*,jsonb_build_object('id',p.id,'po_no',p.po_no,'company',p.company,'department',p.department,'project_name',p.project_name) AS order_info
  FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
  WHERE (p_before IS NULL OR a.id<p_before) AND (p_po IS NULL OR p.id=p_po)
  AND (NOT p_period OR (
   (v_company='' OR lower(p.company)=v_company) AND (v_dept='' OR lower(p.department)=v_dept)
   AND (v_project='' OR lower(p.project_name)=v_project) AND (v_po='' OR lower(p.po_no)=v_po)
   AND ((v_payment='' AND v_state='') OR p.id IN(SELECT order_id FROM linked))
   AND (v_q='' OR p.id IN(SELECT order_id FROM linked) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),v_q)>0)
   AND a.payment_date IS NOT NULL AND (v_start IS NULL OR a.payment_date>=v_start) AND (v_end IS NULL OR a.payment_date<=v_end)
  )) ORDER BY a.id DESC LIMIT p_limit+1
 )
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id DESC) FROM (SELECT * FROM page ORDER BY id DESC LIMIT p_limit) p),'[]'::jsonb),
  'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN (SELECT min(id) FROM (SELECT id FROM page ORDER BY id DESC LIMIT p_limit) p) END) INTO v_result;
 RETURN v_result;
END $$;
REVOKE ALL ON FUNCTION public.invoice_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.invoice_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION public.invoice_register_advance_po_lookup_v1(p_search text DEFAULT '',p_po bigint DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE v_q text:=lower(btrim(coalesce(p_search,'')));v_out jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF length(v_q)>200 THEN RAISE invalid_parameter_value; END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.po_no),'[]'::jsonb) INTO v_out FROM (
 SELECT id,po_no,company,department,project_name FROM public.pos WHERE (p_po IS NULL OR id=p_po) AND (v_q='' OR strpos(lower(concat_ws(' ',po_no,company,project_name,department)),v_q)>0) ORDER BY po_no,id LIMIT 100
 ) p; RETURN v_out;
END $$;
REVOKE ALL ON FUNCTION public.invoice_register_advance_po_lookup_v1(text,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.invoice_register_advance_po_lookup_v1(text,bigint) TO authenticated;
CREATE INDEX IF NOT EXISTS invoice_attachment_record_page_idx ON public.record_attachments(record_type,record_id,created_at DESC,id DESC);
COMMIT;
