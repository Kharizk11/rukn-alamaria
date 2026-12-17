-- ركن العمارية 13.31: قطع لحم موزونة جاهزة — كل قطعة وزنها مكتوب عليها
-- العميل يختار قطعة بعينها وتُحجز ذريًا داخل rukn_place_order (قفل صف القطعة)،
-- فلا تُباع القطعة مرتين. لا وزن تقريبي ولا كتابة وزن من العميل.
-- أسعار الكيلو جملة للمطاعم/التجار وتجزئة للأفراد كما هي في rukn_products.
-- يُنفَّذ بعد 008/009/012. قابل لإعادة التشغيل.
begin;

create table if not exists public.rukn_meat_pieces (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.rukn_products(id) on delete restrict,
  weight_kg numeric(12,3) not null check (weight_kg > 0 and weight_kg <= 1000),
  status text not null default 'available' check (status in ('available','reserved','sold')),
  order_id uuid references public.rukn_orders(id) on delete set null,
  batch text,
  expiry_date date,
  reserved_at timestamptz,
  created_at timestamptz not null default now(),
  check ((status = 'available' and order_id is null) or status <> 'available')
);
create index if not exists rukn_meat_pieces_product_status_idx
  on public.rukn_meat_pieces(product_id, status, weight_kg);
create index if not exists rukn_meat_pieces_order_idx
  on public.rukn_meat_pieces(order_id) where order_id is not null;

alter table public.rukn_order_items
  add column if not exists meat_piece_id uuid references public.rukn_meat_pieces(id) on delete set null;
create unique index if not exists rukn_order_items_meat_piece_uidx
  on public.rukn_order_items(meat_piece_id) where meat_piece_id is not null;

alter table public.rukn_meat_pieces enable row level security;
drop policy if exists rukn_meat_pieces_staff_all on public.rukn_meat_pieces;
create policy rukn_meat_pieces_staff_all on public.rukn_meat_pieces
  for all to authenticated
  using (public.rukn_is_staff()) with check (public.rukn_is_staff());
revoke all on public.rukn_meat_pieces from public, anon;
grant select, insert, update, delete on public.rukn_meat_pieces to authenticated;
grant all on public.rukn_meat_pieces to service_role;

-- العميل يرى القطع المتاحة فقط (بلا أسعار جملة؛ السعر من rukn_catalog حسب نوعه)
create or replace view public.rukn_meat_pieces_available
with (security_invoker = false) as
select mp.id, mp.product_id, p.code as product_code, mp.weight_kg,
       mp.status, mp.batch, mp.expiry_date
  from public.rukn_meat_pieces mp
  join public.rukn_products p on p.id = mp.product_id
 where mp.status = 'available' and p.active and p.sell_unit = 'kg';
revoke all on public.rukn_meat_pieces_available from public;
grant select on public.rukn_meat_pieces_available to anon, authenticated, service_role;

-- إضافة قطعة تزيد مخزون الكيلو بوزنها، وحذف قطعة متاحة ينقصه — مرة واحدة لكل حدث
create or replace function public.rukn_meat_piece_stock_sync()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.rukn_products set stock_pieces = stock_pieces + new.weight_kg
     where id = new.product_id;
    return new;
  elsif tg_op = 'DELETE' then
    if old.status = 'available' then
      update public.rukn_products
         set stock_pieces = greatest(0, stock_pieces - old.weight_kg)
       where id = old.product_id;
    end if;
    return old;
  end if;
  return null;
end $$;
drop trigger if exists rukn_meat_pieces_stock_sync on public.rukn_meat_pieces;
create trigger rukn_meat_pieces_stock_sync
  after insert or delete on public.rukn_meat_pieces
  for each row execute function public.rukn_meat_piece_stock_sync();

