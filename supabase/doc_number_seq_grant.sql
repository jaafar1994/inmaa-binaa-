-- =====================================================================
--  إصلاح: "ليست لديك صلاحية لهذا الإجراء" عند إنشاء طلب شراء أو أمر شراء
--  السبب: عدّادا الترقيم pr_number_seq وpo_number_seq بدون صلاحية للمستخدمين،
--  فكان الترقيم التلقائي يفشل بخطأ permission denied (حتى لمدير النظام).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
grant usage, select on sequence public.pr_number_seq to authenticated;
grant usage, select on sequence public.po_number_seq to authenticated;
