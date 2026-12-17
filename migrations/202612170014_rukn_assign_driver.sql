-- ركن العمارية 13.34: إصلاح تسليم الطلبات للمندوب (014 مصححة: أعمدة المندوب)
-- إسناد محروس من الخادم (لا إسناد لمن ليس مندوبًا)، وإصلاح الطلبات
-- القديمة المسندة باسم/جوال المندوب بلا driver_id فلم تصل جهازه.
-- التنفيذ الحي الأول فشل: column o.driver_phone does not exist — أي أن
-- أعمدة المندوب من 007 غير موجودة فعليًا في rukn_orders الحية. لذلك
-- يضيف هذا الملف أعمدة 007 بنفس تعريفاتها if not exists قبل أي استخدام،
-- فيعمل سواء وُجدت الأعمدة أم لم توجد، ولا يغيّر بيانات قائمة.
-- يُنفَّذ مرة واحدة في SQL Editor، وقابل لإعادة التشغيل.
begin;

-- أعمدة الإسناد والتسليم والتحصيل (تعريفات 007 حرفيًا، إصلاح ذاتي)
alter table public.rukn_orders
  add column if not exists driver_id uuid references public.rukn_profiles(id) on delete set null,
  add column if not exists driver_name text,
  add column if not exists driver_phone text,
  add column if not exists delivery_stage text
    check (delivery_stage is null or delivery_stage in
      ('assigned','picked','enroute','delivered','failed')),
  add column if not exists assigned_at timestamptz,
  add column if not exists picked_at timestamptz,
  add column if not exists enroute_at timestamptz,
  add column if not exists delivered_at timestamptz,
  add column if not exists collected_amount numeric(12,2)
    check (collected_amount is null or collected_amount >= 0),
  add column if not exists collected_method text
    check (collected_method is null or collected_method in ('cash','card')),
  add column if not exists delivery_note text,
  add column if not exists fail_reason text,
  add column if not exists events jsonb not null default '[]'::jsonb;

create index if not exists rukn_orders_driver_idx
  on public.rukn_orders (driver_id, status);

-- دالة المندوب كما في 007 (تأكيد وجودها قبل استخدامها أدناه)
create or replace function public.rukn_is_driver()
returns boolean language sql stable security definer
set search_path = public, pg_temp
as $$ select coalesce(public.rukn_my_role() = 'driver', false) $$;
revoke all on function public.rukn_is_driver() from public, anon;
grant execute on function public.rukn_is_driver() to authenticated, service_role;

-- إصلاح رجعي: طلب فيه اسم/جوال مندوب ولا driver_id، طابِقه بحساب مندوب
update public.rukn_orders o
   set driver_id = p.id
  from public.rukn_profiles p
 where o.driver_id is null
   and p.role = 'driver'
   and o.status not in ('completed','cancelled')
   and ((o.driver_phone is not null and o.driver_phone <> ''
         and p.phone = o.driver_phone)
     or (o.driver_name is not null and o.driver_name <> ''
         and p.name = o.driver_name
         and not exists (select 1 from public.rukn_profiles p2
                          where p2.role = 'driver' and p2.name = o.driver_name
                            and p2.id <> p.id)));

-- إسناد/إعادة إسناد: للمحل فقط، ولمندوب فعلي فقط، قبل الاستلام فقط
create or replace function public.rukn_assign_driver(
  p_order_id uuid, p_driver_id uuid)
returns public.rukn_orders
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  o public.rukn_orders;
  d public.rukn_profiles;
begin
  if not public.rukn_is_staff() then
    raise exception 'الإسناد للمحل فقط';
  end if;
  select * into d from public.rukn_profiles
   where id = p_driver_id and role = 'driver';
  if not found then
    raise exception 'هذا الحساب ليس مندوبًا — اربطه من تبويب المناديب أولًا';
  end if;
  if d.active is false then
    raise exception 'المندوب موقوف مؤقتًا';
  end if;
  select * into o from public.rukn_orders where id = p_order_id for update;
  if not found then
    raise exception 'الطلب غير موجود';
  end if;
  if o.delivery_method <> 'delivery' then
    raise exception 'طلب الاستلام من الفرع لا يحتاج مندوبًا';
  end if;
  if o.status not in ('pending','preparing','confirmed') then
    raise exception 'لا يمكن إسناد هذا الطلب الآن (حالته: %)', o.status;
  end if;
  update public.rukn_orders
     set driver_id = d.id,
         driver_name = coalesce(nullif(d.name,''), driver_name),
         driver_phone = coalesce(nullif(d.phone,''), driver_phone),
         delivery_stage = 'assigned',
         assigned_at = now(),
         fail_reason = null
   where id = o.id
   returning * into o;
  insert into public.rukn_order_events(order_id, actor_id, action, label, note)
  values (o.id, auth.uid(), 'assign',
          'أُسند إلى المندوب ' || coalesce(o.driver_name,''), null);
  update public.rukn_orders
     set events = coalesce(events,'[]'::jsonb) || jsonb_build_array(jsonb_build_object(
       'at', now(), 'action', 'assign',
       'label', 'أُسند إلى المندوب ' || coalesce(o.driver_name,''),
       'by', 'المحل', 'note', ''))
   where id = o.id returning * into o;
  return o;
