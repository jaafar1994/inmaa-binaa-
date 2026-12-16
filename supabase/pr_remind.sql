-- =====================================================================
--  تذكير بالموافقة المتأخرة — Approval reminder
--  أي شخص يرى طلب الشراء يستطيع إرسال تذكير (إشعار في الجرس) لصاحب
--  المرحلة الحالية: مدير المشتريات أو المدير العام أو المالية.
--  التذكير يُسجَّل في سجل الموافقات، ولا يتكرر لنفس الطلب أكثر من مرة كل ساعة.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns int language plpgsql security definer set search_path = public as $$
declare
  r record; roles text[]; title_ar text; title_en text; since timestamptz;
  days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
  targets uuid[];
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;

  case r.status::text
    when 'submitted' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء بانتظار التسعير'; title_en := 'Reminder: purchase request waiting for pricing';
    when 'returned' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
    when 'priced' then roles := array['general_manager'];
      title_ar := 'تذكير: طلب شراء بانتظار موافقتك'; title_en := 'Reminder: purchase request awaiting your approval';
    when 'gm_approved' then roles := array['finance'];
      title_ar := 'تذكير: طلب شراء بانتظار موافقة المالية'; title_en := 'Reminder: purchase request awaiting finance approval';
    when 'fin_approved' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء بانتظار الاعتماد النهائي'; title_en := 'Reminder: purchase request awaiting final approval';
    else raise exception 'INVALID_STATUS';
  end case;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;

  -- منذ متى ينتظر الطلب في مرحلته الحالية
  select max(created_at) into since from purchase_request_events
   where request_id = p_id and action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);
  days := floor(extract(epoch from now() - since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;

  select coalesce(full_name, '') into me from profiles where id = auth.uid();

  select array_agg(id) into targets from profiles
   where active and role::text = any(roles) and id is distinct from auth.uid();
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from auth.uid();
  end if;
  if targets is null then return 0; end if;

  perform notify_users(targets, 'pr_remind', title_ar, title_en,
    r.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''),
    '#/requests/' || p_id);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);

  return coalesce(array_length(targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from public, anon;
grant execute on function public.pr_remind(bigint, text) to authenticated;
