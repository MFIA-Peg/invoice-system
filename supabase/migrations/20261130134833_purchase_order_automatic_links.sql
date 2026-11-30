ALTER TABLE public.pos ADD COLUMN additional_department_ids bigint[] NOT NULL DEFAULT '{}';

CREATE FUNCTION public.validate_po_department_links() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $$
DECLARE department_name text; operation text; department_key bigint;
BEGIN
 operation := CASE WHEN TG_OP='INSERT' THEN 'add' ELSE 'edit' END;
 IF cardinality(NEW.additional_department_ids)=0 THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' AND NEW.additional_department_ids IS NOT DISTINCT FROM OLD.additional_department_ids
    AND NEW.customer_company_id IS NOT DISTINCT FROM OLD.customer_company_id
    AND NEW.department_id IS NOT DISTINCT FROM OLD.department_id
    AND NEW.project_id IS NOT DISTINCT FROM OLD.project_id THEN
  RETURN NEW;
 END IF;
 IF NEW.project_id IS NULL OR NOT public.project_scope(NEW.project_id)
    OR NOT public.department_operation(NEW.department,operation)
    OR NOT public.customer_department_scope(NEW.company,NEW.department) THEN
  RAISE EXCEPTION 'The customer, department or project is outside your purchase order scope';
 END IF;
 IF array_ndims(NEW.additional_department_ids)>1 OR array_position(NEW.additional_department_ids,NULL) IS NOT NULL THEN
  RAISE EXCEPTION 'Invalid additional departments';
 END IF;
 SELECT coalesce(array_agg(DISTINCT id ORDER BY id),'{}'::bigint[]) INTO NEW.additional_department_ids
 FROM unnest(NEW.additional_department_ids) AS ids(id) WHERE id<>NEW.department_id;
 FOREACH department_key IN ARRAY NEW.additional_department_ids LOOP
  SELECT d.name INTO department_name FROM public.departments d JOIN public.department_customer_companies l ON l.department_id=d.id
   WHERE d.id=department_key AND l.customer_company_id=NEW.customer_company_id;
  IF NOT FOUND OR NOT public.department_operation(department_name,operation)
    OR NOT public.customer_department_scope(NEW.company,department_name) THEN
   RAISE EXCEPTION 'An additional department is outside your scope or is not linked to this customer';
  END IF;
 END LOOP;
 RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.validate_po_department_links() FROM PUBLIC,anon,authenticated;

CREATE TRIGGER trg_01_validate_po_department_links
 BEFORE INSERT OR UPDATE OF additional_department_ids,company,department,customer_company_id,department_id,project_id
 ON public.pos FOR EACH ROW EXECUTE FUNCTION public.validate_po_department_links();

CREATE VIEW public.purchase_order_project_links WITH (security_invoker=true) AS
 SELECT DISTINCT p.project_id,p.company,d.name AS department
 FROM public.pos p
 CROSS JOIN LATERAL unnest(array_prepend(p.department_id,p.additional_department_ids)) AS ids(id)
 JOIN public.departments d ON d.id=ids.id
 WHERE p.project_id IS NOT NULL;
REVOKE ALL ON public.purchase_order_project_links FROM PUBLIC,anon;
GRANT SELECT ON public.purchase_order_project_links TO authenticated;

