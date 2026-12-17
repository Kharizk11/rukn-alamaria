-- ركن العمارية 13.20: بيع بالكيلو للحوم والسالمون (008 مصححة 3: أقواس CASE في شروط IF + مصححة 2 قسم لحوم مجمدة بمعرّف uuid صريح)
-- سعر الكيلو = price_piece_retail/wholesale الحالي (كان سعر «الحبة» وحجمها كيلو)، والمخزون بالكيلو.
begin;

-- view rukn_catalog (من 006) تعتمد على stock_pieces، فيجب إسقاطها قبل
-- تغيير نوعه وإعادة إنشائها بنفس الأعمدة والصلاحيات وإخفاء الجملة،
-- وكل ذلك داخل نفس المعاملة فلا يراها العميل غائبة.
drop view if exists public.rukn_catalog;
alter table public.rukn_products drop constraint if exists rukn_products_sell_unit_check;
alter table public.rukn_products add constraint rukn_products_sell_unit_check check (sell_unit in ('piece','carton','both','kg'));
alter table public.rukn_products alter column stock_pieces type numeric(12,3);
alter table public.rukn_order_items drop constraint if exists rukn_order_items_unit_check;
alter table public.rukn_order_items add constraint rukn_order_items_unit_check check (unit in ('piece','carton','kg'));
alter table public.rukn_order_items alter column qty type numeric(12,3);
alter table public.rukn_order_items alter column qty_pieces type numeric(12,3);
alter table public.rukn_inventory_movements alter column qty_pieces type numeric(12,3);
alter table public.rukn_inventory_movements alter column stock_before type numeric(12,3);
alter table public.rukn_inventory_movements alter column stock_after type numeric(12,3);
-- إعادة إنشاء rukn_catalog كما في 006 حرفيًا (أعمدة وصلاحيات وإخفاء جملة)
alter table public.rukn_products
  add column if not exists icon_cat text,
  add column if not exists is_offer boolean not null default false,
  add column if not exists old_price numeric(12,2),
  add column if not exists purchase_price numeric(12,2);
create view public.rukn_catalog
with (security_invoker = false) as
select p.id, p.code, p.barcode, p.name_ar, p.name_en, p.description_ar,
  p.category_id, p.company_id, p.branch_id, p.sell_unit,
  p.pieces_per_carton, p.unit_label,
  p.price_piece_retail,
  case when coalesce(public.rukn_my_role(),'') in
        ('wholesale','staff','admin','owner')
       then p.price_piece_wholesale end as price_piece_wholesale,
  p.price_carton_retail,
  case when coalesce(public.rukn_my_role(),'') in
        ('wholesale','staff','admin','owner')
       then p.price_carton_wholesale end as price_carton_wholesale,
  p.stock_pieces, p.expiry_date, p.availability, p.image_url,
  p.sort_order, p.active, p.created_at, p.updated_at,
  p.icon_cat, p.is_offer, p.old_price,
  case when public.rukn_is_staff() then p.purchase_price end
    as purchase_price
from public.rukn_products p
where p.active or public.rukn_is_staff();
revoke all on public.rukn_catalog from public;
grant select on public.rukn_catalog to anon, authenticated, service_role;

-- المنتجات السبعة: توب سايد/كتف/ريش/أنجوس×2/تندرلين/سالمون — بلا تغيير أي سعر أو مخزون أو كود
update public.rukn_products set sell_unit='kg', unit_label='كيلو'
 where code in ('058','1354','1358','1353','1385','1654','3288');
create or replace function public.rukn_offer_discount(
  p_order_id uuid, p_subtotal numeric, p_price_type text)
returns table(discount numeric, free_shipping boolean, applied jsonb)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_line_ids uuid[]; v_prod uuid[]; v_unit text[]; v_qty numeric[];
  v_price numeric[]; v_cat uuid[]; v_n int;
  o record; v_offers jsonb := '[]'::jsonb; v_m int;
  v_best_saving numeric := 0; v_best_alloc numeric[] := '{}';
  v_best_applied jsonb := '[]'::jsonb;
  v_mask int; v_total_masks int; v_i int; v_j int; v_k int;
  v_rem numeric[]; v_alloc numeric[]; v_applied jsonb; v_saving numeric;
  v_cand_alloc numeric[]; v_cand_consume numeric[]; v_cand_saving numeric;
  v_scoped int[]; v_tot numeric; v_disc numeric;
  v_buy int; v_get int; v_groups int; v_bq int; v_gq int;
  v_items jsonb; v_sets int; v_normal numeric; v_ok boolean;
  v_order int[]; v_tmp int;
