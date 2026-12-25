-- BizPurse: enforce pilot and paid entitlements at the database boundary.
-- Pilot access remains separate from paid subscription fields.

begin;

-- One shared entitlement predicate for server-side feature checks.
create or replace function public.has_active_business_entitlement(p_business_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_has_paid_plan boolean := false;
  v_has_pilot_access boolean := false;
begin
  if auth.uid() is null or not public.can_manage_business(p_business_id) then
    return false;
  end if;

  select exists (
    select 1
    from public.businesses b
    where b.id = p_business_id
      and b.plan_tier in ('pro', 'enterprise')
      and (b.plan_expires_at is null or b.plan_expires_at > clock_timestamp())
  ) into v_has_paid_plan;

  if v_has_paid_plan then
    return true;
  end if;

  select exists (
    select 1
    from public.business_pilot_access p
    where p.business_id = p_business_id
      and p.status = 'active'
      and p.expires_at > clock_timestamp()
  ) into v_has_pilot_access;

  return v_has_pilot_access;
end;
$$;

revoke all on function public.has_active_business_entitlement(uuid) from public, anon;
grant execute on function public.has_active_business_entitlement(uuid) to authenticated;

-- Product quota: Free businesses may have up to 50 products. The business row
-- lock serializes concurrent inserts so two requests cannot exceed the quota.
create or replace function public.enforce_business_product_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_product_count integer;
begin
  if public.has_active_business_entitlement(new.business_id) then
    return new;
  end if;

  perform 1
  from public.businesses b
  where b.id = new.business_id
  for update;

  if not found then
    raise exception 'Business not found.' using errcode = 'P0002';
  end if;

  select count(*)::integer
    into v_product_count
  from public.products p
  where p.business_id = new.business_id;

  if v_product_count >= 50 then
    raise exception 'The Free plan allows up to 50 products. Active pilot or Pro access is required for more.'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_business_product_limit_before_insert on public.products;
create trigger enforce_business_product_limit_before_insert
before insert on public.products
for each row execute function public.enforce_business_product_limit();

-- Staff quota: the Free plan's single seat is the owner account, so no
-- additional staff_accounts may be activated without pilot or paid access.
-- Existing active staff accounts can still be edited; inactive accounts cannot
-- be reactivated after entitlement expiry.
create or replace function public.enforce_business_staff_limit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not new.is_active or public.has_active_business_entitlement(new.business_id) then
    return new;
  end if;

  perform 1
  from public.businesses b
  where b.id = new.business_id
  for update;

  if not found then
    raise exception 'Business not found.' using errcode = 'P0002';
  end if;

  if tg_op = 'INSERT' then
    -- An upsert of an already active account is an edit, not a new seat.
    if exists (
      select 1 from public.staff_accounts a
      where a.business_id = new.business_id
        and a.staff_id = new.staff_id
        and a.is_active
    ) then
      return new;
    end if;
  elsif old.is_active and old.business_id = new.business_id then
    return new;
  end if;

  raise exception 'The Free plan includes the owner account only. Additional staff require active pilot or Pro access.'
    using errcode = '42501';
end;
$$;

drop trigger if exists enforce_business_staff_limit_before_insert on public.staff_accounts;
drop trigger if exists enforce_business_staff_limit_before_update on public.staff_accounts;
create trigger enforce_business_staff_limit_before_insert
before insert on public.staff_accounts
for each row execute function public.enforce_business_staff_limit();
create trigger enforce_business_staff_limit_before_update
before update of is_active, business_id, staff_id on public.staff_accounts
for each row execute function public.enforce_business_staff_limit();

-- Invoice/quotation persistence recognises active pilot access as well as paid
-- Pro/Enterprise subscriptions. Existing documents remain readable.
create or replace function public.save_billing_document(
  p_business_id uuid,
  p_document_id uuid,
  p_document jsonb,
  p_items jsonb
)
returns uuid
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null or not public.can_manage_business(p_business_id) then
    raise exception 'Manager privileges are required to manage billing documents.' using errcode = '42501';
  end if;

  if not public.has_active_business_entitlement(p_business_id) then
    raise exception 'Invoices and quotations require active pilot or Pro access.' using errcode = '42501';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'At least one invoice line item is required.';
  end if;

  if p_document_id is null then
    insert into public.billing_documents (
      business_id, doc_number, doc_type, status, customer_name,
      customer_phone, customer_email, customer_address, issue_date, due_date,
      subtotal, discount_amount, tax_rate, tax_amount, total_amount,
      payment_terms, bank_momo_details, notes, updated_at
    )
    values (
      p_business_id, p_document->>'doc_number', p_document->>'doc_type',
      coalesce(p_document->>'status', 'draft'), p_document->>'customer_name',
      p_document->>'customer_phone', p_document->>'customer_email',
      p_document->>'customer_address', (p_document->>'issue_date')::date,
      nullif(p_document->>'due_date', '')::date,
      coalesce((p_document->>'subtotal')::numeric, 0),
      coalesce((p_document->>'discount_amount')::numeric, 0),
      coalesce((p_document->>'tax_rate')::numeric, 0),
      coalesce((p_document->>'tax_amount')::numeric, 0),
      coalesce((p_document->>'total_amount')::numeric, 0),
      p_document->>'payment_terms', p_document->>'bank_momo_details',
      p_document->>'notes', now()
    ) returning id into v_id;
  else
    update public.billing_documents
    set doc_number = p_document->>'doc_number',
        doc_type = p_document->>'doc_type',
        status = coalesce(p_document->>'status', 'draft'),
        customer_name = p_document->>'customer_name',
        customer_phone = p_document->>'customer_phone',
        customer_email = p_document->>'customer_email',
        customer_address = p_document->>'customer_address',
        issue_date = (p_document->>'issue_date')::date,
        due_date = nullif(p_document->>'due_date', '')::date,
        subtotal = coalesce((p_document->>'subtotal')::numeric, 0),
        discount_amount = coalesce((p_document->>'discount_amount')::numeric, 0),
        tax_rate = coalesce((p_document->>'tax_rate')::numeric, 0),
        tax_amount = coalesce((p_document->>'tax_amount')::numeric, 0),
        total_amount = coalesce((p_document->>'total_amount')::numeric, 0),
        payment_terms = p_document->>'payment_terms',
        bank_momo_details = p_document->>'bank_momo_details',
        notes = p_document->>'notes',
        updated_at = now()
    where id = p_document_id and business_id = p_business_id
    returning id into v_id;

    if v_id is null then
      raise exception 'Invoice was not found in this business.' using errcode = 'P0002';
    end if;

    delete from public.billing_document_items where document_id = v_id;
  end if;

  insert into public.billing_document_items (
    document_id, product_id, description, quantity, unit_price, line_total
  )
  select
    v_id,
    nullif(item->>'product_id', '')::uuid,
    coalesce(nullif(item->>'description', ''), 'Item'),
    coalesce((item->>'quantity')::numeric, 1),
    coalesce((item->>'unit_price')::numeric, 0),
    coalesce((item->>'line_total')::numeric, 0)
  from jsonb_array_elements(p_items) item;

  return v_id;
end;
$$;

revoke all on function public.save_billing_document(uuid, uuid, jsonb, jsonb) from public, anon;
grant execute on function public.save_billing_document(uuid, uuid, jsonb, jsonb) to authenticated;

-- Profit analytics is also protected at the database boundary.
create or replace function public.get_business_profit(
  p_business_id uuid,
  p_start timestamptz,
  p_end timestamptz
)
returns numeric
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_profit numeric(14,2);
begin
  if not public.can_manage_business(p_business_id) then
    raise exception 'Manager privileges are required to view profit.' using errcode = '42501';
  end if;

  if not public.has_active_business_entitlement(p_business_id) then
    raise exception 'Profit analytics requires active pilot or Pro access.' using errcode = '42501';
  end if;

  select coalesce(sum(si.line_total - coalesce(si.total_tax, 0) - si.unit_cost * si.quantity), 0)
    into v_profit
  from public.sales s
  join public.sale_items si on si.sale_id = s.id
  where s.business_id = p_business_id
    and s.sold_at >= p_start
    and s.sold_at < p_end;

  return v_profit;
end;
$$;

revoke all on function public.get_business_profit(uuid, timestamptz, timestamptz) from public, anon;
grant execute on function public.get_business_profit(uuid, timestamptz, timestamptz) to authenticated;


-- Staff login is a separate session path, so include the business pilot
-- entitlement in the authenticated staff-login payload as well.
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

grant execute on function public.authenticate_staff(text, text) to anon, authenticated;

-- Pause direct customer-initiated subscription activation while the pilot runs.
-- Future verified payment processing can use a dedicated trusted server path.
revoke all on function public.upgrade_business_plan(uuid, text, integer, text, numeric, text)
  from public, anon, authenticated;

commit;
