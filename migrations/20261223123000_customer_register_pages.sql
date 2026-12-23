BEGIN;
-- RLS remains the source of record visibility; read-only, bounded results.
CREATE OR REPLACE FUNCTION public.customer_register_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_offset integer DEFAULT 0,p_limit integer DEFAULT 50,p_mode text DEFAULT 'both')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' SET enable_nestloop=off AS $$
DECLARE
 q text:=lower(btrim(coalesce(p_filters->>'search',''))); co text:=lower(btrim(coalesce(p_filters->>'company','')));
 dept text:=lower(btrim(coalesce(p_filters->>'department',''))); pr text:=lower(btrim(coalesce(p_filters->>'project','')));
 st text:=lower(btrim(coalesce(p_filters->>'status',''))); focus text:=coalesce(p_filters->>'focus','');
 closed boolean:=coalesce((p_filters->>'closed')::boolean,false); today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date;
 y1 date:=date_trunc('year',today)::date; y2 date:=(date_trunc('year',today)+interval '1 year')::date; res jsonb;
BEGIN
 IF p_mode IS NULL OR p_mode NOT IN('both','page','summary') OR p_offset IS NULL OR p_offset<0 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR length(q)>200 OR greatest(length(co),length(dept),length(pr),length(st))>300
 OR focus NOT IN('','Billing Incl VAT','Collections','Advances Received','Net Collectible','Pending Approval','Retention','Draft') THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('customers','view'),false) THEN RAISE insufficient_privilege;END IF;
 WITH projects AS MATERIALIZED(SELECT id,coalesce(nullif(btrim(company),''),'Unassigned') name,lower(coalesce(nullif(btrim(company),''),'Unassigned')) k,department,project_name,status FROM public.projects),
 orders AS MATERIALIZED(SELECT p.id,p.project_id,coalesce(nullif(btrim(p.company),''),pr.name) name,lower(coalesce(nullif(btrim(p.company),''),pr.name)) k,p.department,p.po_no,p.vat,p.retention_applicable,p.retention_period_days,round(coalesce(p.po_value_ex_vat,0)*CASE WHEN p.vat THEN 1.15 ELSE 1 END,2) gross FROM public.pos p LEFT JOIN projects pr ON pr.id=p.project_id),
 master AS MATERIALIZED(SELECT id,name,lower(btrim(name)) k FROM public.customer_companies),
 assignments AS MATERIALIZED(SELECT l.customer_company_id,array_agg(DISTINCT d.name ORDER BY d.name) departments FROM public.department_customer_companies l JOIN public.departments d ON d.id=l.department_id GROUP BY l.customer_company_id),
 names AS MATERIALIZED(SELECT id,name,k,false financial_only FROM master UNION ALL SELECT NULL,min(n.name),n.k,true FROM (SELECT name,k FROM projects UNION ALL SELECT name,k FROM orders WHERE k IS NOT NULL)n WHERE NOT EXISTS(SELECT 1 FROM master m WHERE m.k=n.k) GROUP BY n.k),
 decorated AS MATERIALIZED(SELECT n.*,coalesce(a.departments,ARRAY[]::text[]) assigned FROM names n LEFT JOIN assignments a ON a.customer_company_id=n.id),
 wanted AS MATERIALIZED(SELECT n.* FROM decorated n WHERE (co='' OR n.k=co)
 AND (dept='' OR EXISTS(SELECT 1 FROM unnest(n.assigned)d WHERE lower(d)=dept) OR n.k IN(SELECT p.k FROM projects p WHERE lower(p.department)=dept))
 AND ((pr='' AND st='') OR n.k IN(SELECT p.k FROM projects p WHERE(pr='' OR lower(p.project_name)=pr) AND(st='' OR lower(p.status)=st)))
 AND (q='' OR strpos(n.k,q)>0 OR EXISTS(SELECT 1 FROM unnest(n.assigned)d WHERE strpos(lower(d),q)>0) OR n.k IN(SELECT p.k FROM projects p WHERE(strpos(lower(p.department),q)>0 OR strpos(lower(p.project_name),q)>0 OR strpos(lower(p.status),q)>0)))),
 wanted_keys AS MATERIALIZED(SELECT DISTINCT k FROM wanted),
 fallback_orders AS MATERIALIZED(SELECT DISTINCT ON(po_no) * FROM orders WHERE po_no IS NOT NULL ORDER BY po_no,id DESC),
 raw AS MATERIALIZED(SELECT i.id,coalesce(o.id,f.id) order_id,coalesce(o.project_id,f.project_id,i.project_id) order_project_id,i.project_id,
 coalesce(nullif(o.department,''),nullif(f.department,''),p.department,'Unassigned') department,coalesce(o.k,f.k,p.k,'unassigned') k,
 CASE WHEN trim(lower(coalesce(i.status,''))) IN('cancelled','canceled','void') THEN 'cancelled' WHEN trim(lower(coalesce(i.status,'')))='draft' THEN 'draft' WHEN trim(lower(coalesce(i.status,'')))='sent to verification' THEN 'verification' WHEN trim(lower(coalesce(i.status,''))) ~ '^(1-|2-)?(submitted|pending|pending approval|awaiting approval|waiting approval|waiting for approval)$' THEN 'waiting' ELSE 'issued' END workflow,
 lower(btrim(coalesce(i.status,''))) IN('bad debit','bad debits') is_bad,i.approval_date,i.start_date,CASE WHEN i.payment_terms IS NOT NULL THEN i.approval_date::date+i.payment_terms END due_date,
 coalesce(i.retention_due_date,CASE WHEN coalesce(o.retention_applicable,f.retention_applicable) THEN i.approval_date::date+coalesce(o.retention_period_days,f.retention_period_days) END) held_due,
 round(greatest(coalesce(i.invoice_amount,0),0),2) net,coalesce(o.vat,f.vat,false) taxable,
 greatest(coalesce(i.advance_amortisation,0),0) advance,i.advance_invoice_id,
 greatest(coalesce(i.paid_amount,0),0)+greatest(coalesce(i.retention_released_amount,0),0) paid,
 round(greatest(coalesce(i.retention_amount,0)+coalesce(i.retention_vat,0)-greatest(coalesce(i.retention_released_amount,0),0),0),2) retained,
 upper(btrim(coalesce(i.status,'')))='RETENTION' retention_only,
 nullif(btrim(i.invoice_no),'') IS NOT NULL AND lower(btrim(coalesce(i.status,''))) IN('approved','3-approved','partially paid','completed','paid','retention','bad debit','bad debits') retained_invoice
 FROM public.invoices i LEFT JOIN orders o ON o.id=i.pos_id LEFT JOIN fallback_orders f ON o.id IS NULL AND f.po_no=i.po_no LEFT JOIN projects p ON p.id=coalesce(i.project_id,o.project_id,f.project_id)
 WHERE(SELECT public.can_read_module('invoices')) AND lower(btrim(coalesce(i.status,''))) NOT IN('cancelled','canceled','void')),
 amounts AS MATERIALIZED(SELECT r.*,net+CASE WHEN taxable THEN round(net*.15,2) ELSE 0 END invoice_total,net-least(net,advance) payable_net,
 net-least(net,advance)+CASE WHEN taxable THEN round((net-least(net,advance))*.15,2) ELSE 0 END payable FROM raw r JOIN wanted_keys w USING(k)),
 calculated AS MATERIALIZED(SELECT a.*,round(least(payable,paid),2) collected,round(greatest(payable-round(least(payable,paid),2),0),2) remaining FROM amounts a),
 source AS MATERIALIZED(SELECT id,order_id,order_project_id,project_id,department,workflow,is_bad,approval_date,start_date,due_date,invoice_total,
 CASE WHEN advance_invoice_id IS NULL THEN invoice_total ELSE payable END billing_total,
 CASE WHEN advance_invoice_id IS NULL THEN net ELSE payable_net END billing_net,
 CASE WHEN advance_invoice_id IS NULL THEN invoice_total-net ELSE payable-payable_net END billing_vat,collected,remaining,
 CASE WHEN is_bad THEN 0 ELSE remaining-CASE WHEN retention_only THEN remaining ELSE least(retained,remaining) END END balance,
 CASE WHEN retention_only THEN remaining ELSE least(retained,remaining) END retention_balance,retained_invoice AND workflow='issued' retained_invoice,held_due,k FROM calculated),
 billing AS MATERIALIZED(SELECT order_id,sum(invoice_total) gross FROM source WHERE workflow='issued' GROUP BY order_id),
 project_totals AS MATERIALIZED(SELECT k,count(*) projects,array_agg(DISTINCT department ORDER BY department) FILTER(WHERE department IS NOT NULL AND department<>'') departments FROM projects WHERE k IN(SELECT k FROM wanted_keys) GROUP BY k),
 order_totals AS MATERIALIZED(SELECT o.k,count(*) orders,sum(o.gross) po,sum(greatest(o.gross-coalesce(b.gross,0),0)) po_balance FROM orders o LEFT JOIN billing b ON b.order_id=o.id WHERE o.k IN(SELECT k FROM wanted_keys) GROUP BY o.k),
 invoice_totals AS MATERIALIZED(SELECT k,coalesce(sum(invoice_total) FILTER(WHERE workflow='issued'),0) billed,coalesce(sum(collected) FILTER(WHERE workflow='issued'),0) collected,
 coalesce(sum(invoice_total) FILTER(WHERE workflow='waiting'),0) pending,coalesce(sum(balance) FILTER(WHERE workflow='issued' AND due_date<today AND approval_date::date<=today AND NOT is_bad),0) overdue,
 coalesce(sum(balance) FILTER(WHERE workflow='issued' AND (due_date IS NULL OR due_date>=today)),0) not_due,coalesce(sum(retention_balance) FILTER(WHERE workflow='issued'),0) retention,
 coalesce(sum(remaining) FILTER(WHERE workflow='issued' AND NOT is_bad),0) open_balance FROM source GROUP BY k),
 annual AS MATERIALIZED(SELECT i.* FROM source i LEFT JOIN projects p ON p.id=coalesce(i.project_id,i.order_project_id)
 WHERE (dept='' OR lower(i.department)=dept) AND ((pr='' AND st='') OR (p.id IS NOT NULL AND (dept='' OR lower(p.department)=dept) AND (pr='' OR lower(p.project_name)=pr) AND(st='' OR lower(p.status)=st)))),
 receipts AS MATERIALIZED(SELECT a.k,c.invoice_id,c.amount FROM public.invoice_collections c JOIN annual a ON a.id=c.invoice_id WHERE c.collection_date>=y1 AND c.collection_date<y2),
 adv_scope AS MATERIALIZED(SELECT a.id,a.payment_date,a.amount,o.k FROM public.po_advance_payments a JOIN orders o ON o.id=a.po_id LEFT JOIN projects p ON p.id=o.project_id WHERE o.k IN(SELECT k FROM wanted_keys) AND (dept='' OR lower(o.department)=dept) AND ((pr='' AND st='') OR (p.id IS NOT NULL AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr) AND(st='' OR lower(p.status)=st)))),
 advances AS MATERIALIZED(SELECT * FROM adv_scope WHERE payment_date>=y1 AND payment_date<y2),
 focus_keys AS MATERIALIZED(
 SELECT k FROM annual WHERE CASE focus WHEN 'Billing Incl VAT' THEN workflow='issued' AND approval_date::date>=y1 AND approval_date::date<y2 WHEN 'Net Collectible' THEN workflow='issued' AND balance>.005 AND due_date>=y1 AND due_date<y2 WHEN 'Pending Approval' THEN workflow='waiting' WHEN 'Retention' THEN retained_invoice AND NOT is_bad AND approval_date::date<=today AND retention_balance>.005 WHEN 'Draft' THEN workflow='draft' AND start_date::date<=today ELSE false END
 UNION SELECT k FROM receipts WHERE focus='Collections' UNION SELECT k FROM advances WHERE focus='Advances Received'),
 totals AS MATERIALIZED(SELECT w.id,w.name,w.k,w.financial_only,coalesce(CASE WHEN w.financial_only THEN p.departments ELSE w.assigned END,ARRAY[]::text[]) departments,
 coalesce(p.projects,0) projects,coalesce(o.orders,0) orders,coalesce(o.po,0) po,coalesce(o.po_balance,0) po_balance,coalesce(i.billed,0) billed,coalesce(i.collected,0) collected,coalesce(i.pending,0) pending,coalesce(i.overdue,0) overdue,coalesce(i.not_due,0) not_due,coalesce(i.retention,0) retention,coalesce(i.open_balance,0) open_balance
 FROM wanted w LEFT JOIN project_totals p ON p.k=w.k LEFT JOIN order_totals o ON o.k=w.k LEFT JOIN invoice_totals i ON i.k=w.k
 WHERE CASE WHEN focus<>'' THEN w.k IN(SELECT k FROM focus_keys) ELSE ((coalesce(i.open_balance,0)<=.005 AND coalesce(o.po_balance,0)<=.005)=closed) END),
 page AS MATERIALIZED(SELECT * FROM totals ORDER BY open_balance DESC,k,id NULLS LAST OFFSET p_offset LIMIT p_limit+1),
 billed AS (SELECT * FROM annual WHERE workflow='issued' AND approval_date::date>=y1 AND approval_date::date<y2),
 collectible AS (SELECT * FROM annual WHERE workflow='issued' AND due_date>=y1 AND due_date<y2),
 held AS (SELECT * FROM annual WHERE retained_invoice AND NOT is_bad AND approval_date::date<=today AND retention_balance>.005)
 SELECT jsonb_build_object('records',CASE WHEN p_mode='summary' THEN '[]'::jsonb ELSE coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY open_balance DESC,k,id NULLS LAST) FROM(SELECT * FROM page ORDER BY open_balance DESC,k,id NULLS LAST LIMIT p_limit)p),'[]'::jsonb) END,
 'count',CASE WHEN p_mode<>'summary' THEN(SELECT count(*) FROM totals) END,'registered',CASE WHEN p_mode<>'summary' THEN(SELECT count(*) FROM totals WHERE NOT financial_only) END,'next',CASE WHEN p_mode<>'summary' AND(SELECT count(*) FROM page)>p_limit THEN p_offset+p_limit END,
 'summary',CASE WHEN p_mode<>'page' THEN jsonb_build_object('billed',(SELECT jsonb_build_array(coalesce(sum(billing_total),0),count(*),coalesce(sum(billing_net),0),coalesce(sum(billing_vat),0)) FROM billed),
 'collections',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(DISTINCT invoice_id)) FROM receipts),
 'advances',(SELECT jsonb_build_array(coalesce(sum(amount),0),count(*),(SELECT count(*) FROM adv_scope WHERE payment_date IS NULL)) FROM advances),
 'collectible',(SELECT jsonb_build_array(coalesce(sum(balance),0),count(*) FILTER(WHERE balance>.005)) FROM collectible),
 'pending',(SELECT jsonb_build_array(coalesce(sum(invoice_total),0),count(*)) FROM annual WHERE workflow='waiting'),
 'retention',(SELECT jsonb_build_array(coalesce(sum(retention_balance),0),count(*),coalesce(sum(retention_balance) FILTER(WHERE held_due<today),0),count(*) FILTER(WHERE held_due IS NULL)) FROM held),
 'draft',(SELECT jsonb_build_array(coalesce(sum(invoice_total) FILTER(WHERE start_date::date<=today),0),count(*) FILTER(WHERE start_date::date<=today),count(*) FILTER(WHERE start_date IS NULL)) FROM annual WHERE workflow='draft')) END,'today',today,
 'totals',CASE WHEN p_mode='both' THEN(SELECT jsonb_build_object('po',coalesce(sum(po),0),'po_balance',coalesce(sum(po_balance),0),'billed',coalesce(sum(billed),0),'collected',coalesce(sum(collected),0),'pending',coalesce(sum(pending),0),'overdue',coalesce(sum(overdue),0),'not_due',coalesce(sum(not_due),0),'retention',coalesce(sum(retention),0)) FROM totals) END) INTO res;
 RETURN res;