end $$;
revoke all on function public.rukn_assign_driver(uuid,uuid) from public, anon;
grant execute on function public.rukn_assign_driver(uuid,uuid) to authenticated;

-- تحصيل المندوب: طريقة تحصيل صالحة فقط (كانت تقبل أي نص)
create or replace function public.rukn_driver_update(
  p_order_id uuid, p_action text,
  p_amount numeric default null, p_method text default null,
  p_note text default null)
returns public.rukn_orders
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  o public.rukn_orders;
  v_label text;
begin
  if not public.rukn_is_driver() then
    raise exception 'هذه الخطوة للمندوب فقط';
  end if;
  select * into o from public.rukn_orders
   where id = p_order_id and driver_id = auth.uid() for update;
  if not found then
    raise exception 'الطلب غير مسند إليك';
  end if;
  if p_action = 'pickup' then
    if o.status <> 'confirmed' then raise exception 'الاستلام بعد تجهيز الطلب فقط'; end if;
    update public.rukn_orders set status='out_for_delivery',
      delivery_stage='picked', picked_at=now(), fail_reason=null
     where id=o.id returning * into o;
    v_label := 'المندوب استلم الطلب من المحل';
  elsif p_action = 'enroute' then
    if o.status <> 'out_for_delivery' then raise exception 'في الطريق بعد الاستلام فقط'; end if;
    update public.rukn_orders set delivery_stage='enroute', enroute_at=now()
     where id=o.id returning * into o;
    v_label := 'المندوب في الطريق للعميل';
  elsif p_action = 'deliver' then
    if o.status <> 'out_for_delivery' then raise exception 'التسليم والطلب مع المندوب فقط'; end if;
    if coalesce(p_amount, o.total) < 0 then raise exception 'مبلغ التحصيل لا يكون سالبًا'; end if;
    if coalesce(p_method,'cash') not in ('cash','card') then
      raise exception 'طريقة التحصيل نقدي أو شبكة فقط';
    end if;
    update public.rukn_orders set status='completed',
      delivery_stage='delivered', delivered_at=now(),
      collected_amount=coalesce(p_amount, o.total),
      collected_method=coalesce(p_method,'cash'),
      delivery_note=p_note, payment_status='paid'
     where id=o.id returning * into o;
    v_label := 'تم التسليم والتحصيل';
  elsif p_action = 'fail' then
    if o.status <> 'out_for_delivery' then raise exception 'فشل التسليم والطلب مع المندوب فقط'; end if;
    if coalesce(btrim(p_note),'') = '' then raise exception 'اكتب سبب تعذر التسليم'; end if;
    update public.rukn_orders set status='confirmed',
      delivery_stage='failed', fail_reason=p_note
     where id=o.id returning * into o;
    v_label := 'تعذر التسليم';
  else
    raise exception 'خطوة غير معروفة';
  end if;
  insert into public.rukn_order_events(order_id, actor_id, action, label, note)
  values (o.id, auth.uid(), p_action, v_label, p_note);
  update public.rukn_orders
     set events = coalesce(events,'[]'::jsonb) || jsonb_build_array(jsonb_build_object(
       'at', now(), 'action', p_action, 'label', v_label,
       'by', coalesce(o.driver_name,'المندوب'), 'note', coalesce(p_note,'')))
   where id = o.id returning * into o;
  return o;
end $$;
revoke all on function public.rukn_driver_update(uuid,text,numeric,text,text) from public, anon;
grant execute on function public.rukn_driver_update(uuid,text,numeric,text,text) to authenticated;

commit;
