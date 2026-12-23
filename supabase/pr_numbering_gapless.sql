-- ترقيم طلبات الشراء بدون فجوات
-- 1) رقم الطلب الجديد = أكبر رقم موجود في نفس السنة + 1
--    (security definer: يرى كل الطلبات مهما كانت صلاحية المستخدم، وإلا يحسب الرقم
--     من الطلبات الظاهرة له فقط فيعطي رقماً مكرراً)
--    (حذف آخر طلب لا يحرق رقمه، والطلب التالي يأخذ نفس الرقم)
-- 2) إعادة ترقيم الطلبات الحالية بالترتيب 1، 2، 3 ... حسب تاريخ الإنشاء
--    (تسد الفجوات الناتجة عن الطلبات المحذوفة) وتحديث نص الإشعارات.
-- لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.

create or replace function public.set_doc_number()
returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint; yr text := to_char(now(), 'YYYY');
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      -- قفل لمنع رقمين متطابقين عند إنشاء طلبين في نفس اللحظة
      perform pg_advisory_xact_lock(hashtext('pr_number'));
      select coalesce(max(substring(number from '^PR-' || yr || '-(\d+)$')::bigint), 0) + 1
        into n from public.purchase_requests where number like 'PR-' || yr || '-%';
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || yr || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from public, anon, authenticated;

do $$
declare r record; i int := 0; yr text := ''; old_no text; new_no text;
begin
  -- بعد فصل الترقيم حسب النوع (pr_type_numbering.sql) لا يُعاد الترقيم القديم
  if exists (select 1 from public.purchase_requests where number ~ '^(MNT|CONT)-') then return; end if;
  perform pg_advisory_xact_lock(hashtext('pr_number'));
  perform set_config('app.pr_transition', 'on', true);
  for r in select id, number, created_at from public.purchase_requests order by created_at, id loop
    if to_char(r.created_at, 'YYYY') <> yr then yr := to_char(r.created_at, 'YYYY'); i := 0; end if;
    i := i + 1;
    old_no := r.number;
    new_no := 'PR-' || yr || '-' || lpad(i::text, 5, '0');
    if old_no is distinct from new_no then
      update public.purchase_requests set number = new_no where id = r.id;
      update public.notifications set body = replace(body, old_no, new_no)
        where link = '#/requests/' || r.id and body like '%' || old_no || '%';
    end if;
  end loop;
end $$;
