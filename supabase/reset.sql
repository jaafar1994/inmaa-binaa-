-- =====================================================================
--  ⚠️ تنظيف كامل: يحذف جداول النظام وكل بياناتها (لا يحذف حسابات المستخدمين)
--  استخدمه فقط عند الإعداد الأول أو إذا أردت البدء من الصفر، ثم شغّل schema.sql
--  ⚠️ FULL RESET: drops all system tables and their data. Then run schema.sql.
-- =====================================================================
drop trigger if exists on_auth_user_created on auth.users;

drop view if exists public.v_stock, public.v_item_totals, public.v_building_summary, public.v_item_price_stats cascade;

drop table if exists
  public.purchase_request_events, public.purchase_request_lines, public.purchase_order_lines,
  public.purchase_orders, public.purchase_requests, public.stock_movements, public.stock,
  public.buildings, public.items, public.categories, public.suppliers, public.warehouses,
  public.profiles cascade;

drop function if exists
  public.handle_new_user, public.my_role, public.has_role, public.apply_stock_movement,
  public.set_doc_number, public.receive_po_line, public.transfer_stock, public.set_po_status,
  public.set_pr_status, public.pr_to_po, public.guard_profile_role, public.building_before_insert,
  public.building_after_update, public.building_after_delete, public.guard_pr_update,
  public.pr_after_insert, public.pr_action, public.can_see_pr, public.can_edit_pr cascade;

drop type if exists public.app_role, public.movement_type, public.pr_status, public.po_status, public.building_status cascade;
