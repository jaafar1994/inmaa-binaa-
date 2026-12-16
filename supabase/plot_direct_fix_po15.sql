-- =====================================================================
--  تصحيح لمرة واحدة (بموافقة صاحب المشروع): أمر الشراء PO-2026-00015 كان
--  للقسيمة "القبلة 39" نفسها وليس للتخزين. يُعلَّم بدون تخزين، وتُحذف حركات
--  استلامه من مخزن القسيمة، وتُحذف أسطر الرصيد التي تصبح صفراً.
--  لا يُشغَّل مرة أخرى (لم يُضف إلى schema.sql).
-- =====================================================================
update purchase_requests set direct_unit = true where number = 'PR-2026-00016';
update purchase_orders   set direct_unit = true where number = 'PO-2026-00015';
with m as (
  select item_id, warehouse_id, sum(quantity) q from stock_movements
   where ref_type = 'po' and ref_id = (select id from purchase_orders where number = 'PO-2026-00015')
   group by item_id, warehouse_id)
update stock s set quantity = s.quantity - m.q, updated_at = now()
  from m where s.item_id = m.item_id and s.warehouse_id = m.warehouse_id;
delete from stock_movements where ref_type = 'po' and ref_id = (select id from purchase_orders where number = 'PO-2026-00015');
delete from stock s where s.quantity = 0
  and s.warehouse_id = (select warehouse_id from purchase_orders where number = 'PO-2026-00015')
  and not exists (select 1 from stock_movements x where x.item_id = s.item_id and x.warehouse_id = s.warehouse_id);
