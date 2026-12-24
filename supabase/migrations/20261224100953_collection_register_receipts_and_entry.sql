BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('system_admin_scope_changes',0));
ALTER TABLE public.invoice_collections ALTER COLUMN collection_date DROP NOT NULL;
ALTER TABLE public.invoice_collections ADD COLUMN legacy_undated_entry boolean NOT NULL DEFAULT false;
ALTER TABLE public.invoice_collections DROP CONSTRAINT invoice_collections_payment_method_check;
ALTER TABLE public.invoice_collections ADD CONSTRAINT invoice_collections_payment_method_check CHECK (payment_method IN ('Bank Transfer','Cheque','Cash','Other') OR (legacy_undated_entry AND payment_method='Unspecified'));
ALTER TABLE public.invoice_collections ADD CONSTRAINT collection_date_required_except_legacy CHECK (collection_date IS NOT NULL OR legacy_undated_entry);
CREATE FUNCTION public.guard_legacy_collection_entry() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF TG_OP='INSERT' THEN
  IF NEW.legacy_undated_entry THEN
   IF current_user <> 'postgres' OR auth.uid() IS NOT NULL OR NEW.collection_date IS NOT NULL OR NEW.collection_kind<>'invoice' THEN RAISE insufficient_privilege; END IF;
  ELSIF NEW.collection_date IS NULL THEN RAISE EXCEPTION 'Collection date is required'; END IF;
 ELSE
  IF NEW.legacy_undated_entry IS DISTINCT FROM OLD.legacy_undated_entry OR (OLD.legacy_undated_entry AND NEW.invoice_id IS DISTINCT FROM OLD.invoice_id) THEN RAISE EXCEPTION 'Legacy origin cannot be changed'; END IF;
  IF OLD.legacy_undated_entry AND OLD.collection_date IS NULL THEN
   IF NEW.collection_date IS NULL OR NEW.collection_date>(current_timestamp at time zone 'Asia/Riyadh')::date OR NEW.amount IS DISTINCT FROM OLD.amount OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id OR NEW.collection_kind IS DISTINCT FROM OLD.collection_kind THEN RAISE EXCEPTION 'Enter the actual receipt date without changing the existing paid amount or invoice'; END IF;
  ELSIF NEW.collection_date IS NULL THEN RAISE EXCEPTION 'Collection date is required'; END IF;
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_legacy_collection_entry() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_legacy_collection_entry BEFORE INSERT OR UPDATE ON public.invoice_collections FOR EACH ROW EXECUTE FUNCTION public.guard_legacy_collection_entry();

CREATE OR REPLACE FUNCTION public.sync_invoice_paid_amount_from_collection() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE payment_kind text; invoice_key bigint; delta numeric;
BEGIN
 IF TG_OP='INSERT' AND NEW.legacy_undated_entry THEN RETURN NULL; END IF;
 IF TG_OP='UPDATE' AND OLD.invoice_id IS DISTINCT FROM NEW.invoice_id THEN
   UPDATE public.invoices SET paid_amount=greatest(0,coalesce(paid_amount,0)-OLD.amount) WHERE id=OLD.invoice_id;
   UPDATE public.invoices SET paid_amount=coalesce(paid_amount,0)+NEW.amount WHERE id=NEW.invoice_id;
   RETURN NEW;
 END IF;
 IF TG_OP='DELETE' THEN
   payment_kind:=OLD.collection_kind;invoice_key:=OLD.invoice_id;delta:=-OLD.amount;
 ELSE
   payment_kind:=NEW.collection_kind;invoice_key:=NEW.invoice_id;
   delta:=CASE WHEN TG_OP='UPDATE' THEN NEW.amount-OLD.amount ELSE NEW.amount END;
 END IF;
 IF delta=0 THEN RETURN NULL; END IF;
 IF payment_kind='retention' THEN
   UPDATE public.invoices SET retention_released_amount=greatest(0,coalesce(retention_released_amount,0)+delta) WHERE id=invoice_key;
 ELSE
   UPDATE public.invoices SET paid_amount=greatest(0,coalesce(paid_amount,0)+delta) WHERE id=invoice_key;
 END IF;
 RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.sync_invoice_paid_amount_from_collection() FROM PUBLIC,anon,authenticated;

-- Prevent destroying an undated legacy balance accidentally. Date it before any subsequent reversal.
CREATE FUNCTION public.guard_legacy_collection_delete() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF OLD.legacy_undated_entry AND OLD.collection_date IS NULL THEN RAISE EXCEPTION 'Date the legacy receipt before reversing it'; END IF;
 RETURN OLD;
END $$;
REVOKE ALL ON FUNCTION public.guard_legacy_collection_delete() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER guard_legacy_collection_delete BEFORE DELETE ON public.invoice_collections FOR EACH ROW EXECUTE FUNCTION public.guard_legacy_collection_delete();

