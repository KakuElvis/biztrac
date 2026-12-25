-- BizPurse: enforce the Super Admin role on pilot administration RPCs.
-- Support and billing administrators must not read pilot status through the
-- administrative RPC or revoke a business's pilot access.
-- Existing function signatures, return shapes, audit behaviour, and grants
-- are preserved. No business or subscription data is modified by this migration.

begin;

create or replace function public.admin_get_business_pilot_access(
  p_business_ids uuid[]
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  if public.get_admin_role() is distinct from 'super_admin' then
    raise exception 'Unauthorized: Super admin access required'
      using errcode = '42501';
  end if;

  return coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'business_id', p.business_id,
        'status', case
          when p.status = 'active' and p.expires_at <= clock_timestamp() then 'expired'
          else p.status
        end,
        'granted_at', p.granted_at,
        'expires_at', p.expires_at,
        'revoked_at', p.revoked_at
      )
      order by p.granted_at desc
    )
    from public.business_pilot_access p
    where p.business_id = any(coalesce(p_business_ids, '{}'::uuid[]))
  ), '[]'::jsonb);
end;
$$;

revoke all on function public.admin_get_business_pilot_access(uuid[])
  from public, anon;
grant execute on function public.admin_get_business_pilot_access(uuid[])
  to authenticated;

create or replace function public.admin_revoke_business_pilot(
  p_business_id uuid,
  p_reason text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pilot public.business_pilot_access%rowtype;
  v_reason text := nullif(trim(coalesce(p_reason, '')), '');
begin
  if public.get_admin_role() is distinct from 'super_admin' then
    raise exception 'Unauthorized: Super admin access required'
      using errcode = '42501';
  end if;

  if p_business_id is null then
    raise exception 'Business ID is required.' using errcode = '22023';
  end if;

  perform 1 from public.businesses where id = p_business_id;
  if not found then
    raise exception 'Business not found.' using errcode = 'P0002';
  end if;

  select * into v_pilot
  from public.business_pilot_access
  where business_id = p_business_id
  for update;

  if not found
     or v_pilot.status <> 'active'
     or v_pilot.expires_at <= clock_timestamp() then
    raise exception 'This business does not have an active pilot to end.'
      using errcode = '22023';
  end if;

  update public.business_pilot_access
  set status = 'revoked',
      revoked_at = clock_timestamp(),
      revoked_by = auth.uid(),
      updated_at = clock_timestamp()
  where business_id = p_business_id
  returning * into v_pilot;

  insert into public.admin_audit_logs (admin_id, target_business_id, action, metadata)
  values (
    auth.uid(),
    p_business_id,
    'PILOT_ACCESS_REVOKED',
    jsonb_build_object(
      'reason', coalesce(v_reason, 'Pilot access ended by Super Admin'),
      'granted_at', v_pilot.granted_at,
      'expires_at', v_pilot.expires_at,
      'revoked_at', v_pilot.revoked_at
    )
  );

  return jsonb_build_object(
    'success', true,
    'business_id', p_business_id,
    'status', v_pilot.status,
    'revoked_at', v_pilot.revoked_at,
    'expires_at', v_pilot.expires_at
  );
end;
$$;

revoke all on function public.admin_revoke_business_pilot(uuid, text)
  from public, anon;
grant execute on function public.admin_revoke_business_pilot(uuid, text)
  to authenticated;

commit;