create or replace function public.rukn_place_order(
  p_items jsonb,
  p_customer jsonb,
  p_idempotency_key text,
  p_delivery text default 'delivery',
  p_branch uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role          text := public.rukn_my_role();
  v_uid           uuid := auth.uid();
  v_price_type    text;
  v_customer_type text;
  v_name          text := nullif(btrim(coalesce(p_customer ->> 'name', '')), '');
  v_phone         text := nullif(btrim(coalesce(p_customer ->> 'phone', '')), '');
  v_payment       text := coalesce(nullif(p_customer ->> 'payment_method', ''), 'cash');
  v_delivery      text := coalesce(nullif(btrim(coalesce(p_delivery, '')), ''), 'delivery');
  v_branch        uuid := p_branch;
  v_existing      public.rukn_orders%rowtype;
  v_order_id      uuid;
  v_subtotal      numeric(12,2) := 0;
  v_vat_rate      numeric := 0.15;
  v_vat_included  boolean := true;
  v_vat_amount    numeric(12,2) := 0;
  v_delivery_fee  numeric(12,2) := 0;
  v_free_threshold numeric := 0;
  v_min_order     numeric := 0;
  v_total         numeric(12,2) := 0;
  v_setting       jsonb;
  rec             record;
  v_product       public.rukn_products%rowtype;
  v_qty_pieces    numeric;
  v_unit_price    numeric(12,2);
  v_line_total    numeric(12,2);
  v_discount      numeric(12,2) := 0;
  v_free_shipping boolean := false;
  v_applied       jsonb := '[]'::jsonb;
  v_net_subtotal  numeric(12,2) := 0;
  v_piece         public.rukn_meat_pieces%rowtype;
begin
  -- ---- Validate envelope -------------------------------------------------
  if p_idempotency_key is null or length(btrim(p_idempotency_key)) < 8 then
    raise exception 'مفتاح عدم التكرار مطلوب (idempotency_key)' using errcode = '22023';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) = 0 or jsonb_array_length(p_items) > 100 then
    raise exception 'سلة الطلب فارغة أو غير صالحة' using errcode = '22023';
  end if;
  if v_name is null or v_phone is null then
    raise exception 'الاسم ورقم الجوال مطلوبان' using errcode = '22023';
  end if;
  if v_delivery not in ('delivery', 'pickup') then
    raise exception 'طريقة الاستلام غير صالحة' using errcode = '22023';
  end if;
  if v_payment not in ('cash', 'card_on_delivery', 'bank_transfer', 'online') then
    raise exception 'طريقة الدفع غير صالحة' using errcode = '22023';
  end if;
  if v_delivery = 'delivery'
     and nullif(btrim(coalesce(p_customer ->> 'address', '')), '') is null then
    raise exception 'العنوان مطلوب للتوصيل' using errcode = '22023';
  end if;

  -- Serialize concurrent retries carrying the same idempotency key.
  perform pg_advisory_xact_lock(hashtextextended(btrim(p_idempotency_key), 0));

  -- ---- Idempotent replay ---------------------------------------------------
  select * into v_existing
  from public.rukn_orders
  where idempotency_key = btrim(p_idempotency_key);
  if found then
    if v_existing.customer_id is not null and v_uid is not null
       and v_existing.customer_id <> v_uid
       and coalesce(v_role, '') not in ('owner', 'admin', 'staff') then
      raise exception 'مفتاح الطلب مستخدم لحساب آخر' using errcode = '42501';
    end if;
    return public.rukn_order_json(v_existing.id, true);
  end if;

  -- ---- Settings ------------------------------------------------------------
  select value into v_setting from public.rukn_settings where key = 'store_open';
  if v_setting is not null and (v_setting #>> '{}')::boolean is false
     and coalesce(v_role, '') not in ('owner', 'admin', 'staff') then
    raise exception 'المتجر مغلق حاليًا ولا يستقبل طلبات' using errcode = 'P0001';
  end if;

  select value into v_setting from public.rukn_settings where key = 'allow_guest_orders';
  if v_uid is null and v_setting is not null
     and (v_setting #>> '{}')::boolean is false then
    raise exception 'طلبات الزوار غير مفعّلة، سجّل الدخول أولًا' using errcode = '42501';
  end if;

  select value into v_setting from public.rukn_settings where key = 'vat_rate';
  if v_setting is not null then v_vat_rate := (v_setting #>> '{}')::numeric; end if;
  select value into v_setting from public.rukn_settings where key = 'vat_included';
  if v_setting is not null then v_vat_included := (v_setting #>> '{}')::boolean; end if;
  select value into v_setting from public.rukn_settings where key = 'delivery_fee';
  if v_setting is not null then v_delivery_fee := (v_setting #>> '{}')::numeric; end if;
  select value into v_setting from public.rukn_settings where key = 'free_delivery_threshold';
  if v_setting is not null then v_free_threshold := (v_setting #>> '{}')::numeric; end if;
  select value into v_setting from public.rukn_settings where key = 'min_order_amount';
  if v_setting is not null then v_min_order := (v_setting #>> '{}')::numeric; end if;

  -- ---- Who is buying / which price column ----------------------------------
  if coalesce(v_role, '') in ('wholesale', 'staff', 'admin', 'owner') then
    v_price_type := 'wholesale';
  else
    v_price_type := 'retail';
  end if;
  v_customer_type := case
    when v_uid is null then 'guest'
    when v_role = 'wholesale' then 'wholesale'
    else 'retail'
  end;

  -- ---- Branch ----------------------------------------------------------------
  if v_branch is not null then
    if not exists (select 1 from public.rukn_branches b
                   where b.id = v_branch and b.active) then
      raise exception 'الفرع المختار غير متاح' using errcode = '22023';
    end if;
  else
    select b.id into v_branch
    from public.rukn_branches b
    where b.active
    order by b.is_main desc, b.sort_order, b.created_at
    limit 1;
  end if;

  -- Signed-in caller without a profile yet (e.g. auth trigger dropped in a
  -- shared project): create the default retail profile so the FK holds.
  -- The guard trigger forces role=retail here; no escalation is possible.
  if v_uid is not null then
    insert into public.rukn_profiles (id, role, name, phone)
    values (v_uid, 'retail', v_name, v_phone)
    on conflict (id) do nothing;
  end if;

  -- ---- Create order shell (totals filled after lines; failure rolls back) ---
  insert into public.rukn_orders (
    customer_id, customer_type, customer_name, customer_phone, customer_email,
    address, notes, branch_id, delivery_method, payment_method,
    vat_rate, vat_included, idempotency_key
  ) values (
    v_uid, v_customer_type, v_name, v_phone,
    nullif(btrim(coalesce(p_customer ->> 'email', '')), ''),
    nullif(btrim(coalesce(p_customer ->> 'address', '')), ''),
    nullif(btrim(coalesce(p_customer ->> 'notes', '')), ''),
    v_branch, v_delivery, v_payment,
    v_vat_rate, v_vat_included, btrim(p_idempotency_key)
  )
  returning id into v_order_id;

  -- ---- Lines: merge duplicates, lock in product_id order, price from DB -----
  for rec in
    select
      coalesce(x.product_id, x.id) as product_id,
      lower(coalesce(nullif(x.unit, ''), 'piece')) as unit,
      sum(coalesce(x.qty, x.quantity)) as qty,
      x.piece_id as piece_id
    from jsonb_to_recordset(p_items)
      as x(product_id uuid, id uuid, unit text, qty numeric, quantity numeric, piece_id uuid)
    group by coalesce(x.product_id, x.id),
             lower(coalesce(nullif(x.unit, ''), 'piece')), x.piece_id
    order by coalesce(x.product_id, x.id),
             lower(coalesce(nullif(x.unit, ''), 'piece')), x.piece_id
  loop
    if rec.product_id is null or rec.qty is null or rec.qty <= 0 or rec.qty > 100000 then
      raise exception 'بند غير صالح في السلة' using errcode = '22023';
    end if;
    if rec.unit not in ('piece', 'carton', 'kg') then
      raise exception 'وحدة بيع غير صالحة: %', rec.unit using errcode = '22023';
    end if;

    select * into v_product
    from public.rukn_products
    where id = rec.product_id
    for update;

    if not found or not v_product.active then
      raise exception 'منتج غير متاح في السلة' using errcode = 'P0001';
    end if;
    if v_product.availability <> 'available' then
      raise exception 'المنتج غير متوفر حاليًا: %', v_product.name_ar using errcode = 'P0001';
    end if;
    if v_product.sell_unit <> 'both' and v_product.sell_unit <> rec.unit then
      raise exception 'المنتج لا يُباع بهذه الوحدة: %', v_product.name_ar using errcode = '22023';
    end if;
    if rec.unit = 'kg' then
      if rec.piece_id is null then
        raise exception 'اختر قطعة موزونة بعينها لمنتج: %', v_product.name_ar using errcode = '22023';
      end if;
      select * into v_piece from public.rukn_meat_pieces
       where id = rec.piece_id for update;
      if not found or v_piece.product_id <> v_product.id then
        raise exception 'القطعة المختارة لا تخص هذا المنتج: %', v_product.name_ar using errcode = '22023';
      end if;
      if v_piece.status <> 'available' then
        raise exception 'هذه القطعة حُجزت لعميل آخر: %', v_product.name_ar using errcode = 'P0001';
      end if;
      if rec.qty <> v_piece.weight_kg then
        raise exception 'وزن القطعة ثابت كما هو مكتوب عليها: %', v_piece.weight_kg using errcode = '22023';
      end if;
    elsif rec.piece_id is not null then
      raise exception 'القطع الموزونة لمنتجات الكيلو فقط' using errcode = '22023';
    end if;
    if v_branch is not null and v_product.branch_id is not null
       and v_product.branch_id <> v_branch then
      raise exception 'المنتج غير متاح في هذا الفرع: %', v_product.name_ar using errcode = 'P0001';
    end if;

    v_qty_pieces := rec.qty * case when rec.unit = 'carton'
                                   then v_product.pieces_per_carton else 1 end;
    if v_product.stock_pieces < v_qty_pieces then
      raise exception 'المخزون لا يكفي للمنتج: % (المتاح % حبة)',
        v_product.name_ar, v_product.stock_pieces using errcode = 'P0001';
    end if;

    v_unit_price := case
      when rec.unit in ('piece','kg') and v_price_type = 'wholesale' then v_product.price_piece_wholesale
      when rec.unit in ('piece','kg') then v_product.price_piece_retail
      when rec.unit = 'carton' and v_price_type = 'wholesale' then v_product.price_carton_wholesale
      else v_product.price_carton_retail
    end;
    if v_unit_price is null or v_unit_price <= 0 then
      raise exception 'المنتج غير مسعّر بهذه الوحدة: %', v_product.name_ar using errcode = 'P0001';
    end if;

    v_line_total := round(v_unit_price * rec.qty, 2);
    v_subtotal := v_subtotal + v_line_total;

    update public.rukn_products
    set stock_pieces = stock_pieces - v_qty_pieces
    where id = v_product.id;

    insert into public.rukn_order_items (
      order_id, product_id, product_code, product_name_ar, unit, qty,
      pieces_per_carton, qty_pieces, price_type, unit_price, line_total,
      meat_piece_id, actual_qty
    ) values (
      v_order_id, v_product.id, v_product.code, v_product.name_ar, rec.unit,
      rec.qty, v_product.pieces_per_carton, v_qty_pieces, v_price_type,
      v_unit_price, v_line_total,
      case when rec.unit = 'kg' then rec.piece_id else null end,
      case when rec.unit = 'kg' then rec.qty else null end
    );
    if rec.unit = 'kg' then
      update public.rukn_meat_pieces
         set status = 'reserved', order_id = v_order_id, reserved_at = now()
       where id = rec.piece_id and status = 'available';
      if not found then
        raise exception 'هذه القطعة حُجزت لعميل آخر: %', v_product.name_ar using errcode = 'P0001';
      end if;
    end if;

    insert into public.rukn_inventory_movements (
      product_id, branch_id, order_id, movement_type, qty_pieces,
      stock_before, stock_after, reason, created_by
    ) values (
      v_product.id, v_branch, v_order_id, 'sale', -v_qty_pieces,
      v_product.stock_pieces, v_product.stock_pieces - v_qty_pieces,
      'بيع - طلب', v_uid
    );
  end loop;

  if v_subtotal <= 0 then
    raise exception 'سلة الطلب فارغة أو غير صالحة' using errcode = '22023';
  end if;
  -- ---- Offers: server-side discount, same logic as client 13.7 --------------
  select d.discount, d.free_shipping, d.applied
    into v_discount, v_free_shipping, v_applied
  from public.rukn_offer_discount(v_order_id, v_subtotal, v_price_type) d;
  v_discount := coalesce(v_discount,0);
  v_net_subtotal := round(v_subtotal - v_discount, 2);

  if v_min_order > 0 and v_net_subtotal < v_min_order then
    raise exception 'الحد الأدنى للطلب % ريال', v_min_order using errcode = 'P0001';
  end if;

  -- ---- Totals (VAT after discount) -------------------------------------------
  if v_delivery = 'pickup' then
    v_delivery_fee := 0;
  elsif v_free_shipping then
    v_delivery_fee := 0;
  elsif v_free_threshold > 0 and v_net_subtotal >= v_free_threshold then
    v_delivery_fee := 0;
  end if;

  if v_vat_included then
    v_vat_amount := case when v_vat_rate > 0
                         then round(v_net_subtotal - v_net_subtotal / (1 + v_vat_rate), 2)
                         else 0 end;
    v_total := v_net_subtotal + v_delivery_fee;
  else
    v_vat_amount := round(v_net_subtotal * v_vat_rate, 2);
    v_total := v_net_subtotal + v_vat_amount + v_delivery_fee;
  end if;

  update public.rukn_orders
  set subtotal = v_subtotal,
      discount_total = v_discount,
      vat_amount = v_vat_amount,
      delivery_fee = v_delivery_fee,
      total = v_total
  where id = v_order_id;

  return public.rukn_order_json(v_order_id, false);
end;
$$;


revoke all on function public.rukn_place_order(jsonb, jsonb, text, text, uuid) from public;
grant execute on function public.rukn_place_order(jsonb, jsonb, text, text, uuid)
  to anon, authenticated, service_role;

-- إلغاء الطلب يحرّر قطعه المحجوزة (والمخزون يُعاد بدالة الإلغاء الأصلية)
create or replace function public.rukn_release_meat_pieces()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'cancelled' and old.status <> 'cancelled' then
    update public.rukn_meat_pieces
       set status = 'available', order_id = null, reserved_at = null
     where order_id = new.id and status = 'reserved';
  elsif new.status = 'completed' and old.status <> 'completed' then
    update public.rukn_meat_pieces set status = 'sold'
     where order_id = new.id and status = 'reserved';
  end if;
  return new;
end $$;
drop trigger if exists rukn_orders_release_meat_pieces on public.rukn_orders;
create trigger rukn_orders_release_meat_pieces
  after update of status on public.rukn_orders
  for each row execute function public.rukn_release_meat_pieces();

commit;
