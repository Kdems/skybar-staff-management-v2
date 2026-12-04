-- Skybar V2 — 013 Admin-managed leave blackout dates.
-- New AL, PH and EL requests (including half days) cannot overlap any active blackout.
-- No automatic cancellation, no default blackout dates, no impact on OT or PH expiry.
CREATE TABLE IF NOT EXISTS public.leave_blackout_dates (
 blackout_date date PRIMARY KEY,
 reason text NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 200),
 active boolean NOT NULL DEFAULT true,
 updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.leave_blackout_dates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.leave_blackout_dates FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.leave_blackout_dates TO service_role;

CREATE OR REPLACE FUNCTION public.assert_leave_not_blackout_v2(p_start date,p_end date)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE v_date date;
BEGIN
 SELECT min(blackout_date) INTO v_date FROM public.leave_blackout_dates
 WHERE active AND blackout_date BETWEEN p_start AND p_end;
 IF v_date IS NOT NULL THEN
   RAISE EXCEPTION 'Leave unavailable: % is a blackout date',v_date;
 END IF;
END $$;
REVOKE EXECUTE ON FUNCTION public.assert_leave_not_blackout_v2(date,date) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.assert_leave_not_blackout_v2(date,date) TO service_role;

CREATE OR REPLACE FUNCTION public.admin_set_blackout_v2(p_actor uuid,p_start date,p_end date,p_reason text,p_active boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE v_today date:=(now() AT TIME ZONE 'Asia/Kuala_Lumpur')::date;
 v_conflict date; v_count integer;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.staff WHERE id=p_actor AND active AND role='ADMIN') THEN
  RAISE EXCEPTION 'Admin access required'; END IF;
 IF p_start IS NULL OR p_end IS NULL OR p_start<v_today OR p_end<p_start
 OR p_end-p_start>365 OR p_active IS NULL THEN RAISE EXCEPTION 'Choose a valid current or future date range (maximum 366 days)'; END IF;
 IF p_active AND (length(trim(coalesce(p_reason,''))) NOT BETWEEN 1 AND 200) THEN
  RAISE EXCEPTION 'Enter an event or reason (1–200 characters)'; END IF;
 PERFORM pg_advisory_xact_lock(20270101);
 IF p_active THEN
  SELECT min(leave_date) INTO v_conflict FROM public.leave_days
  WHERE leave_date BETWEEN p_start AND p_end AND status IN ('PENDING','APPROVED');
  IF v_conflict IS NOT NULL THEN
   RAISE EXCEPTION 'Existing pending or approved leave on %. Resolve it before blocking this range.',v_conflict; END IF;
  INSERT INTO public.leave_blackout_dates(blackout_date,reason,active,updated_at)
   SELECT p_start+n,trim(p_reason),true,now() FROM generate_series(0,p_end-p_start) n
   ON CONFLICT(blackout_date) DO UPDATE SET reason=excluded.reason,active=true,updated_at=now();
 ELSE
  UPDATE public.leave_blackout_dates SET active=false,updated_at=now()
   WHERE active AND blackout_date BETWEEN p_start AND p_end;
 END IF;
 GET DIAGNOSTICS v_count=ROW_COUNT;
 INSERT INTO public.audit_log(actor_staff_id,action,record_id,metadata)
 VALUES(p_actor,CASE WHEN p_active THEN 'SET_BLACKOUT_DATE' ELSE 'REMOVE_BLACKOUT_DATE' END,
  p_start::text,jsonb_build_object('start',p_start,'end',p_end,'reason',p_reason,'dates',v_count));
 RETURN jsonb_build_object('ok',true,'count',v_count);
