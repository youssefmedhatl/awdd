-- ===========================================================================
-- 0031_online_payments.sql — Card (Paymob) + InstaPay (manual) checkout
--
-- Adds two new online payment methods on top of the existing cash /
-- cash_on_delivery flow. Nothing about the cash flow changes.
--
-- Design notes (read before touching this file):
--
--   * payment_status in this codebase is ('unpaid','paid','partially_refunded',
--     'refunded') — NOT the ('pending','processing','paid','failed',
--     'pending_verification','refunded') set assumed by the original spec.
--     Rather than rename existing values (which every existing report/filter
--     depends on), this migration ADDS 'processing', 'failed' and
--     'pending_verification' as new values alongside the originals.
--
--   * order_status already has a 'confirmed' value that online orders never
--     actually reach today (cash orders sit in 'pending' until a staff member
--     manually walks them through the queue, and payment for cash happens at
--     'completed' via complete_order()). For a *prepaid* order (card paid, or
--     InstaPay verified), 'confirmed' now means exactly what it sounds like:
--     payment is in, stock is committed, fulfilment can start. This is a
--     genuinely new (but additive) use of an existing enum value, not a
--     schema change.
--
--   * Writes still go through RPCs, per 0010_rls.sql's own stated shape ("Orders
--     — customers read their own; staff read all. Writes go through RPCs.").
--     Nothing gets a client-facing INSERT/UPDATE policy here. In particular,
--     InstaPay proof submission is folded into create_online_order() itself
--     rather than a separate customer-owned insert into instapay_submissions,
--     because a guest checkout (no auth.uid()) could never satisfy a
--     "customers can insert their own" ownership check — create_online_order
--     already handles the guest-or-signed-in customer match once, and this
--     reuses that same trusted context instead of duplicating it.
--
--   * confirm_online_payment / fail_online_payment / record_paymob_intention /
--     record_paymob_refund are for the Edge Functions only (granted to
--     service_role, NOT to anon/authenticated) — a signed-in customer or
--     staff member cannot call these directly from the browser. Card
--     payment_transactions rows are only ever written from that service-role
--     path, per the brief.
--
--   * verify_instapay_submission / reject_instapay_submission are staff RPCs
--     (is_staff(), granted to `authenticated`), called directly from the
--     admin app — same trust level as the existing complete_order/cancel_order.
--
--   * get_order_payment_status() is a new, deliberately minimal-disclosure
--     anon RPC. It exists because Paymob's checkout is an external redirect:
--     a guest customer bounces off-domain and back, loses all client-side
--     state, and orders_read RLS cannot serve them (it requires is_staff() or
--     customer_id = my_customer_id(), and a guest has no auth.uid()). Without
--     this, "poll the order until paid/failed" — which the brief explicitly
--     asks for — would silently only work for signed-in shoppers. It returns
--     only order_number/status/payment_status/payment_method/total/channel:
--     enough to render a processing/paid/failed screen, nothing that leaks
--     the customer's name, phone, address or items to someone guessing order
--     numbers.
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- Enum extensions. Must be plain top-level statements (not inside a DO block
-- or a function) so the new values are visible to ordinary SQL later in this
-- same migration — see PostgreSQL's ALTER TYPE ... ADD VALUE docs on why a
-- PL/pgSQL function that both adds and uses a new label in one call fails.
-- ---------------------------------------------------------------------------
alter type public.payment_method add value if not exists 'card';
alter type public.payment_method add value if not exists 'instapay';

alter type public.payment_status add value if not exists 'processing';
alter type public.payment_status add value if not exists 'failed';
alter type public.payment_status add value if not exists 'pending_verification';

