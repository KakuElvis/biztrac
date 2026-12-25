-- BizPurse: periodically deactivate non-owner staff after pilot grace expires.
-- The existing login/session RPCs enforce access immediately on use. This job
-- performs the persisted account deactivation even when nobody logs in.
-- It does not change paid subscription fields or delete staff records.

begin;

create extension if not exists pg_cron;

create or replace function public.process_expired_pilot_staff_grace()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_business_id uuid;
  v_deactivated_count integer := 0;
  v_business_count integer;
begin
  for v_business_id in
    select distinct p.business_id
    from public.business_pilot_access p
    where public.business_pilot_staff_grace_expired(p.business_id)
      and not public.business_has_active_paid_entitlement(p.business_id)
  loop
    v_business_count := public.deactivate_business_staff_after_pilot_grace(v_business_id);
    v_deactivated_count := v_deactivated_count + coalesce(v_business_count, 0);
  end loop;

  return v_deactivated_count;
end;
$$;

-- Only the database owner / scheduled job should execute this maintenance RPC.
revoke all on function public.process_expired_pilot_staff_grace()
  from public, anon, authenticated;

-- Replace an existing job with the same stable name so this migration is safe
-- to re-run in a development database.
do $$
declare
  v_existing_job_id bigint;
begin
  select jobid
    into v_existing_job_id
  from cron.job
  where jobname = 'bizpurse-pilot-staff-grace-cleanup'
  limit 1;

  if v_existing_job_id is not null then
    perform cron.unschedule(v_existing_job_id);
  end if;

  perform cron.schedule(
    'bizpurse-pilot-staff-grace-cleanup',
    '*/15 * * * *',
    'select public.process_expired_pilot_staff_grace();'
  );
end;
$$;

commit;
