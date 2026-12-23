BEGIN;
CREATE OR REPLACE FUNCTION public.department_register_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_offset integer DEFAULT 0,p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 q text:=lower(btrim(coalesce(p_filters->>'search','')));
 focus text:=coalesce(p_filters->>'focus','');
 sort_key text:=coalesce(p_filters->>'sort','name');
 desc_sort boolean:=coalesce((p_filters->>'descending')::boolean,false);
 today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 y1 date:=date_trunc('year',today)::date;
 y2 date:=(date_trunc('year',today)+interval '1 year')::date;
 res jsonb;
BEGIN
 IF p_offset IS NULL OR p_offset<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR length(q)>200 OR focus NOT IN('','Billing Incl VAT','Collections','Advances Received','Net Collectible','Pending Approval','Retention','Draft') OR sort_key NOT IN('name','customers','po','billing','collected','overdue','retention') THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('departments','view'),false) THEN RAISE insufficient_privilege;END IF;
 WITH departments AS MATERIALIZED(SELECT id,name FROM public.departments),
 customers AS MATERIALIZED(SELECT id,name FROM public.customer_companies),
 links AS MATERIALIZED(SELECT department_id,customer_company_id FROM public.department_customer_companies),
 link_counts AS MATERIALIZED(SELECT department_id,count(*) customers FROM links GROUP BY department_id),
 only_link AS MATERIALIZED(SELECT customer_company_id,min(department_id) department_id FROM links GROUP BY customer_company_id HAVING count(DISTINCT department_id)=1),
 wanted AS MATERIALIZED(
 SELECT d.* FROM departments d WHERE q='' OR strpos(lower(d.name),q)>0 OR EXISTS(SELECT 1 FROM links l JOIN customers c ON c.id=l.customer_company_id WHERE l.department_id=d.id AND strpos(lower(c.name),q)>0)
 ), project_scope AS MATERIALIZED(
 SELECT p.id,p.company,p.department,coalesce(d.id,sole.department_id) resolved
 FROM public.projects p LEFT JOIN departments d ON lower(btrim(d.name))=lower(btrim(p.department))
 LEFT JOIN customers c ON lower(btrim(c.name))=lower(btrim(p.company)) LEFT JOIN only_link sole ON sole.customer_company_id=c.id
 ), scoped_orders AS MATERIALIZED(
 SELECT p.id,p.project_id,p.department,p.company,round(coalesce(p.po_value_ex_vat,0)*CASE WHEN p.vat THEN 1.15 ELSE 1 END,2) gross,
   coalesce(di.id,dn.id,dp.id,sole.department_id,pr.resolved) resolved
 FROM public.pos p LEFT JOIN departments di ON di.id=p.department_id
 LEFT JOIN departments dn ON lower(btrim(dn.name))=lower(btrim(p.department))
 LEFT JOIN project_scope pr ON pr.id=p.project_id LEFT JOIN departments dp ON lower(btrim(dp.name))=lower(btrim(pr.department))
 LEFT JOIN customers ci ON ci.id=p.customer_company_id
 LEFT JOIN customers cn ON ci.id IS NULL AND lower(btrim(cn.name))=lower(btrim(p.company))
 LEFT JOIN only_link sole ON sole.customer_company_id=coalesce(ci.id,cn.id)
 ), source AS MATERIALIZED(
 SELECT i.id,i.order_id,i.department,i.workflow,i.is_bad,i.approval_date,i.start_date,
 CASE WHEN i.payment_terms IS NOT NULL THEN i.due_date END due_date,i.invoice_total,i.billing_total,i.billing_net,i.billing_vat,i.collected,i.balance,i.retention_balance,i.retained_invoice,i.held_due,
 coalesce(o.resolved,pr.resolved) resolved
 FROM public.financial_report_invoice_source_v1 i LEFT JOIN scoped_orders o ON o.id=i.order_id LEFT JOIN project_scope pr ON pr.id=coalesce(i.project_id,o.project_id)
 WHERE i.workflow<>'cancelled'
 ), annual AS MATERIALIZED(SELECT i.*,d.id department_id FROM source i JOIN wanted d ON d.name=i.department),
 receipts AS MATERIALIZED(SELECT a.department_id,c.invoice_id,c.amount FROM public.invoice_collections c JOIN annual a ON a.id=c.invoice_id WHERE c.collection_date>=y1 AND c.collection_date<y2),
 adv_scope AS MATERIALIZED(SELECT a.*,d.id department_id FROM public.po_advance_payments a JOIN scoped_orders o ON o.id=a.po_id JOIN wanted d ON d.name=o.department),
 advances AS MATERIALIZED(SELECT * FROM adv_scope WHERE payment_date>=y1 AND payment_date<y2),
 chosen AS MATERIALIZED(
 SELECT d.* FROM wanted d WHERE focus='' OR CASE focus
 WHEN 'Billing Incl VAT' THEN EXISTS(SELECT 1 FROM annual i WHERE i.department_id=d.id AND i.workflow='issued' AND i.approval_date::date>=y1 AND i.approval_date::date<y2)
 WHEN 'Collections' THEN EXISTS(SELECT 1 FROM receipts r WHERE r.department_id=d.id)
 WHEN 'Advances Received' THEN EXISTS(SELECT 1 FROM advances a WHERE a.department_id=d.id)
 WHEN 'Net Collectible' THEN EXISTS(SELECT 1 FROM annual i WHERE i.department_id=d.id AND i.workflow='issued' AND i.balance>.005 AND i.due_date>=y1 AND i.due_date<y2)
 WHEN 'Pending Approval' THEN EXISTS(SELECT 1 FROM annual i WHERE i.department_id=d.id AND i.workflow='waiting')
 WHEN 'Retention' THEN EXISTS(SELECT 1 FROM annual i WHERE i.department_id=d.id AND i.retained_invoice AND NOT i.is_bad AND i.approval_date::date<=today AND i.retention_balance>.005)
 WHEN 'Draft' THEN EXISTS(SELECT 1 FROM annual i WHERE i.department_id=d.id AND i.workflow='draft' AND i.start_date::date<=today)
 ELSE false END
 ), order_totals AS MATERIALIZED(SELECT resolved department_id,sum(gross) po FROM scoped_orders WHERE resolved IN(SELECT id FROM chosen) GROUP BY resolved),
 invoice_totals AS MATERIALIZED(
 SELECT resolved department_id,coalesce(sum(invoice_total) FILTER(WHERE workflow='issued'),0) billing,coalesce(sum(collected) FILTER(WHERE workflow='issued'),0) collected,
 coalesce(sum(invoice_total) FILTER(WHERE workflow='waiting'),0) pending,
 coalesce(sum(balance) FILTER(WHERE workflow='issued' AND due_date<today),0) overdue,
 coalesce(sum(balance) FILTER(WHERE workflow='issued' AND (due_date IS NULL OR due_date>=today)),0) "notDue",
 coalesce(sum(retention_balance) FILTER(WHERE workflow='issued'),0) retention
 FROM source WHERE resolved IN(SELECT id FROM chosen) GROUP BY resolved
 ), totals AS MATERIALIZED(
 SELECT d.id,d.name,coalesce(l.customers,0) customers,coalesce(o.po,0) po,coalesce(i.billing,0) billing,coalesce(i.collected,0) collected,coalesce(i.pending,0) pending,coalesce(i.overdue,0) overdue,coalesce(i."notDue",0) "notDue",coalesce(i.retention,0) retention
 FROM chosen d LEFT JOIN link_counts l ON l.department_id=d.id LEFT JOIN order_totals o ON o.department_id=d.id LEFT JOIN invoice_totals i ON i.department_id=d.id
 ), ranked AS (
 SELECT *,row_number() OVER(ORDER BY
 CASE WHEN sort_key='name' AND NOT desc_sort THEN lower(name) END ASC,
 CASE WHEN sort_key='name' AND desc_sort THEN lower(name) END DESC,
 CASE WHEN NOT desc_sort THEN CASE sort_key WHEN 'customers' THEN customers WHEN 'po' THEN po WHEN 'billing' THEN billing WHEN 'collected' THEN collected WHEN 'overdue' THEN overdue WHEN 'retention' THEN retention END END ASC,
 CASE WHEN desc_sort THEN CASE sort_key WHEN 'customers' THEN customers WHEN 'po' THEN po WHEN 'billing' THEN billing WHEN 'collected' THEN collected WHEN 'overdue' THEN overdue WHEN 'retention' THEN retention END END DESC,
 id) rn FROM totals
 ), page AS (SELECT * FROM ranked WHERE rn>p_offset AND rn<=p_offset+p_limit+1),
 billed AS (SELECT * FROM annual WHERE workflow='issued' AND approval_date::date>=y1 AND approval_date::date<y2),
 collectible AS (SELECT * FROM annual WHERE workflow='issued' AND due_date>=y1 AND due_date<y2),
 held AS (SELECT * FROM annual WHERE retained_invoice AND NOT is_bad AND approval_date::date<=today AND retention_balance>.005)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p)-'rn' ORDER BY rn) FROM page p WHERE rn<=p_offset+p_limit),'[]'::jsonb),
 'count',(SELECT count(*) FROM totals),'accessible',(SELECT count(*) FROM departments),'next',CASE WHEN EXISTS(SELECT 1 FROM page WHERE rn=p_offset+p_limit+1) THEN p_offset+p_limit END,
 'summary',jsonb_build_object(
 'billed',(SELECT jsonb_build_array(coalesce(sum(billing_total),0),count(*),coalesce(sum(billing_net),0),coalesce(sum(billing_vat),0)) FROM billed),
 'collections',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(DISTINCT invoice_id)) FROM receipts),
 'advances',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(*),(SELECT count(*) FROM adv_scope WHERE payment_date IS NULL)) FROM advances),
 'collectible',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM collectible),
 'pending',(SELECT jsonb_build_array(coalesce(sum(invoice_total),0),count(*)) FROM annual WHERE workflow='waiting'),
 'retention',(SELECT jsonb_build_array(coalesce(sum(retention_balance),0),count(*),coalesce(sum(retention_balance) FILTER(WHERE held_due<today),0),count(*) FILTER(WHERE held_due IS NULL)) FROM held),
 'draft',(SELECT jsonb_build_array(coalesce(sum(invoice_total) FILTER(WHERE start_date::date<=today),0),count(*) FILTER(WHERE start_date::date<=today),count(*) FILTER(WHERE start_date IS NULL)) FROM annual WHERE workflow='draft')
 ),'today',today) INTO res;
 RETURN res;
