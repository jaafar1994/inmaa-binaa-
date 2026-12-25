-- =====================================================================
--  التوفير = (متوسط عروض الموردين − العرض المختار) + خصم المورد
--  • مثال: ثلاثة عروض 20 و30 و40، المتوسط 30. اختيار عرض 20 يوفّر 10، ثم يُضاف خصم المورد في التقرير.
--  • يدخل في المتوسط كل مورد سعّر كل الأصناف، مهما كان عددهم. من لم يقدّم سعراً لا يدخل في الجمع ولا في العدد.
--  • عرض واحد فقط، أو عرض مختار ليس أقل من المتوسط = لا توفير.
--  • يُحفظ الفرق على أمر الشراء (rfq_saving) عند إصداره للمورد المختار نفسه.
--  • «السعر قبل التفاوض» (list_price) لم يعد يدخل في التوفير. الأسعار المسجّلة سابقاً باقية كما هي.
--  لا يغيّر أي طلب موجود، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists rfq_saving numeric(14,3) not null default 0 check (rfq_saving >= 0);

create or replace function public.po_rfq_saving()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  with q as (select id, chosen_supplier_id from rfqs where pr_id = new.request_id and chosen_supplier_id = new.supplier_id order by id desc limit 1),
  offers as (
    select s.supplier_id, sum(qq.unit_price * l.quantity) as total
      from q join rfq_suppliers s on s.rfq_id = q.id join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     group by s.id, s.supplier_id having count(*) = (select count(*) from rfq_lines x join q on x.rfq_id = q.id))
  select coalesce(greatest(round(avg(total) - max(total) filter (where supplier_id = new.supplier_id), 3), 0), 0) into new.rfq_saving from offers;
  return new;
end $$;
revoke execute on function public.po_rfq_saving() from public, anon, authenticated;
drop trigger if exists trg_po_rfq_saving on public.purchase_orders;
create trigger trg_po_rfq_saving before insert on public.purchase_orders
  for each row execute function public.po_rfq_saving();

-- اختيار عرض مورد: كما كان، بدون تعبئة «السعر قبل التفاوض»
create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint;
begin
  select * into r from rfqs where id = p_rfq for update;
  if not found or not pr_perm(r.request_type, 'rfq') then raise exception 'NOT_ALLOWED'; end if;
  if r.pr_id is not null then raise exception 'RFQ_HAS_PR'; end if;
  select id into v_rs from rfq_suppliers where rfq_id = p_rfq and supplier_id = p_supplier;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = v_rs;
  if v_total is null then raise exception 'NEED_PRICES'; end if;
  if abs(v_total - p_total) > 0.0005 then raise exception 'RFQ_CHANGED'; end if;

  insert into purchase_requests (warehouse_id, unit_id, request_type, needed_by, direct_unit, notes, supplier_id, requested_by)
  values (r.warehouse_id, r.unit_id, case when r.request_type = 'maintenance' then r.request_type else coalesce(nullif(p_type, ''), r.request_type) end, r.needed_by,
          coalesce((select kind::text = 'site' from warehouses where id = r.warehouse_id), false),
          concat_ws(' — ', r.notes, 'من طلب عرض السعر ' || r.number), p_supplier, auth.uid())
  returning id into v_pr;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price)
  select v_pr, l.item_id, l.quantity, l.unit, w.unit_price
    from rfq_lines l left join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
   where l.rfq_id = p_rfq order by l.id;
  update rfqs set status = 'closed', chosen_supplier_id = p_supplier, pr_id = v_pr, closed_at = coalesce(closed_at, now()) where id = p_rfq;
  return v_pr;
end $$;

notify pgrst, 'reload schema';