begin
  select array_agg(i.id order by i.created_at, i.id),
         array_agg(i.product_id order by i.created_at, i.id),
         array_agg(i.unit order by i.created_at, i.id),
         array_agg(i.qty order by i.created_at, i.id),
         array_agg(i.unit_price order by i.created_at, i.id),
         array_agg(p.category_id order by i.created_at, i.id)
    into v_line_ids, v_prod, v_unit, v_qty, v_price, v_cat
  from public.rukn_order_items i
  left join public.rukn_products p on p.id = i.product_id
  where i.order_id = p_order_id;
  v_n := coalesce(array_length(v_prod,1),0);
  discount := 0; free_shipping := false; applied := '[]'::jsonb;
  if v_n = 0 or p_subtotal <= 0 then return next; return; end if;

  for o in
    select ofr.*,
      coalesce((select jsonb_agg(jsonb_build_object(
                  'product_id',oi.product_id,'qty',oi.qty)
                  order by oi.created_at, oi.id)
                from public.rukn_offer_items oi
                where oi.offer_id = ofr.id),'[]'::jsonb) as items
    from public.rukn_offers ofr
    where ofr.active
      and (ofr.starts_at is null or ofr.starts_at <= now())
      and (ofr.ends_at is null or ofr.ends_at > now())
      and (ofr.applies_to = 'all' or ofr.applies_to = p_price_type)
    order by case ofr.offer_type when 'buy_x_get_y' then 1
      when 'bundle' then 2 when 'special_price' then 3
      when 'percent_discount' then 4 when 'amount_discount' then 5
      else 9 end, ofr.created_at, ofr.id
  loop
    v_offers := v_offers || jsonb_build_object(
      'id',o.id,'title',o.title_ar,'type',o.offer_type,
      'percent',coalesce(o.discount_percent,0),
      'amount',coalesce(o.discount_amount,0),
      'special',coalesce(o.special_price,0),
      'buy_qty',coalesce(o.buy_qty,1),'get_qty',coalesce(o.get_qty,1),
      'min_subtotal',coalesce(o.min_subtotal,0),
      'scope',coalesce(o.scope,'products'),'pack',coalesce(o.pack,'any'),
      'category_id',o.category_id,'get_product_id',o.get_product_id,
      'items',o.items);
  end loop;
  v_m := jsonb_array_length(v_offers);

  -- شحن مجاني: عتبته على المبلغ بعد الخصم (يُحسم بعد حساب الخصم)
  v_total_masks := case when v_m <= 12 then (1 << v_m) else 1 end;
  for v_mask in 1..greatest(v_total_masks-1,1) loop
    v_rem := v_qty; v_alloc := array_fill(0::numeric, array[v_n]);
    v_applied := '[]'::jsonb; v_saving := 0;
    for v_i in 0..v_m-1 loop
      if v_m <= 12 and (v_mask & (1 << v_i)) = 0 then continue; end if;
      o := null;
      select * into o from jsonb_to_record(v_offers->v_i) as x(
        id uuid, title text, type text, percent numeric, amount numeric,
        special numeric, buy_qty int, get_qty int, min_subtotal numeric,
        scope text, pack text, category_id uuid, get_product_id uuid,
        items jsonb);
      if o.type = 'free_shipping' then continue; end if;
      if o.min_subtotal > 0 and p_subtotal < o.min_subtotal then continue; end if;
      v_cand_alloc := array_fill(0::numeric, array[v_n]);
      v_cand_consume := array_fill(0, array[v_n]);
      v_cand_saving := 0;
      if o.type in ('percent_discount','special_price','amount_discount') then
        v_scoped := '{}';
        for v_j in 1..v_n loop
          if v_rem[v_j] > 0
             and (o.pack = 'any' or o.pack = v_unit[v_j])
             and (o.scope = 'all'
                  or (o.scope = 'category' and o.category_id = v_cat[v_j])
                  or (o.scope <> 'category' and exists (
                        select 1 from jsonb_array_elements(o.items) e
                        where (e->>'product_id')::uuid = v_prod[v_j])))
          then v_scoped := v_scoped || v_j; end if;
        end loop;
        if array_length(v_scoped,1) is null then continue; end if;
        if o.type = 'percent_discount' then
          if o.percent <= 0 then continue; end if;
          foreach v_j in array v_scoped loop
            v_disc := v_price[v_j]*v_rem[v_j]*least(100,o.percent)/100;
            v_cand_alloc[v_j] := v_cand_alloc[v_j]+v_disc;
            v_cand_saving := v_cand_saving+v_disc;
            v_cand_consume[v_j] := v_cand_consume[v_j]+v_rem[v_j];
          end loop;
        elsif o.type = 'special_price' then
          foreach v_j in array v_scoped loop
            v_disc := greatest(0, v_price[v_j]-o.special)*v_rem[v_j];
            v_cand_alloc[v_j] := v_cand_alloc[v_j]+v_disc;
            v_cand_saving := v_cand_saving+v_disc;
            v_cand_consume[v_j] := v_cand_consume[v_j]+v_rem[v_j];
          end loop;
        else
          if o.amount <= 0 then continue; end if;
          v_tot := 0;
          foreach v_j in array v_scoped loop
            v_tot := v_tot + v_price[v_j]*v_rem[v_j]; end loop;
          if v_tot <= 0 then continue; end if;
          v_disc := least(o.amount, v_tot);
          foreach v_j in array v_scoped loop
            v_cand_alloc[v_j] := v_cand_alloc[v_j]
              + v_disc*(v_price[v_j]*v_rem[v_j]/v_tot);
            v_cand_consume[v_j] := v_cand_consume[v_j]+v_rem[v_j];
          end loop;
          v_cand_saving := v_disc;
        end if;
      elsif o.type = 'buy_x_get_y' then
        if jsonb_array_length(o.items) = 0 then continue; end if;
        v_buy := null; v_get := null;
        for v_j in 1..v_n loop
          if v_prod[v_j] = (o.items->0->>'product_id')::uuid
             and v_unit[v_j] = (case when o.pack='carton' then 'carton' else 'piece' end)
          then v_buy := v_j; end if;
          if v_prod[v_j] = coalesce(o.get_product_id,
               (o.items->0->>'product_id')::uuid)
             and v_unit[v_j] = (case when o.pack='carton' then 'carton' else 'piece' end)
          then v_get := v_j; end if;
        end loop;
        if v_buy is null or v_get is null then continue; end if;
        v_bq := greatest(1,o.buy_qty); v_gq := greatest(1,o.get_qty);
        if v_get = v_buy then
          v_groups := v_rem[v_buy] / (v_bq+v_gq);
        else
          v_groups := least(v_rem[v_buy]/v_bq, v_rem[v_get]/v_gq);
        end if;
        if v_groups < 1 then continue; end if;
        if v_get = v_buy then
          v_cand_alloc[v_buy] := v_groups*v_gq*v_price[v_buy];
          v_cand_consume[v_buy] := v_groups*(v_bq+v_gq);
        else
          v_cand_consume[v_buy] := v_groups*v_bq;
          v_cand_alloc[v_get] := v_groups*v_gq*v_price[v_get];
          v_cand_consume[v_get] := v_groups*v_gq;
        end if;
        v_cand_saving := v_groups*v_gq*v_price[v_get];
      elsif o.type = 'bundle' then
        if jsonb_array_length(o.items) < 2 then continue; end if;
        v_sets := null; v_normal := 0; v_ok := true;
        for v_j in 0..jsonb_array_length(o.items)-1 loop
          v_tmp := null;
          for v_k in 1..v_n loop
            if v_prod[v_k] = (o.items->v_j->>'product_id')::uuid
               and v_unit[v_k] = 'piece' then v_tmp := v_k; end if;
          end loop;
          if v_tmp is null then v_ok := false; exit; end if;
          v_sets := least(coalesce(v_sets, 2147483647),
            v_rem[v_tmp] / greatest(1,(o.items->v_j->>'qty')::int));
          v_normal := v_normal
            + v_price[v_tmp]*greatest(1,(o.items->v_j->>'qty')::int);
        end loop;
        if not v_ok or coalesce(v_sets,0) < 1 or v_normal <= 0 then continue; end if;
        v_disc := v_sets*(v_normal-o.special);
        if v_disc <= 0 then continue; end if;
        for v_j in 0..jsonb_array_length(o.items)-1 loop
          v_tmp := null;
          for v_k in 1..v_n loop
            if v_prod[v_k] = (o.items->v_j->>'product_id')::uuid
               and v_unit[v_k] = 'piece' then v_tmp := v_k; end if;
          end loop;
          v_cand_alloc[v_tmp] := v_cand_alloc[v_tmp] + v_disc*(
            v_price[v_tmp]*greatest(1,(o.items->v_j->>'qty')::int)/v_normal);
          v_cand_consume[v_tmp] := v_cand_consume[v_tmp]
            + v_sets*greatest(1,(o.items->v_j->>'qty')::int);
        end loop;
        v_cand_saving := v_disc;
      else
        continue;
      end if;
      v_cand_saving := round(v_cand_saving,2);
      if v_cand_saving <= 0 then continue; end if;
      for v_j in 1..v_n loop
        v_rem[v_j] := v_rem[v_j]-v_cand_consume[v_j];
        v_alloc[v_j] := v_alloc[v_j]+v_cand_alloc[v_j];
      end loop;
      v_saving := v_saving + v_cand_saving;
      v_applied := v_applied || jsonb_build_object(
        'id',o.id,'name',o.title,'type',o.type,'saving',v_cand_saving);
    end loop;
    v_saving := round(least(v_saving,p_subtotal),2);
    if v_saving > v_best_saving + 0.004
       or (abs(v_saving-v_best_saving) <= 0.004
           and jsonb_array_length(v_applied)
               < jsonb_array_length(v_best_applied)) then
      v_best_saving := v_saving; v_best_alloc := v_alloc;
      v_best_applied := v_applied;
    end if;
    exit when v_m > 12;
  end loop;

  discount := 0;
  if array_length(v_best_alloc,1) is not null then
    for v_j in 1..v_n loop
      discount := discount
        + round(least(v_price[v_j]*v_qty[v_j],
                      coalesce(v_best_alloc[v_j],0)),2);
    end loop;
  end if;
  discount := least(round(discount,2), p_subtotal);
  applied := v_best_applied;

  select exists (
    select 1 from jsonb_array_elements(v_offers) e
    where e->>'type' = 'free_shipping'
      and p_subtotal - discount >= coalesce((e->>'min_subtotal')::numeric,0)
  ) into free_shipping;
  return next;
