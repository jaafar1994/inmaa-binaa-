-- =====================================================================
--  لكل شيء صلاحية: فصل الصلاحيات التي كانت تجمع أكثر من عمل
--  • الصلاحية الجديدة تتبع القديمة التي خرجت منها (perm_parents) ما لم يضبطها المدير بنفسها،
--    فيبقى لكل حساب ما عنده قبل الفصل بالضبط، بدون تعديل أي حساب.
--  • المنع هنا في قاعدة البيانات، والأزرار في الموقع تتبع القواعد نفسها (js/perms.js).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد po_details_hide.sql
-- =====================================================================
create or replace function public.perm_parents(p_key text)
returns text[] language sql immutable as $$
  select case
    when p_key in ('units_add', 'warranty_add') then array['buildings']
    when p_key in ('units_edit', 'warranty_edit') then array['buildings_edit']
    when p_key in ('move_in', 'move_out', 'move_transfer', 'move_adjust') then array['move']
    when p_key in ('del_items', 'del_categories', 'del_warehouses', 'del_suppliers', 'del_buildings', 'del_pr', 'del_mpr') then array['delete']
    when p_key = 'price_final' then array['price']
    when p_key in ('mrfq', 'mprice_final', 'minvoice', 'mpay') then array['mprice']
    when p_key in ('invoice', 'pay') then array['price', 'po']
    when p_key = 'po_del' then array['po']
    when p_key = 'po_return' then array['receive', 'po']
    when p_key = 'sup_balance' then array['suppliers', 'po', 'finance']
    when p_key = 'sup_pay' then array['sup_balance']
    when p_key like '%\_edit' then array[left(p_key, -5)]
  end
$$;

-- الصلاحية الفعلية: ما ضبطه المدير للحساب، ثم الصلاحية الأصل، ثم الدور
create or replace function public.perm_eff(p_role text, p_perms jsonb, p_key text)
returns boolean language sql immutable as $$
  select case when p_role = 'admin' then true else coalesce(
    (p_perms ->> p_key)::boolean,
    (select bool_or(public.perm_eff(p_role, p_perms, k)) from unnest(public.perm_parents(p_key)) k),
    public.role_perm_default(p_role, p_key)) end
$$;
revoke execute on function public.perm_eff(text, jsonb, text) from public, anon, authenticated;

create or replace function public.user_perm(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select perm_eff(p.role::text, p.perms, p_key) from profiles p where p.id = p_uid and p.active), false)
$$;
create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select perm_eff(p.role::text, p.perms, p_key) from profiles p where p.id = auth.uid() and p.active), false)
$$;

create or replace function public.pr_key(p_type text, p_key text)
returns text language sql immutable as $$
  select case when p_type = 'maintenance' then case p_key
      when 'pr' then 'mpr' when 'see_all_pr' then 'see_all_mpr' when 'price' then 'mprice' when 'rfq' then 'mrfq'
      when 'gm' then 'mgm' when 'finance' then 'mfinance' when 'price_final' then 'mprice_final'
      when 'invoice' then 'minvoice' when 'pay' then 'mpay' when 'del_pr' then 'del_mpr' else p_key end
    else p_key end
$$;

create or replace function public.can_supplier_balance()
returns boolean language sql stable security definer set search_path = public as $$
  select has_perm('sup_balance')
$$;

-- من يعمل على سعر طلبات الصيانة يراه دائماً
create or replace function public.user_mprice_hidden(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from unnest(array['view_mprices', 'mrfq', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'minvoice', 'mpay']) k
                      where user_perm(p_uid, k))
$$;

-- قراءة أوامر الشراء: صفحة الأوامر، أو عمل يحتاجها (تسعير، فاتورة، دفع، حساب المورد)
create or replace function public.can_read_po()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (
       exists (select 1 from unnest(array['view_orders', 'po', 'price', 'price_final', 'mprice', 'mprice_final', 'invoice', 'pay', 'minvoice', 'mpay', 'sup_balance']) k where has_perm(k))
    or (has_perm('view_reports') and has_perm('view_po_details') and (
            has_perm('view_rep_item') or has_perm('view_rep_consumption') or has_perm('view_rep_units')
         or has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_returns')
         or has_perm('view_rep_transport') or has_perm('view_rep_monthly'))))
$$;
create or replace function public.po_details_hidden()
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from unnest(array['view_po_details', 'view_orders', 'po', 'price', 'price_final', 'mprice', 'mprice_final', 'invoice', 'pay', 'minvoice', 'mpay', 'sup_balance']) k where has_perm(k))
$$;

