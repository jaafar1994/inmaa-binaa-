-- =====================================================================
--  النسخة الاحتياطية: عمود «الميزانية» في ورقة القسائم
--  و«موعد السداد» في ورقة أوامر الشراء.
--  يعدّل الدالة backup_sheets الموجودة في مكانها، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
do $do$
declare
  d text := pg_get_functiondef('public.backup_sheets()'::regprocedure);
  o text[] := array[
    $q$u.building_id = b.id), b.notes)$q$,       $q$u.building_id = b.id), (select g.amount from building_budgets g where g.building_id = b.id), b.notes)$q$,
    $q$'عدد الوحدات', 'ملاحظات')$q$,             $q$'عدد الوحدات', 'الميزانية (د.ك)', 'ملاحظات')$q$,
    $q$bk_d(o.expected_date), o.invoice_no$q$,   $q$bk_d(o.expected_date), bk_d(o.due_date), o.invoice_no$q$,
    $q$'تاريخ التوريد المتوقع', 'رقم فاتورة المورد'$q$, $q$'تاريخ التوريد المتوقع', 'موعد السداد', 'رقم فاتورة المورد'$q$
  ];
  i int;
begin
  if position('building_budgets' in d) > 0 then return; end if;
  for i in 1 .. array_length(o, 1) by 2 loop
    if (length(d) - length(replace(d, o[i], ''))) <> length(o[i]) then
      raise exception 'backup_sheets: لم يُعثر على الموضع %', i;
    end if;
    d := replace(d, o[i], o[i + 1]);
  end loop;
  execute d;
end $do$;
