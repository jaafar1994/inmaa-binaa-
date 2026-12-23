-- =====================================================================
--  ترقيم مستقل لكل نوع من طلبات الشراء
--    الصيانة:   MNT-سنة-00001  (تسلسل خاص يبدأ من 1)
--    المقاولات: CONT-سنة-00001 (تسلسل خاص يبدأ من 1)
--  يسري على الطلبات الجديدة فقط، والطلبات القديمة تبقى بأرقامها PR كما هي.
--  أوامر الشراء PO وعروض الأسعار RFQ لا تتغير.
--  لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.
-- =====================================================================

-- الرقم التالي لنوع الطلب = أكبر رقم موجود لنفس النوع في نفس السنة + 1
create or replace function public.next_pr_number(p_type text)
returns text language plpgsql security definer set search_path = public as $$
declare n bigint; yr text := to_char(now(), 'YYYY');
        maint boolean := p_type is not distinct from 'maintenance';
begin
  -- قفل لمنع رقمين متطابقين عند إنشاء طلبين في نفس اللحظة
  perform pg_advisory_xact_lock(hashtext('pr_number'));
  select coalesce(max(substring(number from '-(\d+)$')::bigint), 0) + 1 into n
    from public.purchase_requests
   where number ~ (case when maint then '^MNT-' else '^CONT-' end || yr || '-\d+$');
  return case when maint then 'MNT-' else 'CONT-' end || yr || '-' || lpad(n::text, 5, '0');
end $$;
revoke execute on function public.next_pr_number(text) from public, anon, authenticated;

create or replace function public.set_doc_number()
returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint;
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      new.number := public.next_pr_number(new.request_type);
      return new;
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from public, anon, authenticated;

-- إذا غُيّر نوع الطلب بين صيانة ومقاولات يأخذ رقماً من تسلسل نوعه الجديد، ويتحدّث نص إشعاراته.
-- الطلبات القديمة (PR) لا يتغير رقمها أبداً.
-- (يعمل بعد trg_guard_pr_update حسب ترتيب الأسماء، فلا يتأثر منع تغيير الرقم يدوياً)
create or replace function public.pr_renumber_on_type()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.number ~ '^(MNT|CONT)-'
     and (new.request_type is not distinct from 'maintenance') <> (old.request_type is not distinct from 'maintenance') then
    new.number := public.next_pr_number(new.request_type);
    update public.notifications set body = replace(body, old.number, new.number)
     where (link in ('#/requests/' || new.id, '#/mrequests/' || new.id)
            or link in (select '#/orders/' || o.id from public.purchase_orders o where o.request_id = new.id))
       and body like '%' || old.number || '%';
  end if;
  return new;
end $$;
revoke execute on function public.pr_renumber_on_type() from public, anon, authenticated;
drop trigger if exists trg_pr_renumber on public.purchase_requests;
create trigger trg_pr_renumber before update of request_type on public.purchase_requests
  for each row execute function public.pr_renumber_on_type();