end;
$$;
revoke all on function public.rukn_offer_discount(uuid,numeric,text)
  from public, anon, authenticated;

-- استبدال دالة الطلب: نفس الأصل + خصم عروض + ضريبة بعد الخصم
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
      sum(coalesce(x.qty, x.quantity)) as qty
    from jsonb_to_recordset(p_items)
      as x(product_id uuid, id uuid, unit text, qty numeric, quantity numeric)
    group by coalesce(x.product_id, x.id),
             lower(coalesce(nullif(x.unit, ''), 'piece'))
    order by coalesce(x.product_id, x.id),
             lower(coalesce(nullif(x.unit, ''), 'piece'))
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
      pieces_per_carton, qty_pieces, price_type, unit_price, line_total
    ) values (
      v_order_id, v_product.id, v_product.code, v_product.name_ar, rec.unit,
      rec.qty, v_product.pieces_per_carton, v_qty_pieces, v_price_type,
      v_unit_price, v_line_total
    );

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
-- قسم «لحوم مجمدة» مستقل للحوم فقط (قطعيات ومفروم خام وكبدة؛ لا دجاج ولا مصنعات)
-- مخطط الأساس: rukn_categories.id uuid default gen_random_uuid()، وslug text unique، وname_ar text.
-- لا يُكتب أي slug نصي في عمود uuid أبدًا؛ المطابقة بالاسم العربي ثم slug، والنقل بأكواد المنتجات كنص.
do $$
declare v_cat uuid;
begin
  select id into v_cat from public.rukn_categories
   where name_ar='لحوم مجمدة' or slug='frozen-meat'
   order by (name_ar='لحوم مجمدة') desc limit 1;
  if v_cat is null then
    insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active)
    values (gen_random_uuid(),'لحوم مجمدة','Frozen Meat','frozen-meat',5,true)
    returning id into v_cat;
  end if;
  update public.rukn_products set category_id=v_cat
   where code::text in ('058','88','109','1031','1046','1353','1354','1358','1369','1370','1385','1386','1654','2031','2525');
end $$;
commit;