-- ---------- الفاتورة والدفع ----------
-- p_key: invoice أو pay. مستند الصيانة يقبل صلاحية الصيانة أو صلاحية أوامر الشراء
create or replace function public.doc_perm(p_kind text, p_id bigint, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from (select request_type, warehouse_id from purchase_requests where p_kind = 'pr' and id = p_id
                   union all select request_type, warehouse_id from purchase_orders where p_kind = 'po' and id = p_id) d
     where (has_perm(p_key) or pr_perm(d.request_type, p_key)) and wh_ok(d.warehouse_id))
$$;
revoke execute on function public.doc_perm(text, bigint, text) from public, anon, authenticated;

create or replace function public.set_invoice_no(p_kind text, p_id bigint, p_no text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not doc_perm(p_kind, p_id, 'invoice') then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then update purchase_requests set invoice_no = nullif(trim(p_no), '') where id = p_id;
  else update purchase_orders set invoice_no = nullif(trim(p_no), '') where id = p_id; end if;
end $$;
revoke execute on function public.set_invoice_no(text, bigint, text) from public, anon;
grant execute on function public.set_invoice_no(text, bigint, text) to authenticated;

-- الكتابة المباشرة في خانات الفاتورة والدفع (بدون الدوال أعلاه) تحتاج الصلاحية نفسها
create or replace function public.guard_doc_fields()
returns trigger language plpgsql set search_path = public as $$
declare n jsonb := to_jsonb(new); o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) else '{}'::jsonb end; k text;
begin
  if current_user <> 'authenticated' then return new; end if;
  foreach k in array array['invoice_no', 'invoice_path', 'invoice_name', 'invoice_files', 'payment_method', 'cheque_no', 'paid', 'paid_at', 'due_date', 'proof_path', 'proof_name', 'proof_files'] loop
    if coalesce(nullif(nullif(n -> k, 'null'), '[]'), 'false') is distinct from coalesce(nullif(nullif(o -> k, 'null'), '[]'), 'false')
       and not (has_perm(case when k like 'invoice%' then 'invoice' else 'pay' end)
                or pr_perm(new.request_type, case when k like 'invoice%' then 'invoice' else 'pay' end)) then
      raise exception 'NOT_ALLOWED';
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists trg_a_guard_doc on public.purchase_requests;
create trigger trg_a_guard_doc before insert or update on public.purchase_requests for each row execute function public.guard_doc_fields();
drop trigger if exists trg_a_guard_doc on public.purchase_orders;
create trigger trg_a_guard_doc before insert or update on public.purchase_orders for each row execute function public.guard_doc_fields();

-- ---------- الدوال: كل عمل بصلاحيته ----------
-- يستبدل فحص الصلاحية فقط في الدالة الموجودة (بعد p_after)، ويتوقف إذا لم يجده
create or replace function pg_temp.perm_swap(p_fn regprocedure, p_old text, p_new text, p_after text default '')
returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn); h text; r text; i int := position(p_after in d);
begin
  if i = 0 and p_after <> '' then raise exception '%: unexpected definition (%)', p_fn, p_after; end if;
  h := left(d, greatest(i - 1, 0)); r := substr(d, greatest(i, 1));
  if position(p_new in r) > 0 then return; end if;
  if position(p_old in r) = 0 then raise exception '%: unexpected definition (%)', p_fn, p_old; end if;
  execute h || replace(r, p_old, p_new);
end $$;

