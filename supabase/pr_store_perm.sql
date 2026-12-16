-- =====================================================================
--  طلب شراء للمخزن: نفس طلب الشراء العادي ومراحله، لكنه يُخزَّن عند الاستلام.
--  له صلاحية خاصة pr_store (افتراضياً لمدير المشتريات)، يضبطها المدير من 🔐 الصلاحيات.
--  طلب الشراء العادي للقسائم (بدون تخزين) يبقى بصلاحية pr.
--  يحذف دالة store_po_approve (أمر الشراء المباشر بدون موافقات) التي أُلغيت.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq', 'pr_store') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('pr_store'))
              and status = 'submitted' and requested_by = auth.uid());

-- طلب يُخزَّن يحتاج صلاحية "طلب شراء للمخزن" (أو التسعير، لتحويل طلب عرض السعر)،
-- وطلب القسيمة بدون تخزين يحتاج صلاحية "طلب شراء"
create or replace function public.pr_store_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if new.direct_unit and not has_perm('pr') then raise exception 'NOT_ALLOWED'; end if;
  if not new.direct_unit and not (has_perm('pr_store') or has_perm('price')) then raise exception 'NOT_ALLOWED'; end if;
  return new;
end $$;
revoke execute on function public.pr_store_check() from anon, public, authenticated;
drop trigger if exists trg_pr_store_check on public.purchase_requests;
create trigger trg_pr_store_check before insert on public.purchase_requests
  for each row execute function public.pr_store_check();

drop function if exists public.store_po_approve(bigint);
