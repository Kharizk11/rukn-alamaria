-- ركن العمارية 13.23: الوزن الفعلي حسب الميزان (009)
-- العميل يطلب وزنًا تقريبيًا، والمحل يكتب الوزن الفعلي عند التجهيز
-- فيتحدث سعر البند وإجمالي الطلب والضريبة والمخزون بالفرق.
begin;
alter table public.rukn_order_items
  add column if not exists approx_qty numeric(12,3),
  add column if not exists actual_qty numeric(12,3);
update public.rukn_order_items set approx_qty = qty
 where unit = 'kg' and approx_qty is null;

create or replace function public.rukn_set_actual_weight(
  p_order_id uuid, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_order public.rukn_orders%rowtype;
  v_item record;
  v_actual numeric;
  v_delta numeric;
  v_stock numeric;
  v_subtotal numeric;
  v_discount numeric;
  v_sub numeric;
  v_vat numeric;
  v_total numeric;
begin
  if not public.rukn_is_staff() then
    raise exception 'للمحل فقط' using errcode = '42501';
  end if;
  select * into v_order from public.rukn_orders
   where id = p_order_id for update;
  if not found then raise exception 'الطلب غير موجود'; end if;
  if v_order.status in ('completed','cancelled') then
    raise exception 'لا يُعدَّل وزن طلب مُسلَّم أو ملغي';
  end if;

  for v_item in
    select i.* from public.rukn_order_items i
     where i.order_id = p_order_id and i.unit = 'kg'
     order by i.created_at, i.id
  loop
    select (x->>'actual_qty')::numeric into v_actual
      from jsonb_array_elements(coalesce(p_items,'[]'::jsonb)) x
     where (x->>'product_id')::uuid = v_item.product_id
     limit 1;
    if v_actual is null or v_actual <= 0 then
      raise exception 'اكتب الوزن الفعلي من الميزان لكل بند بالكيلو';
    end if;
    v_actual := round(v_actual, 3);
    v_delta := v_actual - v_item.qty;
    if v_delta <> 0 then
      select stock_pieces into v_stock from public.rukn_products
       where id = v_item.product_id for update;
      if v_stock is null or v_delta > v_stock then
        raise exception 'المخزون لا يكفي للوزن الفعلي من %', v_item.product_name_ar;
      end if;
      update public.rukn_products
         set stock_pieces = stock_pieces - v_delta
       where id = v_item.product_id;
      insert into public.rukn_inventory_movements
        (product_id, order_id, movement_type, qty_pieces,
         stock_before, stock_after, reason)
      values (v_item.product_id, p_order_id, 'adjustment', -v_delta,
              v_stock, v_stock - v_delta, 'فرق الوزن الفعلي حسب الميزان');
    end if;
    update public.rukn_order_items
       set approx_qty = coalesce(approx_qty, qty),
           actual_qty = v_actual,
           qty = v_actual,
           qty_pieces = v_actual,
           line_total = round(unit_price * v_actual, 2)
     where id = v_item.id;
  end loop;

  select coalesce(sum(line_total),0) into v_subtotal
    from public.rukn_order_items where order_id = p_order_id;
  -- خصم العروض يُعاد حسابه من الدالة القائمة على المجموع الجديد
  select coalesce(discount,0) into v_discount
    from public.rukn_offer_discount(p_order_id, v_subtotal,
      case when v_order.customer_type='wholesale' then 'wholesale' else 'retail' end);
  v_sub := round(v_subtotal - v_discount, 2);
  if coalesce(v_order.vat_rate,0) = 0 then
    v_vat := 0;
  elsif coalesce(v_order.vat_included,true) then
    v_vat := round(v_sub - v_sub / (1 + v_order.vat_rate), 2);
  else
    v_vat := round(v_sub * v_order.vat_rate, 2);
  end if;
  v_total := round(v_sub + coalesce(v_order.delivery_fee,0)
    + case when coalesce(v_order.vat_included,true) then 0 else v_vat end, 2);
  update public.rukn_orders
     set subtotal = v_subtotal, discount_total = v_discount,
         vat_amount = v_vat, total = v_total
   where id = p_order_id;
  return jsonb_build_object('order_id', p_order_id,
    'subtotal', v_subtotal, 'discount_total', v_discount,
    'vat_amount', v_vat, 'total', v_total);
end;
$$;
revoke all on function public.rukn_set_actual_weight(uuid,jsonb) from public, anon;
grant execute on function public.rukn_set_actual_weight(uuid,jsonb) to authenticated;
commit;
