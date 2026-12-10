-- نوع الدفع: إضافة (رابط)
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));
