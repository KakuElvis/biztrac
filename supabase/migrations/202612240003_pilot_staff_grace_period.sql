-- BizPurse: seven-day staff grace period after pilot expiry or revocation.
-- Pro feature entitlement ends immediately. This grace period applies only to
-- existing non-owner staff accounts and never changes paid subscription fields.

begin;

-- -----------------------------------------------------------------------------
-- 1. Internal entitlement and grace-period helpers
-- -----------------------------------------------------------------------------
create or replace function public.business_has_active_paid_entitlement(p_business_id uuid)
returns boolean
language sql
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.businesses b
    where b.id = p_business_id
      and b.plan_tier in ('pro', 'enterprise')
      and (b.plan_expires_at is null or b.plan_expires_at > clock_timestamp())
  );
$$;

create or replace function public.business_pilot_staff_grace_ends_at(p_business_id uuid)
returns timestamptz
language sql
security definer
set search_path = ''
as $$
  select
    (case
      when p.status = 'revoked' then coalesce(p.revoked_at, p.expires_at)
      else p.expires_at
    end) + interval '7 days'
  from public.business_pilot_access p
  where p.business_id = p_business_id
    and (
      p.status in ('expired', 'revoked')
      or (p.status = 'active' and p.expires_at <= clock_timestamp())
    )
  limit 1;
$$;

create or replace function public.business_pilot_staff_grace_expired(p_business_id uuid)
returns boolean
language sql
security definer
set search_path = ''
as $$
  select coalesce(
    public.business_pilot_staff_grace_ends_at(p_business_id) <= clock_timestamp(),
    false
  );
$$;