END $$;
REVOKE ALL ON FUNCTION public.customer_register_page_v1(jsonb,integer,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_register_page_v1(jsonb,integer,integer,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.customer_register_lookup_v1(p_field text,p_search text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,''))); out jsonb;
BEGIN
 IF p_field IS NULL OR p_field NOT IN('company','department','project','status') OR length(q)>200 THEN RAISE invalid_parameter_value; END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('customers','view'),false) THEN RAISE insufficient_privilege;END IF;
 SELECT coalesce(jsonb_agg(n ORDER BY lower(n),n),'[]'::jsonb) INTO out FROM(
 SELECT n FROM(
 SELECT name n FROM public.customer_companies WHERE p_field='company'
 UNION ALL SELECT company FROM public.pos WHERE p_field='company'
 UNION ALL SELECT CASE p_field WHEN 'company' THEN company WHEN 'department' THEN department WHEN 'project' THEN project_name ELSE status END FROM public.projects
 UNION ALL SELECT name FROM public.departments WHERE p_field='department')s WHERE nullif(btrim(n),'') IS NOT NULL AND(q='' OR strpos(lower(n),q)>0) GROUP BY n ORDER BY lower(n),n LIMIT 50)s;
 RETURN out;
END $$;
REVOKE ALL ON FUNCTION public.customer_register_lookup_v1(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_register_lookup_v1(text,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.customer_register_drill_v1(p_company text,p_project bigint DEFAULT NULL,p_order bigint DEFAULT NULL,p_closed boolean DEFAULT false,p_after bigint DEFAULT NULL,p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE co text:=lower(btrim(coalesce(p_company,'')));today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date; result jsonb;
BEGIN
 IF co='' OR length(co)>300 OR p_closed IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR(p_order IS NOT NULL AND p_project IS NULL) THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('customers','view'),false) THEN RAISE insufficient_privilege;END IF;
 IF p_project IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.projects p WHERE id=p_project AND(lower(btrim(p.company))=co OR EXISTS(SELECT 1 FROM public.pos o WHERE o.project_id=p.id AND lower(btrim(o.company))=co))) THEN RAISE insufficient_privilege;END IF;
 IF p_order IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.pos p WHERE id=p_order AND project_id=p_project AND lower(btrim(p.company))=co) THEN RAISE insufficient_privilege;END IF;
 WITH orders AS MATERIALIZED(SELECT id,project_id,po_no,status,archive,po_value_ex_vat,vat,round(coalesce(po_value_ex_vat,0)*CASE WHEN vat THEN 1.15 ELSE 1 END,2) gross FROM public.pos WHERE lower(btrim(company))=co AND(p_project IS NULL OR project_id=p_project) AND(p_order IS NULL OR id=p_order)),
 inv AS MATERIALIZED(SELECT i.id,i.invoice_no,i.status,i.order_id,i.order_project_id,i.workflow,i.is_bad,i.is_closed,i.approval_date,i.net,i.invoice_total,i.collected,i.balance,i.retention_balance,CASE WHEN i.payment_terms IS NOT NULL THEN i.due_date END due_date,i.held_due FROM public.financial_report_invoice_source_v1 i JOIN orders o ON o.id=i.order_id WHERE lower(btrim(i.company))=co),
 order_billed AS MATERIALIZED(SELECT order_id,coalesce(sum(net) FILTER(WHERE workflow='issued'),0) billed,bool_or(is_closed) any_closed FROM inv WHERE workflow='issued' OR is_closed GROUP BY order_id),
 projects AS MATERIALIZED(SELECT p.id,p.project_name,p.department,p.status,(p.archive IS TRUE OR lower(btrim(coalesce(p.status,''))) IN('closed','completed','cancelled','canceled','void')) closed FROM public.projects p WHERE(p_project IS NULL OR p.id=p_project) AND(lower(btrim(p.company))=co OR p.id IN(SELECT project_id FROM orders))),
 records AS MATERIALIZED(
 SELECT p.id,to_jsonb(p) data FROM projects p WHERE p_project IS NULL AND ((p.closed=p_closed) OR(p_closed AND p.id IN(SELECT order_project_id FROM inv WHERE is_closed)))
 UNION ALL SELECT o.id,to_jsonb(o) FROM orders o LEFT JOIN order_billed b ON b.order_id=o.id WHERE p_project IS NOT NULL AND p_order IS NULL AND (((o.archive IS TRUE OR lower(btrim(coalesce(o.status,''))) IN('closed','completed','cancelled','canceled','void') OR(coalesce(o.po_value_ex_vat,0)>0 AND coalesce(b.billed,0)>=o.po_value_ex_vat-.005))=p_closed) OR(p_closed AND b.any_closed))
 UNION ALL SELECT i.id,to_jsonb(i) FROM inv i WHERE p_order IS NOT NULL AND i.is_closed=p_closed),
 page AS MATERIALIZED(SELECT * FROM records WHERE(p_after IS NULL OR id>p_after) ORDER BY id LIMIT p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(data ORDER BY id) FROM(SELECT * FROM page ORDER BY id LIMIT p_limit)x),'[]'::jsonb),
 'next',CASE WHEN(SELECT count(*) FROM page)>p_limit THEN(SELECT max(id) FROM(SELECT id FROM page ORDER BY id LIMIT p_limit)x) END,
 'project',(SELECT to_jsonb(p) FROM projects p WHERE p.id=p_project),'order',(SELECT to_jsonb(o) FROM orders o WHERE o.id=p_order),
 'customer',(SELECT jsonb_build_object('id',c.id,'name',c.name) FROM public.customer_companies c WHERE lower(btrim(c.name))=co LIMIT 1),
 'summary',(SELECT jsonb_build_object('balance',coalesce(sum(balance),0),'overdue',coalesce(sum(balance) FILTER(WHERE due_date<today),0),'retention',coalesce(sum(retention_balance),0),'retentionOverdue',coalesce(sum(retention_balance) FILTER(WHERE held_due<today),0)) FROM inv WHERE workflow='issued' AND NOT is_bad AND approval_date::date<=today)) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.customer_register_drill_v1(text,bigint,bigint,boolean,bigint,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_register_drill_v1(text,bigint,bigint,boolean,bigint,integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.customer_register_advance_page_v1(p_filters jsonb DEFAULT '{}'::jsonb,p_before bigint DEFAULT NULL,p_po bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_period boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_filters->>'search','')));co text:=lower(btrim(coalesce(p_filters->>'company','')));dept text:=lower(btrim(coalesce(p_filters->>'department','')));pr text:=lower(btrim(coalesce(p_filters->>'project','')));st text:=lower(btrim(coalesce(p_filters->>'status',''))); today date:=(CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Riyadh')::date; out jsonb;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_period IS NULL OR length(q)>200 THEN RAISE invalid_parameter_value;END IF;
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege;END IF;
 WITH names AS MATERIALIZED(SELECT lower(btrim(name)) k FROM public.customer_companies UNION SELECT lower(btrim(company)) FROM public.projects UNION SELECT lower(btrim(company)) FROM public.pos),
 wanted AS MATERIALIZED(SELECT n.k FROM names n WHERE(co='' OR n.k=co)
 AND (dept='' OR EXISTS(SELECT 1 FROM public.projects p WHERE lower(btrim(p.company))=n.k AND lower(p.department)=dept) OR EXISTS(SELECT 1 FROM public.customer_companies c JOIN public.department_customer_companies l ON l.customer_company_id=c.id JOIN public.departments d ON d.id=l.department_id WHERE lower(btrim(c.name))=n.k AND lower(d.name)=dept))
 AND ((pr='' AND st='') OR EXISTS(SELECT 1 FROM public.projects p WHERE lower(btrim(p.company))=n.k AND(pr='' OR lower(p.project_name)=pr) AND(st='' OR lower(p.status)=st)))
 AND(q='' OR strpos(n.k,q)>0 OR EXISTS(SELECT 1 FROM public.projects p WHERE lower(btrim(p.company))=n.k AND(strpos(lower(p.department),q)>0 OR strpos(lower(p.project_name),q)>0 OR strpos(lower(p.status),q)>0)) OR EXISTS(SELECT 1 FROM public.customer_companies c JOIN public.department_customer_companies l ON l.customer_company_id=c.id JOIN public.departments d ON d.id=l.department_id WHERE lower(btrim(c.name))=n.k AND strpos(lower(d.name),q)>0))),
 page AS MATERIALIZED(SELECT a.*,jsonb_build_object('id',o.id,'po_no',o.po_no,'company',o.company,'department',o.department,'project_name',o.project_name) order_info FROM public.po_advance_payments a JOIN public.pos o ON o.id=a.po_id LEFT JOIN public.projects p ON p.id=o.project_id
 WHERE(p_before IS NULL OR a.id<p_before) AND(p_po IS NULL OR o.id=p_po)
 AND(NOT p_period OR(lower(btrim(coalesce(nullif(o.company,''),p.company))) IN(SELECT k FROM wanted) AND(dept='' OR lower(o.department)=dept) AND((pr='' AND st='') OR(p.id IS NOT NULL AND(dept='' OR lower(p.department)=dept) AND(pr='' OR lower(p.project_name)=pr) AND(st='' OR lower(p.status)=st))) AND a.payment_date>=date_trunc('year',today)::date AND a.payment_date<(date_trunc('year',today)+interval '1 year')::date)) ORDER BY a.id DESC LIMIT p_limit+1)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY id DESC) FROM(SELECT * FROM page ORDER BY id DESC LIMIT p_limit)p),'[]'::jsonb),'next',CASE WHEN(SELECT count(*) FROM page)>p_limit THEN(SELECT min(id) FROM(SELECT id FROM page ORDER BY id DESC LIMIT p_limit)p)END) INTO out;
 RETURN out;
END $$;
REVOKE ALL ON FUNCTION public.customer_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_register_advance_page_v1(jsonb,bigint,bigint,integer,boolean) TO authenticated;
CREATE INDEX IF NOT EXISTS customer_register_projects_name_idx ON public.projects(lower(btrim(company)),id);
CREATE INDEX IF NOT EXISTS customer_register_orders_name_idx ON public.pos(lower(btrim(company)),id);
CREATE INDEX IF NOT EXISTS customer_register_master_name_idx ON public.customer_companies(lower(btrim(name)),id);
COMMIT;