END $$;
REVOKE ALL ON FUNCTION public.department_register_page_v1(jsonb,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.department_register_page_v1(jsonb,integer,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.department_customer_page_v1(p_department bigint,p_unlinked boolean DEFAULT false,p_search text DEFAULT '',p_offset integer DEFAULT 0,p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,''))); res jsonb;
BEGIN
 IF p_department IS NULL OR p_unlinked IS NULL OR p_offset IS NULL OR p_offset<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR length(q)>200 THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('departments','view'),false) OR NOT EXISTS(SELECT 1 FROM public.departments WHERE id=p_department) THEN RAISE insufficient_privilege;END IF;
 WITH matches AS MATERIALIZED(
 SELECT c.id,c.name,l.id link_id FROM public.customer_companies c LEFT JOIN public.department_customer_companies l ON l.customer_company_id=c.id AND l.department_id=p_department
 WHERE (q='' OR strpos(lower(c.name),q)>0) AND (CASE WHEN p_unlinked THEN l.id IS NULL ELSE l.id IS NOT NULL END)
 ), page AS MATERIALIZED(SELECT * FROM matches ORDER BY lower(name),id OFFSET p_offset LIMIT p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY lower(name),id) FROM (SELECT * FROM page ORDER BY lower(name),id LIMIT p_limit)p),'[]'::jsonb),'count',(SELECT count(*) FROM matches),'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN p_offset+p_limit END) INTO res;
 RETURN res;
