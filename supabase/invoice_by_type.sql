-- =====================================================================
--  تنبيه موعد السداد حسب نوع الأمر
--  فاتورة الصيانة: لمن يسجّل دفع الصيانة ويرى كل القسائم، ومعه المالية. وإذا لم يوجد موظف كذلك تصل مدير النظام.
--  بقية الفواتير كما كانت: مدير النظام والمالية والمشتريات.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

create or replace function public.invoice_due_targets(p_type text)
returns uuid[] language sql stable security definer set search_path = public as $$
  with payers as (
    select id from profiles
     where p_type is not distinct from 'maintenance' and active and role::text <> 'admin'
       and coalesce(cardinality(building_ids), 0) = 0 and user_perm(id, 'mpay') and user_perm(id, 'view_orders'))
  select coalesce(array_agg(id), '{}') from profiles
   where active and (role::text = 'finance' or id in (select id from payers)
     or (role::text in ('admin', 'purchasing') and not exists (select 1 from payers)))
$$;
revoke all on function public.invoice_due_targets(text) from public, anon, authenticated;

select pg_temp.swap('public.invoice_due_notify()', 'select p.id, p.number, p.invoice_no,', 'select p.id, p.number, p.request_type, p.invoice_no,');
select pg_temp.swap('public.invoice_due_notify()', $a$notify_roles(array['admin', 'finance', 'purchasing'], null, 'invoice_due'$a$,
  $a$notify_users(invoice_due_targets(o.request_type), 'invoice_due'$a$);