CREATE OR REPLACE FUNCTION public.create_purchase_order_with_invoice_drafts(p_order jsonb, p_drafts jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  purchase_order public.pos%ROWTYPE;
  project public.projects%ROWTYPE;
  draft_count integer;
BEGIN
  IF auth.uid() IS NULL OR coalesce(public.current_user_must_change_password(), true) THEN
    RAISE EXCEPTION 'Sign in before creating a purchase order';
  END IF;
  IF jsonb_typeof(p_order) IS DISTINCT FROM 'object'
     OR jsonb_typeof(p_drafts) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Invalid purchase order or draft data';
  END IF;


  purchase_order := jsonb_populate_record(NULL::public.pos, p_order);
  purchase_order.po_no := nullif(btrim(purchase_order.po_no), '');
  IF purchase_order.po_no IS NULL OR coalesce(purchase_order.po_value_ex_vat, 0) <= 0 THEN
    RAISE EXCEPTION 'Enter a purchase order number and a positive value';
  END IF;
  IF jsonb_array_length(p_drafts)>0 AND (purchase_order.status IS DISTINCT FROM 'Open' OR coalesce(purchase_order.archive, false)) THEN
    RAISE EXCEPTION 'Create drafts only for an open purchase order';
  END IF;
  SELECT * INTO project FROM public.projects WHERE id = purchase_order.project_id;
  IF NOT FOUND OR lower(btrim(coalesce(project.status,''))) NOT IN ('active','open','pending') THEN
    RAISE EXCEPTION 'Select an active project for the chosen customer and department';
  END IF;

  -- These inserts use the caller's existing order and invoice RLS policies.
  INSERT INTO public.pos (
    po_no, erp_code, company, department, project_id, project_name, po_value_ex_vat,
    vat, po_date, expiry_date, retention_basis, retention_applicable,
    retention_percentage, retention_period_days, advance_payment_percentage,
    status, archive, notes, additional_department_ids
  ) VALUES (
    purchase_order.po_no, purchase_order.erp_code, purchase_order.company, purchase_order.department,
    project.id, project.project_name, purchase_order.po_value_ex_vat, purchase_order.vat,
    purchase_order.po_date, purchase_order.expiry_date, purchase_order.retention_basis,
    purchase_order.retention_applicable, purchase_order.retention_percentage,
    purchase_order.retention_period_days, purchase_order.advance_payment_percentage,
    purchase_order.status, coalesce(purchase_order.archive,false), purchase_order.notes, coalesce(purchase_order.additional_department_ids,'{}'::bigint[])
  ) RETURNING * INTO purchase_order;

  draft_count:=CASE WHEN jsonb_array_length(p_drafts)>0 THEN public.append_purchase_order_invoice_drafts(purchase_order.id,p_drafts) ELSE 0 END;

  RETURN jsonb_build_object('id', purchase_order.id, 'draft_count', draft_count);
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_purchase_order(p_po_id bigint, p_patch jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE old_po public.pos%ROWTYPE; new_po public.pos%ROWTYPE; pr public.projects%ROWTYPE;
 links_changed boolean; parking_id bigint; parking_no text; invoice_ids bigint[]; before_invoices jsonb; before_collections jsonb; n integer;
BEGIN
 IF auth.uid() IS NULL OR public.access_actor_id() IS NULL OR NOT public.can_module('orders','edit') THEN RAISE EXCEPTION 'Purchase order Edit permission is required';END IF;
 IF p_patch IS NULL OR jsonb_typeof(p_patch)<>'object' OR EXISTS(SELECT 1 FROM jsonb_object_keys(p_patch) k WHERE k NOT IN('company','department','project_id','project_name','po_no','vat','po_value_ex_vat','po_date','expiry_date','notes','archive','retention_applicable','retention_percentage','retention_period_days','status','advance_payment_percentage','advance_received_amount','retention_basis','erp_code','additional_department_ids')) THEN RAISE EXCEPTION 'Invalid purchase order fields';END IF;
 PERFORM set_config('lock_timeout','3s',true);
 PERFORM pg_advisory_xact_lock(hashtextextended('system_admin_scope_changes',0));
 -- Serialize link reassignment with invoice/collection writes and the merge service.
 LOCK TABLE public.invoice_collections,public.invoices,public.pos IN SHARE ROW EXCLUSIVE MODE;
 SELECT * INTO old_po FROM public.pos WHERE id=p_po_id FOR UPDATE;
 IF old_po.id IS NULL OR NOT public.po_scope(old_po.id) OR NOT public.department_operation(old_po.department,'edit') THEN RAISE EXCEPTION 'Purchase order is outside your editable scope';END IF;
 new_po:=jsonb_populate_record(old_po,p_patch);
 new_po.po_no:=btrim(new_po.po_no);
 new_po.erp_code:=nullif(btrim(new_po.erp_code),'');
 IF nullif(new_po.po_no,'') IS NULL OR nullif(new_po.company,'') IS NULL OR nullif(new_po.department,'') IS NULL OR new_po.project_id IS NULL THEN RAISE EXCEPTION 'Select a registered customer, department and project, and enter the PO number';END IF;
 SELECT * INTO pr FROM public.projects WHERE id=new_po.project_id;
 IF pr.id IS NULL OR NOT public.project_scope(pr.id) OR NOT public.customer_department_scope(new_po.company,new_po.department) OR NOT public.department_operation(new_po.department,'edit') THEN RAISE EXCEPTION 'Destination customer, department or project is outside your editable scope';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.department_customer_companies dc JOIN public.customer_companies c ON c.id=dc.customer_company_id JOIN public.departments d ON d.id=dc.department_id WHERE c.name=new_po.company AND d.name=new_po.department) THEN RAISE EXCEPTION 'Customer must be linked to the selected department';END IF;
 links_changed:=old_po.po_no IS DISTINCT FROM new_po.po_no OR old_po.project_id IS DISTINCT FROM new_po.project_id OR old_po.company IS DISTINCT FROM new_po.company OR old_po.department IS DISTINCT FROM new_po.department;
 IF old_po.project_id IS DISTINCT FROM new_po.project_id AND lower(btrim(coalesce(pr.status,''))) NOT IN ('active','open','pending') THEN RAISE EXCEPTION 'Select an open project';END IF;
 new_po.project_name:=pr.project_name;
 IF coalesce(new_po.po_value_ex_vat,0)<0 OR coalesce(new_po.advance_received_amount,0)<0 OR coalesce(new_po.retention_percentage,0) NOT BETWEEN 0 AND 100 OR coalesce(new_po.advance_payment_percentage,0) NOT BETWEEN 0 AND 100 OR coalesce(new_po.retention_period_days,0)<0 OR new_po.retention_basis NOT IN('before_vat','after_vat') THEN RAISE EXCEPTION 'Invalid financial values or retention settings';END IF;
 IF EXISTS(SELECT 1 FROM public.pos WHERE po_no=new_po.po_no AND id<>p_po_id) THEN RAISE EXCEPTION 'This purchase order number already exists';END IF;
 SELECT coalesce(array_agg(id ORDER BY id),ARRAY[]::bigint[]) INTO invoice_ids FROM public.invoices WHERE pos_id=p_po_id OR (po_no=old_po.po_no AND project_id=old_po.project_id);
 n:=cardinality(invoice_ids);
 IF links_changed AND n>0 THEN
  IF NOT public.can_module('invoices','edit') THEN RAISE EXCEPTION 'Invoice Edit permission is required to move linked invoices';END IF;
  IF EXISTS(SELECT 1 FROM public.invoices i WHERE id=ANY(invoice_ids) AND (NOT public.invoice_scope(i.id) OR i.project_id IS DISTINCT FROM old_po.project_id OR i.po_no IS DISTINCT FROM old_po.po_no OR i.pos_id IS DISTINCT FROM p_po_id)) THEN RAISE EXCEPTION 'Linked invoices require review before reassignment';END IF;
  SELECT jsonb_agg(to_jsonb(i) ORDER BY id) INTO before_invoices FROM public.invoices i WHERE id=ANY(invoice_ids);
  SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY id),'[]') INTO before_collections FROM public.invoice_collections c WHERE invoice_id=ANY(invoice_ids);
  parking_no:='__PO_EDIT_'||gen_random_uuid();
  INSERT INTO public.pos(company,project_name,po_no,vat,po_value_ex_vat,po_date,expiry_date,notes,archive,department,project_id,retention_applicable,retention_percentage,retention_period_days,status,advance_payment_percentage,advance_received_amount,retention_basis)
  VALUES(old_po.company,old_po.project_name,parking_no,old_po.vat,old_po.po_value_ex_vat,old_po.po_date,old_po.expiry_date,old_po.notes,old_po.archive,old_po.department,old_po.project_id,old_po.retention_applicable,old_po.retention_percentage,old_po.retention_period_days,old_po.status,old_po.advance_payment_percentage,0,old_po.retention_basis) RETURNING id INTO parking_id;
  UPDATE public.invoices SET po_no=parking_no,pos_id=parking_id WHERE id=ANY(invoice_ids);
 END IF;
 UPDATE public.pos SET erp_code=new_po.erp_code,company=new_po.company,department=new_po.department,project_id=new_po.project_id,project_name=new_po.project_name,po_no=new_po.po_no,vat=new_po.vat,po_value_ex_vat=new_po.po_value_ex_vat,po_date=new_po.po_date,expiry_date=new_po.expiry_date,notes=new_po.notes,archive=new_po.archive,retention_applicable=new_po.retention_applicable,retention_percentage=new_po.retention_percentage,retention_period_days=new_po.retention_period_days,status=new_po.status,advance_payment_percentage=new_po.advance_payment_percentage,advance_received_amount=new_po.advance_received_amount,retention_basis=new_po.retention_basis,additional_department_ids=new_po.additional_department_ids WHERE id=p_po_id;
 IF parking_id IS NOT NULL THEN
  UPDATE public.invoices SET po_no=new_po.po_no,pos_id=p_po_id,project_id=new_po.project_id,project_name=new_po.project_name WHERE id=ANY(invoice_ids);
  DELETE FROM public.pos WHERE id=parking_id;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(before_invoices) b JOIN public.invoices i ON i.id=(b->>'id')::bigint WHERE (to_jsonb(i)-ARRAY['po_no','pos_id','project_id','project_name']) IS DISTINCT FROM (b-ARRAY['po_no','pos_id','project_id','project_name'])) THEN RAISE EXCEPTION 'Invoice values changed unexpectedly; update cancelled';END IF;
  IF (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY id),'[]') FROM public.invoice_collections c WHERE invoice_id=ANY(invoice_ids)) IS DISTINCT FROM before_collections THEN RAISE EXCEPTION 'Collection records changed unexpectedly; update cancelled';END IF;
 END IF;
 IF links_changed THEN INSERT INTO public.po_link_change_audit(actor_id,po_id,before_record,after_record,invoice_count) SELECT auth.uid(),p_po_id,to_jsonb(old_po),to_jsonb(p),n FROM public.pos p WHERE id=p_po_id;END IF;
 RETURN jsonb_build_object('id',p_po_id,'updated',true,'linked_invoices',n);
END $function$;

NOTIFY pgrst,'reload schema';