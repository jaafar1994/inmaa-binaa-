-- =====================================================================
--  مراجعة الأمان (31 ديسمبر 2026) — الجزء 2 من 2
--  يُطبَّق بعد نشر الواجهة الجديدة (js/app.js يقرأ من profiles_full). قبلها يتوقف الدخول في النسخة القديمة.
--  بريد الزملاء وجوالهم وآخر ظهورهم لا يقرؤها الموظف العادي. الاسم والدور والواتساب تبقى لأن شاشات العمل تحتاجها.
-- =====================================================================
begin;
revoke select on public.profiles from authenticated, anon;
grant select (id, full_name, role, active, whatsapp, perms, building_ids, created_at) on public.profiles to authenticated;
commit;
