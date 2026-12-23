-- =====================================================================
--  تنبيهات طلبات المقاولات تتبع الصلاحية التي أعطاها المدير للحساب، وليس اسم الدور (كما في الصيانة)
--    التسعير والإرجاع والرفض ← price     موافقة المدير العام ← gm     المالية ← finance     الاعتماد النهائي ← price_final
--    طلب عرض سعر وعروض الموردين ← rfq     الاستعداد للاستلام ← receive (للنوعين)
--    اكتمال الاستلام ← price_final أو mprice_final للصيانة
--  إذا لم تكن الصلاحية عند أي حساب يصل التنبيه لمدير النظام كما كان.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد perm_split.sql
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_old in d) > 0 then execute replace(d, p_old, p_new);
  elsif position(p_new in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
end $$;

select pg_temp.swap('public.pr_event_notify()', format('notify_roles(array[''purchasing''], who, ''%s''', k), format('notify_perm(''%s'', who, ''%s''', p, k))
  from (values ('pr_submitted', 'price'), ('pr_returned', 'price'), ('pr_rejected', 'price'), ('pr_approved', 'price_final')) v(k, p);
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''general_manager''], who', 'notify_perm(''gm'', who');
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''finance''], who', 'notify_perm(''finance'', who');
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''storekeeper''], who', 'notify_perm(''receive'', who');

-- التذكير اليدوي والتلقائي
select pg_temp.swap('public.pr_waiting(bigint,uuid)', format('pkey := ''%s''; prole := ''%s''', m, r), format('pkey := ''%s''; prole := ''%s''', m, c))
  from (values ('mprice', 'purchasing', 'price'), ('mprop', 'general_manager', 'gm'), ('mprice_final', 'purchasing', 'price_final')) v(m, r, c);
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  'case when maint then p.role::text <> ''admin'' and public.user_perm(p.id, pkey) else p.role::text = prole end',
  'p.role::text <> ''admin'' and public.user_perm(p.id, case when maint then pkey else prole end)');

-- عروض الأسعار
select pg_temp.swap('public.rfq_notify()', 'notify_roles(array[''purchasing''], new.created_by', 'notify_perm(''rfq'', new.created_by');
select pg_temp.swap(oid::regprocedure,
  'case when r.request_type = ''maintenance'' then role::text <> ''admin'' and user_perm(id, ''mrfq'') else role::text = ''purchasing'' end',
  '(role::text <> ''admin'' and user_perm(id, case when r.request_type = ''maintenance'' then ''mrfq'' else ''rfq'' end))')
  from pg_proc where pronamespace = 'public'::regnamespace and proname = 'rfq_quote_submit';

-- اكتمال الاستلام
select pg_temp.swap('public.po_received_notify()', 'then ''maint_purchasing'' else ''purchasing'' end', 'then ''mprice_final'' else ''price_final'' end');
select pg_temp.swap('public.po_received_notify()', 'notify_roles(array[buyer], auth.uid()', 'notify_perm(buyer, auth.uid()');
select pg_temp.swap('public.po_received_notify()', 'where id = req and role::text = buyer)', 'where id = req and role::text <> ''admin'' and user_perm(id, buyer))');