do $$
declare f record; w text;
begin
  -- الاعتماد النهائي، وإلغاء طلبات الآخرين
  perform pg_temp.perm_swap('public.pr_action(bigint,text,text)', 'pr_perm(pr.request_type, ''price'')', 'pr_perm(pr.request_type, ''price_final'')', 'p_action = ''final_approve''');
  perform pg_temp.perm_swap('public.pr_action(bigint,text,text)', 'not has_perm(''delete'')', 'not pr_perm(pr.request_type, ''del_pr'')');
  perform pg_temp.perm_swap('public.pr_waiting(bigint,uuid)', 'when ''fin_approved'' then pkey := ''mprice''', 'when ''fin_approved'' then pkey := ''mprice_final''');
  perform pg_temp.perm_swap('public.pr_event_notify()', 'notify_perm(''mprice'', who, ''pr_approved''', 'notify_perm(''mprice_final'', who, ''pr_approved''');
  perform pg_temp.perm_swap('public.rfq_notify()', 'notify_perm(''mprice'', new.created_by', 'notify_perm(''mrfq'', new.created_by');
  for f in select oid::regprocedure as p from pg_proc where pronamespace = 'public'::regnamespace and proname = 'rfq_quote_submit' loop
    perform pg_temp.perm_swap(f.p, 'user_perm(id, ''mprice'')', 'user_perm(id, ''mrfq'')');
  end loop;
  if to_regprocedure('public.costing_pr_inbox(text,text,text)') is not null then
    perform pg_temp.perm_swap('public.costing_pr_inbox(text,text,text)', 'r.status::text = ''fin_approved'' and has_perm(''mprice'')', 'r.status::text = ''fin_approved'' and has_perm(''mprice_final'')');
    perform pg_temp.perm_swap('public.costing_pr_inbox(text,text,text)', 'r.status::text = ''fin_approved'' and has_perm(''price'')', 'r.status::text = ''fin_approved'' and has_perm(''price_final'')');
  end if;
  if to_regprocedure('public.costing_stock(text,text,text)') is not null then
    perform pg_temp.perm_swap('public.costing_stock(text,text,text)', 'has_perm(''move'')', 'has_perm(''move_transfer'')');
  end if;
  -- أوامر الشراء
  perform pg_temp.perm_swap('public.set_po_status(bigint,po_status)', 'not has_perm(''po'')', 'not has_perm(''po_del'')', 'p_status = ''cancelled''');
  perform pg_temp.perm_swap('public.set_po_discount(bigint,numeric)', 'if not has_perm(''po'')',
    'if not (has_perm(''po_edit'') or (has_perm(''po'') and exists (select 1 from purchase_orders where id = p_id and status = ''draft'' and created_by = auth.uid())))');
  perform pg_temp.perm_swap('public.create_purchase_return(bigint,date,text,jsonb)', 'if not (has_perm(''po'') or has_perm(''receive''))', 'if not has_perm(''po_return'')');
  -- الفاتورة والدفع
  w := 'if not (has_perm(''price'') or has_perm(''mprice'') or has_perm(''po''))';
  perform pg_temp.perm_swap('public.edit_invoice_files(text,bigint,text,text,text)', w, 'if not doc_perm(p_kind, p_id, ''invoice'')');
  perform pg_temp.perm_swap('public.edit_payment_proof(text,bigint,text,text,text)', w, 'if not doc_perm(p_kind, p_id, ''pay'')');
  perform pg_temp.perm_swap('public.set_payment_proof(text,bigint,text,text)', w, 'if not doc_perm(p_kind, p_id, ''pay'')');
  perform pg_temp.perm_swap('public.set_payment(text,bigint,text,text,boolean)', w, 'if not doc_perm(p_kind, p_id, ''pay'')');
  perform pg_temp.perm_swap('public.set_due_date(text,bigint,date)', w, 'if not doc_perm(p_kind, p_id, ''pay'')');
  -- المخزون والوحدات والكفالات وحساب المورد
  perform pg_temp.perm_swap('public.transfer_stock(bigint,bigint,bigint,numeric,text)', 'has_perm(''move'')', 'has_perm(''move_transfer'')');
  perform pg_temp.perm_swap('public.add_unit_type(text)', 'public.has_perm(''buildings'') or public.has_perm(''buildings_edit'')', 'public.has_perm(''units_add'') or public.has_perm(''units_edit'')');
  perform pg_temp.perm_swap('public.uw_entry_only_doc()', 'has_perm(''buildings_edit'')', 'has_perm(''warranty_edit'')');
  for f in select oid::regprocedure as p from pg_proc where pronamespace = 'public'::regnamespace
             and proname in ('supplier_ledger_add', 'supplier_ledger_update', 'supplier_ledger_edit_proof', 'supplier_ledger_set_proof') loop
    perform pg_temp.perm_swap(f.p, 'if not can_supplier_balance()', 'if not has_perm(''sup_pay'')');
  end loop;
end $$;

-- ---------- الجداول ----------
-- من ينشئ الأمر يستطيع إزالة مسودته الفارغة إذا تعثّر حفظ بنودها
create or replace function public.po_is_empty(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from purchase_order_lines where order_id = p_id)
$$;
revoke execute on function public.po_is_empty(bigint) from public, anon;
grant execute on function public.po_is_empty(bigint) to authenticated;

-- أوامر الشراء: الإنشاء (po)، والتعديل (po_edit)، والحذف (po_del). ومن أنشأ المسودة يكتب بنودها
drop policy if exists "po_update" on public.purchase_orders;
create policy "po_update" on public.purchase_orders for update to authenticated
  using (status = 'draft' and public.has_perm('po_edit')) with check (status = 'draft');
drop policy if exists "po_delete" on public.purchase_orders;
create policy "po_delete" on public.purchase_orders for delete to authenticated
  using (status = 'draft' and (public.has_perm('po_del')
    or (public.has_perm('po') and created_by = auth.uid() and public.po_is_empty(id))));
drop policy if exists "pol_write" on public.purchase_order_lines;
create policy "pol_write" on public.purchase_order_lines for all to authenticated
  using (exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'
                  and (public.has_perm('po_edit') or (public.has_perm('po') and o.created_by = auth.uid()))))
  with check (exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'
                  and (public.has_perm('po_edit') or (public.has_perm('po') and o.created_by = auth.uid()))));

