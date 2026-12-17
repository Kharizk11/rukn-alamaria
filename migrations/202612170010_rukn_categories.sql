-- ركن العمارية 13.25: إعادة تنظيم الأقسام (010) — دجاج مجمد وحده، صدور مجمدة وحدها، برجر بجميع أنواعه وحده، مصنعات وحدها
-- القواعد بلا تداخل وبأولوية: برجر (برجر/همبرجر) ← صدور مجمدة ← مصنعات (ناجت/استربس/زنجر/نقانق/هوت دوج/بيبروني/كفتة/شاورما/شيش/مسحب/بوب كورن/أصابع/كوردن/مقرمش/فاهيتا/كرات لحم/مفروم دجاج/فيليه/صدر حبش مدخن) ← دجاج مجمد (كامل/أفخاذ/سمان/بط مجمد) ← لحوم مجمدة (قطعيات ومفروم خام وكبدة).
-- النقل بأكواد المنتجات كنص (الأصفار الأولى محفوظة)؛ الدجاج المبرد وباقي الأقسام لا تُمس. يُنفَّذ بعد 008.
begin;
do $$
declare v_frozen_chicken uuid; v_breast uuid; v_burger uuid; v_processed uuid; v_frozen_meat uuid;
begin
  select id into v_frozen_chicken from public.rukn_categories where name_ar='دجاج مجمد' or slug='frozen-chicken' order by (name_ar='دجاج مجمد') desc limit 1;
  if v_frozen_chicken is null then insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active) values (gen_random_uuid(),'دجاج مجمد','Frozen Chicken','frozen-chicken',2,true) returning id into v_frozen_chicken; end if;
  update public.rukn_categories set active=true, sort_order=2 where id=v_frozen_chicken;
  select id into v_breast from public.rukn_categories where name_ar='صدور دجاج مجمدة' or slug='frozen-chicken-breast' order by (name_ar='صدور دجاج مجمدة') desc limit 1;
  if v_breast is null then insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active) values (gen_random_uuid(),'صدور دجاج مجمدة','Frozen Chicken Breast','frozen-chicken-breast',3,true) returning id into v_breast; end if;
  update public.rukn_categories set active=true, sort_order=3 where id=v_breast;
  select id into v_burger from public.rukn_categories where name_ar='برجر' or slug='burger' order by (name_ar='برجر') desc limit 1;
  if v_burger is null then insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active) values (gen_random_uuid(),'برجر','Burger','burger',4,true) returning id into v_burger; end if;
  update public.rukn_categories set active=true, sort_order=4 where id=v_burger;
  select id into v_processed from public.rukn_categories where name_ar='مصنعات' or slug='processed' order by (name_ar='مصنعات') desc limit 1;
  if v_processed is null then insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active) values (gen_random_uuid(),'مصنعات','Processed','processed',5,true) returning id into v_processed; end if;
  update public.rukn_categories set active=true, sort_order=5 where id=v_processed;
  select id into v_frozen_meat from public.rukn_categories where name_ar='لحوم مجمدة' or slug='frozen-meat' order by (name_ar='لحوم مجمدة') desc limit 1;
  if v_frozen_meat is null then insert into public.rukn_categories (id,name_ar,name_en,slug,sort_order,active) values (gen_random_uuid(),'لحوم مجمدة','Frozen Meat','frozen-meat',6,true) returning id into v_frozen_meat; end if;
  update public.rukn_categories set active=true, sort_order=6 where id=v_frozen_meat;
  -- برجر: 17 منتجًا
  update public.rukn_products set category_id=v_burger where code::text in ('1020','8347','32','5486','1029','10020','10200','1021','1022','1079','2221','2222','5436','8072','8528','99520','99586');
  -- صدور دجاج مجمدة: 21 منتجًا
  update public.rukn_products set category_id=v_breast where code::text in ('1777','2079','2091','20130','2019','20173','1059','1060','1202','166','20120','2013','20170','2023','2277','2404','2406','2606','2777','5222','99320');
  -- مصنعات: 73 منتجًا
  update public.rukn_products set category_id=v_processed where code::text in ('1795','1023','1039','1095','1243','2086','517','78','518','1024','1038','519','1025','1256','6662','1034','6656','3202','5006','5009','9924','1002','1007','1032','1043','1203','1209','1257','1288','1321','1335','1339','1348','1349','1381','1554','1595','1812','2005','2030','2105','3376','3381','3407','3408','3412','4171','4176','4431','4444','5002','5179','5183','520','521','5433','6002','6144','6582','6958','7406','8063','8069','8073','99','99206','99318','99524','99525','99526','99571','99587','999');
  -- دجاج مجمد: 36 منتجًا
  update public.rukn_products set category_id=v_frozen_chicken where code::text in ('1010','1999','3791','3152','9735','1016','1997','3034','3035','3036','3038','3039','3048','3076','3098','3153','3154','3155','3156','3158','4155','5080','5497','7227','800','8065','8067','99352','99466','99516','99517','99518','99519','99536','99592','99593');
  -- لحوم مجمدة: 15 منتجًا
  update public.rukn_products set category_id=v_frozen_meat where code::text in ('058','1370','88','1354','1358','1031','1046','109','1353','1369','1385','1386','1654','2031','2525');
  -- منتجات بلا كود أو أُضيفت لاحقًا: قواعد بالاسم، مقصورة على أقسام دجاج/لحوم/صدور الحالية أو بلا قسم، والمبرد لا يُمس
  update public.rukn_products p set category_id=v_burger where (p.name_ar like '%برجر%' or p.name_ar like '%همبرجر%') and p.name_ar not like '%صلصة%' and p.name_ar not like '%صوص%' and (p.category_id is null or p.category_id in (select id from public.rukn_categories where name_ar in ('دجاج','لحوم')));
  update public.rukn_products p set category_id=v_breast where p.name_ar like 'صدور %' and p.name_ar not like '%مبرد%' and (p.category_id is null or p.category_id in (select id from public.rukn_categories where name_ar in ('دجاج','صدور دجاج مجمدة')));
  -- إخفاء قسمي دجاج/لحوم القدامى فقط إن فرغا تمامًا (لا حذف)
  update public.rukn_categories c set active=false where c.name_ar in ('دجاج','لحوم') and not exists (select 1 from public.rukn_products p where p.category_id=c.id);
end $$;
commit;
