-- =====================================================================
--  النسخة الأسبوعية بشكل واضح: كل ورقة بعناوين عربية، والأسماء بدل الأرقام
--  (الصنف، المورد، المخزن، القسيمة، الوحدة، المستخدم)، والحالات والتواريخ بالعربي.
--  الدالة السحابية weekly-backup تستدعي backup_sheets() (لمفتاح الخدمة فقط).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- ترجمة الرموز إلى العربية
create or replace function public.bk_lbl(p_kind text, p_code text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_code is null then null
    when p_kind = 'pr' then case p_code
      when 'draft' then 'مسودة' when 'submitted' then 'بانتظار مدير المشتريات' when 'priced' then 'بانتظار المدير العام'
      when 'returned' then 'معاد للتعديل' when 'gm_approved' then 'بانتظار موافقة المالية' when 'fin_approved' then 'بانتظار الاعتماد النهائي'
      when 'approved' then 'معتمد' when 'rejected' then 'مرفوض' when 'ordered' then 'صدر أمر الشراء' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'po' then case p_code
      when 'draft' then 'مسودة' when 'approved' then 'معتمد' when 'sent' then 'مرسل للمورد'
      when 'partially_received' then 'مستلم جزئياً' when 'received' then 'مستلم بالكامل' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'mv' then case p_code
      when 'receipt' then 'إضافة / استلام' when 'issue' then 'صرف' when 'transfer_in' then 'تحويل وارد'
      when 'transfer_out' then 'تحويل صادر' when 'adjustment' then 'تسوية جرد' when 'return_out' then 'مرتجع للمورد' else p_code end
    when p_kind = 'role' then case p_code
      when 'admin' then 'مدير النظام' when 'general_manager' then 'المدير العام' when 'finance' then 'المالية'
      when 'purchasing' then 'مدير المشتريات' when 'storekeeper' then 'أمين مخزن' when 'requester' then 'مقدم طلب' when 'viewer' then 'مشاهد فقط' else p_code end
    when p_kind = 'bs' then case p_code
      when 'planned' then 'مخطط' when 'active' then 'قيد التنفيذ' when 'on_hold' then 'متوقف' when 'completed' then 'مكتمل' else p_code end
    when p_kind = 'rt' then case p_code when 'maintenance' then 'صيانة' when 'contracting' then 'مقاولات' else p_code end
    when p_kind = 'pm' then case p_code
      when 'cash' then 'كاش' when 'knet' then 'كي نت' when 'cheque' then 'شيك' when 'transfer' then 'تحويل بنكي'
      when 'link' then 'رابط' when 'balance' then 'خصم من الرصيد' else p_code end
    when p_kind = 'ev' then case p_code
      when 'submit' then 'قدّم الطلب' when 'price' then 'أدخل الأسعار وأرسل للمدير العام'
      when 'gm_approve' then 'وافق المدير العام' when 'gm_reject' then 'رفض المدير العام الطلب' when 'gm_return' then 'أعاد المدير العام الطلب للتعديل'
      when 'fin_approve' then 'وافقت المالية' when 'fin_reject' then 'رفضت المالية الطلب' when 'fin_return' then 'أعادت المالية الطلب للتعديل'
      when 'final_approve' then 'اعتماد نهائي وإصدار أمر الشراء' when 'cancel' then 'ألغى الطلب'
      when 'admin_edit' then 'تعديل من مدير النظام' when 'admin_po_deleted' then 'حذف أمر الشراء من مدير النظام' else p_code end
    when p_kind = 'rfq' then case p_code when 'open' then 'مفتوح' when 'closed' then 'مغلق' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'led' then case p_code when 'deposit' then 'إيداع' when 'withdraw' then 'سحب' else p_code end
    when p_kind = 'au' then case p_code when 'insert' then 'إضافة' when 'update' then 'تعديل' when 'delete' then 'حذف' else p_code end
    when p_kind = 'tbl' then case p_code
      when 'purchase_requests' then 'طلبات الشراء' when 'purchase_request_lines' then 'بنود طلب الشراء'
      when 'purchase_orders' then 'أوامر الشراء' when 'purchase_order_lines' then 'بنود أمر الشراء'
      when 'purchase_returns' then 'فواتير المرتجع' when 'purchase_return_lines' then 'بنود فاتورة المرتجع'
      when 'rfqs' then 'طلبات عرض السعر' when 'rfq_lines' then 'بنود عرض السعر' when 'rfq_suppliers' then 'موردو عرض السعر'
      when 'rfq_quotes' then 'أسعار الموردين' when 'stock_movements' then 'حركات المخزن' when 'items' then 'الأصناف'
      when 'categories' then 'التصنيفات' when 'warehouses' then 'المخازن' when 'buildings' then 'القسائم'
      when 'building_units' then 'الوحدات' when 'unit_warranties' then 'الكفالات' when 'suppliers' then 'الموردون'
      when 'supplier_items' then 'أصناف الموردين' when 'profiles' then 'المستخدمون' when 'allowed_domains' then 'النطاقات المسموحة'
      when 'supplier_ledger' then 'رصيد الموردين' else p_code end
    else p_code end;
$$;

create or replace function public.bk_ts(t timestamptz)
returns text language sql stable as $$ select to_char(t at time zone 'Asia/Kuwait', 'YYYY-MM-DD HH24:MI') $$;
create or replace function public.bk_d(d date)
returns text language sql immutable as $$ select to_char(d, 'YYYY-MM-DD') $$;
create or replace function public.bk_yn(b boolean)
returns text language sql immutable as $$ select case when b then 'نعم' when not b then 'لا' end $$;

-- كل الأوراق: [{name, headers[], rows[[...]]}]
create or replace function public.backup_sheets()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  res jsonb := '[]'::jsonb;
  r jsonb;
begin
  -- مساعدات أسماء
  create temp table if not exists _u on commit drop as select id, coalesce(nullif(full_name, ''), email) n from profiles;
  create temp table if not exists _w on commit drop as
    select w.id, case when w.kind = 'site' then coalesce(b.name_ar, w.name_ar) || ' (' || coalesce(b.code, w.code) || ')' else w.name_ar end n
    from warehouses w left join buildings b on b.warehouse_id = w.id;
  create temp table if not exists _bu on commit drop as select u.id, u.unit_no n, b.name_ar bn from building_units u join buildings b on b.id = u.building_id;

  -- الأصناف
  select coalesce(jsonb_agg(jsonb_build_array(i.sku, i.name_ar, i.name_en, c.name_ar, i.unit, i.reorder_level, i.unit_cost,
           (select coalesce(sum(s.quantity), 0) from stock s where s.item_id = i.id), bk_yn(i.active), bk_ts(i.created_at)) order by length(i.sku), i.sku), '[]')
    into r from items i left join categories c on c.id = i.category_id;
  res := res || jsonb_build_object('name', 'الأصناف', 'headers', jsonb_build_array('رمز الصنف', 'الاسم بالعربي', 'الاسم بالإنجليزي', 'التصنيف', 'الوحدة', 'حد إعادة الطلب', 'التكلفة (د.ك)', 'الرصيد الإجمالي', 'فعّال', 'تاريخ الإضافة'), 'rows', r);

  -- التصنيفات
  select coalesce(jsonb_agg(jsonb_build_array(c.name_ar, c.name_en, (select count(*) from items i where i.category_id = c.id)) order by c.name_ar), '[]')
    into r from categories c;
  res := res || jsonb_build_object('name', 'التصنيفات', 'headers', jsonb_build_array('التصنيف', 'الاسم بالإنجليزي', 'عدد الأصناف'), 'rows', r);

  -- المخازن
  select coalesce(jsonb_agg(jsonb_build_array(w.code, w.name_ar, case when w.kind = 'site' then 'مخزن قسيمة' else 'مخزن رئيسي' end, w.location, bk_yn(w.active)) order by w.kind, length(w.code), w.code), '[]')
    into r from warehouses w;
  res := res || jsonb_build_object('name', 'المخازن', 'headers', jsonb_build_array('الرمز', 'الاسم', 'النوع', 'الموقع', 'فعّال'), 'rows', r);

  -- المخزون
  select coalesce(jsonb_agg(jsonb_build_array(i.sku, i.name_ar, i.unit, w.n, s.quantity, i.unit_cost, round(s.quantity * coalesce(i.unit_cost, 0), 3), bk_ts(s.updated_at)) order by w.n, i.sku), '[]')
    into r from stock s join items i on i.id = s.item_id left join _w w on w.id = s.warehouse_id;
  res := res || jsonb_build_object('name', 'المخزون', 'headers', jsonb_build_array('رمز الصنف', 'الصنف', 'الوحدة', 'المخزن', 'الكمية', 'التكلفة (د.ك)', 'القيمة (د.ك)', 'آخر تحديث'), 'rows', r);

  -- حركات المخزن
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(m.created_at), bk_lbl('mv', m.movement_type::text), i.sku, i.name_ar, i.unit, w.n, bu.n, m.quantity, m.unit_cost,
           case when m.ref_type = 'po' then (select number from purchase_orders where id = m.ref_id) else m.ref_type || coalesce(' #' || m.ref_id, '') end,
           m.note, u.n) order by m.created_at), '[]')
    into r from stock_movements m left join items i on i.id = m.item_id left join _w w on w.id = m.warehouse_id
    left join _bu bu on bu.id = m.unit_id left join _u u on u.id = m.created_by;
  res := res || jsonb_build_object('name', 'حركات المخزن', 'headers', jsonb_build_array('التاريخ', 'نوع الحركة', 'رمز الصنف', 'الصنف', 'الوحدة', 'المخزن', 'الوحدة السكنية', 'الكمية', 'التكلفة (د.ك)', 'المرجع', 'ملاحظة', 'المستخدم'), 'rows', r);

  -- القسائم
  select coalesce(jsonb_agg(jsonb_build_array(b.code, b.name_ar, b.area, b.block, b.plot_no, b.client_name, b.engineer, b.guard_phone, bk_lbl('bs', b.status::text),
           (select count(*) from building_units u where u.building_id = b.id), b.notes) order by length(b.code), b.code), '[]')
    into r from buildings b;
  res := res || jsonb_build_object('name', 'القسائم', 'headers', jsonb_build_array('الرمز', 'الاسم', 'المنطقة', 'القطعة', 'رقم القسيمة', 'المالك / العميل', 'حارس البناية', 'هاتف الحارس', 'الحالة', 'عدد الوحدات', 'ملاحظات'), 'rows', r);

  -- الوحدات
  select coalesce(jsonb_agg(jsonb_build_array(b.code, b.name_ar, u.unit_no, u.unit_type, u.floor, u.notes) order by b.code, u.unit_no), '[]')
    into r from building_units u join buildings b on b.id = u.building_id;
  res := res || jsonb_build_object('name', 'الوحدات', 'headers', jsonb_build_array('رمز القسيمة', 'القسيمة', 'رقم الوحدة', 'نوع الوحدة', 'الدور', 'ملاحظات'), 'rows', r);

  -- الكفالات
  select coalesce(jsonb_agg(jsonb_build_array(bu.bn, bu.n, i.sku, i.name_ar, s.name, bk_d(k.start_date), bk_d(k.end_date),
           case when k.end_date >= current_date then 'سارية' else 'منتهية' end, bk_yn(k.doc_path is not null), k.notes) order by bu.bn, bu.n), '[]')
    into r from unit_warranties k left join _bu bu on bu.id = k.unit_id left join items i on i.id = k.item_id left join suppliers s on s.id = k.supplier_id;
  res := res || jsonb_build_object('name', 'الكفالات', 'headers', jsonb_build_array('القسيمة', 'الوحدة', 'رمز الصنف', 'الصنف', 'المورد', 'من تاريخ', 'إلى تاريخ', 'الحالة', 'توجد صورة', 'ملاحظات'), 'rows', r);

  -- الموردون
  select coalesce(jsonb_agg(jsonb_build_array(s.name, s.contact_person, s.phone, s.email, s.address,
           (select coalesce(sum(case when l.kind = 'deposit' then l.amount else -l.amount end), 0) from supplier_ledger l where l.supplier_id = s.id),
           bk_yn(s.active), bk_ts(s.created_at)) order by s.name), '[]')
    into r from suppliers s;
  res := res || jsonb_build_object('name', 'الموردون', 'headers', jsonb_build_array('المورد', 'المسؤول', 'الهاتف', 'البريد', 'العنوان', 'رصيدنا لدى المورد (د.ك)', 'فعّال', 'تاريخ الإضافة'), 'rows', r);

  -- أصناف الموردين
  select coalesce(jsonb_agg(jsonb_build_array(s.name, i.sku, i.name_ar, i.unit, x.last_price, bk_d(x.last_date)) order by s.name, i.sku), '[]')
    into r from supplier_items x join suppliers s on s.id = x.supplier_id join items i on i.id = x.item_id;
  res := res || jsonb_build_object('name', 'أصناف الموردين', 'headers', jsonb_build_array('المورد', 'رمز الصنف', 'الصنف', 'الوحدة', 'آخر سعر (د.ك)', 'آخر تاريخ'), 'rows', r);

  -- رصيد الموردين
  select coalesce(jsonb_agg(jsonb_build_array(bk_d(l.entry_date), s.name, bk_lbl('led', l.kind),
           case when l.kind = 'deposit' then l.amount end, case when l.kind = 'withdraw' then l.amount end,
           po.number, bk_lbl('pm', l.payment_method), l.cheque_no, l.notes, bk_yn(l.proof_path is not null), u.n) order by s.name, l.entry_date, l.id), '[]')
    into r from supplier_ledger l join suppliers s on s.id = l.supplier_id left join purchase_orders po on po.id = l.order_id left join _u u on u.id = l.created_by;
  res := res || jsonb_build_object('name', 'رصيد الموردين', 'headers', jsonb_build_array('التاريخ', 'المورد', 'النوع', 'إيداع (د.ك)', 'سحب (د.ك)', 'أمر الشراء', 'نوع الدفع', 'رقم الشيك', 'ملاحظات', 'يوجد إثبات', 'المستخدم'), 'rows', r);

  -- طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, bk_ts(p.created_at), bk_lbl('pr', p.status::text), bk_lbl('rt', p.request_type), w.n, bu.n, s.name, rq.n, bk_d(p.needed_by),
           (select count(*) from purchase_request_lines l where l.request_id = p.id),
           (select round(coalesce(sum(l.quantity * coalesce(l.unit_price, 0)), 0), 3) from purchase_request_lines l where l.request_id = p.id),
           po.number, pb.n, bk_ts(p.priced_at), gb.n, bk_ts(p.gm_at), fb.n, bk_ts(p.fin_at), xb.n, bk_ts(p.final_at), p.last_comment, p.notes) order by p.created_at), '[]')
    into r from purchase_requests p left join _w w on w.id = p.warehouse_id left join _bu bu on bu.id = p.unit_id left join suppliers s on s.id = p.supplier_id
    left join _u rq on rq.id = p.requested_by left join purchase_orders po on po.id = p.po_id
    left join _u pb on pb.id = p.priced_by left join _u gb on gb.id = p.gm_by left join _u fb on fb.id = p.fin_by left join _u xb on xb.id = p.final_by;
  res := res || jsonb_build_object('name', 'طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'التاريخ', 'الحالة', 'نوع الطلب', 'المخزن / القسيمة', 'الوحدة', 'المورد', 'مقدم الطلب', 'مطلوب بتاريخ', 'عدد البنود', 'الإجمالي (د.ك)', 'أمر الشراء', 'سعّره', 'تاريخ التسعير', 'المدير العام', 'تاريخ موافقة المدير العام', 'المالية', 'تاريخ موافقة المالية', 'الاعتماد النهائي', 'تاريخ الاعتماد', 'آخر تعليق', 'ملاحظات'), 'rows', r);

  -- بنود طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.unit_price,
           round(l.quantity * coalesce(l.unit_price, 0), 3), l.note) order by p.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by request_id order by id) rn from purchase_request_lines) l join purchase_requests p on p.id = l.request_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)', 'ملاحظة'), 'rows', r);

  -- مراحل طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, bk_ts(e.created_at), bk_lbl('ev', e.action), bk_lbl('pr', e.from_status::text), bk_lbl('pr', e.to_status::text), e.comment, u.n) order by p.created_at, e.created_at), '[]')
    into r from purchase_request_events e join purchase_requests p on p.id = e.request_id left join _u u on u.id = e.user_id;
  res := res || jsonb_build_object('name', 'مراحل طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'التاريخ', 'الإجراء', 'من حالة', 'إلى حالة', 'التعليق', 'المستخدم'), 'rows', r);

  -- أوامر الشراء
  select coalesce(jsonb_agg(jsonb_build_array(o.number, bk_d(o.order_date), bk_lbl('po', o.status::text), bk_lbl('rt', o.request_type), s.name, w.n, bu.n, pr.number,
           (select count(*) from purchase_order_lines l where l.order_id = o.id),
           (select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_order_lines l where l.order_id = o.id),
           bk_d(o.expected_date), o.invoice_no, bk_lbl('pm', o.payment_method), o.cheque_no,
           case when o.paid then 'تم الدفع' else 'لم يتم الدفع' end, bk_ts(o.paid_at), bk_yn(o.invoice_path is not null), bk_yn(o.proof_path is not null),
           cb.n, ab.n, o.notes) order by o.created_at), '[]')
    into r from purchase_orders o left join suppliers s on s.id = o.supplier_id left join _w w on w.id = o.warehouse_id left join _bu bu on bu.id = o.unit_id
    left join purchase_requests pr on pr.id = o.request_id left join _u cb on cb.id = o.created_by left join _u ab on ab.id = o.approved_by;
  res := res || jsonb_build_object('name', 'أوامر الشراء', 'headers', jsonb_build_array('رقم الأمر', 'التاريخ', 'الحالة', 'نوع الطلب', 'المورد', 'المخزن / القسيمة', 'الوحدة', 'طلب الشراء', 'عدد البنود', 'الإجمالي (د.ك)', 'تاريخ التوريد المتوقع', 'رقم فاتورة المورد', 'نوع الدفع', 'رقم الشيك', 'حالة الدفع', 'تاريخ الدفع', 'توجد فاتورة', 'يوجد إثبات دفع', 'أنشأه', 'اعتمده', 'ملاحظات'), 'rows', r);

  -- بنود أوامر الشراء
  select coalesce(jsonb_agg(jsonb_build_array(o.number, s.name, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.received_qty,
           l.unit_price, round(l.quantity * l.unit_price, 3)) order by o.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by order_id order by id) rn from purchase_order_lines) l join purchase_orders o on o.id = l.order_id left join suppliers s on s.id = o.supplier_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود أوامر الشراء', 'headers', jsonb_build_array('رقم الأمر', 'المورد', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'الكمية المستلمة', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- المرتجعات
  select coalesce(jsonb_agg(jsonb_build_array(x.number, bk_d(x.return_date), o.number, s.name, w.n, x.invoice_no,
           (select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_return_lines l where l.return_id = x.id), x.notes, u.n) order by x.created_at), '[]')
    into r from purchase_returns x left join purchase_orders o on o.id = x.order_id left join suppliers s on s.id = x.supplier_id
    left join _w w on w.id = x.warehouse_id left join _u u on u.id = x.created_by;
  res := res || jsonb_build_object('name', 'المرتجعات', 'headers', jsonb_build_array('رقم المرتجع', 'التاريخ', 'أمر الشراء', 'المورد', 'المخزن', 'رقم الفاتورة', 'الإجمالي (د.ك)', 'ملاحظات', 'المستخدم'), 'rows', r);

  -- بنود المرتجعات
  select coalesce(jsonb_agg(jsonb_build_array(x.number, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.unit_price, round(l.quantity * l.unit_price, 3)) order by x.created_at, l.id), '[]')
    into r from purchase_return_lines l join purchase_returns x on x.id = l.return_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود المرتجعات', 'headers', jsonb_build_array('رقم المرتجع', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- طلبات عرض السعر
  select coalesce(jsonb_agg(jsonb_build_array(q.number, bk_ts(q.created_at), bk_lbl('rfq', q.status), bk_lbl('rt', q.request_type), w.n, bu.n, bk_d(q.needed_by),
           (select count(*) from rfq_lines l where l.rfq_id = q.id), (select count(*) from rfq_suppliers x where x.rfq_id = q.id),
           s.name, pr.number, bk_ts(q.closed_at), u.n, q.notes) order by q.created_at), '[]')
    into r from rfqs q left join _w w on w.id = q.warehouse_id left join _bu bu on bu.id = q.unit_id left join suppliers s on s.id = q.chosen_supplier_id
    left join purchase_requests pr on pr.id = q.pr_id left join _u u on u.id = q.created_by;
  res := res || jsonb_build_object('name', 'طلبات عرض السعر', 'headers', jsonb_build_array('الرقم', 'التاريخ', 'الحالة', 'نوع الطلب', 'المخزن / القسيمة', 'الوحدة', 'آخر موعد للرد', 'عدد الأصناف', 'عدد الموردين', 'المورد المختار', 'طلب الشراء', 'تاريخ الإغلاق', 'مقدم الطلب', 'ملاحظات'), 'rows', r);

  -- بنود عرض السعر
  select coalesce(jsonb_agg(jsonb_build_array(q.number, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity) order by q.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by rfq_id order by id) rn from rfq_lines) l join rfqs q on q.id = l.rfq_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود عرض السعر', 'headers', jsonb_build_array('رقم الطلب', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية'), 'rows', r);

  -- عروض الموردين (لكل مورد في كل طلب)
  select coalesce(jsonb_agg(jsonb_build_array(q.number, s.name, bk_ts(x.sent_at), bk_ts(x.quoted_at), x.delivery_days,
           (select round(coalesce(sum(qt.unit_price * l.quantity), 0), 3) from rfq_quotes qt join rfq_lines l on l.id = qt.rfq_line_id where qt.rfq_supplier_id = x.id),
           bk_yn(q.chosen_supplier_id = x.supplier_id), x.quote_notes) order by q.created_at, s.name), '[]')
    into r from rfq_suppliers x join rfqs q on q.id = x.rfq_id left join suppliers s on s.id = x.supplier_id;
  res := res || jsonb_build_object('name', 'موردو عرض السعر', 'headers', jsonb_build_array('رقم الطلب', 'المورد', 'تاريخ الإرسال', 'تاريخ الرد', 'مدة التوريد (أيام)', 'إجمالي العرض (د.ك)', 'المختار', 'ملاحظات'), 'rows', r);

  -- أسعار الموردين لكل صنف
  select coalesce(jsonb_agg(jsonb_build_array(q.number, s.name, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, qt.unit_price, round(qt.unit_price * l.quantity, 3)) order by q.created_at, s.name, l.id), '[]')
    into r from rfq_quotes qt join rfq_suppliers x on x.id = qt.rfq_supplier_id join rfqs q on q.id = x.rfq_id join rfq_lines l on l.id = qt.rfq_line_id
    left join suppliers s on s.id = x.supplier_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'أسعار الموردين', 'headers', jsonb_build_array('رقم الطلب', 'المورد', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- المستخدمون
  select coalesce(jsonb_agg(jsonb_build_array(p.full_name, p.email, bk_lbl('role', p.role::text), bk_yn(p.active), p.whatsapp, bk_yn(p.signature is not null),
           bk_ts(p.last_seen_at), bk_ts(p.created_at),
           nullif((select string_agg(k || ': ' || case when v::text = 'true' then 'مسموح' else 'ممنوع' end, '، ') from jsonb_each(coalesce(p.perms, '{}')) e(k, v)), '')) order by p.created_at), '[]')
    into r from profiles p;
  res := res || jsonb_build_object('name', 'المستخدمون', 'headers', jsonb_build_array('الاسم', 'البريد', 'الدور', 'فعّال', 'الواتساب', 'يوجد توقيع', 'آخر ظهور', 'تاريخ التسجيل', 'صلاحيات خاصة'), 'rows', r);

  -- النطاقات المسموحة
  select coalesce(jsonb_agg(jsonb_build_array(d.domain, bk_ts(d.created_at), u.n) order by d.domain), '[]')
    into r from allowed_domains d left join _u u on u.id = d.created_by;
  res := res || jsonb_build_object('name', 'النطاقات المسموحة', 'headers', jsonb_build_array('النطاق', 'تاريخ الإضافة', 'أضافه'), 'rows', r);

  -- سجل النشاط
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(a.created_at), coalesce(a.user_name, u.n, 'النظام'), bk_lbl('au', a.action), bk_lbl('tbl', a.table_name), a.label,
           case when a.action = 'update' then
             (select string_agg(f || ': ' || coalesce(a.old_data ->> f, '—') || ' ← ' || coalesce(a.new_data ->> f, '—'), ' | ') from unnest(a.changed) f)
           end) order by a.created_at desc), '[]')
    into r from audit_log a left join _u u on u.id = a.user_id;
  res := res || jsonb_build_object('name', 'سجل النشاط', 'headers', jsonb_build_array('التاريخ', 'المستخدم', 'العملية', 'القسم', 'السجل', 'التغييرات (قبل ← بعد)'), 'rows', r);

  -- الإشعارات
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(n.created_at), u.n, n.title_ar, n.body, case when n.read_at is null then 'غير مقروء' else 'مقروء' end) order by n.created_at desc), '[]')
    into r from notifications n left join _u u on u.id = n.user_id;
  res := res || jsonb_build_object('name', 'الإشعارات', 'headers', jsonb_build_array('التاريخ', 'المستلم', 'العنوان', 'النص', 'الحالة'), 'rows', r);

  return res;
end $$;
revoke execute on function public.backup_sheets() from anon, authenticated, public;
grant execute on function public.backup_sheets() to service_role;