-- الوحدات وأجهزتها، والكفالات
drop policy if exists "bu_insert" on public.building_units;
create policy "bu_insert" on public.building_units for insert to authenticated with check (public.has_perm('units_add'));
drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated using (public.has_perm('units_edit')) with check (public.has_perm('units_edit'));
drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated using (public.has_perm('units_edit'));
drop policy if exists "ui_insert" on public.unit_items;
create policy "ui_insert" on public.unit_items for insert to authenticated with check (public.has_perm('units_add'));
drop policy if exists "ui_update" on public.unit_items;
create policy "ui_update" on public.unit_items for update to authenticated using (public.has_perm('units_edit')) with check (public.has_perm('units_edit'));
drop policy if exists "ui_delete" on public.unit_items;
create policy "ui_delete" on public.unit_items for delete to authenticated using (public.has_perm('units_edit'));
drop policy if exists "uw_insert" on public.unit_warranties;
create policy "uw_insert" on public.unit_warranties for insert to authenticated with check (public.has_perm('warranty_add'));
drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_perm('warranty_edit') or (public.has_perm('warranty_add') and doc_path is null))
  with check (public.has_perm('warranty_edit') or public.has_perm('warranty_add'));
drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated using (public.has_perm('warranty_edit'));

-- حركات المخزون: لكل نوع صلاحيته
drop policy if exists "movements_insert" on public.stock_movements;
create policy "movements_insert" on public.stock_movements for insert to authenticated
  with check (created_by = auth.uid() and public.wh_ok(warehouse_id) and case movement_type::text
    when 'receipt' then public.has_perm('move_in') when 'issue' then public.has_perm('move_out')
    when 'adjustment' then public.has_perm('move_adjust') else false end);

-- الحذف: لكل قسم صلاحيته
drop policy if exists "write_delete" on public.items;
create policy "write_delete" on public.items for delete to authenticated using (public.has_perm('del_items'));
drop policy if exists "write_delete" on public.categories;
create policy "write_delete" on public.categories for delete to authenticated using (public.has_perm('del_categories'));
drop policy if exists "write_delete" on public.warehouses;
create policy "write_delete" on public.warehouses for delete to authenticated using (public.has_perm('del_warehouses'));
drop policy if exists "write_delete" on public.suppliers;
create policy "write_delete" on public.suppliers for delete to authenticated using (public.has_perm('del_suppliers'));
drop policy if exists "write_delete" on public.buildings;
create policy "write_delete" on public.buildings for delete to authenticated using (public.has_perm('del_buildings'));
drop policy if exists "mu_delete" on public.measure_units;
create policy "mu_delete" on public.measure_units for delete to authenticated using (public.has_perm('del_items'));
drop policy if exists "ut_delete" on public.unit_types;
create policy "ut_delete" on public.unit_types for delete to authenticated using (public.has_perm('del_buildings'));
drop policy if exists "pr_delete" on public.purchase_requests;
create policy "pr_delete" on public.purchase_requests for delete to authenticated
  using ((status::text = 'submitted' and (requested_by = auth.uid() or public.pr_perm(request_type, 'del_pr')))
         or (status::text = 'draft' and requested_by = auth.uid()));
drop policy if exists "rfq_delete" on public.rfqs;
create policy "rfq_delete" on public.rfqs for delete to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.pr_perm(request_type, 'del_pr') or public.rfq_owner_can_edit(id));

-- ملفات الفواتير وإثبات الدفع والكفالات
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and case
    when name like 'proof/sup/%' then public.has_perm('sup_pay')
    when name like 'proof/%' then public.has_perm('pay') or public.has_perm('mpay')
    when name like 'warranty/%' then public.has_perm('warranty_add') or public.has_perm('warranty_edit')
    when name like 'po\_pdf/%' then public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice') or public.has_perm('receive')
                                 or public.has_perm('move_in') or public.has_perm('move_out') or public.has_perm('move_transfer') or public.has_perm('move_adjust')
    when name like 'rfq\_pdf/%' then public.has_perm('rfq') or public.has_perm('mrfq')
    else public.has_perm('invoice') or public.has_perm('minvoice') end);
drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and case when name like 'proof/%' then public.has_perm('pay') or public.has_perm('mpay')
    when name like 'po/%' or name like 'pr/%' then public.has_perm('invoice') or public.has_perm('minvoice')
    else public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po') end);
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and case when name like 'proof/%' then public.has_perm('pay') or public.has_perm('mpay')
    when name like 'po/%' or name like 'pr/%' then public.has_perm('invoice') or public.has_perm('minvoice')
    else public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po') end);
