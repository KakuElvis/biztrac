-- BizPurse: business pilot access foundation
-- Pilot policy: open registration, 60 days per newly registered business.
-- Payment/subscription fields are deliberately not modified by this migration.

begin;

-- -----------------------------------------------------------------------------
-- 1. Platform-wide pilot registration settings (one singleton row)
-- -----------------------------------------------------------------------------
create table if not exists public.pilot_settings (
  id boolean primary key default true check (id = true),
  registration_open boolean not null default true,
  duration_days integer not null default 60 check (duration_days between 1 and 365),
  opened_at timestamptz,
  closed_at timestamptz,
  updated_at timestamptz not null default clock_timestamp(),
  updated_by uuid references auth.users(id) on delete set null
);

insert into public.pilot_settings (id, registration_open, duration_days, opened_at)
values (true, true, 60, clock_timestamp())
on conflict (id) do nothing;

alter table public.pilot_settings enable row level security;
revoke all on table public.pilot_settings from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 2. Per-business pilot entitlement
-- -----------------------------------------------------------------------------
create table if not exists public.business_pilot_access (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null unique references public.businesses(id) on delete cascade,
  status text not null default 'active'
    check (status in ('active', 'expired', 'revoked')),
  granted_at timestamptz not null default clock_timestamp(),
  expires_at timestamptz not null,
  revoked_at timestamptz,
  revoked_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  constraint business_pilot_access_expiry_after_grant
    check (expires_at > granted_at)
);

create index if not exists idx_business_pilot_access_status_expiry
  on public.business_pilot_access (status, expires_at);

alter table public.business_pilot_access enable row level security;
revoke all on table public.business_pilot_access from public, anon;
revoke insert, update, delete, truncate, references, trigger
  on table public.business_pilot_access from authenticated;
grant select on table public.business_pilot_access to authenticated;

drop policy if exists "Business members can read pilot access" on public.business_pilot_access;
create policy "Business members can read pilot access"
  on public.business_pilot_access
  for select
  to authenticated
  using (public.is_business_member(business_id));

-- -----------------------------------------------------------------------------
-- 3. Super Admin controls for the pilot switch
-- -----------------------------------------------------------------------------
create or replace function public.admin_get_pilot_settings()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_settings public.pilot_settings%rowtype;
begin
  if public.get_admin_role() is distinct from 'super_admin' then
    raise exception 'Unauthorized: Super admin access required' using errcode = '42501';
  end if;

  select * into v_settings
  from public.pilot_settings
  where id = true;

  return jsonb_build_object(
    'registration_open', v_settings.registration_open,
    'duration_days', v_settings.duration_days,
    'opened_at', v_settings.opened_at,
    'closed_at', v_settings.closed_at,
    'updated_at', v_settings.updated_at
  );
end;
$$;

revoke all on function public.admin_get_pilot_settings() from public, anon;
grant execute on function public.admin_get_pilot_settings() to authenticated;

create or replace function public.admin_set_pilot_registration(
  p_registration_open boolean,
  p_duration_days integer default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_settings public.pilot_settings%rowtype;
  v_old_open boolean;
  v_old_duration integer;
begin
  if public.get_admin_role() is distinct from 'super_admin' then
    raise exception 'Unauthorized: Super admin access required' using errcode = '42501';
  end if;

  if p_registration_open is null then
    raise exception 'Registration state is required' using errcode = '22023';
  end if;

  if p_duration_days is not null and p_duration_days not between 1 and 365 then
    raise exception 'Pilot duration must be between 1 and 365 days' using errcode = '22023';
  end if;

  select registration_open, duration_days
    into v_old_open, v_old_duration
  from public.pilot_settings
  where id = true
  for update;

  update public.pilot_settings
  set registration_open = p_registration_open,
      duration_days = coalesce(p_duration_days, duration_days),
      opened_at = case
        when p_registration_open and not registration_open then clock_timestamp()
        else opened_at
      end,
      closed_at = case
        when not p_registration_open and registration_open then clock_timestamp()
        else closed_at
      end,
      updated_at = clock_timestamp(),
      updated_by = auth.uid()
  where id = true
  returning * into v_settings;

  insert into public.admin_audit_logs (admin_id, action, metadata)
  values (
    auth.uid(),
    'PILOT_REGISTRATION_SETTINGS_UPDATED',
    jsonb_build_object(
      'previous_registration_open', v_old_open,
      'registration_open', v_settings.registration_open,
      'previous_duration_days', v_old_duration,
      'duration_days', v_settings.duration_days
    )
  );

  return jsonb_build_object(
    'registration_open', v_settings.registration_open,
    'duration_days', v_settings.duration_days,
    'opened_at', v_settings.opened_at,
    'closed_at', v_settings.closed_at,
    'updated_at', v_settings.updated_at
  );
end;
$$;

revoke all on function public.admin_set_pilot_registration(boolean, integer) from public, anon;
grant execute on function public.admin_set_pilot_registration(boolean, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 4. Grant pilot access at business creation, inside the existing auth trigger
-- -----------------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_business_id uuid;
  business_name text;
  v_registration_open boolean := false;
  v_duration_days integer := 60;
  v_granted_at timestamptz;
begin
  insert into public.profiles (id, full_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name', ''));

  business_name := nullif(trim(new.raw_user_meta_data ->> 'business_name'), '');

  if business_name is not null then
    insert into public.businesses (owner_id, name, phone, email, location)
    values (
      new.id,
      business_name,
      nullif(trim(new.raw_user_meta_data ->> 'business_phone'), ''),
      nullif(trim(new.raw_user_meta_data ->> 'business_email'), ''),
      nullif(trim(new.raw_user_meta_data ->> 'business_location'), '')
    )
    returning id into new_business_id;

    insert into public.business_members (business_id, user_id, role)
    values (new_business_id, new.id, 'owner');

    select registration_open, duration_days
      into v_registration_open, v_duration_days
    from public.pilot_settings
    where id = true;

    if coalesce(v_registration_open, false) then
      v_granted_at := clock_timestamp();
      insert into public.business_pilot_access (
        business_id, status, granted_at, expires_at
      )
      values (
        new_business_id,
        'active',
        v_granted_at,
        v_granted_at + make_interval(days => v_duration_days)
      )
      on conflict (business_id) do nothing;
    end if;
  end if;

  return new;
end;
$$;

commit;