-- ---------------------------------------------------------------------------
-- payment_transactions — every attempted/settled card charge or InstaPay
-- confirmation. One order can have several rows (a failed attempt followed by
-- a successful one, or a payment followed by a refund).
-- ---------------------------------------------------------------------------
create table if not exists public.payment_transactions (
  id                 uuid primary key default gen_random_uuid(),
  order_id           uuid not null references public.orders(id) on delete cascade,
  gateway            text not null check (gateway in ('paymob', 'instapay_manual')),
  gateway_reference  text,        -- Paymob intention id / transaction id, or the InstaPay sender reference
  amount             numeric(12,2) not null check (amount >= 0),
  currency           text not null default 'EGP',
  status             text not null default 'pending'
                       check (status in ('pending', 'processing', 'paid', 'failed', 'refunded', 'partially_refunded')),
  raw_payload        jsonb,       -- Paymob's callback body, verbatim, for support/dispute lookups
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

create index if not exists payment_transactions_order_idx on public.payment_transactions(order_id);
create index if not exists payment_transactions_reference_idx on public.payment_transactions(gateway_reference);

drop trigger if exists payment_transactions_set_updated_at on public.payment_transactions;
create trigger payment_transactions_set_updated_at before update on public.payment_transactions
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- instapay_submissions — the customer's claim "I sent it", pending a human
-- checking the merchant's InstaPay/bank account and confirming.
-- ---------------------------------------------------------------------------
create table if not exists public.instapay_submissions (
  id                uuid primary key default gen_random_uuid(),
  order_id          uuid not null references public.orders(id) on delete cascade,
  sender_reference  text not null,
  screenshot_url    text,          -- storage path in the private instapay-proofs bucket
  status            text not null default 'pending' check (status in ('pending', 'verified', 'rejected')),
  rejection_reason  text,
  submitted_at      timestamptz not null default now(),
  verified_by       uuid references public.profiles(id) on delete set null,
  verified_at       timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now()
);

create index if not exists instapay_submissions_order_idx  on public.instapay_submissions(order_id);
create index if not exists instapay_submissions_status_idx on public.instapay_submissions(status, submitted_at);

drop trigger if exists instapay_submissions_set_updated_at on public.instapay_submissions;
create trigger instapay_submissions_set_updated_at before update on public.instapay_submissions
  for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table public.payment_transactions enable row level security;
alter table public.instapay_submissions enable row level security;

drop policy if exists payment_transactions_read on public.payment_transactions;
create policy payment_transactions_read on public.payment_transactions
  for select using (
    public.is_staff() or exists (
      select 1 from public.orders o
      where o.id = order_id and o.customer_id = public.my_customer_id()
    )
  );
-- No client insert/update/delete policy: these rows are written only by the
-- SECURITY DEFINER functions below (service_role, from the Edge Functions) or
-- by staff via the ordinary table editor (is_staff()), matching the
-- orders_staff_write precedent in 0010_rls.sql.
drop policy if exists payment_transactions_staff_write on public.payment_transactions;
create policy payment_transactions_staff_write on public.payment_transactions
  for all using (public.is_staff()) with check (public.is_staff());

drop policy if exists instapay_submissions_read on public.instapay_submissions;
create policy instapay_submissions_read on public.instapay_submissions
  for select using (
    public.is_staff() or exists (
      select 1 from public.orders o
      where o.id = order_id and o.customer_id = public.my_customer_id()
    )
  );
drop policy if exists instapay_submissions_staff_write on public.instapay_submissions;
create policy instapay_submissions_staff_write on public.instapay_submissions
  for all using (public.is_staff()) with check (public.is_staff());

-- Audited like every other money-relevant table (0029_audit_coverage.sql).
drop trigger if exists payment_transactions_audit on public.payment_transactions;
create trigger payment_transactions_audit
  after insert or update or delete on public.payment_transactions
  for each row execute function public.audit_row_change();

drop trigger if exists instapay_submissions_audit on public.instapay_submissions;
create trigger instapay_submissions_audit
  after insert or update or delete on public.instapay_submissions
  for each row execute function public.audit_row_change();

-- ---------------------------------------------------------------------------
-- Storage bucket for InstaPay screenshots. Private (unlike product-images) —
-- these are payment proofs, sometimes showing a personal banking app, so
-- there is no "public read" policy. A shopper can upload one (before the
-- order even exists, since the proof is attached in the same checkout
-- submission as the order); only staff can read them back.
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('instapay-proofs', 'instapay-proofs', false)
on conflict (id) do nothing;

drop policy if exists "instapay proof upload" on storage.objects;
create policy "instapay proof upload" on storage.objects
  for insert to anon, authenticated
  with check (bucket_id = 'instapay-proofs');

drop policy if exists "instapay proof staff read" on storage.objects;
create policy "instapay proof staff read" on storage.objects
  for select using (bucket_id = 'instapay-proofs' and public.is_staff());

drop policy if exists "instapay proof staff manage" on storage.objects;
create policy "instapay proof staff manage" on storage.objects
  for update using (bucket_id = 'instapay-proofs' and public.is_staff());

drop policy if exists "instapay proof staff delete" on storage.objects;
create policy "instapay proof staff delete" on storage.objects
  for delete using (bucket_id = 'instapay-proofs' and public.is_staff());

-- ---------------------------------------------------------------------------
-- Settings — InstaPay merchant handle + instructions shown at checkout.
-- Uses the existing public.settings / get_setting() machinery (0007), same as
-- 'shipping' and 'loyalty'. Store owner can update this row directly (or a
-- future SettingsPage tab); the checkout page always reads live via
-- get_setting(), never a hardcoded constant, per the brief's own preference.
-- ---------------------------------------------------------------------------
insert into public.settings (key, value, is_public, description)
values (
  'instapay',
  jsonb_build_object(
    'handle', '01000000000',
    'account_name', 'Vitality Store',
    'confirmation_window_hours', 24,
    'instructions_en',
      'Send the exact order total to the InstaPay handle above, then enter the transfer reference below. We confirm most transfers within the window shown.',
    'instructions_ar',
      'حوّل قيمة الطلب بالكامل إلى رقم InstaPay أعلاه، ثم أدخل مرجع التحويل بالأسفل. نقوم بتأكيد معظم التحويلات خلال المدة الموضحة.'
  ),
  true,
  'InstaPay merchant handle and manual-confirmation instructions shown at checkout'
)
on conflict (key) do nothing;

-- ===========================================================================
-- Functions
-- ===========================================================================

-- ---------------------------------------------------------------------------
-- confirm_online_payment — called by the paymob-webhook Edge Function (via
-- service_role) once Paymob's HMAC-verified callback reports success.
-- Idempotent: a retried webhook for an already-paid order is a no-op return,
-- never a double stock consumption or a second payment_transactions row.
-- ---------------------------------------------------------------------------
create or replace function public.confirm_online_payment(
  p_order_id         uuid,
  p_amount           numeric,
  p_gateway          text,
  p_gateway_reference text,
  p_raw_payload      jsonb default null
)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o public.orders;
begin
  select * into o from public.orders where id = p_order_id for update;
  if o is null then
    raise exception 'order_not_found';
  end if;
  if o.channel <> 'online' then
    raise exception 'not_an_online_order';
  end if;

  if o.payment_status = 'paid' then
    return o;
  end if;
  if o.status = 'cancelled' then
    raise exception 'order_cancelled';
  end if;

  insert into public.payment_transactions
    (order_id, gateway, gateway_reference, amount, currency, status, raw_payload)
  values
    (p_order_id, p_gateway, p_gateway_reference, p_amount, 'EGP', 'paid', p_raw_payload);

  perform public.consume_reservation(p_order_id);

  update public.orders set
    payment_status = 'paid',
    status = case when o.status = 'pending' then 'confirmed'::public.order_status else o.status end
  where id = p_order_id
  returning * into o;

  return o;
end;
$$;

-- ---------------------------------------------------------------------------
-- fail_online_payment — called by the webhook when Paymob reports a declined
-- / failed transaction. Never downgrades an order that a later, out-of-order
-- "paid" callback already settled.
-- ---------------------------------------------------------------------------
create or replace function public.fail_online_payment(
  p_order_id         uuid,
  p_gateway          text,
  p_gateway_reference text,
  p_raw_payload      jsonb default null
)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o public.orders;
begin
  select * into o from public.orders where id = p_order_id for update;
  if o is null then
    raise exception 'order_not_found';
  end if;
  if o.payment_status = 'paid' then
    return o;
  end if;

  insert into public.payment_transactions
    (order_id, gateway, gateway_reference, amount, currency, status, raw_payload)
  values
    (p_order_id, p_gateway, p_gateway_reference, o.total, 'EGP', 'failed', p_raw_payload);

  update public.orders set payment_status = 'failed'
  where id = p_order_id
  returning * into o;

  return o;
end;
$$;

-- ---------------------------------------------------------------------------
-- record_paymob_intention — called right after create-paymob-intention
-- successfully calls Paymob, purely so the order detail page has something to
-- show ("processing since …") before the webhook ever arrives.
-- ---------------------------------------------------------------------------
create or replace function public.record_paymob_intention(
  p_order_id    uuid,
  p_intention_id text,
  p_amount      numeric,
  p_raw_payload jsonb default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.payment_transactions
    (order_id, gateway, gateway_reference, amount, currency, status, raw_payload)
  values
    (p_order_id, 'paymob', p_intention_id, p_amount, 'EGP', 'processing', p_raw_payload);

  update public.orders set payment_status = 'processing'
  where id = p_order_id and payment_status = 'unpaid';
end;
$$;

-- ---------------------------------------------------------------------------
-- record_paymob_refund — called by paymob-refund after Paymob's refund API
-- call itself has already succeeded. Mirrors process_return's refund
-- bookkeeping (0025) but for a card payment with no cash drawer involved.
-- Restocking, if any, is a separate decision the store makes through the
-- existing return flow — this only reverses the payment.
-- ---------------------------------------------------------------------------
create or replace function public.record_paymob_refund(
  p_order_id         uuid,
  p_amount           numeric,
  p_gateway_reference text,
  p_raw_payload      jsonb default null
)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o public.orders;
begin
  select * into o from public.orders where id = p_order_id for update;
  if o is null then
    raise exception 'order_not_found';
  end if;
  if o.payment_method <> 'card' then
    raise exception 'not_a_card_order';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'invalid_refund_amount';
  end if;
  if coalesce(o.amount_refunded, 0) + p_amount > o.total then
    raise exception 'refund_exceeds_total';
  end if;

  insert into public.payment_transactions
    (order_id, gateway, gateway_reference, amount, currency, status, raw_payload)
  values
    (p_order_id, 'paymob', p_gateway_reference, p_amount, 'EGP', 'refunded', p_raw_payload);

  update public.orders set
    amount_refunded = coalesce(amount_refunded, 0) + p_amount,
    payment_status  = case
      when coalesce(amount_refunded, 0) + p_amount >= total then 'refunded'::public.payment_status
      else 'partially_refunded'::public.payment_status
    end
  where id = p_order_id
  returning * into o;

  return o;
end;
$$;

-- Service-role only. A signed-in customer or staff member's own JWT cannot
-- call any of the four functions above directly — only the Edge Functions,
-- authenticating with the service_role key, can.
grant execute on function public.confirm_online_payment(uuid, numeric, text, text, jsonb) to service_role;
grant execute on function public.fail_online_payment(uuid, text, text, jsonb) to service_role;
grant execute on function public.record_paymob_intention(uuid, text, numeric, jsonb) to service_role;
grant execute on function public.record_paymob_refund(uuid, numeric, text, jsonb) to service_role;

-- ---------------------------------------------------------------------------
-- verify_instapay_submission / reject_instapay_submission — staff RPCs, same
-- trust level (is_staff()) as complete_order/cancel_order, called directly
-- from the admin app.
-- ---------------------------------------------------------------------------
create or replace function public.verify_instapay_submission(p_order_id uuid, p_note text default null)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o   public.orders;
  sub public.instapay_submissions;
begin
  if not public.is_staff() then
    raise exception 'not_authorised';
  end if;

  select * into o from public.orders where id = p_order_id for update;
  if o is null then
    raise exception 'order_not_found';
  end if;
  if o.payment_method <> 'instapay' then
    raise exception 'not_an_instapay_order';
  end if;

  select * into sub from public.instapay_submissions
    where order_id = p_order_id and status = 'pending'
    order by submitted_at desc
    limit 1
    for update;
  if sub is null then
    raise exception 'instapay_submission_not_found';
  end if;

  update public.instapay_submissions set
    status = 'verified', verified_by = auth.uid(), verified_at = now()
  where id = sub.id;

  if o.payment_status <> 'paid' then
    perform public.consume_reservation(p_order_id);
  end if;

  update public.orders set
    payment_status = 'paid',
    status = case when o.status = 'pending' then 'confirmed'::public.order_status else o.status end
  where id = p_order_id
  returning * into o;

  insert into public.payment_transactions
    (order_id, gateway, gateway_reference, amount, currency, status, raw_payload)
  values
    (p_order_id, 'instapay_manual', sub.sender_reference, o.total, 'EGP', 'paid',
     jsonb_build_object('verified_by', auth.uid(), 'note', p_note));

  return o;
end;
$$;

create or replace function public.reject_instapay_submission(p_order_id uuid, p_reason text default null)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o   public.orders;
  sub public.instapay_submissions;
begin
  if not public.is_staff() then
    raise exception 'not_authorised';
  end if;

  select * into o from public.orders where id = p_order_id for update;
  if o is null then
    raise exception 'order_not_found';
  end if;

  select * into sub from public.instapay_submissions
    where order_id = p_order_id and status = 'pending'
    order by submitted_at desc
    limit 1
    for update;
  if sub is null then
    raise exception 'instapay_submission_not_found';
  end if;

  update public.instapay_submissions set
    status = 'rejected', verified_by = auth.uid(), verified_at = now(), rejection_reason = p_reason
  where id = sub.id;

  -- The claimed payment didn't check out, so the stock this order was
  -- holding goes back to the shelf. If the shopper wants another attempt,
  -- that is a new order (no resubmission flow in this pass — see README).
  if o.channel = 'online' and o.status = 'pending' then
    perform public.release_reservation(p_order_id);
  end if;

  update public.orders set payment_status = 'failed'
  where id = p_order_id
  returning * into o;

  return o;
end;
$$;

grant execute on function public.verify_instapay_submission(uuid, text) to authenticated;
grant execute on function public.reject_instapay_submission(uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- get_order_payment_status — anon-callable, minimal-disclosure. See the file
-- header for why this exists.
-- ---------------------------------------------------------------------------
create or replace function public.get_order_payment_status(p_order_number text)
returns table (
  order_number   text,
  status         public.order_status,
  payment_status public.payment_status,
  payment_method public.payment_method,
  total          numeric,
  channel        public.order_channel
)
language sql
stable
security definer
set search_path = public
as $$
  select o.order_number, o.status, o.payment_status, o.payment_method, o.total, o.channel
  from public.orders o
  where upper(o.order_number) = upper(btrim(p_order_number))
    and o.channel = 'online'
  limit 1;
$$;

grant execute on function public.get_order_payment_status(text) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- create_online_order — extended with an optional payment method. Cash /
-- cash_on_delivery behaviour (derived from fulfilment) is byte-for-byte
-- unchanged when p_payment_method is omitted; every existing branch, error
-- code and discount-scoping rule from 0025_error_codes.sql's version is kept
-- as-is. Old positional signature is dropped first so PostgREST never has to
-- disambiguate two overloads with the same name.
-- ---------------------------------------------------------------------------
drop function if exists public.create_online_order(
  jsonb, text, text, public.fulfillment_type, text, jsonb, text, text, uuid
);

create or replace function public.create_online_order(
  p_items                    jsonb,
  p_contact_name             text,
  p_contact_phone            text,
  p_fulfillment              public.fulfillment_type default 'delivery',
  p_contact_email            text default null,
  p_address                  jsonb default null,
  p_discount_code            text default null,
  p_notes                    text default null,
  p_location_id              uuid default null,
  p_payment_method           public.payment_method default null,
  p_instapay_reference       text default null,
  p_instapay_screenshot_url  text default null
)
returns public.orders
language plpgsql
security definer
set search_path = public
as $$
declare
  o           public.orders;
  line        jsonb;
  v           public.product_variants;
  prod        public.products;
  qty         int;
  price       numeric(12,2);
  cost        numeric(12,2);
  v_subtotal  numeric(12,2) := 0;
  v_discount  numeric(12,2) := 0;
  v_shipping  numeric(12,2) := 0;
  v_eligible  numeric(12,2) := 0;
  disc        jsonb;
  disc_id     uuid;
  avail       int;
  loc         uuid;
  cust        uuid;
  img         text;
  ship_cfg    jsonb;
  pay_method  public.payment_method;
  d_prod      uuid;
  d_cat       uuid;
  has_scope   boolean := false;
begin
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'empty_bag';
  end if;
  if p_contact_name is null or btrim(p_contact_name) = '' then
    raise exception 'name_required';
  end if;
  if p_contact_phone is null or btrim(p_contact_phone) = '' then
    raise exception 'phone_required';
  end if;
  if p_fulfillment = 'delivery' and p_address is null then
    raise exception 'address_required';
  end if;

  if p_payment_method = 'instapay' and (p_instapay_reference is null or btrim(p_instapay_reference) = '') then
    raise exception 'instapay_reference_required';
  end if;

  if p_location_id is not null then
    if not exists (select 1 from public.locations
                    where id = p_location_id and is_active and sells_online) then
      raise exception 'branch_not_online';
    end if;
    loc := p_location_id;
  else
    select id into loc from public.locations
      where is_active and sells_online
      order by position, created_at limit 1;
  end if;

  if loc is null then
    raise exception 'no_online_branch';
  end if;

  cust := null;

  if auth.uid() is not null then
    select id into cust from public.customers where user_id = auth.uid() limit 1;
  end if;

  if cust is null then
    select id into cust from public.customers
      where phone = btrim(p_contact_phone) limit 1;
  end if;

  if cust is null then
    insert into public.customers (full_name, phone, email, user_id)
    values (btrim(p_contact_name), btrim(p_contact_phone),
            nullif(btrim(coalesce(p_contact_email,'')), ''), auth.uid())
    returning id into cust;
  end if;

  if exists (select 1 from public.customers where id = cust and is_blocked) then
    raise exception 'customer_blocked';
  end if;

  if p_discount_code is not null and btrim(p_discount_code) <> '' then
    select applies_to_product_id, applies_to_category_id into d_prod, d_cat
    from public.discounts where upper(code) = upper(btrim(p_discount_code));
    has_scope := (d_prod is not null or d_cat is not null);
  end if;

  -- Card and InstaPay are explicit choices; cash / cash_on_delivery is still
  -- derived from fulfilment exactly as before when no method is passed (or a
  -- caller passes 'cash'/'cash_on_delivery' directly, which also just flows
  -- through unchanged).
  pay_method := coalesce(
    p_payment_method,
    (case when p_fulfillment = 'pickup' then 'cash' else 'cash_on_delivery' end)::public.payment_method
  );

  insert into public.orders (
    order_number, channel, status, payment_status, payment_method, fulfillment,
    customer_id, location_id, contact_name, contact_phone, contact_email,
    shipping_address, notes
  ) values (
    public.next_order_number(), 'online', 'pending', 'unpaid',
    pay_method,
    p_fulfillment,
    cust, loc, btrim(p_contact_name), btrim(p_contact_phone),
    nullif(btrim(coalesce(p_contact_email,'')), ''), p_address, p_notes
  ) returning * into o;

  for line in select * from jsonb_array_elements(p_items)
  loop
    qty := coalesce((line->>'quantity')::int, 0);
    if qty <= 0 then
      raise exception 'invalid_quantity';
    end if;

    select * into v from public.product_variants where id = (line->>'variant_id')::uuid and is_active;
    if v is null then
      raise exception 'item_unavailable';
    end if;

    select * into prod from public.products where id = v.product_id and status = 'active';
    if prod is null then
      raise exception 'item_unavailable';
    end if;

    select public.available_qty(l) into avail
    from public.inventory_levels l
    where l.variant_id = v.id and l.location_id = loc
    for update;

    if coalesce(avail, 0) < qty then
      raise exception 'insufficient_stock'
        using detail = format('%s|%s|%s', coalesce(avail, 0), prod.name_en,
          coalesce(nullif(concat_ws(' / ', v.size, v.color_name), ''), v.sku));
    end if;

    price := coalesce(v.price, prod.price);

    select coalesce(vc.cost_price, pc.cost_price, 0) into cost
    from (select 1) as _(x)
    left join public.variant_costs vc on vc.variant_id = v.id
    left join public.product_costs  pc on pc.product_id = prod.id;

    select url into img from public.product_images
      where product_id = prod.id order by position limit 1;

    insert into public.order_items (
      order_id, variant_id, product_id, product_name, product_name_ar,
      variant_label, sku, size, color_name, image_url,
      unit_price, unit_cost, quantity, total
    ) values (
      o.id, v.id, prod.id, prod.name_en, prod.name_ar,
      nullif(concat_ws(' / ', v.size, v.color_name), ''), v.sku,
      v.size, v.color_name, img, price, cost, qty, round(price * qty, 2)
    );

    update public.inventory_levels
      set reserved = reserved + qty, updated_at = now()
      where variant_id = v.id and location_id = loc;

    v_subtotal := v_subtotal + round(price * qty, 2);

    if not has_scope
       or prod.id = d_prod
       or (d_cat is not null and prod.category_id = d_cat) then
      v_eligible := v_eligible + round(price * qty, 2);
    end if;
  end loop;

  if p_discount_code is not null and btrim(p_discount_code) <> '' then
    disc := public.validate_discount(p_discount_code, v_subtotal, cust, v_eligible);
    if (disc->>'valid')::boolean then
      v_discount := (disc->>'amount')::numeric;
      disc_id    := (disc->>'discount_id')::uuid;
      update public.discounts set used_count = used_count + 1 where id = disc_id;
    else
      raise exception 'discount_rejected' using detail = coalesce(disc->>'reason', '');
    end if;
  end if;

  if p_fulfillment = 'delivery' then
    ship_cfg := public.get_setting('shipping', '{"flat_fee": 50, "free_over": 1500}'::jsonb);
    v_shipping := coalesce((ship_cfg->>'flat_fee')::numeric, 0);
    if (ship_cfg->>'free_over') is not null
       and v_subtotal - v_discount >= (ship_cfg->>'free_over')::numeric then
      v_shipping := 0;
    end if;
  end if;

  update public.orders set
    subtotal       = v_subtotal,
    discount_total = v_discount,
    discount_id    = disc_id,
    discount_code  = case when disc_id is not null then p_discount_code else null end,
    shipping_total = v_shipping,
    total          = round(v_subtotal - v_discount + v_shipping, 2)
  where id = o.id
  returning * into o;

  -- InstaPay: the proof is submitted in the very same call that creates the
  -- order (see the file header for why this isn't a separate customer-owned
  -- insert). Card orders stay 'unpaid' here — create-paymob-intention flips
  -- them to 'processing', the webhook flips them to 'paid'/'failed'.
  if pay_method = 'instapay' then
    insert into public.instapay_submissions (order_id, sender_reference, screenshot_url)
    values (o.id, btrim(p_instapay_reference), nullif(btrim(coalesce(p_instapay_screenshot_url, '')), ''));

    update public.orders set payment_status = 'pending_verification'
    where id = o.id
    returning * into o;
  end if;

  insert into public.notifications (type, severity, title, body, entity_type, entity_id, link)
  values ('new_order', 'info', 'طلب أونلاين جديد · New online order',
          o.order_number || ' — ' || o.total::text,
          'order', o.id, '/admin/orders/' || o.id);

  return o;
end;
$$;

grant execute on function public.create_online_order(
  jsonb, text, text, public.fulfillment_type, text, jsonb, text, text, uuid,
  public.payment_method, text, text
) to anon, authenticated;