END $$;
REVOKE ALL ON FUNCTION public.department_customer_page_v1(bigint,boolean,text,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.department_customer_page_v1(bigint,boolean,text,integer,integer) TO authenticated;
-- Advance Payments opened from the annual KPI uses the same department search scope.
CREATE OR REPLACE FUNCTION public.department_register_advance_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before bigint DEFAULT NULL,p_po bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_period boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_filters->>'search',''))); today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date; out jsonb;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_period IS NULL OR length(q)>200 THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege;END IF;
 WITH wanted AS MATERIALIZED(SELECT d.name FROM public.departments d WHERE q='' OR strpos(lower(d.name),q)>0 OR EXISTS(SELECT 1 FROM public.department_customer_companies l JOIN public.customer_companies c ON c.id=l.customer_company_id WHERE l.department_id=d.id AND strpos(lower(c.name),q)>0)),
 page AS MATERIALIZED(SELECT a.*,jsonb_build_object('id',p.id,'po_no',p.po_no,'company',p.company,'department',p.department,'project_name',p.project_name) order_info
 FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id WHERE (p_before IS NULL OR a.id<p_before) AND (p_po IS NULL OR p.id=p_po)
 AND (NOT p_period OR (p.department IN(SELECT name FROM wanted) AND a.payment_date>=date_trunc('year',today)::date AND a.payment_date<(date_trunc('year',today)+interval '1 year')::date)) ORDER BY a.id DESC LIMIT p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id DESC) FROM(SELECT * FROM page ORDER BY id DESC LIMIT p_limit)p),'[]'::jsonb),'next',CASE WHEN(SELECT count(*) FROM page)>p_limit THEN(SELECT min(id) FROM(SELECT id FROM page ORDER BY id DESC LIMIT p_limit)p)END) INTO out;
 RETURN out;
END $$;
REVOKE ALL ON FUNCTION public.department_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.department_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) TO authenticated;
CREATE INDEX IF NOT EXISTS department_customer_register_link_idx ON public.department_customer_companies(department_id,customer_company_id);
COMMIT;
