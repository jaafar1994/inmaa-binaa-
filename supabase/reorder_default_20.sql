-- حد إعادة الطلب الافتراضي = 20، وتعبئة الأصناف التي حدّها صفر بالقيمة 20 (لا يحذف بيانات)
alter table public.items alter column reorder_level set default 20;
update public.items set reorder_level = 20 where reorder_level = 0;
