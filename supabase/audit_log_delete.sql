-- =====================================================================
--  سجل النشاط: السماح لمدير النظام فقط بحذف حركات من السجل
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
drop policy if exists audit_log_admin_delete on public.audit_log;
create policy audit_log_admin_delete on public.audit_log for delete to authenticated using (public.my_role() = 'admin');
grant delete on public.audit_log to authenticated;
