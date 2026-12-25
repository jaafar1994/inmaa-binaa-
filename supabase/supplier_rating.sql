-- =====================================================================
--  تقييم الموردين + «متى وصلت المواد فعلاً»
--  1) purchase_orders.arrived_at: وقت وصول المواد الفعلي، يكتبه المستلم (اختياري). إن بقي فارغاً يُحسب من وقت تسجيل الاستلام.
--     الدوال الحالية receive_po_line و receive_po_batch لم تتغيّر (يستخدمها برنامج التكاليف أيضاً)، والدوال الجديدة تستدعيها.
--  2) supplier_ratings(): لكل مورد نسبة «ننصح به»، نصفها للسرعة ونصفها للسعر والخصم:
--     • السرعة: من إصدار أمر الشراء إلى وصول المواد بأيام العمل. تبدأ من 100 وتنقص 20 عن كل يوم عمل.
--     • السعر: عرض المورد مقارنة بمتوسط العروض + نسبة خصمه. المساوي للمتوسط بلا خصم = 70، وكل 1% أرخص أو خصم = نقطتان، وكل 1% أغلى = ناقص نقطتين.
--     • بدون عروض أسعار تُحسب النسبة من السرعة وحدها. أقل من 3 طلبات = تقييم مبدئي.
--     • لا يُقاس طلب سُجّل استلامه خلال 15 دقيقة من إصدار أمره ولم يُكتب وقت وصوله، ولا طلب وصلت مواده قبل إصدار أمره.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists arrived_at timestamptz;

-- وقت الوصول يخص آخر استلام: أي استلام جديد أو تراجع عن الاستلام يفرّغه، ثم تكتبه دوال الاستلام أدناه إن وُجد
create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
      new.received_at := now();
      new.arrived_at := null;
    end if;
  else
    new.received_date := null;
    new.received_at := null;
    new.arrived_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

create or replace function public.set_po_arrived(p_order_id bigint, p_at timestamptz)
returns void language plpgsql security definer set search_path = public as $$
declare po record;
begin
  if not has_perm('receive') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order_id for update;
  if not found or not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('partially_received', 'received') then raise exception 'INVALID_STATUS'; end if;
  if p_at > coalesce(po.received_at, ((po.received_date + 1)::timestamp at time zone 'Asia/Kuwait'), now()) then
    raise exception 'ARRIVED_LATE';
  end if;
  update purchase_orders set arrived_at = p_at where id = p_order_id;
end $$;
revoke execute on function public.set_po_arrived(bigint, timestamptz) from public, anon;
grant execute on function public.set_po_arrived(bigint, timestamptz) to authenticated;

