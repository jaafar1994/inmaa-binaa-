-- ترقيم أوامر الشراء: عدّاد مستقل يبدأ من 1 (PO-سنة-00001، 00002، ...)
-- لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.

create sequence if not exists public.pr_number_seq start 1;
create sequence if not exists public.po_number_seq start 1;

create or replace function public.set_doc_number()
returns trigger language plpgsql set search_path = public as $$
declare n bigint;
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      n := nextval('public.pr_number_seq');
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from authenticated;

-- إعادة ترقيم أوامر الشراء الحالية بالترتيب (مرة واحدة فقط)
do $$
declare r record; i int := 0; old_no text; new_no text;
begin
  if exists (select 1 from public.app_settings where key = 'po_renumbered') then return; end if;
  for r in select id, number, created_at from public.purchase_orders order by created_at, id loop
    i := i + 1;
    old_no := r.number;
    new_no := 'PO-' || to_char(r.created_at, 'YYYY') || '-' || lpad(i::text, 5, '0');
    if old_no is distinct from new_no then
      update public.purchase_orders set number = new_no where id = r.id;
      update public.notifications set body = replace(body, old_no, new_no)
        where link = '#/orders/' || r.id and body like '%' || old_no || '%';
    end if;
  end loop;
  perform setval('public.po_number_seq', greatest(i, 1), i > 0);
  insert into public.app_settings(key, value) values ('po_renumbered', '"done"'::jsonb);
end $$;