revoke all on function public.business_has_active_paid_entitlement(uuid) from public, anon, authenticated;
revoke all on function public.business_pilot_staff_grace_ends_at(uuid) from public, anon, authenticated;
revoke all on function public.business_pilot_staff_grace_expired(uuid) from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 2. Deactivate non-owner staff after the grace period and invalidate sessions
-- -----------------------------------------------------------------------------
create or replace function public.deactivate_business_staff_after_pilot_grace(p_business_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deactivated_count integer := 0;
begin
  if p_business_id is null
     or public.business_has_active_paid_entitlement(p_business_id)
     or not public.business_pilot_staff_grace_expired(p_business_id) then
    return 0;
  end if;

  with deactivated as (
    update public.staff_accounts a
    set is_active = false,
        updated_at = clock_timestamp()
    where a.business_id = p_business_id
      and a.role <> 'owner'
      and a.is_active = true
    returning a.id
  ), deleted_sessions as (
    delete from public.staff_sessions s
    using deactivated d
    where s.staff_account_id = d.id
  )
  select count(*)::integer into v_deactivated_count
  from deactivated;

  return coalesce(v_deactivated_count, 0);
end;
$$;

revoke all on function public.deactivate_business_staff_after_pilot_grace(uuid)
  from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 3. Enforce grace-period policy at staff login
-- -----------------------------------------------------------------------------
create or replace function public.authenticate_staff(
  p_staff_id text,
  p_password text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_staff public.staff_accounts%rowtype;
  v_biz public.businesses%rowtype;
  v_remaining_seconds integer;
  v_new_failed integer;
  v_raw_token text;
  v_token_hash text;
  v_session_id uuid;
  v_pilot_access jsonb;
begin
  if p_staff_id is null or trim(p_staff_id) = '' then
    return jsonb_build_object('success', false, 'error', 'Staff ID is required.');
  end if;

  if p_password is null or trim(p_password) = '' then
    return jsonb_build_object('success', false, 'error', 'Password is required.');
  end if;

  select * into v_staff
  from public.staff_accounts
  where upper(trim(staff_id)) = upper(trim(p_staff_id))
    and is_active = true;

  if not found then
    return jsonb_build_object('success', false, 'error', 'Invalid Staff ID or password.');
  end if;

  if v_staff.locked_until is not null and v_staff.locked_until > clock_timestamp() then
    v_remaining_seconds := ceil(extract(epoch from (v_staff.locked_until - clock_timestamp())));
    return jsonb_build_object(
      'success', false,
      'error', 'Account is temporarily locked. Try again in ' || ceil(v_remaining_seconds / 60.0)::text || ' minute(s), or ask your store owner to unlock your account.',
      'locked', true,
      'remaining_minutes', ceil(v_remaining_seconds / 60.0)
    );
  end if;

  if v_staff.password_hash is null or (
    case
      when v_staff.password_hash like '$2%' then
        v_staff.password_hash <> extensions.crypt(trim(p_password), v_staff.password_hash)
      else
        v_staff.password_hash <> trim(p_password)
    end
  ) then
    v_new_failed := coalesce(v_staff.failed_login_attempts, 0) + 1;
    if v_new_failed >= 5 then
      update public.staff_accounts
      set failed_login_attempts = v_new_failed,
          locked_until = clock_timestamp() + interval '15 minutes',
          updated_at = now()
      where id = v_staff.id;

      return jsonb_build_object(
        'success', false,
        'error', 'Account locked: 5 consecutive failed PIN attempts. Try again in 15 minutes, or ask your store owner to unlock your account.',
        'locked', true,
        'locked_until', clock_timestamp() + interval '15 minutes',
        'remaining_minutes', 15
      );
    else
      update public.staff_accounts
      set failed_login_attempts = v_new_failed,
          updated_at = now()
      where id = v_staff.id;

      return jsonb_build_object(
        'success', false,
        'error', 'Incorrect password. ' || (5 - v_new_failed) || ' attempt(s) remaining before temporary lockout.'
      );
    end if;
  end if;

  -- Owners retain access. Other staff retain access during the seven-day
  -- grace period, but are deactivated after it unless the business upgrades.
  if v_staff.role <> 'owner'
     and not public.business_has_active_paid_entitlement(v_staff.business_id)
     and public.business_pilot_staff_grace_expired(v_staff.business_id) then
    perform public.deactivate_business_staff_after_pilot_grace(v_staff.business_id);
    return jsonb_build_object(
      'success', false,
      'error', 'Your pilot has ended and the 7-day staff grace period has expired. Ask the business owner to upgrade BizPurse to restore staff access.'
    );
  end if;

  update public.staff_accounts
  set failed_login_attempts = 0,
      locked_until = null,
      password_hash = case
        when v_staff.password_hash not like '$2%' then extensions.crypt(trim(p_password), extensions.gen_salt('bf', 8))
        else v_staff.password_hash
      end,
      updated_at = now()
  where id = v_staff.id;

  select * into v_biz
  from public.businesses
  where id = v_staff.business_id;

  select jsonb_build_object(
    'status', p.status,
    'granted_at', p.granted_at,
    'expires_at', p.expires_at,
    'revoked_at', p.revoked_at
  )
  into v_pilot_access
  from public.business_pilot_access p
  where p.business_id = v_staff.business_id;

  v_raw_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_token_hash := encode(extensions.digest(v_raw_token, 'sha256'), 'hex');

  delete from public.staff_sessions
  where staff_account_id = v_staff.id
    and expires_at < clock_timestamp();

  insert into public.staff_sessions (
    staff_account_id, business_id, session_token_hash, expires_at
  ) values (
    v_staff.id, v_staff.business_id, v_token_hash, clock_timestamp() + interval '14 hours'
  ) returning id into v_session_id;

  return jsonb_build_object(
    'success', true,
    'session_token', v_raw_token,
    'expires_at', clock_timestamp() + interval '14 hours',
    'staff', jsonb_build_object(
      'id', v_staff.id,
      'business_id', v_staff.business_id,
      'staff_id', v_staff.staff_id,
      'full_name', v_staff.full_name,
      'phone', coalesce(v_staff.phone, ''),
      'email', coalesce(v_staff.email, ''),
      'role', v_staff.role
    ),
    'business', jsonb_build_object(
      'id', coalesce(v_biz.id, v_staff.business_id),
      'name', coalesce(v_biz.name, 'BizPurse Store'),
      'currency', coalesce(v_biz.currency, 'GHS'),
      'location', coalesce(v_biz.location, ''),
      'phone', coalesce(v_biz.phone, ''),
      'slogan', coalesce(v_biz.slogan, ''),
      'momo_details', coalesce(v_biz.momo_details, ''),
      'return_policy', coalesce(v_biz.return_policy, 'Goods sold in good condition are not returnable after 3 days.'),
      'receipt_width', coalesce(v_biz.receipt_width, '58mm'),
      'receipt_footer', coalesce(v_biz.receipt_footer, 'Thank you for your patronage! Visit again.'),
      'vat_enabled', coalesce(v_biz.vat_enabled, false),
      'tin_number', coalesce(v_biz.tin_number, ''),
      'tax_pricing_mode', coalesce(v_biz.tax_pricing_mode, 'exclusive'),
      'vat_rate', coalesce(v_biz.vat_rate, 15.00),
      'nhil_rate', coalesce(v_biz.nhil_rate, 2.50),
      'getfund_rate', coalesce(v_biz.getfund_rate, 2.50),
      'plan_tier', coalesce(v_biz.plan_tier, 'free'),
      'plan_expires_at', v_biz.plan_expires_at,
      'pilot_access', v_pilot_access
    )
  );
end;
$$;

revoke all on function public.authenticate_staff(text, text) from public;
grant execute on function public.authenticate_staff(text, text) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 4. Enforce the same policy for already-issued staff sessions
-- -----------------------------------------------------------------------------
create or replace function public.verify_staff_session(p_business_id uuid, p_session_token text)
returns public.staff_sessions
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash text;
  v_session public.staff_sessions%rowtype;
  v_staff_role text;
begin
  if nullif(trim(coalesce(p_session_token, '')), '') is null then
    return null;
  end if;

  v_hash := encode(extensions.digest(trim(p_session_token), 'sha256'), 'hex');

  select a.role into v_staff_role
  from public.staff_sessions s
  join public.staff_accounts a on a.id = s.staff_account_id
  where s.session_token_hash = v_hash
    and s.business_id = p_business_id
    and s.expires_at > clock_timestamp()
    and a.is_active
    and (a.locked_until is null or a.locked_until <= clock_timestamp());

  if not found then
    return null;
  end if;

  if v_staff_role <> 'owner'
     and not public.business_has_active_paid_entitlement(p_business_id)
     and public.business_pilot_staff_grace_expired(p_business_id) then
    perform public.deactivate_business_staff_after_pilot_grace(p_business_id);
    return null;
  end if;

  select s.* into v_session
  from public.staff_sessions s
  join public.staff_accounts a on a.id = s.staff_account_id
  where s.session_token_hash = v_hash
    and s.business_id = p_business_id
    and s.expires_at > clock_timestamp()
    and a.is_active
    and (a.locked_until is null or a.locked_until <= clock_timestamp());

  return v_session;
end;
$$;

revoke all on function public.verify_staff_session(uuid, text) from public;
grant execute on function public.verify_staff_session(uuid, text) to authenticated, anon;

commit;
