BEGIN;
-- These endpoints use existing scoped RLS on all source relations. No grants,
-- policies or approval rules are changed.
CREATE OR REPLACE FUNCTION public.operational_register_page_v1(
 p_kind text, p_filters jsonb DEFAULT '{}'::jsonb, p_offset integer DEFAULT 0,
 p_limit integer DEFAULT 50, p_summary boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 co text:=lower(btrim(coalesce(p_filters->>'company','')));
 dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project','')));
 st text:=lower(btrim(coalesce(p_filters->>'status','')));
 q text:=lower(btrim(coalesce(p_filters->>'search','')));
 rs text:=coalesce(p_filters->>'recordState','open');
 focus text:=coalesce(p_filters->>'focus','');
 sort_key text:=coalesce(p_filters->>'sort','id');
 sort_desc boolean:=coalesce((p_filters->>'descending')::boolean,false);
 report_day date:=coalesce(nullif(p_filters->>'reportDate','')::date,(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date);
 today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 target_id bigint:=nullif(p_filters->>'id','')::bigint;
 result jsonb;
 fast boolean:=false;
 selected_ids bigint[]:=ARRAY[]::bigint[];
 batch_ids bigint[];
 match_ids bigint[];
 candidate_cursor bigint:=nullif(p_filters->>'after','')::bigint;
 batch_count integer:=0;
 skip_count integer:=CASE WHEN nullif(p_filters->>'after','') IS NULL THEN p_offset ELSE 0 END;
 output_offset integer:=p_offset;
BEGIN
 IF p_kind IS NULL OR p_kind NOT IN ('orders','projects')
 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_offset IS NULL OR p_offset<0
 OR p_summary IS NULL OR rs NOT IN ('all','open','closed') OR length(q)>200
 OR focus NOT IN ('','PO Value Incl VAT','Invoiced Incl VAT','Open PO Balance Incl VAT')
 OR sort_key NOT IN ('id','name','company','department','status','value','billed','remaining')
 THEN RAISE invalid_parameter_value; END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true)
 OR NOT coalesce(public.can_module(p_kind,'view'),false) THEN RAISE insufficient_privilege; END IF;
 -- Fast ordinary next pages: choose bounded IDs before financial projection.
 -- The aggregate summary, status filters and financial sorting remain full-scope.
 IF NOT p_summary AND sort_key='id' AND NOT sort_desc AND focus='' AND st='' AND rs<>'closed' THEN
  fast:=true;output_offset:=0;
  IF p_kind='projects' THEN
   SELECT coalesce(array_agg(id ORDER BY id),ARRAY[]::bigint[]) INTO selected_ids
   FROM (SELECT p.id FROM public.projects p
     WHERE (candidate_cursor IS NULL OR p.id>candidate_cursor) AND (target_id IS NULL OR p.id=target_id) AND(pr='' OR lower(p.project_name)=pr)
     AND(q='' OR strpos(lower(concat_ws(' ',p.project_name,p.company,p.department,p.status,p.description)),q)>0)
     AND(rs='all' OR (coalesce((to_jsonb(p)->>'archive')::boolean,false) OR lower(btrim(coalesce(p.status,''))) IN ('closed','completed','cancelled','canceled','void'))=(rs='closed'))
     AND((co='' AND dept='') OR EXISTS(SELECT 1 FROM public.pos o WHERE o.project_id=p.id AND (co='' OR lower(o.company)=co) AND(dept='' OR lower(o.department)=dept))
       OR ((co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept) AND NOT EXISTS(SELECT 1 FROM public.pos o WHERE o.project_id=p.id)))
     ORDER BY p.id OFFSET skip_count LIMIT p_limit+1)x;
  ELSE
   LOOP
    batch_count:=batch_count+1;
    IF batch_count>16 THEN fast:=false;output_offset:=p_offset;EXIT;END IF;
    SELECT coalesce(array_agg(id ORDER BY id),ARRAY[]::bigint[]) INTO batch_ids FROM(
     SELECT p.id FROM public.pos p WHERE(candidate_cursor IS NULL OR p.id>candidate_cursor)
     AND(target_id IS NULL OR p.id=target_id) AND(co='' OR lower(p.company)=co) AND(dept='' OR lower(p.department)=dept)
     AND(pr='' OR lower(p.project_name)=pr) AND(q='' OR strpos(lower(concat_ws(' ',p.po_no,p.erp_code,p.company,p.department,p.project_name,p.notes)),q)>0)
     ORDER BY p.id LIMIT 256)x;
    EXIT WHEN cardinality(batch_ids)=0;
    candidate_cursor:=batch_ids[cardinality(batch_ids)];
    SELECT coalesce(array_agg(id ORDER BY id),ARRAY[]::bigint[]) INTO match_ids FROM(
     SELECT p.id FROM public.pos p LEFT JOIN LATERAL(
      SELECT coalesce(sum(invoice_amount),0) billed FROM(
       SELECT i.invoice_amount,i.status FROM public.invoices i WHERE i.pos_id=p.id
       UNION ALL SELECT i.invoice_amount,i.status FROM public.invoices i WHERE i.po_no=p.po_no AND (i.pos_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.pos op WHERE op.id=i.pos_id))
      )v WHERE lower(btrim(coalesce(status,''))) NOT IN('cancelled','canceled','void','draft','sent to verification')
       AND lower(btrim(coalesce(status,''))) !~ '^(1-|2-)?(submitted|pending|pending approval|awaiting approval|waiting approval|waiting for approval)$'
     )i ON true
     WHERE p.id=ANY(batch_ids) AND (rs='all' OR
      (p.archive IS TRUE OR lower(btrim(coalesce(p.status,''))) IN ('closed','completed','cancelled','canceled','void') OR (coalesce(p.po_value_ex_vat,0)>0 AND round(i.billed,2)>=p.po_value_ex_vat-.005))=(rs='closed'))
     ORDER BY p.id OFFSET skip_count LIMIT p_limit+1-cardinality(selected_ids))x;
    -- skip_count must reflect all matching records when a skipped batch returns none.
    IF skip_count>0 THEN
     -- Count matching rows in this bounded batch, not in the whole register.
     SELECT greatest(0,skip_count-count(*)) INTO skip_count FROM public.pos p LEFT JOIN LATERAL(
      SELECT coalesce(sum(invoice_amount),0) billed FROM(
       SELECT i.invoice_amount,i.status FROM public.invoices i WHERE i.pos_id=p.id
       UNION ALL SELECT i.invoice_amount,i.status FROM public.invoices i WHERE i.po_no=p.po_no AND(i.pos_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.pos op WHERE op.id=i.pos_id))
      )v WHERE lower(btrim(coalesce(status,''))) NOT IN('cancelled','canceled','void','draft','sent to verification')
      AND lower(btrim(coalesce(status,''))) !~ '^(1-|2-)?(submitted|pending|pending approval|awaiting approval|waiting approval|waiting for approval)$'
     )i ON true WHERE p.id=ANY(batch_ids) AND(rs='all' OR
      (p.archive IS TRUE OR lower(btrim(coalesce(p.status,''))) IN('closed','completed','cancelled','canceled','void') OR(coalesce(p.po_value_ex_vat,0)>0 AND round(i.billed,2)>=p.po_value_ex_vat-.005))=(rs='closed'));
    END IF;
    selected_ids:=selected_ids||match_ids;
    EXIT WHEN cardinality(selected_ids)>p_limit OR cardinality(batch_ids)<256;
   END LOOP;
  END IF;
 END IF;
 WITH project_candidates AS MATERIALIZED(
   SELECT p.* FROM public.projects p
   WHERE p_kind='projects' AND (NOT fast OR p.id=ANY(selected_ids)) AND (target_id IS NULL OR p.id=target_id)
   AND (pr='' OR lower(p.project_name)=pr) AND (st='' OR lower(p.status)=st)
   AND (q='' OR strpos(lower(concat_ws(' ',p.project_name,p.company,p.department,p.status,p.description)),q)>0)
 ), order_candidates AS MATERIALIZED(
   SELECT p.*,round(coalesce(p.po_value_ex_vat,0)*CASE WHEN p.vat THEN 1.15 ELSE 1 END,2) gross
   FROM public.pos p
   WHERE (co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept)
     AND (CASE WHEN p_kind='orders' THEN (NOT fast OR p.id=ANY(selected_ids)) AND (target_id IS NULL OR p.id=target_id) AND (pr='' OR lower(p.project_name)=pr)
         AND (q='' OR strpos(lower(concat_ws(' ',p.po_no,p.erp_code,p.company,p.department,p.project_name,p.notes)),q)>0)
       ELSE p.project_id IN(SELECT id FROM project_candidates) END)
 ), projects AS MATERIALIZED(
   SELECT p.* FROM project_candidates p
   WHERE (co='' AND dept='') OR p.id IN(SELECT project_id FROM order_candidates)
      OR ((co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept)
          AND NOT EXISTS (SELECT 1 FROM public.pos o WHERE o.project_id=p.id))
 ), inv AS MATERIALIZED(
   SELECT i.id,i.order_id,coalesce(o.project_id,i.project_id) project_id,i.workflow,i.invoice_total,
     i.invoice_amount,i.advance_amortisation,i.collected,i.retention_balance,i.balance,CASE WHEN i.payment_terms IS NOT NULL THEN i.due_date END AS due_date,i.approval_date,i.is_bad,i.billing_total
   FROM public.financial_report_invoice_source_v1 i
   LEFT JOIN order_candidates o ON o.id=i.order_id
   WHERE (NOT fast OR i.pos_id IN(SELECT id FROM order_candidates) OR i.po_no IN(SELECT po_no FROM order_candidates) OR (p_kind='projects' AND i.project_id IN(SELECT id FROM projects))) AND ((p_kind='orders' AND o.id IS NOT NULL)
     OR (p_kind='projects' AND (
       o.project_id IN(SELECT id FROM projects)
       OR (i.order_id IS NULL AND EXISTS(SELECT 1 FROM projects p WHERE p.id=i.project_id
          AND (co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept))))))
 ), order_sums AS MATERIALIZED(
   SELECT order_id, count(*) FILTER(WHERE workflow='issued') inv_count,
   coalesce(sum(invoice_amount) FILTER(WHERE workflow='issued'),0) invoiced,
   coalesce(sum(invoice_total) FILTER(WHERE workflow='issued'),0) billed,
   coalesce(sum(advance_amortisation) FILTER(WHERE workflow='issued'),0) amort,
   count(*) FILTER(WHERE workflow='issued' AND approval_date::date<=report_day) kpi_count,
   coalesce(sum(invoice_total) FILTER(WHERE workflow='issued' AND approval_date::date<=report_day),0) kpi_gross,
   coalesce(sum(billing_total) FILTER(WHERE workflow='issued' AND approval_date::date<=report_day),0) kpi_billed
   FROM inv GROUP BY order_id
 ), order_calc AS MATERIALIZED(
   SELECT p.*,coalesce(s.inv_count,0) inv_count,coalesce(s.invoiced,0) invoiced,coalesce(s.billed,0) billed,
     coalesce(s.amort,0) amort,round(p.gross-coalesce(s.billed,0),2) remaining,
     coalesce(s.kpi_count,0) kpi_count,coalesce(s.kpi_billed,0) kpi_billed,
     coalesce(s.kpi_gross,0) kpi_gross,
     (coalesce(p.po_value_ex_vat,0)>0 AND round(coalesce(s.invoiced,0),2)>=p.po_value_ex_vat-.005) completed
   FROM order_candidates p LEFT JOIN order_sums s ON s.order_id=p.id
 ), orders AS MATERIALIZED(
   SELECT p.*, CASE WHEN coalesce(p.status,'') ~* 'cancelled|canceled|void' THEN 'Cancelled'
     WHEN p.completed OR lower(btrim(coalesce(p.status,'')))='completed' THEN 'Completed'
     WHEN p.archive IS TRUE OR lower(btrim(coalesce(p.status,'')))='closed' THEN 'Closed'
     WHEN p.po_date::date>p.expiry_date::date THEN 'Invalid Dates'
     WHEN p.po_date::date>today THEN 'Not Yet Active'
     WHEN p.expiry_date::date<today THEN 'Expired' ELSE 'Open' END calculated_status,
     (p.completed OR p.archive IS TRUE OR lower(btrim(coalesce(p.status,''))) IN ('closed','completed','cancelled','canceled','void')) closed
   FROM order_calc p
 ), scoped_orders AS MATERIALIZED(SELECT * FROM orders WHERE p_kind='projects' OR st='' OR lower(calculated_status)=st),
 project_orders AS MATERIALIZED(
   SELECT project_id,count(*) po_count,sum(gross) po_value,sum(greatest(0,remaining)) remaining FROM scoped_orders GROUP BY project_id
 ), project_inv AS MATERIALIZED(
   SELECT project_id,count(*) FILTER(WHERE workflow='issued') inv_count,
     coalesce(sum(invoice_total) FILTER(WHERE workflow='issued'),0) billed,
     coalesce(sum(collected) FILTER(WHERE workflow='issued'),0) paid,
     coalesce(sum(balance) FILTER(WHERE workflow='issued' AND (due_date IS NULL OR due_date>=today)),0) not_due,
     coalesce(sum(balance) FILTER(WHERE workflow='issued' AND NOT is_bad AND approval_date::date<=today AND due_date<today),0) overdue,
     coalesce(sum(retention_balance) FILTER(WHERE workflow='issued'),0) retention
   FROM inv GROUP BY project_id
 ), project_rows AS MATERIALIZED(
   SELECT p.id,p.company,p.department,p.project_name,p.status,
     coalesce(po.po_count,0) po_count,coalesce(po.po_value,0) po_value,coalesce(po.remaining,0) remaining,
     coalesce(i.inv_count,0) inv_count,coalesce(i.billed,0) billed,coalesce(i.paid,0) paid,
     coalesce(i.not_due,0) not_due,coalesce(i.overdue,0) overdue,coalesce(i.retention,0) retention,
     (coalesce((to_jsonb(p)->>'archive')::boolean,false) OR lower(btrim(coalesce(p.status,''))) IN ('closed','completed','cancelled','canceled','void')) closed
   FROM projects p LEFT JOIN project_orders po ON po.project_id=p.id LEFT JOIN project_inv i ON i.project_id=p.id
 ), output AS MATERIALIZED(
   SELECT id,po_no name,company,department,calculated_status status,gross value,billed,remaining,closed,
     jsonb_build_object('metrics',jsonb_build_object('grossValue',gross,'grossInvoiced',billed,'grossRemaining',remaining,'count',inv_count,'status',calculated_status,'amort',amort)) data
   FROM scoped_orders p WHERE p_kind='orders' AND
     (CASE focus WHEN 'PO Value Incl VAT' THEN (po_date IS NULL OR po_date::date<=report_day) AND gross<>0
       WHEN 'Invoiced Incl VAT' THEN (po_date IS NULL OR po_date::date<=report_day) AND kpi_count>0
       WHEN 'Open PO Balance Incl VAT' THEN (po_date IS NULL OR po_date::date<=report_day) AND gross-kpi_gross>.005
       ELSE rs='all' OR closed=(rs='closed') END)
   UNION ALL
   SELECT id,project_name,company,department,status,po_value,billed,remaining,closed,
     jsonb_build_object('metrics',jsonb_build_object('poCount',po_count,'invoiceCount',inv_count,'poValue',po_value,'billed',billed,'gross',billed,'paid',paid,'balance',not_due,'retention',retention,'overdue',overdue,'remaining',remaining))
   FROM project_rows r WHERE p_kind='projects' AND (CASE WHEN focus='' THEN rs='all' OR r.closed=(rs='closed') ELSE EXISTS(SELECT 1 FROM scoped_orders o WHERE o.project_id=r.id AND (o.po_date IS NULL OR o.po_date::date<=report_day) AND CASE focus WHEN 'PO Value Incl VAT' THEN o.gross<>0 WHEN 'Invoiced Incl VAT' THEN o.kpi_count>0 WHEN 'Open PO Balance Incl VAT' THEN o.gross-o.kpi_gross>.005 ELSE false END) END)
 ), ranked AS (
   SELECT *,row_number() OVER(ORDER BY
    CASE WHEN NOT sort_desc THEN CASE sort_key WHEN 'name' THEN lower(name) WHEN 'company' THEN lower(company) WHEN 'department' THEN lower(department) WHEN 'status' THEN lower(status) END END ASC NULLS LAST,
    CASE WHEN sort_desc THEN CASE sort_key WHEN 'name' THEN lower(name) WHEN 'company' THEN lower(company) WHEN 'department' THEN lower(department) WHEN 'status' THEN lower(status) END END DESC NULLS LAST,
    CASE WHEN NOT sort_desc THEN CASE sort_key WHEN 'id' THEN id::numeric WHEN 'value' THEN value WHEN 'billed' THEN billed WHEN 'remaining' THEN remaining END END ASC NULLS LAST,
    CASE WHEN sort_desc THEN CASE sort_key WHEN 'id' THEN id::numeric WHEN 'value' THEN value WHEN 'billed' THEN billed WHEN 'remaining' THEN remaining END END DESC NULLS LAST,
    id ASC) rn FROM output
 ), page AS (SELECT * FROM ranked WHERE rn>output_offset AND rn<=output_offset+p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(data ORDER BY rn) FROM (SELECT page.rn,CASE WHEN p_kind='orders' THEN to_jsonb(o) ELSE to_jsonb(p) END||page.data data FROM page LEFT JOIN public.pos o ON p_kind='orders' AND o.id=page.id LEFT JOIN public.projects p ON p_kind='projects' AND p.id=page.id WHERE rn<=output_offset+p_limit) full_rows),'[]'::jsonb),
   'next',CASE WHEN EXISTS(SELECT 1 FROM page WHERE rn=output_offset+p_limit+1) THEN p_offset+p_limit END,
 'after',CASE WHEN sort_key='id' AND NOT sort_desc AND focus='' AND st='' AND rs<>'closed' AND EXISTS(SELECT 1 FROM page WHERE rn=output_offset+p_limit+1) THEN (SELECT id FROM page WHERE rn=output_offset+p_limit) END,
   'count',CASE WHEN p_summary THEN (SELECT count(*) FROM output) END,
   'summary',CASE WHEN p_summary THEN
     (SELECT jsonb_build_object('value',coalesce(sum(gross),0),'billed',coalesce(sum(kpi_billed),0),'remaining',coalesce(sum(greatest(0,gross-kpi_billed)),0),
       'orderCount',count(*),'invoiceCount',coalesce(sum(kpi_count),0),'openCount',count(*) FILTER(WHERE gross-kpi_billed>.005))
       FROM scoped_orders WHERE po_date IS NULL OR po_date::date<=report_day) END) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.operational_register_page_v1(text,jsonb,integer,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operational_register_page_v1(text,jsonb,integer,integer,boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.operational_register_lookup_v1(p_kind text,p_field text,p_search text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,''))); result jsonb;