-- Snapshot and reconcile positive differences only. Existing invoice data must remain byte-for-byte unchanged.
LOCK TABLE public.invoice_collections,public.invoices IN SHARE ROW EXCLUSIVE MODE;
CREATE TEMP TABLE legacy_invoice_snapshot ON COMMIT DROP AS SELECT id,to_jsonb(i) snapshot FROM public.invoices i;
CREATE TEMP TABLE legacy_receipt_candidates ON COMMIT DROP AS
 SELECT i.id invoice_id,round(i.paid_amount-coalesce(sum(c.amount) FILTER(WHERE c.collection_kind<>'retention'),0),2) amount
 FROM public.invoices i LEFT JOIN public.invoice_collections c ON c.invoice_id=i.id
 GROUP BY i.id,i.paid_amount HAVING i.paid_amount-coalesce(sum(c.amount) FILTER(WHERE c.collection_kind<>'retention'),0)>.005;
INSERT INTO public.invoice_collections(invoice_id,collection_date,amount,payment_method,reference_no,notes,collection_kind,legacy_undated_entry)
 SELECT invoice_id,NULL,amount,'Unspecified',NULL,'Migrated existing paid balance; verify receipt date and method','invoice',true FROM legacy_receipt_candidates;
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM legacy_invoice_snapshot s FULL JOIN public.invoices i ON i.id=s.id WHERE s.snapshot IS DISTINCT FROM to_jsonb(i)) THEN RAISE EXCEPTION 'Invoice changed during conversion; rolled back'; END IF;
 IF EXISTS(SELECT 1 FROM legacy_receipt_candidates d JOIN public.invoices i ON i.id=d.invoice_id WHERE abs(i.paid_amount-coalesce((SELECT sum(c.amount) FROM public.invoice_collections c WHERE c.invoice_id=i.id AND c.collection_kind<>'retention'),0))>.005) THEN RAISE EXCEPTION 'Legacy reconciliation failed; rolled back';END IF;
