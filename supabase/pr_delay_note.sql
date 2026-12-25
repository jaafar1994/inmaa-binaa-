-- =====================================================================
--  سبب التأخير: خانة اختيارية في صفحة الطلب يكتب فيها الموظف سبب تأخر الطلب، وتظهر في تقرير «أداء المشتريات»
--  • تُحفظ كحدث (delay_note) في سجل الطلب باسم كاتبها ووقتها. لا تغيّر حالة الطلب ولا ترسل تنبيهاً.
--  • يكتبها كل من يستطيع رؤية الطلب.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.pr_delay_note(p_id bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare r record; v_note text := nullif(left(btrim(coalesce(p_note, '')), 500), '');
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found or not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  if r.status::text in ('draft', 'cancelled', 'rejected') then raise exception 'INVALID_STATUS'; end if;
  if v_note is null then raise exception 'NEED_COMMENT'; end if;
  insert into purchase_request_events (request_id, action, from_status, to_status, comment) values (p_id, 'delay_note', null, null, v_note);
end $$;
revoke execute on function public.pr_delay_note(bigint, text) from public, anon;
grant execute on function public.pr_delay_note(bigint, text) to authenticated;

-- كتابة السبب لا تصفّر مدة الانتظار في التذكيرات، وتظهر باسمها في النسخة الاحتياطية
do $do$
declare f record; d text;
begin
  for f in select * from (values
    ('public.pr_waiting(bigint,uuid)', $q$('remind', 'admin_edit')$q$, $q$('remind', 'admin_edit', 'delay_note')$q$),
    ('public.bk_lbl(text,text)', $q$when 'cancel' then 'ألغى الطلب'$q$, $q$when 'cancel' then 'ألغى الطلب' when 'delay_note' then 'كتب سبب التأخير'$q$)) x(fn, old, new) loop
    d := pg_get_functiondef(f.fn::regprocedure);
    continue when position('delay_note' in d) > 0;
    if position(f.old in d) = 0 then raise exception 'NOT_FOUND in %', f.fn; end if;
    execute replace(d, f.old, f.new);
  end loop;
end $do$;

notify pgrst, 'reload schema';