END $$;
REVOKE EXECUTE ON FUNCTION public.admin_set_blackout_v2(uuid,date,date,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.admin_set_blackout_v2(uuid,date,date,text,boolean) TO service_role;

create or replace function public.submit_leave_v2(
  p_staff_id uuid,p_leave_type text,p_duration text,
  p_start date,p_end date,p_reason text,p_code text
) returns jsonb language plpgsql security definer set search_path=public
as $$
declare v_date date; v_today date := (now() at time zone 'Asia/Kuala_Lumpur')::date;
 v_month date := date_trunc('month',now() at time zone 'Asia/Kuala_Lumpur')::date;
 v_days integer; v_units numeric; v_slots integer; v_available numeric;
 v_request uuid; v_credit record; v_needed numeric; v_use numeric;
begin
  -- Operations locked until target go-live, including admin.
  if v_today<date '2027-01-01' then raise exception 'Live submissions open 1 January 2027'; end if;
  if not exists (select 1 from public.staff where id=p_staff_id and active) then raise exception 'Inactive account'; end if;
  if p_leave_type not in ('AL','PH','EL') or p_duration not in ('FULL','HALF_AM','HALF_PM') then raise exception 'Invalid leave type or duration'; end if;
  if p_start is null or p_end is null or p_start>p_end or p_start<v_today
     or p_start<v_month or p_end>=(v_month+interval '1 month')::date then
    raise exception 'Only future dates within the current month are allowed';
  end if;
  if length(trim(coalesce(p_reason,'')))<3 or length(p_reason)>500 then raise exception 'Please enter a reason (3–500 characters)'; end if;
  v_days:=p_end-p_start+1; if v_days>31 then raise exception 'Invalid leave range'; end if;
  v_units:=v_days*(case when p_duration='FULL' then 1 else 0.5 end);

  -- Serialize all overlapping leave and PH credit submissions with one lock.
  perform pg_advisory_xact_lock(20270101);
  perform public.assert_leave_not_blackout_v2(p_start,p_end);
  for v_date in select generate_series(p_start,p_end,'1 day'::interval)::date loop
    select count(*) into v_slots from public.leave_days where leave_date=v_date and status in ('PENDING','APPROVED');
    if v_slots>=2 then raise exception '% is full (2 staff maximum)',v_date; end if;
    if exists(select 1 from public.leave_days where leave_date=v_date and staff_id=p_staff_id and status in ('PENDING','APPROVED')) then
      raise exception 'You already have leave on %',v_date;
    end if;
  end loop;
  if p_leave_type='AL' then
    select coalesce(sum(entitlement+carry_forward+adjustment),0) into v_available
    from public.al_balances where staff_id=p_staff_id and source_year=extract(year from v_today)::integer;
    -- Only this year's allowance is usable; carry-forward is explicitly stored in this year's row.
    -- Do not double count older year's entitlement and the carry-forward figure.
    select v_available-coalesce(sum(units),0) into v_available from public.leave_requests
      where staff_id=p_staff_id and leave_type='AL' and status in ('PENDING','APPROVED')
        and start_date>=make_date(extract(year from v_today)::integer,1,1)
        and start_date<make_date(extract(year from v_today)::integer+1,1,1);
    if v_available<v_units then raise exception 'Insufficient AL balance'; end if;
  elsif p_leave_type='PH' then
    select coalesce(sum(greatest(0,c.units-coalesce((
      select sum(u.units) from public.ph_usage u join public.leave_requests r on r.id=u.request_id
      where u.credit_id=c.id and r.status in ('PENDING','APPROVED')),0))),0)
      into v_available from public.ph_credits c
      where c.staff_id=p_staff_id and c.active and (c.release_mode='MANUAL' or c.holiday_date<=v_today) and (c.expires_on is null or (v_today<c.expires_on and p_end<c.expires_on));
    if v_available<v_units then raise exception 'Insufficient unlocked PH balance'; end if;
  end if;
  insert into public.leave_requests(request_code,staff_id,leave_type,duration,start_date,end_date,units,reason)
    values(p_code,p_staff_id,p_leave_type,p_duration,p_start,p_end,v_units,trim(p_reason)) returning id into v_request;
  for v_date in select generate_series(p_start,p_end,'1 day'::interval)::date loop
    insert into public.leave_days(request_id,staff_id,leave_date,status) values(v_request,p_staff_id,v_date,'PENDING');
  end loop;
  if p_leave_type='PH' then
    v_needed:=v_units;
    for v_credit in
      select c.id,c.units-coalesce((
        select sum(u.units) from public.ph_usage u join public.leave_requests r on r.id=u.request_id
        where u.credit_id=c.id and r.status in ('PENDING','APPROVED')),0) as remaining
      from public.ph_credits c where c.staff_id=p_staff_id and c.active
        and (c.release_mode='MANUAL' or c.holiday_date<=v_today) and (c.expires_on is null or (v_today<c.expires_on and p_end<c.expires_on))
      order by c.source_year,c.holiday_date nulls first,c.created_at
    loop
      exit when v_needed<=0;
      v_use:=least(v_needed,greatest(v_credit.remaining,0));
      if v_use>0 then
        insert into public.ph_usage(request_id,credit_id,units) values(v_request,v_credit.id,v_use);
        v_needed:=v_needed-v_use;
      end if;
    end loop;
    if v_needed>0 then raise exception 'PH allocation failed'; end if;
  end if;
  insert into public.audit_log(actor_staff_id,action,record_id) values(p_staff_id,'SUBMIT_LEAVE',v_request::text);
  return jsonb_build_object('requestCode',p_code,'requestId',v_request);
end $$;

REVOKE EXECUTE ON FUNCTION public.submit_leave_v2(uuid,text,text,date,date,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.submit_leave_v2(uuid,text,text,date,date,text,text) TO service_role;
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.leave_blackout_dates'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.leave_blackout_dates','SELECT')
 OR has_table_privilege('authenticated','public.leave_blackout_dates','SELECT')
 OR has_function_privilege('anon','public.admin_set_blackout_v2(uuid,date,date,text,boolean)','EXECUTE')
 OR has_function_privilege('authenticated','public.admin_set_blackout_v2(uuid,date,date,text,boolean)','EXECUTE')
 OR NOT has_function_privilege('service_role','public.admin_set_blackout_v2(uuid,date,date,text,boolean)','EXECUTE')
 OR pg_get_functiondef('public.submit_leave_v2(uuid,text,text,date,date,text,text)'::regprocedure) NOT LIKE '%assert_leave_not_blackout_v2(p_start,p_end)%'
 OR pg_get_functiondef('public.submit_leave_v2(uuid,text,text,date,date,text,text)'::regprocedure) NOT LIKE '%c.expires_on%'
 OR pg_get_functiondef('public.submit_leave_v2(uuid,text,text,date,date,text,text)'::regprocedure) NOT LIKE '%2027-01-01%' THEN
  RAISE EXCEPTION 'Blackout migration validation failed';
 END IF;
END;
$verify$;
NOTIFY pgrst,'reload schema';
