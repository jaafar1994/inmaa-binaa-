-- =====================================================================
--  الإشعارات — Notifications
--  (included in schema.sql; this file can also be run on its own)
-- =====================================================================
create table if not exists public.notifications (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  kind        text not null,
  title_ar    text not null,
  title_en    text,
  body        text,
  link        text,
  read_at     timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists notifications_user_idx on public.notifications(user_id, created_at desc);
create index if not exists notifications_unread_idx on public.notifications(user_id) where read_at is null;

alter table public.notifications enable row level security;
drop policy if exists "notif_read" on public.notifications;
create policy "notif_read" on public.notifications for select to authenticated using (user_id = auth.uid());
drop policy if exists "notif_update" on public.notifications;
create policy "notif_update" on public.notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "notif_delete" on public.notifications;
create policy "notif_delete" on public.notifications for delete to authenticated using (user_id = auth.uid());
grant select, update, delete on public.notifications to authenticated;

-- Send one notification to a list of users (skips nulls and duplicates)
create or replace function public.notify_users(p_users uuid[], p_kind text, p_title_ar text, p_title_en text, p_body text, p_link text)
returns void language sql security definer set search_path = public as $$
  insert into notifications (user_id, kind, title_ar, title_en, body, link)
  select distinct u, p_kind, p_title_ar, p_title_en, p_body, p_link
    from unnest(p_users) as u
    join profiles p on p.id = u and p.active
   where u is not null;
$$;

-- Send to everyone holding one of the roles (except the person who did the action).
-- If nobody holds those roles, the system admins are notified instead.
create or replace function public.notify_roles(p_roles text[], p_exclude uuid, p_kind text, p_title_ar text, p_title_en text, p_body text, p_link text)
returns void language plpgsql security definer set search_path = public as $$
declare targets uuid[];
begin
  select array_agg(id) into targets from profiles
   where active and role::text = any(p_roles) and id is distinct from p_exclude;
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from p_exclude;
  end if;
  if targets is not null then
    perform notify_users(targets, p_kind, p_title_ar, p_title_en, p_body, p_link);
  end if;
end $$;

-- Purchase request workflow → notify the next person in the chain
create or replace function public.pr_event_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pr record; total numeric; amount text; po record; who uuid := new.user_id;
  link text := '#/requests/' || new.request_id;
  requester uuid[];
begin
  select r.*, coalesce(w.name_ar, '') as wname, coalesce(p.full_name, '') as req_name
    into pr
    from purchase_requests r
    left join warehouses w on w.id = r.warehouse_id
    left join profiles p on p.id = r.requested_by
   where r.id = new.request_id;
  if not found then return new; end if;
  requester := case when pr.requested_by is distinct from who then array[pr.requested_by] else array[]::uuid[] end;
  select sum(quantity * coalesce(unit_price, 0)) into total from purchase_request_lines where request_id = pr.id;
  amount := to_char(coalesce(total, 0), 'FM999,999,999,990.000') || ' د.ك';

  if new.action = 'submit' then
    perform notify_roles(array['purchasing'], who, 'pr_submitted',
      'طلب شراء جديد بانتظار التسعير', 'New purchase request to price',
      pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);

  elsif new.action = 'price' then
    perform notify_roles(array['general_manager'], who, 'pr_priced',
      'طلب شراء بانتظار موافقتك', 'Purchase request awaiting your approval',
      pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافق المدير العام — بانتظار الاعتماد النهائي', 'Approved by GM — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'gm_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعاد المدير العام الطلب للتعديل', 'Request returned for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفض المدير العام طلب الشراء', 'Purchase request rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'final_approve' then
    select o.id, o.number, coalesce(s.name, '') as supplier into po
      from purchase_orders o left join suppliers s on s.id = o.supplier_id where o.id = pr.po_id;
    if found then
      perform notify_users(requester, 'po_issued',
        'صدر أمر الشراء لطلبك', 'A purchase order was issued for your request',
        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_roles(array['storekeeper'], who, 'po_issued',
        'أمر شراء جديد — استعد للاستلام', 'New purchase order — prepare to receive',
        po.number || ' — ' || po.supplier || case when pr.wname <> '' then ' — ' || pr.wname else '' end, '#/orders/' || po.id);
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_pr_event_notify on public.purchase_request_events;
create trigger trg_pr_event_notify after insert on public.purchase_request_events
  for each row execute function public.pr_event_notify();

-- Item drops to (or below) its reorder level → notify purchasing & storekeepers once
create or replace function public.stock_low_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare it record; after_total numeric; before_total numeric;
begin
  if new.quantity >= old.quantity then return new; end if;
  select id, sku, name_ar, unit, reorder_level into it from items where id = new.item_id;
  if not found or it.reorder_level <= 0 then return new; end if;
  select coalesce(sum(quantity), 0) into after_total from stock where item_id = new.item_id;
  before_total := after_total + (old.quantity - new.quantity);
  if before_total > it.reorder_level and after_total <= it.reorder_level then
    perform notify_roles(array['purchasing', 'storekeeper'], null, 'low_stock',
      'صنف وصل حد إعادة الطلب', 'Item reached its reorder level',
      it.sku || ' — ' || it.name_ar || ' — ' || to_char(after_total, 'FM999,999,990.###') || ' ' || it.unit, '#/reports/low');
  end if;
  return new;
end $$;
drop trigger if exists trg_stock_low_notify on public.stock;
create trigger trg_stock_low_notify after update of quantity on public.stock
  for each row execute function public.stock_low_notify();

-- Purchase order fully received → notify purchasing and the original requester
create or replace function public.po_received_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare req uuid; sup text;
begin
  if new.status = 'received' and old.status is distinct from 'received' then
    select coalesce(name, '') into sup from suppliers where id = new.supplier_id;
    perform notify_roles(array['purchasing'], auth.uid(), 'po_received',
      'تم استلام أمر الشراء بالكامل', 'Purchase order fully received',
      new.number || ' — ' || sup, '#/orders/' || new.id);
    select requested_by into req from purchase_requests where id = new.request_id;
    if req is not null and req is distinct from auth.uid()
       and not exists (select 1 from profiles where id = req and role::text = 'purchasing') then
      perform notify_users(array[req], 'po_received',
        'وصلت المواد المطلوبة', 'Your requested materials were received',
        new.number || ' — ' || sup, '#/orders/' || new.id);
    end if;
  end if;
  return new;
end $$;
drop trigger if exists trg_po_received_notify on public.purchase_orders;
create trigger trg_po_received_notify after update of status on public.purchase_orders
  for each row execute function public.po_received_notify();

-- Internal functions: not callable through the API
revoke execute on function public.notify_users(uuid[], text, text, text, text, text) from public, anon, authenticated;
revoke execute on function public.notify_roles(text[], uuid, text, text, text, text, text) from public, anon, authenticated;
revoke execute on function public.pr_event_notify() from public, anon, authenticated;
revoke execute on function public.stock_low_notify() from public, anon, authenticated;
revoke execute on function public.po_received_notify() from public, anon, authenticated;

-- Live updates (Supabase Realtime)
do $$ begin
  alter publication supabase_realtime add table public.notifications;
exception when duplicate_object then null; when undefined_object then null; end $$;
