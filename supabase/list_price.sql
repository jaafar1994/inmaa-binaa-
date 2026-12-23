-- =====================================================================
--  السعر قبل التفاوض (اختياري) لكل بند عند تسعير طلب الشراء
--  • list_price على بنود الطلب، وينتقل تلقائياً إلى بنود أمر الشراء عند إصداره.
--  • إذا عدّله المدير بعد صدور الأمر يتحدّث في الأمر أيضاً.
--  • منه يُحسب التوفير في تقرير سرعة استلام الطلبات. لا يغيّر أي سعر أو مجموع.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_request_lines add column if not exists list_price numeric(14,3) check (list_price >= 0);
alter table public.purchase_order_lines   add column if not exists list_price numeric(14,3) check (list_price >= 0);

-- عند إصدار أمر الشراء: يأخذ البند السعر قبل التفاوض من بند الطلب المطابق
create or replace function public.po_line_list_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.list_price is null then
    select l.list_price into new.list_price
      from purchase_orders o
      join purchase_requests r on r.id = o.request_id
      join purchase_request_lines l on l.request_id = r.id
     where o.id = new.order_id and l.item_id = new.item_id and l.quantity = new.quantity and l.unit_price = new.unit_price
       and coalesce(l.supplier_id, r.supplier_id) = o.supplier_id and l.list_price is not null
     order by l.id limit 1;
  end if;
  return new;
end $$;
revoke execute on function public.po_line_list_price() from public, anon, authenticated;
drop trigger if exists trg_po_line_list_price on public.purchase_order_lines;
create trigger trg_po_line_list_price before insert on public.purchase_order_lines
  for each row execute function public.po_line_list_price();

-- تعديل المدير للطلب بعد صدور الأمر
create or replace function public.pr_line_list_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update purchase_order_lines pl set list_price = new.list_price
    from purchase_orders o join purchase_requests r on r.id = o.request_id
   where o.request_id = new.request_id and pl.order_id = o.id
     and pl.item_id = new.item_id and pl.quantity = new.quantity and pl.unit_price = new.unit_price
     and coalesce(new.supplier_id, r.supplier_id) = o.supplier_id
     and pl.list_price is distinct from new.list_price;
  return null;
end $$;
revoke execute on function public.pr_line_list_price() from public, anon, authenticated;
drop trigger if exists trg_pr_line_list_price on public.purchase_request_lines;
create trigger trg_pr_line_list_price after insert or update of list_price on public.purchase_request_lines
  for each row execute function public.pr_line_list_price();

-- تعديل المدير للطلب يحفظ السعر قبل التفاوض (تعديل الدالة الموجودة في مكانها)
do $do$
declare
  d text := pg_get_functiondef('public.admin_update_pr(bigint,jsonb,jsonb)'::regprocedure);
  o text[] := array[
    'unit_price, supplier_id)', 'unit_price, supplier_id, list_price)',
    $q$nullif(l->>'supplier_id', '')::bigint$q$, $q$nullif(l->>'supplier_id', '')::bigint, nullif(l->>'list_price', '')::numeric$q$
  ];
  i int;
begin
  if position('list_price' in d) > 0 then return; end if;
  for i in 1 .. array_length(o, 1) by 2 loop
    if (length(d) - length(replace(d, o[i], ''))) <> length(o[i]) then
      raise exception 'admin_update_pr: لم يُعثر على الموضع %', i;
    end if;
    d := replace(d, o[i], o[i + 1]);
  end loop;
  execute d;
end $do$;
