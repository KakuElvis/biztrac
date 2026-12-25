-- Correct the sale-item tax snapshot column used by the protected sale RPC.
-- The existing sale_items column is tax_treatment_snapshot; products.tax_treatment
-- remains the source classification. Preserve the function's existing logic,
-- signature, security settings, and privileges; only correct the insert column.

begin;

create or replace function public.record_sale_internal_cost_protected(
  p_business_id uuid,
  p_payment_method text,
  p_items jsonb,
  p_customer_id uuid default null,
  p_customer_name text default null,
  p_customer_phone text default null,
  p_notes text default null,
  p_amount_paid numeric default null,
  p_due_date date default null,
  p_session_token text default null,
  p_client_sale_id uuid default null,
  p_staff_account_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_user_id uuid := auth.uid();
  v_session public.staff_sessions%rowtype;
  v_staff_account_id uuid := null;
  v_sold_by uuid := null;
  v_existing_sale public.sales%rowtype;
  v_biz public.businesses%rowtype;
  v_sale_id uuid := gen_random_uuid();
  v_reference text;
  v_customer_id uuid := p_customer_id;
  v_customer public.customers%rowtype;
  v_customer_json jsonb := null;
  v_item jsonb;
  v_product public.products%rowtype;
  v_quantity integer;

  -- Tax variables (Ghana consumption tax)
  v_vat_enabled boolean := false;
  v_pricing_mode text := 'exclusive';
  v_vat_rate numeric(5, 4) := 0.15;
  v_nhil_rate numeric(5, 4) := 0.025;
  v_getfund_rate numeric(5, 4) := 0.025;
  v_combined_rate numeric(5, 4) := 0.20;

  v_item_raw numeric(12, 2);
  v_taxable_amount numeric(12, 2);
  v_item_nhil numeric(12, 2);
  v_item_getfund numeric(12, 2);
  v_item_vat numeric(12, 2);
  v_item_tax numeric(12, 2);
  v_line_total numeric(12, 2);

  v_subtotal_ex_tax numeric(12, 2) := 0;
  v_total_nhil numeric(12, 2) := 0;
  v_total_getfund numeric(12, 2) := 0;
  v_total_vat numeric(12, 2) := 0;
  v_total_tax numeric(12, 2) := 0;
  v_grand_total numeric(12, 2) := 0;
  v_amount_paid numeric(12, 2) := 0;

  v_updated_product public.products%rowtype;
  v_updated_products jsonb := '[]'::jsonb;
  v_sale public.sales%rowtype;
begin
  -- Authenticate caller: either Supabase user or verified staff session
  if v_user_id is not null then
    if not public.is_business_member(p_business_id) then
      raise exception 'A signed-in business member is required to record sales.' using errcode = '42501';
    end if;
    v_sold_by := v_user_id;
  else
    v_session := public.verify_staff_session(p_business_id, p_session_token);
    if v_session.id is null then
      raise exception 'Counter session is invalid, expired, or missing. Please sign in with your Staff ID.' using errcode = '42501';
    end if;
    -- Secure server-side staff attribution
    v_staff_account_id := v_session.staff_account_id;
  end if;

  select * into v_biz
  from public.businesses
  where id = p_business_id;

  if not found then
    raise exception 'Store not found or invalid business.' using errcode = '42501';
  end if;

  -- Idempotency protection for offline sync
  if p_client_sale_id is not null then
    select * into v_existing_sale from public.sales where business_id = p_business_id and client_sale_id = p_client_sale_id;
    if found then
      return jsonb_build_object('sale', to_jsonb(v_existing_sale), 'customer', null, 'updated_products', '[]'::jsonb);
    end if;
  end if;

  -- Read business tax settings
  v_vat_enabled := coalesce(v_biz.vat_enabled, false);
  v_pricing_mode := coalesce(v_biz.tax_pricing_mode, 'exclusive');
  v_vat_rate := coalesce(v_biz.vat_rate, 15.00) / 100.0;
  v_nhil_rate := coalesce(v_biz.nhil_rate, 2.50) / 100.0;
  v_getfund_rate := coalesce(v_biz.getfund_rate, 2.50) / 100.0;
  -- Standard additive Ghana consumption tax rate (15% VAT + 2.5% NHIL + 2.5% GETFund = 20.00%)
  v_combined_rate := v_vat_rate + v_nhil_rate + v_getfund_rate;

  if p_payment_method not in ('cash', 'momo', 'bank', 'credit') then
    raise exception 'Unsupported payment method.';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one product to the cart.';
  end if;

  if p_customer_id is not null then
    select *
    into v_customer
    from public.customers
    where id = p_customer_id
      and business_id = p_business_id;

    if not found then
      raise exception 'Selected customer was not found.';
    end if;

    v_customer_json := to_jsonb(v_customer);
  elsif nullif(trim(coalesce(p_customer_name, '')), '') is not null then
    insert into public.customers (business_id, name, phone)
    values (
      p_business_id,
      trim(p_customer_name),
      nullif(trim(coalesce(p_customer_phone, '')), '')
    )
    returning * into v_customer;

    v_customer_id := v_customer.id;
    v_customer_json := to_jsonb(v_customer);
  end if;

  if p_payment_method = 'credit' and v_customer_id is null then
    raise exception 'Credit sales require a customer.';
  end if;

  v_reference :=
    'BT-' ||
    to_char(clock_timestamp(), 'YYYYMMDD-HH24MISS') ||
    '-' ||
    upper(substr(gen_random_uuid()::text, 1, 6));

  insert into public.sales (
    id,
    business_id,
    customer_id,
    reference,
    payment_method,
    subtotal,
    discount,
    total,
    amount_paid,
    notes,
    sold_by,
    due_date,
    subtotal_ex_tax,
    total_nhil,
    total_getfund,
    total_vat,
    total_tax,
    tin_snapshot,
    tax_mode_snapshot,
    staff_account_id,
    client_sale_id
  )
  values (
    v_sale_id,
    p_business_id,
    v_customer_id,
    v_reference,
    p_payment_method,
    0,
    0,
    0,
    0,
    nullif(trim(coalesce(p_notes, '')), ''),
    v_sold_by,
    p_due_date,
    0,
    0,
    0,
    0,
    0,
    v_biz.tin_number,
    v_pricing_mode,
    v_staff_account_id,
    p_client_sale_id
  );

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_quantity := (v_item ->> 'quantity')::integer;

    if v_quantity is null or v_quantity <= 0 then
      raise exception 'Sale quantities must be whole numbers greater than zero.';
    end if;

    select *
    into v_product
    from public.products
    where id = (v_item ->> 'product_id')::uuid
      and business_id = p_business_id
    for update;

    if not found then
      raise exception 'A cart product was not found.';
    end if;

    if v_product.quantity < v_quantity then
      raise exception '% only has % in stock.', v_product.name, v_product.quantity;
    end if;

    v_item_raw := round(v_quantity * v_product.selling_price, 2);

    -- Compute line taxes (matching client taxCalculator.js standard additive calculations)
    if (not v_vat_enabled) or (v_product.tax_treatment in ('zero_rated', 'exempt')) then
      v_taxable_amount := v_item_raw;
      v_item_nhil := 0;
      v_item_getfund := 0;
      v_item_vat := 0;
      v_item_tax := 0;
      v_line_total := v_item_raw;
    elsif v_pricing_mode = 'inclusive' then
      v_taxable_amount := round(v_item_raw / (1 + v_combined_rate), 2);
      v_item_nhil := round(v_taxable_amount * v_nhil_rate, 2);
      v_item_getfund := round(v_taxable_amount * v_getfund_rate, 2);
      v_item_vat := round(v_taxable_amount * v_vat_rate, 2);
      v_item_tax := v_item_nhil + v_item_getfund + v_item_vat;
      v_line_total := v_item_raw;
    else
      -- Exclusive pricing
      v_taxable_amount := v_item_raw;
      v_item_nhil := round(v_taxable_amount * v_nhil_rate, 2);
      v_item_getfund := round(v_taxable_amount * v_getfund_rate, 2);
      v_item_vat := round(v_taxable_amount * v_vat_rate, 2);
      v_item_tax := v_item_nhil + v_item_getfund + v_item_vat;
      v_line_total := v_taxable_amount + v_item_tax;
    end if;

    v_subtotal_ex_tax := v_subtotal_ex_tax + v_taxable_amount;
    v_total_nhil := v_total_nhil + v_item_nhil;
    v_total_getfund := v_total_getfund + v_item_getfund;
    v_total_vat := v_total_vat + v_item_vat;
    v_total_tax := v_total_tax + v_item_tax;
    v_grand_total := v_grand_total + v_line_total;

    insert into public.sale_items (
      sale_id,
      product_id,
      product_name,
      quantity,
      unit_price,
      unit_cost,
      line_total,
      taxable_amount,
      nhil_amount,
      getfund_amount,
      vat_amount,
      total_tax,
      tax_treatment_snapshot
    )
    values (
      v_sale_id,
      v_product.id,
      v_product.name,
      v_quantity,
      v_product.selling_price,
      v_product.cost_price,
      v_line_total,
      v_taxable_amount,
      v_item_nhil,
      v_item_getfund,
      v_item_vat,
      v_item_tax,
      coalesce(v_product.tax_treatment, 'standard')
    );

    update public.products
    set quantity = quantity - v_quantity
    where id = v_product.id
      and business_id = p_business_id
    returning * into v_updated_product;

    v_updated_products := v_updated_products || jsonb_build_array(to_jsonb(v_updated_product));
  end loop;

  if p_amount_paid is not null then
    v_amount_paid := greatest(0, least(v_grand_total, p_amount_paid));
  elsif p_payment_method = 'credit' then
    v_amount_paid := 0;
  else
    v_amount_paid := v_grand_total;
  end if;

  if v_amount_paid < v_grand_total and v_customer_id is null then
    raise exception 'Sales with an unpaid balance require a customer.' using errcode = '23514';
  end if;

  update public.sales
  set subtotal = v_subtotal_ex_tax,
      total = v_grand_total,
      amount_paid = v_amount_paid,
      subtotal_ex_tax = v_subtotal_ex_tax,
      total_nhil = v_total_nhil,
      total_getfund = v_total_getfund,
      total_vat = v_total_vat,
      total_tax = v_total_tax
  where id = v_sale_id
  returning * into v_sale;

  return jsonb_build_object(
    'sale', to_jsonb(v_sale),
    'customer', v_customer_json,
    'updated_products', v_updated_products
  );
end;
$$;

commit;