END $$;
CREATE FUNCTION public.collection_cash_register_v2(p_filters jsonb DEFAULT '{}'::jsonb,p_before_date date DEFAULT NULL,p_before_id bigint DEFAULT NULL,p_limit integer DEFAULT 50,p_summary boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE
 co text:=lower(btrim(coalesce(p_filters->>'company',''))); dept text:=lower(btrim(coalesce(p_filters->>'department','')));
 pr text:=lower(btrim(coalesce(p_filters->>'project',''))); po text:=lower(btrim(coalesce(p_filters->>'po','')));
 inv text:=lower(btrim(coalesce(p_filters->>'invoice',''))); method text:=lower(btrim(coalesce(p_filters->>'method','')));
 undated_only boolean:=coalesce((p_filters->>'undated')::boolean,false);
 ref text:=lower(btrim(coalesce(p_filters->>'reference',''))); q text:=lower(btrim(coalesce(p_filters->>'search','')));
 f date:=nullif(p_filters->>'from','')::date; t date:=least(coalesce(nullif(p_filters->>'to','')::date,(current_timestamp at time zone 'Asia/Riyadh')::date),(current_timestamp at time zone 'Asia/Riyadh')::date);
 result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) THEN RAISE insufficient_privilege; END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_summary IS NULL OR length(q)>200 OR (p_before_date IS NULL)<>(p_before_id IS NULL) OR (f>t AND nullif(p_filters->>'to','')::date<f) THEN RAISE invalid_parameter_value; END IF;
 WITH mapping AS MATERIALIZED (
 SELECT DISTINCT i.id,i.invoice_no,i.company,i.department,i.display_project,i.po_no,i.invoice_type,i.invoice_total,i.collected,i.balance,i.retention_balance,i.order_id
 FROM public.collection_register_invoice_v1 i
 ), unique_mapping AS MATERIALIZED (
 SELECT m.*,count(*) OVER(PARTITION BY id) mapping_count FROM mapping m
 ), receipts AS MATERIALIZED (
 SELECT c.id,c.id*2 sort_id,c.invoice_id,c.collection_date,coalesce(c.collection_date,date '0001-01-01') sort_date,c.legacy_undated_entry,c.amount,c.payment_method,c.reference_no,c.notes,c.collection_kind,
 'invoice'::text receipt_source,CASE WHEN c.collection_kind='retention' THEN 'Retention payment' WHEN i.invoice_type='advance_payment' THEN 'Advance payment' ELSE 'Invoice payment' END receipt_type,
 to_jsonb(i)-'mapping_count' invoice_info
 FROM public.invoice_collections c JOIN unique_mapping i ON i.id=c.invoice_id AND i.mapping_count=1
 WHERE ((c.collection_date IS NOT NULL AND NOT undated_only AND (f IS NULL OR c.collection_date>=f) AND c.collection_date<=t) OR (c.collection_date IS NULL AND (undated_only OR (f IS NULL AND nullif(p_filters->>'to','') IS NULL))))
 AND (co='' OR lower(i.company)=co) AND (dept='' OR lower(i.department)=dept) AND (pr='' OR lower(i.display_project)=pr) AND (po='' OR lower(i.po_no)=po) AND (inv='' OR lower(i.invoice_no)=inv)
 AND (method='' OR lower(c.payment_method)=method) AND (ref='' OR lower(c.reference_no)=ref)
 AND (q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.display_project,i.company,i.department,c.payment_method,c.reference_no,c.notes,c.collection_date)),q)>0)
 UNION ALL
 SELECT a.id,a.id*2+1,NULL::bigint,a.payment_date,a.payment_date,false,a.amount,NULL::text,a.reference_no,a.notes,'advance','po_advance','PO advance payment',
 jsonb_build_object('id',NULL,'invoice_no',NULL,'company',p.company,'department',p.department,'display_project',p.project_name,'po_no',p.po_no,'order_id',p.id)
 FROM public.po_advance_payments a JOIN public.pos p ON p.id=a.po_id
 WHERE NOT undated_only AND (f IS NULL OR a.payment_date>=f) AND a.payment_date<=t AND inv='' AND method=''
 AND (co='' OR lower(p.company)=co) AND (dept='' OR lower(p.department)=dept) AND (pr='' OR lower(p.project_name)=pr) AND (po='' OR lower(p.po_no)=po) AND (ref='' OR lower(a.reference_no)=ref)
 AND (q='' OR strpos(lower(concat_ws(' ',p.po_no,p.project_name,p.company,p.department,a.reference_no,a.notes,a.payment_date)),q)>0)
 ), page AS MATERIALIZED (
 SELECT * FROM receipts WHERE p_before_id IS NULL OR (sort_date,sort_id)<(p_before_date,p_before_id)
 ORDER BY sort_date DESC,sort_id DESC LIMIT p_limit+1
 ), shown AS MATERIALIZED(SELECT * FROM page ORDER BY sort_date DESC,sort_id DESC LIMIT p_limit)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY sort_date DESC,sort_id DESC) FROM shown s),'[]'::jsonb),
 'next',CASE WHEN (SELECT count(*) FROM page)>p_limit THEN (SELECT jsonb_build_array(sort_date,sort_id) FROM shown ORDER BY sort_date,sort_id LIMIT 1) END,
 'count',CASE WHEN p_summary THEN (SELECT count(*) FROM receipts) END,
 'total',CASE WHEN p_summary THEN (SELECT coalesce(sum(amount) FILTER(WHERE collection_date IS NOT NULL),0) FROM receipts) END,
 'undated_count',CASE WHEN p_summary THEN (SELECT count(*) FILTER(WHERE collection_date IS NULL) FROM receipts) END,
 'undated_total',CASE WHEN p_summary THEN (SELECT coalesce(sum(amount) FILTER(WHERE collection_date IS NULL),0) FROM receipts) END)
 INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.collection_cash_register_v2(jsonb,date,bigint,integer,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.collection_cash_register_v2(jsonb,date,bigint,integer,boolean) TO authenticated;

CREATE FUNCTION public.collection_entry_search_v2(p_search text DEFAULT '',p_legacy boolean DEFAULT false,p_after bigint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path='' AS $$
DECLARE q text:=lower(btrim(coalesce(p_search,'')));result jsonb;
BEGIN
 IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(),true) OR NOT coalesce(public.can_module('collections','view'),false) OR NOT coalesce(public.can_module('collections','add'),false) OR (p_legacy AND NOT coalesce(public.is_finance_manager(),false)) THEN RAISE insufficient_privilege; END IF;
 IF p_legacy IS NULL OR length(q)>200 THEN RAISE invalid_parameter_value; END IF;
 WITH m AS MATERIALIZED(SELECT DISTINCT i.id,i.invoice_no,i.po_no,i.company,i.department,i.display_project,i.invoice_type,i.status,i.invoice_total,i.collected,i.balance,i.retention_balance,i.paid_amount,i.completed_date
 FROM public.collection_register_invoice_v1 i WHERE (p_after IS NULL OR i.id<p_after)
 AND (q='' OR strpos(lower(concat_ws(' ',i.invoice_no,i.po_no,i.display_project,i.company,i.department)),q)>0)),
 u AS MATERIALIZED(SELECT m.*,count(*) over(partition by id) mapping_count FROM m),
 eligible AS MATERIALIZED(SELECT u.*,CASE WHEN p_legacy THEN greatest(coalesce(u.paid_amount,0)-coalesce((SELECT sum(c.amount) FROM public.invoice_collections c WHERE c.invoice_id=u.id AND c.collection_kind<>'retention'),0),0) ELSE 0 END legacy_remaining
 FROM u WHERE mapping_count=1 AND (p_legacy OR u.balance>.005 OR u.retention_balance>.005)
 AND public.collection_operation(u.id,'add')),
 page AS MATERIALIZED(SELECT * FROM eligible WHERE NOT p_legacy OR legacy_remaining>.005 ORDER BY id DESC LIMIT 51),
 shown AS MATERIALIZED(SELECT * FROM page ORDER BY id DESC LIMIT 50)
 SELECT jsonb_build_object('records',coalesce((SELECT jsonb_agg(to_jsonb(s)-'mapping_count' ORDER BY id DESC) FROM shown s),'[]'::jsonb),'next',CASE WHEN (SELECT count(*) FROM page)>50 THEN (SELECT min(id) FROM shown) END) INTO result;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.collection_entry_search_v2(text,boolean,bigint) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.collection_entry_search_v2(text,boolean,bigint) TO authenticated;
COMMIT;
