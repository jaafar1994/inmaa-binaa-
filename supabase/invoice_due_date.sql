-- =====================================================================
--  موعد سداد الفاتورة — Invoice due date + reminder before it
--  موعد السداد يُسجَّل في خانات الدفع (طلب الشراء وأمر الشراء)، وينتقل من الطلب إلى أمره.
--  كل يوم الساعة 8 صباحاً بتوقيت الكويت يصل إشعار في الجرس عن كل فاتورة غير مدفوعة:
--    مرة قبل الموعد بثلاثة أيام، ومرة يوم الموعد.
--  يصل إلى المالية ومدير المشتريات ومدير النظام. تغيير الموعد يعيد التنبيه للموعد الجديد.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists due_date date;
alter table public.purchase_orders   add column if not exists due_date date;

-- التنبيهات المرسلة: يمنع تكرار نفس التنبيه لنفس الموعد
create table if not exists public.invoice_due_alerts (
  order_id bigint not null references public.purchase_orders(id) on delete cascade,
  due_date date   not null,
  stage    text   not null check (stage in ('soon', 'due')),
  sent_at  timestamptz not null default now(),
  primary key (order_id, due_date, stage)
);
alter table public.invoice_due_alerts enable row level security;   -- internal: no policies
revoke all on public.invoice_due_alerts from anon, authenticated;

-- نفس صلاحية تسجيل الدفع؛ الطلب وأمر الشراء الصادر منه يبقيان متطابقين
create or replace function public.set_due_date(p_kind text, p_id bigint, p_date date)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (has_perm('price') or has_perm('mprice') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set due_date = p_date where id = p_id;
    update purchase_orders set due_date = p_date
     where id = (select r.po_id from purchase_requests r where r.id = p_id);
  elsif p_kind = 'po' then
    update purchase_orders set due_date = p_date where id = p_id;
    update purchase_requests set due_date = p_date where po_id = p_id;
  else
    raise exception 'NOT_ALLOWED';
  end if;
end $$;
revoke execute on function public.set_due_date(text, bigint, date) from public, anon;
grant execute on function public.set_due_date(text, bigint, date) to authenticated;

-- أمر الشراء الصادر من طلب يأخذ موعد السداد (لنفس مورد الطلب فقط، مثل بيانات الدفع)
create or replace function public.po_inherit_due_date()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.request_id is not null and new.due_date is null then
    select r.due_date into new.due_date from purchase_requests r
     where r.id = new.request_id and (r.supplier_id is null or r.supplier_id = new.supplier_id);
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_due_date() from public, anon, authenticated;
drop trigger if exists trg_po_inherit_due_date on public.purchase_orders;
create trigger trg_po_inherit_due_date before insert on public.purchase_orders
  for each row execute function public.po_inherit_due_date();

-- إرسال تنبيهات اليوم؛ ترجع عدد الفواتير التي أُرسل عنها تنبيه
create or replace function public.invoice_due_notify()
returns int language plpgsql security definer set search_path = public as $$
declare
  o record; v_today date := (now() at time zone 'Asia/Kuwait')::date;
  d int; v_stage text; ar text; en text; left_txt text; sent int := 0;
begin
  for o in
    select p.id, p.number, p.invoice_no, p.due_date, coalesce(s.name, '') as supplier,
           coalesce((select sum(l.quantity * coalesce(l.unit_price, 0)) from purchase_order_lines l where l.order_id = p.id), 0)
             - coalesce(p.discount, 0)
             - coalesce((select sum(rl.quantity * coalesce(rl.unit_price, 0)) from purchase_returns r
                           join purchase_return_lines rl on rl.return_id = r.id where r.order_id = p.id), 0) as amount
      from purchase_orders p left join suppliers s on s.id = p.supplier_id
     where not p.paid and p.due_date <= v_today + 3 and p.status::text not in ('draft', 'cancelled')
     order by p.due_date, p.id
  loop
    d := o.due_date - v_today;
    v_stage := case when d > 0 then 'soon' else 'due' end;
    insert into invoice_due_alerts (order_id, due_date, stage) values (o.id, o.due_date, v_stage)
      on conflict do nothing;
    if not found then continue; end if;
    if d > 0 then
      ar := 'اقترب موعد سداد فاتورة'; en := 'Invoice payment due soon';
      left_txt := case d when 1 then 'غداً' when 2 then 'بعد يومين' else 'بعد ' || d || ' أيام' end;
    elsif d = 0 then
      ar := 'موعد سداد فاتورة اليوم'; en := 'Invoice payment due today'; left_txt := 'اليوم';
    else
      ar := 'فاتورة تجاوزت موعد السداد'; en := 'Invoice payment overdue'; left_txt := 'متأخرة';
    end if;
    perform notify_roles(array['admin', 'finance', 'purchasing'], null, 'invoice_due', ar, en,
      o.supplier || coalesce(' — فاتورة ' || nullif(o.invoice_no, ''), '') || ' — ' || o.number
        || ' — ' || to_char(o.amount, 'FM999,999,999,990.000') || ' د.ك'
        || ' — ' || to_char(o.due_date, 'DD/MM/YYYY') || ' (' || left_txt || ')',
      '#/orders/' || o.id);
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.invoice_due_notify() from public, anon, authenticated;

-- يومياً الساعة 8 صباحاً بتوقيت الكويت (05:00 UTC)
create extension if not exists pg_cron;
select cron.schedule('invoice-due-notify', '0 5 * * *', 'select public.invoice_due_notify()');
