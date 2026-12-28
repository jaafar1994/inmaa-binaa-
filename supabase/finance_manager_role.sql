-- =====================================================================
--  دور جديد: المدير المالي (finance_manager)
--  صلاحياته الافتراضية مثل دور «المالية»: موافقة المالية على طلبات المقاولات والصيانة،
--  وتنبيه موعد سداد الفواتير. ويضبطها مدير النظام لكل حساب من 🔐 الصلاحيات.
--  لا يغيّر دور أي مستخدم ولا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'finance_manager' before 'finance';

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- الصلاحيات الافتراضية (same rules as PERMS in js/app.js)
select pg_temp.swap('public.role_perm_default(text,text)', format('when p_key = %L then p_role in (''finance'')', k),
  format('when p_key = %L then p_role in (''finance_manager'', ''finance'')', k)) from unnest(array['finance', 'mfinance']) k;

-- تنبيه موعد سداد الفواتير
select pg_temp.swap('public.invoice_due_targets(text)', 'role::text = ''finance''', 'role::text in (''finance_manager'', ''finance'')');

-- اسم الدور بالعربي في النسخة الأسبوعية
select pg_temp.swap('public.bk_lbl(text,text)', 'when ''finance'' then ''المالية''',
  'when ''finance_manager'' then ''المدير المالي'' when ''finance'' then ''المالية''');

notify pgrst, 'reload schema';
