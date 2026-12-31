-- حذف الزائد بعد موافقة جعفر (31 ديسمبر 2026): دوال لا يستدعيها الموقع. نصوصها القديمة في سجل git.
drop function if exists public.run_weekly_backup();
drop function if exists public.set_payment_proof(text, bigint, text, text);
drop function if exists public.supplier_ledger_set_proof(bigint, text, text);
