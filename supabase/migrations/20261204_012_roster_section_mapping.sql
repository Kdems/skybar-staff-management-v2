-- Skybar V2 — 012 shared persistent roster section mapping.
-- Manual SQL Editor patch. No changes to existing job titles, roles, PH/AL or leave.
BEGIN;
ALTER TABLE public.staff ADD COLUMN IF NOT EXISTS roster_section text;
DO $constraint$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_constraint
   WHERE conrelid='public.staff'::regclass AND conname='staff_roster_section_check') THEN
   ALTER TABLE public.staff ADD CONSTRAINT staff_roster_section_check
     CHECK (roster_section IN ('MANAGEMENT','BARTENDER','HOSTESS','CASHIER / FLOOR SERVICE','UNASSIGNED'));
 END IF;
END;
$constraint$;

-- Only the authenticated Edge service may invoke this function. UUID-based
-- mapping survives employee ID, name and job-title edits.
CREATE OR REPLACE FUNCTION public.admin_save_roster_sections_v2(p_actor uuid,p_changes jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE
 v_item jsonb; v_id uuid; v_section text; v_expected text; v_old text;
 v_seen uuid[]:=ARRAY[]::uuid[]; v_count integer:=0;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.staff WHERE id=p_actor AND active AND role='ADMIN')
   THEN RAISE EXCEPTION 'Admin access required'; END IF;
 IF jsonb_typeof(p_changes) IS DISTINCT FROM 'array' THEN
   RAISE EXCEPTION 'Invalid roster mapping';
 END IF;
 IF jsonb_array_length(p_changes)>100 THEN RAISE EXCEPTION 'Maximum 100 mapping changes'; END IF;
 -- Consistent UUID order avoids concurrent batches taking locks in opposite order.
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_changes) ORDER BY value->>'staffId' LOOP
   IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR NOT(v_item ? 'expected')
     THEN RAISE EXCEPTION 'Invalid mapping entry'; END IF;
   v_id:=(v_item->>'staffId')::uuid;
   v_section:=v_item->>'section'; v_expected:=v_item->>'expected';
   IF v_id IS NULL OR v_id=ANY(v_seen) OR v_section IS NULL OR
      v_section NOT IN ('MANAGEMENT','BARTENDER','HOSTESS','CASHIER / FLOOR SERVICE','UNASSIGNED')
     THEN RAISE EXCEPTION 'Invalid or duplicate roster section'; END IF;
   v_seen:=array_append(v_seen,v_id);
   SELECT roster_section INTO v_old FROM public.staff
     WHERE id=v_id AND active AND employee_id<>'ADMIN001' FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION 'Staff account changed; reopen roster mapping'; END IF;
   IF v_old IS DISTINCT FROM v_expected THEN
     RAISE EXCEPTION 'Another admin changed roster mapping. Reopen mapping and review.';
   END IF;
   IF v_old IS DISTINCT FROM v_section THEN
     UPDATE public.staff SET roster_section=v_section WHERE id=v_id;
     INSERT INTO public.audit_log(actor_staff_id,action,record_id,metadata)
       VALUES(p_actor,'SAVE_ROSTER_SECTION',v_id::text,jsonb_build_object('from',v_old,'to',v_section));
     v_count:=v_count+1;
   END IF;
 END LOOP;
 RETURN jsonb_build_object('ok',true,'updated',v_count);
END $$;
REVOKE EXECUTE ON FUNCTION public.admin_save_roster_sections_v2(uuid,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.admin_save_roster_sections_v2(uuid,jsonb) TO service_role;
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.staff'::regclass AND attname='roster_section' AND NOT attisdropped)
   OR has_function_privilege('anon','public.admin_save_roster_sections_v2(uuid,jsonb)','EXECUTE')
   OR has_function_privilege('authenticated','public.admin_save_roster_sections_v2(uuid,jsonb)','EXECUTE')
   OR NOT has_function_privilege('service_role','public.admin_save_roster_sections_v2(uuid,jsonb)','EXECUTE') THEN
   RAISE EXCEPTION 'Roster mapping installation validation failed';
 END IF;
END;
$verify$;
COMMIT;
NOTIFY pgrst, 'reload schema';
SELECT 'ROSTER MAPPING — SQL PASS' AS result,
 count(*) FILTER(WHERE active AND employee_id<>'ADMIN001') AS operational_staff,
 count(*) FILTER(WHERE active AND employee_id<>'ADMIN001' AND roster_section IS NOT NULL) AS mapped_staff
FROM public.staff;