-- الاستلام مع وقت الوصول، في عملية واحدة
create or replace function public.receive_po_batch_at(p_order_id bigint, p_lines jsonb, p_note text default null, p_arrived timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform receive_po_batch(p_order_id, p_lines, p_note);
  if p_arrived is not null then perform set_po_arrived(p_order_id, p_arrived); end if;
end $$;
revoke execute on function public.receive_po_batch_at(bigint, jsonb, text, timestamptz) from public, anon;
grant execute on function public.receive_po_batch_at(bigint, jsonb, text, timestamptz) to authenticated;

create or replace function public.receive_po_line_at(p_line_id bigint, p_qty numeric, p_note text default null, p_arrived timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform receive_po_line(p_line_id, p_qty, p_note);
  if p_arrived is not null then
    perform set_po_arrived((select order_id from purchase_order_lines where id = p_line_id), p_arrived);
  end if;
end $$;
revoke execute on function public.receive_po_line_at(bigint, numeric, text, timestamptz) from public, anon;
grant execute on function public.receive_po_line_at(bigint, numeric, text, timestamptz) to authenticated;

-- أيام العمل (بالكسور) بين وقتين، بإعدادات الدوام نفسها في تقرير أداء المشتريات والتذكيرات
create or replace function public.work_days(p_from timestamptz, p_to timestamptz)
returns numeric language sql stable security definer set search_path = public as $$
  with c as (
    select coalesce(v->>'start', '08:00')::time as s, coalesce(v->>'end', '17:00')::time as e,
           coalesce(v->'weekend', '[5]') as we, coalesce(v->'holidays', '[]') as ho
      from (select (select value from app_settings where key = 'approval_reminders') as v) x)
  select coalesce(sum(greatest(extract(epoch from
           least(p_to, (d + c.e) at time zone 'Asia/Kuwait') - greatest(p_from, (d + c.s) at time zone 'Asia/Kuwait')), 0)
           / extract(epoch from c.e - c.s)), 0)::numeric
    from c, generate_series((p_from at time zone 'Asia/Kuwait')::date::timestamp, (p_to at time zone 'Asia/Kuwait')::date::timestamp, interval '1 day') d
   where not c.we @> to_jsonb(extract(isodow from d)::int) and not c.ho @> to_jsonb(to_char(d, 'YYYY-MM-DD'))
$$;
revoke execute on function public.work_days(timestamptz, timestamptz) from public, anon, authenticated;

-- أرقام العروض والخصم لا تصل لمن أُخفي عنه السعر، والنسبة نفسها واحدة للجميع
create or replace function public.supplier_ratings()
returns table (supplier_id bigint, score int, preliminary boolean, rate text, speed_score int, price_score int,
               orders int, avg_days numeric, day_minutes int, unmeasured int, offers int, offer_pct numeric, discount_pct numeric)
language sql stable security definer set search_path = public as $$
  with o as (
    select p.*, case when p.request_id is not null then p.created_at   -- يصدر الأمر عند الاعتماد النهائي للطلب
                else (select min(a.created_at) from audit_log a where a.table_name = 'purchase_orders' and a.record_id = p.id::text
                        and a.new_data->>'status' = 'approved') end as started,
           coalesce(p.arrived_at, p.received_at) as ended,
           (select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_order_lines l where l.order_id = p.id) as gross
      from purchase_orders p where p.status not in ('draft', 'cancelled')),
  timed as (
    select o.supplier_id, x.days, o.status = 'received' as done, o.status = 'received' and o.ended is not null as exact
      from o cross join lateral (select case
        when o.started is null then null
        when o.status <> 'received' then (select w from work_days(o.started, now()) w where w > 2)   -- لم يكتمل وصوله وتجاوز يومي عمل
        when o.ended is null then   -- تاريخ بدون وقت
          case when o.received_date <= (o.started at time zone 'Asia/Kuwait')::date then 0.5
               else work_days(((o.started at time zone 'Asia/Kuwait')::date + 1)::timestamp at time zone 'Asia/Kuwait',
                              (o.received_date + 1)::timestamp at time zone 'Asia/Kuwait') end
        when o.ended < o.started or (o.arrived_at is null and o.ended < o.started + interval '15 minutes') then null
        else work_days(o.started, o.ended) end as days) x),
  speed as (
    select t.supplier_id, count(t.days)::int as n, avg(t.days) as d, avg(t.days) filter (where t.exact or t.days > 2) as shown,
           avg(greatest(0, 100 - 20 * t.days)) filter (where t.days is not null) as pts
      from timed t group by 1),
  disc as (select o.supplier_id, 100 * sum(coalesce(o.discount, 0)) / nullif(sum(o.gross), 0) as pct from o group by 1),
  offer as (   -- العروض التي سعّرت كل الأصناف
    select s.rfq_id, s.supplier_id, sum(qq.unit_price * l.quantity) as total
      from rfq_suppliers s join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     group by s.id, s.rfq_id, s.supplier_id having count(*) = (select count(*) from rfq_lines x where x.rfq_id = s.rfq_id)),
  versus as (
    select f.supplier_id, 100 * (a.av - f.total) / a.av as pct
      from offer f join (select rfq_id, avg(total) as av from offer group by 1 having count(*) > 1) a on a.rfq_id = f.rfq_id where a.av > 0),
  price as (select v.supplier_id, count(*)::int as n, avg(v.pct) as pct from versus v group by 1),
  pts as (
    select s.id, sp.n as sn, sp.d, sp.shown, case when sp.n > 0 then sp.pts end as sp, pr.n as pn, pr.pct as opct, di.pct as dpct,
           case when pr.n > 0 then least(100, greatest(0, 70 + 2 * (pr.pct + coalesce(di.pct, 0)))) end as pp
      from suppliers s left join speed sp on sp.supplier_id = s.id left join price pr on pr.supplier_id = s.id left join disc di on di.supplier_id = s.id)
  select p.id, round(case when p.sp is null then p.pp when p.pp is null then p.sp else (p.sp + p.pp) / 2 end)::int,
         greatest(coalesce(p.sn, 0), coalesce(p.pn, 0)) < 3,
         case when p.sp is null then null when p.d <= 1 then 'fast' when p.d <= 2 then 'mid' else 'slow' end,
         round(p.sp)::int, round(p.pp)::int, coalesce(p.sn, 0), round(p.shown, 4),
         (select (extract(epoch from coalesce(v->>'end', '17:00')::time - coalesce(v->>'start', '08:00')::time) / 60)::int
            from (select (select value from app_settings where key = 'approval_reminders') as v) c),
         (select count(*)::int from timed t where t.supplier_id = p.id and t.done and t.days is null),
         coalesce(p.pn, 0), case when not mprice_hidden() then round(p.opct, 1) end, case when not mprice_hidden() then round(p.dpct, 1) end
    from pts p
   where supplier_reader() and (p.sn is not null or p.pn is not null)
$$;
revoke execute on function public.supplier_ratings() from public, anon;
grant execute on function public.supplier_ratings() to authenticated;

notify pgrst, 'reload schema';
