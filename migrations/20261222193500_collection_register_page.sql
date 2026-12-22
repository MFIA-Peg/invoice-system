BEGIN;
CREATE OR REPLACE VIEW public.collection_register_invoice_v1 WITH (security_invoker=true) AS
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
 WHERE (SELECT public.can_module('collections','view'))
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
REVOKE ALL ON public.collection_register_invoice_v1 FROM PUBLIC,anon;
GRANT SELECT ON public.collection_register_invoice_v1 TO authenticated;

CREATE OR REPLACE FUNCTION public.collection_register_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before_date date DEFAULT NULL,p_before_id bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_summary boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project','')));po text:=lower(btrim(coalesce(p_filters->>'po','')));
 inv text:=lower(btrim(coalesce(p_filters->>'invoice','')));method text:=lower(btrim(coalesce(p_filters->>'method','')));
 ref text:=lower(btrim(coalesce(p_filters->>'reference','')));q text:=lower(btrim(coalesce(p_filters->>'search','')));
 f date:=nullif(p_filters->>'from','')::date;t date:=nullif(p_filters->>'to','')::date;
 closed boolean:=coalesce((p_filters->>'closed')::boolean,false);focus text:=coalesce(p_filters->>'focus','');
 v_today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 v_start date;v_end date;result jsonb;v_cursor_date date:=p_before_date;v_cursor_id bigint:=p_before_id;v_batch jsonb;v_rows jsonb:='[]'::jsonb;v_size integer;v_last_date date;v_last_id bigint;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_summary IS NULL OR length(q)>200 OR f>t OR (p_before_date IS NULL)<>(p_before_id IS NULL) OR focus NOT IN ('','Billing Incl VAT','Collections','Advances Received','Net Collectible','Pending Approval','Retention','Draft') THEN RAISE invalid_parameter_value; END IF;
 v_start:=f;v_end:=t;
 IF f IS NULL AND t IS NULL THEN v_start:=date_trunc('year',v_today)::date;v_end:=(date_trunc('year',v_today)+interval '1 year - 1 day')::date;END IF;
 -- Ordinary page follows the receipt date/id index; joined rows are scoped by RLS.
 IF NOT p_summary THEN
 LOOP
 WITH candidate AS MATERIALIZED (
 SELECT c.* FROM public.invoice_collections c
 WHERE (v_cursor_id IS NULL OR (c.collection_date,c.id)<(v_cursor_date,v_cursor_id))
 AND (method='' OR lower(c.payment_method)=method) AND (ref='' OR lower(c.reference_no)=ref)
 AND CASE WHEN focus='' THEN (f IS NULL OR c.collection_date>=f) AND (t IS NULL OR c.collection_date<=t)
 WHEN focus='Collections' THEN (v_start IS NULL OR c.collection_date>=v_start) AND (v_end IS NULL OR c.collection_date<=v_end) ELSE false END
 ORDER BY c.collection_date DESC,c.id DESC LIMIT 128
 ), page AS MATERIALIZED (
 SELECT c.*,to_jsonb(i) invoice_info FROM candidate c
 CROSS JOIN LATERAL (SELECT * FROM public.collection_register_invoice_v1 i WHERE i.id=c.invoice_id LIMIT 1)i
 WHERE (co='' OR lower(i.company)=co) AND (dept='' OR lower(i.department)=dept) AND (pr='' OR lower(i.display_project)=pr)
 AND (po='' OR lower(i.po_no)=po) AND (inv='' OR lower(i.invoice_no)=inv)
 AND (method='' OR lower(c.payment_method)=method) AND (ref='' OR lower(c.reference_no)=ref)
 AND (q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department,c.payment_method,c.reference_no,c.notes,c.collection_date)),q)>0)
 AND CASE WHEN focus='' THEN i.is_closed=closed AND (f IS NULL OR c.collection_date>=f) AND (t IS NULL OR c.collection_date<=t)
 WHEN focus='Collections' THEN i.workflow<>'cancelled' AND (v_start IS NULL OR c.collection_date>=v_start) AND (v_end IS NULL OR c.collection_date<=v_end)
 ELSE false END

 ORDER BY c.collection_date DESC,c.id DESC LIMIT p_limit+1-jsonb_array_length(v_rows)
 )
 SELECT coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY collection_date DESC,id DESC) FROM page x),'[]'::jsonb),
 (SELECT count(*) FROM candidate),(SELECT collection_date FROM candidate ORDER BY collection_date,id LIMIT 1),(SELECT id FROM candidate ORDER BY collection_date,id LIMIT 1)
 INTO v_batch,v_size,v_last_date,v_last_id;
 v_rows:=v_rows||v_batch;
 EXIT WHEN jsonb_array_length(v_rows)>p_limit OR v_size<128;
 v_cursor_date:=v_last_date;v_cursor_id:=v_last_id;
 END LOOP;
 RETURN jsonb_build_object('records',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN v_rows-p_limit ELSE v_rows END,
 'next',CASE WHEN jsonb_array_length(v_rows)>p_limit THEN jsonb_build_array(v_rows->(p_limit-1)->>'collection_date',(v_rows->(p_limit-1)->>'id')::bigint) END);
 END IF;
 WITH dim AS MATERIALIZED(
 SELECT i.* FROM public.collection_register_invoice_v1 i
 WHERE (co='' OR lower(i.company)=co) AND (dept='' OR lower(i.department)=dept) AND (pr='' OR lower(i.display_project)=pr)
 AND (po='' OR lower(i.po_no)=po) AND (inv='' OR lower(i.invoice_no)=inv)
 AND (q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department)),q)>0 OR EXISTS(SELECT 1 FROM public.invoice_collections c WHERE c.invoice_id=i.id AND strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department,c.payment_method,c.reference_no,c.notes,c.collection_date)),q)>0))
 ), live AS MATERIALIZED(SELECT * FROM dim WHERE workflow<>'cancelled'),
 receipts AS MATERIALIZED(
 SELECT c.*,i.workflow,i.is_closed FROM public.invoice_collections c JOIN dim i ON i.id=c.invoice_id
 WHERE (method='' OR lower(c.payment_method)=method) AND (ref='' OR lower(c.reference_no)=ref)
 AND (q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department,c.payment_method,c.reference_no,c.notes,c.collection_date)),q)>0)
 ), period_receipts AS MATERIALIZED(SELECT * FROM receipts WHERE workflow<>'cancelled' AND (v_start IS NULL OR collection_date>=v_start) AND (v_end IS NULL OR collection_date<=v_end)),
 advances_scope AS MATERIALIZED(
 SELECT a.* FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
 WHERE (co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept) AND (pr='' OR lower(p.project_name)=pr) AND (po='' OR lower(p.po_no)=po)
 AND (inv='' OR EXISTS(SELECT 1 FROM dim i WHERE i.order_id=p.id))
 AND(q='' OR EXISTS(SELECT 1 FROM dim i WHERE i.order_id=p.id) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),q)>0)
 ), advances AS MATERIALIZED(SELECT * FROM advances_scope WHERE payment_date IS NOT NULL AND(v_start IS NULL OR payment_date>=v_start) AND(v_end IS NULL OR payment_date<=v_end)),
 history AS MATERIALIZED(SELECT c.invoice_id,sum(c.amount) total,coalesce(sum(c.amount) FILTER(WHERE c.collection_kind='retention'),0) released FROM public.invoice_collections c JOIN live i ON i.id=c.invoice_id WHERE coalesce(t,v_today)<v_today AND c.collection_date<=coalesce(t,v_today) GROUP BY c.invoice_id),
 retained AS MATERIALIZED(SELECT i.*,CASE WHEN coalesce(t,v_today)<v_today THEN round(least(i.retention_balance,greatest(coalesce(i.retention_amount,0)+coalesce(i.retention_vat,0)-coalesce(h.released,0),0),greatest(i.payable_total-coalesce(h.total,0),0)),2) ELSE i.retention_balance END held
 FROM live i LEFT JOIN history h ON h.invoice_id=i.id WHERE i.retained_invoice AND NOT i.is_bad AND i.approval_date::date<=coalesce(t,v_today)),
 selected AS MATERIALIZED(SELECT * FROM receipts WHERE CASE WHEN focus='' THEN is_closed=closed AND(f IS NULL OR collection_date>=f) AND(t IS NULL OR collection_date<=t) WHEN focus='Collections' THEN id IN(SELECT id FROM period_receipts) ELSE false END)
 SELECT jsonb_build_object('count',(SELECT count(*) FROM selected),
 'billed',(SELECT jsonb_build_array(coalesce(sum(billing_total),0),count(*),coalesce(sum(billing_net),0),coalesce(sum(billing_vat),0)) FROM live WHERE workflow='issued' AND approval_date IS NOT NULL AND(v_start IS NULL OR approval_date::date>=v_start) AND(v_end IS NULL OR approval_date::date<=v_end)),
 'collections',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(DISTINCT invoice_id)) FROM period_receipts),
 'advances',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(*),(SELECT count(*) FROM advances_scope WHERE payment_date IS NULL)) FROM advances),
 'collectible',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM live WHERE workflow='issued' AND due_date IS NOT NULL AND(v_start IS NULL OR due_date>=v_start) AND(v_end IS NULL OR due_date<=v_end)),
 'pending',(SELECT jsonb_build_array(coalesce(sum(invoice_total),0),count(*)) FROM live WHERE workflow='waiting'),
 'retention',(SELECT jsonb_build_array(coalesce(sum(held),0),count(*) FILTER(WHERE held>.005),coalesce(sum(held) FILTER(WHERE held_due<coalesce(t,v_today)),0),count(*) FILTER(WHERE held_due IS NULL AND held>.005)) FROM retained),
 'draft',(SELECT jsonb_build_array(coalesce(sum(invoice_total) FILTER(WHERE live.start_date::date<=v_today),0),count(*) FILTER(WHERE live.start_date::date<=v_today),count(*) FILTER(WHERE live.start_date IS NULL)) FROM live WHERE workflow='draft'),
 'periodFrom',v_start,'periodTo',v_end,'today',v_today,'retentionAsOf',coalesce(t,v_today)) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.collection_register_page_v1(jsonb,date,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.collection_register_page_v1(jsonb,date,bigint,integer,boolean) TO authenticated;
CREATE INDEX IF NOT EXISTS collection_register_date_id_idx ON public.invoice_collections(collection_date DESC,id DESC);
CREATE INDEX IF NOT EXISTS collection_register_invoice_date_idx ON public.invoice_collections(invoice_id,collection_date);
CREATE INDEX IF NOT EXISTS collection_register_reference_idx ON public.invoice_collections(lower(reference_no));

CREATE OR REPLACE FUNCTION public.collection_register_lookup_v1(p_kind text,p_search text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,'')));result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF p_kind IS NULL OR p_kind NOT IN('company','department','project','po','invoice','method','reference','entry') OR length(q)>200 THEN RAISE invalid_parameter_value;END IF;
 IF p_kind='entry' THEN
 SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY id DESC),'[]'::jsonb) INTO result FROM (
 SELECT * FROM public.collection_register_invoice_v1 i WHERE balance>.005 AND (q='' OR strpos(lower(concat_ws(' ',invoice_no,po_no,display_project)),q)>0) ORDER BY id DESC LIMIT 50
 ) i;RETURN result;
 END IF;
 SELECT coalesce(jsonb_agg(value ORDER BY value),'[]'::jsonb) INTO result FROM (
 SELECT DISTINCT value FROM (
 SELECT CASE p_kind WHEN 'company' THEN company WHEN 'department' THEN department WHEN 'project' THEN project_name END value FROM public.projects WHERE p_kind IN('company','department','project')
 UNION ALL SELECT po_no FROM public.pos WHERE p_kind='po'
 UNION ALL SELECT invoice_no FROM public.invoices WHERE p_kind='invoice'
 UNION ALL SELECT CASE p_kind WHEN 'method' THEN payment_method WHEN 'reference' THEN reference_no END FROM public.invoice_collections WHERE p_kind IN('method','reference')
 ) src WHERE nullif(btrim(value),'') IS NOT NULL AND(q='' OR strpos(lower(value),q)>0) ORDER BY value LIMIT 100
 ) opt; RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.collection_register_lookup_v1(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.collection_register_lookup_v1(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.collection_register_advance_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before bigint DEFAULT NULL,p_po bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_period boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project','')));po text:=lower(btrim(coalesce(p_filters->>'po','')));
 inv text:=lower(btrim(coalesce(p_filters->>'invoice','')));q text:=lower(btrim(coalesce(p_filters->>'search','')));
 f date:=nullif(p_filters->>'from','')::date;t date:=nullif(p_filters->>'to','')::date;
 today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege;END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_period IS NULL OR length(q)>200 OR f>t THEN RAISE invalid_parameter_value;END IF;
 IF p_period AND f IS NULL AND t IS NULL THEN f:=date_trunc('year',today)::date;t:=(date_trunc('year',today)+interval '1 year - 1 day')::date;END IF;
 WITH linked AS MATERIALIZED (
 SELECT DISTINCT i.order_id FROM public.collection_register_invoice_v1 i
 WHERE p_period AND(inv<>'' OR q<>'') AND(co='' OR lower(i.company)=co) AND(dept='' OR lower(i.department)=dept) AND(pr='' OR lower(i.display_project)=pr) AND(po='' OR lower(i.po_no)=po) AND(inv='' OR lower(i.invoice_no)=inv)
 AND(q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department)),q)>0 OR EXISTS(SELECT 1 FROM public.invoice_collections c WHERE c.invoice_id=i.id AND strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.project_name,i.company,i.department,c.payment_method,c.reference_no,c.notes,c.collection_date)),q)>0))
 ), page AS MATERIALIZED (
 SELECT a.*,jsonb_build_object('id',p.id,'po_no',p.po_no,'company',p.company,'department',p.department,'project_name',p.project_name) order_info
 FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
 WHERE (p_before IS NULL OR a.id<p_before) AND(p_po IS NULL OR p.id=p_po)
 AND(NOT p_period OR((co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr) AND(po='' OR lower(p.po_no)=po)
 AND(inv='' OR p.id IN(SELECT order_id FROM linked)) AND(q='' OR p.id IN(SELECT order_id FROM linked) OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,p.notes)),q)>0)
 AND a.payment_date IS NOT NULL AND(f IS NULL OR a.payment_date>=f) AND(t IS NULL OR a.payment_date<=t)))
 ORDER BY a.id DESC LIMIT p_limit+1
 )
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY id DESC) FROM(SELECT * FROM page ORDER BY id DESC LIMIT p_limit)x),'[]'::jsonb),'next',CASE WHEN(SELECT count(*) FROM page)>p_limit THEN(SELECT min(id) FROM(SELECT id FROM page ORDER BY id DESC LIMIT p_limit)x) END) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.collection_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.collection_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) TO authenticated;
COMMIT;
