-- =====================================================================
--  أوامر المقاولات لمن له علاقة بالمقاولات فقط
--  صلاحيات أوامر الشراء (يرى، يرسل، يستلم، يدفع…) واحدة للنوعين. من أُغلقت عنه طلبات المقاولات كلها
--  (لا صفحتها، ولا طلبات غيره، ولا أي مرحلة موافقة فيها) تعمل عنده هذه الصلاحيات على أوامر الصيانة وحدها.
--  بقية الحسابات كما هي. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

create or replace function public.contracting_ok()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from unnest(array['view_requests', 'see_all_pr', 'price', 'gm', 'finance', 'price_final']) k where has_perm(k))
$$;
create or replace function public.po_ok(p_type text, p_wh bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select wh_ok(p_wh) and (p_type is not distinct from 'maintenance' or contracting_ok())
$$;
revoke all on function public.contracting_ok(), public.po_ok(text, bigint) from public, anon;
grant execute on function public.contracting_ok(), public.po_ok(text, bigint) to authenticated;

-- القراءة والكتابة المباشرة
alter policy "read_all" on public.purchase_orders
  using ((select can_read_po()) and wh_ok(warehouse_id) and (request_type is not distinct from 'maintenance' or (select contracting_ok())));
alter policy "po_insert" on public.purchase_orders
  with check (has_perm('po') and status = 'draft'::po_status and po_ok(request_type, warehouse_id));
alter policy "po_update" on public.purchase_orders
  using (status = 'draft'::po_status and has_perm('po_edit') and po_ok(request_type, warehouse_id))
  with check (status = 'draft'::po_status and po_ok(request_type, warehouse_id));
alter policy "po_delete" on public.purchase_orders
  using (status = 'draft'::po_status and po_ok(request_type, warehouse_id)
    and (has_perm('po_del') or (has_perm('po') and created_by = auth.uid() and po_is_empty(id))));
alter policy "read_all" on public.purchase_returns
  using ((select can_read_po()) and wh_ok(warehouse_id) and exists (select 1 from purchase_orders o where o.id = order_id));

-- الإجراءات: الإرسال والإلغاء والاستلام والخصم والمرتجع والفاتورة والدفع والملفات والتواقيع
select pg_temp.swap(f::regprocedure, 'wh_ok(po.warehouse_id)', 'po_ok(po.request_type, po.warehouse_id)')
  from unnest(array['public.set_po_status(bigint,po_status)', 'public.receive_po_line(bigint,numeric,text)', 'public.receive_po_batch(bigint,jsonb,text)',
    'public.set_po_arrived(bigint,timestamptz)', 'public.set_po_discount(bigint,numeric)', 'public.create_purchase_return(bigint,date,text,jsonb)']) f;
select pg_temp.swap('public.doc_perm(text,bigint,text)', 'wh_ok(d.warehouse_id)', 'po_ok(d.request_type, d.warehouse_id)');
select pg_temp.swap('public.costing_po_receivable(text,text,text)', 'public.wh_ok(o.warehouse_id)', 'public.po_ok(o.request_type, o.warehouse_id)');
select pg_temp.swap('public.doc_file_ok(text)', 'wh_ok(o.warehouse_id)', 'po_ok(o.request_type, o.warehouse_id)');
select pg_temp.swap('public.doc_file_ok(text)', 'wh_ok(r.warehouse_id)', 'po_ok(r.request_type, r.warehouse_id)');
select pg_temp.swap('public.doc_signatures(text,bigint)', 'can_read_po() and wh_ok(x.warehouse_id)', 'can_read_po() and po_ok(x.request_type, x.warehouse_id)');
select pg_temp.swap('public.doc_signatures(text,bigint)', 'can_read_po() and wh_ok(t.warehouse_id)',
  'can_read_po() and exists (select 1 from purchase_orders y where y.id = t.order_id and po_ok(y.request_type, y.warehouse_id))');
