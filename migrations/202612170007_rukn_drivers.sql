-- ركن العمارية 13.16: مناديب التوصيل ومتابعة الطلبات (مصححة 2 — قيد أدوار شامل)
-- كل الجداول ببادئة rukn_ كما في الأساس: rukn_orders لا orders،
-- وrukn_profiles لا profiles، وrukn_order_items لا order_items.
-- إن ظهر خطأ «relation public.orders does not exist» فالنص المنفَّذ
-- ليس هذا الملف؛ انسخ الملف الخام كاملًا دون إعادة كتابة.
-- يُنفَّذ مرة واحدة في SQL Editor. قبل تنفيذه يعمل الإسناد/التحصيل محليًا
-- على جهاز المحل فقط، ولا يصل جهاز المندوب.
-- المندوب: يرى طلباته المسندة فقط، لا إدارة ولا أسعار جملة (rukn_catalog
-- لا يمنح الجملة إلا wholesale/staff/admin/owner) ولا طلبات غيره.
begin;

-- فحص مسبق: جداول الأساس موجودة بأسمائها الفعلية قبل أي تغيير
do $$
begin
  if to_regclass('public.rukn_orders') is null
     or to_regclass('public.rukn_order_items') is null
     or to_regclass('public.rukn_profiles') is null then
    raise exception 'جداول ركن الأساسية غير موجودة (rukn_orders/rukn_order_items/rukn_profiles) — نفّذ migration الأساس أولًا';
  end if;
end $$;

-- قيد الأدوار شامل: أدوار الأساس والعميل الحالية
-- (owner/admin/staff/driver/wholesale/retail — ومنها الصفوف الحية
-- owner وretail) مضافًا إليها أدوار مستقبلية محجوزة
-- (manager/warehouse/sales/customer). لا يُعدَّل أي صف موجود؛
-- إدراج دور في القيد لا يمنحه صلاحية بذاته (الصلاحيات في
-- rukn_is_staff/rukn_is_admin وسياسات RLS كما هي).
alter table public.rukn_profiles drop constraint if exists rukn_profiles_role_check;
alter table public.rukn_profiles add constraint rukn_profiles_role_check
  check (role in ('owner','admin','manager','warehouse','sales','staff',
                  'driver','customer','retail','wholesale'));

create or replace function public.rukn_is_driver()
returns boolean language sql stable security definer
set search_path = public, pg_temp
as $$ select coalesce(public.rukn_my_role() = 'driver', false) $$;
revoke all on function public.rukn_is_driver() from public, anon;
grant execute on function public.rukn_is_driver() to authenticated, service_role;

-- أعمدة الإسناد والتسليم والتحصيل على الطلب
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

-- أحداث حالة الطلب (سجل لا يُعدَّل من العميل)
create table if not exists public.rukn_order_events (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.rukn_orders(id) on delete cascade,
  actor_id uuid references public.rukn_profiles(id) on delete set null,
  action text not null,
  label text not null,
  note text,
  created_at timestamptz not null default now()
);
alter table public.rukn_order_events enable row level security;
drop policy if exists rukn_order_events_select on public.rukn_order_events;
create policy rukn_order_events_select on public.rukn_order_events
  for select to authenticated
  using (public.rukn_is_staff()
    or exists (select 1 from public.rukn_orders o
               where o.id = order_id
                 and (o.customer_id = auth.uid() or o.driver_id = auth.uid())));
-- منح صريح للجدول الجديد (السياسة وحدها لا تكفي دون grant)
revoke all on public.rukn_order_events from public, anon;
grant select on public.rukn_order_events to authenticated;
grant all on public.rukn_order_events to service_role;

-- المندوب يقرأ طلباته المسندة وبنودها فقط (لا تحديث مباشر: عبر RPC أدناه)
drop policy if exists rukn_orders_select on public.rukn_orders;
create policy rukn_orders_select on public.rukn_orders
  for select to authenticated
  using (customer_id = auth.uid() or driver_id = auth.uid()
         or public.rukn_is_staff());
drop policy if exists rukn_order_items_select on public.rukn_order_items;
create policy rukn_order_items_select on public.rukn_order_items
  for select to authenticated
  using (public.rukn_is_staff()
    or exists (select 1 from public.rukn_orders o
               where o.id = order_id
                 and (o.customer_id = auth.uid() or o.driver_id = auth.uid())));

-- تحديث المندوب: انتقالات محروسة لطلباته فقط، مع تسجيل حدث وتحصيل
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