BEGIN
 IF p_kind NOT IN('orders','projects') OR p_field NOT IN('company','department','project','status') OR length(q)>200 THEN RAISE invalid_parameter_value; END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module(p_kind,'view'),false) THEN RAISE insufficient_privilege; END IF;
 WITH valueset AS (
 SELECT CASE p_field WHEN 'company' THEN p.company WHEN 'department' THEN p.department WHEN 'project' THEN p.project_name WHEN 'status' THEN p.status END value FROM public.pos p WHERE p_kind='orders' OR p_field IN('company','department')
 UNION
 SELECT CASE p_field WHEN 'company' THEN p.company WHEN 'department' THEN p.department WHEN 'project' THEN p.project_name WHEN 'status' THEN p.status END FROM public.projects p WHERE p_kind='projects'
 ), page AS (SELECT value FROM valueset WHERE nullif(btrim(value),'') IS NOT NULL AND (q='' OR strpos(lower(value),q)>0) ORDER BY value LIMIT 50)
 SELECT coalesce(jsonb_agg(value ORDER BY value),'[]'::jsonb) INTO result FROM page;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.operational_register_lookup_v1(text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operational_register_lookup_v1(text,text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.operational_register_detail_v1(p_kind text,p_id bigint,p_child text,p_after bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_filters jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE out jsonb; co text:=lower(btrim(coalesce(p_filters->>'company',''))); dept text:=lower(btrim(coalesce(p_filters->>'department','')));
BEGIN
 IF p_kind NOT IN('orders','projects') OR p_child NOT IN('orders','invoices') OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_id IS NULL OR (p_kind='orders' AND p_child='orders') THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module(p_kind,'view'),false) THEN RAISE insufficient_privilege;END IF;
 IF p_kind='orders' AND NOT EXISTS(SELECT 1 FROM public.pos WHERE id=p_id) OR p_kind='projects' AND NOT EXISTS(SELECT 1 FROM public.projects WHERE id=p_id) THEN RAISE insufficient_privilege;END IF;
 WITH scoped_orders AS MATERIALIZED (
 SELECT p.* FROM public.pos p WHERE (CASE p_kind WHEN 'orders' THEN p.id=p_id ELSE p.project_id=p_id END)
 AND (p_kind='orders' OR ((co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept)))
 ), candidates AS (
 SELECT i.id,to_jsonb(i) data FROM public.financial_report_invoice_source_v1 i
 WHERE p_child='invoices' AND (p_after IS NULL OR i.id>p_after)
 AND (i.order_id IN(SELECT id FROM scoped_orders) OR (p_kind='projects' AND i.order_id IS NULL AND EXISTS(SELECT 1 FROM public.projects p WHERE p.id=p_id AND i.project_id=p.id AND (co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept))))
 UNION ALL
 SELECT p.id,to_jsonb(p) FROM scoped_orders p WHERE p_child='orders' AND (p_after IS NULL OR p.id>p_after)
 ), page AS MATERIALIZED(SELECT * FROM candidates ORDER BY id LIMIT p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(data ORDER BY id) FROM (SELECT * FROM page ORDER BY id LIMIT p_limit)x),'[]'::jsonb),
 'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN (SELECT max(id) FROM(SELECT id FROM page ORDER BY id LIMIT p_limit)x) END) INTO out;
 RETURN out;
END $$;
REVOKE ALL ON FUNCTION public.operational_register_detail_v1(text,bigint,text,bigint,integer,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operational_register_detail_v1(text,bigint,text,bigint,integer,jsonb) TO authenticated;
CREATE INDEX IF NOT EXISTS operational_orders_project_id_idx ON public.pos(project_id,id);
CREATE INDEX IF NOT EXISTS operational_orders_scope_idx ON public.pos(lower(company),lower(department),id);
CREATE INDEX IF NOT EXISTS operational_projects_scope_idx ON public.projects(lower(company),lower(department),id);
CREATE INDEX IF NOT EXISTS operational_invoice_order_idx ON public.invoices(pos_id,id);
CREATE INDEX IF NOT EXISTS operational_invoice_po_idx ON public.invoices(po_no,id);
COMMIT;
