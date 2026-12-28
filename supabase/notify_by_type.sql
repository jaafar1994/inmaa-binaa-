-- =====================================================================
--  إشعارات الصيانة لأصحابها، وإشعارات المقاولات لمدير النظام
--  • الصيانة: لا يصل مدير النظام إشعار بمرحلة يملكها موظف، حتى لو كان هذا الموظف هو من نفّذ المرحلة السابقة.
--    إذا لم يملك المرحلة أي موظف تصل مدير النظام كما كانت. والاستلام يصل صاحب الاعتماد النهائي للصيانة.
--  • المقاولات: يصل مدير النظام إشعار بموافقة المدير العام أيضاً (وكانت تصل المالية فقط)،
--    وإشعار الاستلام لا يصل إلا من يرى طلبات المقاولات.
--  الموافقات والمراحل والصلاحيات كما هي. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- مرحلة صيانة يملكها موظف غير مدير النظام
create or replace function public.maint_step_held(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select p_key in ('mprice', 'mrfq', 'mprop', 'mgm', 'mfinance', 'mprice_final')
     and exists (select 1 from profiles where active and role::text <> 'admin' and user_perm(id, p_key))
$$;
revoke all on function public.maint_step_held(text) from public, anon, authenticated;

select pg_temp.swap('public.notify_perm(text,uuid,text,text,text,text,text)',
  'if targets is null then', 'if targets is null and not maint_step_held(p_key) then');
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  'if targets is null then', 'if targets is null and not (maint and maint_step_held(pkey)) then');

-- المقاولات: موافقة المدير العام تصل مدير النظام أيضاً
select pg_temp.swap('public.pr_event_notify()',
$a$  elsif new.action = 'gm_approve' then
    perform notify_perm('finance', who,$a$,
$a$  elsif new.action = 'gm_approve' then
    perform notify_users(array(select id from profiles where active and role::text = 'admin' and id is distinct from who
        and exists (select 1 from profiles f where f.active and f.role::text <> 'admin' and f.id is distinct from who and user_perm(f.id, 'finance'))),
      'pr_approved', 'وافق المدير العام على طلب مقاولات', 'GM approved a contracting request',
      pr.number || ' — ' || amount, link);
    perform notify_perm('finance', who,$a$);

-- أمر المقاولات الجديد: لمن يستلم ويرى طلبات المقاولات
select pg_temp.swap('public.pr_event_notify()',
$a$        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_perm('receive', who, 'po_issued',$a$,
$a$        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_users(array(select id from profiles where active and id is distinct from who
          and (role::text = 'admin' or (user_perm(id, 'receive') and user_perm(id, 'see_all_pr')))), 'po_issued',$a$);

-- أمر الصيانة الجديد: إذا كان من أصدره هو من يستلم، ولا مستلم غيره، فلا إشعار لمدير النظام
select pg_temp.swap('public.pr_event_notify()',
$a$ '#/orders/' || po.id);
      end if;
    end if;
    return new;$a$,
$a$ '#/orders/' || po.id)
          where not coalesce(user_perm(who, 'receive'), false)
             or exists (select 1 from profiles where active and role::text <> 'admin' and id is distinct from who and user_perm(id, 'receive'));
      end if;
    end if;
    return new;$a$);

-- الاستلام: أمر الصيانة لأصحاب الاعتماد النهائي للصيانة، وغيره لمدير النظام
create or replace function public.receipt_targets(p_type text)
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from profiles
   where active and case when p_type is not distinct from 'maintenance' and maint_step_held('mprice_final')
                         then role::text <> 'admin' and user_perm(id, 'mprice_final') else role::text = 'admin' end
$$;
revoke all on function public.receipt_targets(text) from public, anon, authenticated;

select pg_temp.swap('public.receive_po_batch(bigint,jsonb,text)',
  $a$perform notify_roles(array['admin'], null, 'po_shortage',$a$,
  $a$perform notify_users(receipt_targets(po.request_type), 'po_shortage',$a$);
select pg_temp.swap('public.receive_po_batch(bigint,jsonb,text)',
  $a$p.active and p.role::text = 'admin'
        and not exists$a$,
  $a$p.id = any (receipt_targets(po.request_type))
        and not exists$a$);
