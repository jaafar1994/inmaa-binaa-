-- =====================================================================
--  نظام إدارة المشتريات والمخازن - Procurement & Inventory System
--  Run this whole file once in Supabase: SQL Editor -> New query -> Run
-- =====================================================================

-- ---------- Roles ----------
do $$ begin
  create type app_role as enum ('admin', 'general_manager', 'purchasing', 'storekeeper', 'requester', 'viewer');
exception when duplicate_object then null; end $$;
-- admin = مدير النظام | general_manager = المدير العام | purchasing = مدير المشتريات
-- storekeeper = أمين المخزن | requester = مقدم طلب | viewer = مشاهد فقط
alter type app_role add value if not exists 'general_manager';
alter type app_role add value if not exists 'requester';

-- ---------- Profiles (one per auth user) ----------
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  email       text,
  full_name   text,
  role        app_role not null default 'viewer',
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
-- e-signature (PNG image as data URL)
alter table public.profiles add column if not exists signature text;
alter table public.profiles drop constraint if exists profiles_signature_size;
alter table public.profiles add constraint profiles_signature_size check (signature is null or (signature like 'data:image/png;base64,%' and length(signature) < 400000));

-- First user to sign up becomes admin, everyone else starts as viewer
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name, role)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email, '@', 1)),
    case when exists (select 1 from public.profiles) then 'viewer'::app_role else 'admin'::app_role end
  );
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Users who signed up before this script ran get a profile; the earliest becomes admin if there is none
insert into public.profiles (id, email, full_name, role)
select u.id, u.email, coalesce(u.raw_user_meta_data->>'full_name', split_part(u.email, '@', 1)), 'viewer'
  from auth.users u
 where not exists (select 1 from public.profiles p where p.id = u.id);
update public.profiles set role = 'admin'
 where id = (select id from public.profiles order by created_at, id limit 1)
   and not exists (select 1 from public.profiles where role = 'admin');

-- Role helpers (security definer so they bypass RLS on profiles)
create or replace function public.my_role()
returns app_role language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and active
$$;

drop function if exists public.has_role(app_role[]) cascade;  -- old version (policies are recreated below)
create or replace function public.has_role(roles text[])
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select role::text = any(roles) from public.profiles where id = auth.uid() and active), false)
$$;

-- ---------- Per-account permissions (صلاحيات كل حساب) ----------
-- profiles.perms holds only the admin's overrides, e.g. {"move": true, "view_reports": false};
-- anything not listed follows the account's role. System admins always have every permission.
alter table public.profiles add column if not exists perms jsonb not null default '{}'::jsonb;

create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean, public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = auth.uid() and p.active), false)
$$;
revoke execute on function public.has_perm(text) from anon, public;
grant execute on function public.has_perm(text) to authenticated;

-- ---------- Master data ----------
create table if not exists public.warehouses (
  id          bigint generated always as identity primary key,
  code        text not null unique,
  name_ar     text not null,
  name_en     text,
  location    text,
  kind        text not null default 'main' check (kind in ('main', 'site')),  -- main = مخزن رئيسي, site = مخزن قسيمة
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
alter table public.warehouses add column if not exists kind text not null default 'main' check (kind in ('main', 'site'));

-- ---------- Buildings / plots (القسائم) — each one gets its own site warehouse ----------
do $$ begin
  create type building_status as enum ('planned', 'active', 'on_hold', 'completed');
exception when duplicate_object then null; end $$;

create table if not exists public.buildings (
  id            bigint generated always as identity primary key,
  code          text not null unique,               -- رقم/رمز القسيمة
  name_ar       text not null,
  name_en       text,
  area          text,                               -- المنطقة
  block         text,                               -- القطعة
  plot_no       text,                               -- رقم القسيمة
  client_name   text,                               -- المالك / العميل
  engineer      text,                               -- حارس البناية
  guard_phone   text,                               -- رقم هاتف الحارس
  status        building_status not null default 'active',
  notes         text,
  active        boolean not null default true,
  warehouse_id  bigint unique references public.warehouses(id),
  created_at    timestamptz not null default now()
);

-- Create the site warehouse automatically
alter table public.buildings add column if not exists guard_phone text;

create or replace function public.building_before_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare w_id bigint;
begin
  insert into warehouses (code, name_ar, name_en, location, kind, active)
  values ('SITE-' || new.code, new.name_ar, new.name_en,
          concat_ws(' - ', new.area, nullif('ق ' || coalesce(new.block, ''), 'ق '), nullif('قسيمة ' || coalesce(new.plot_no, ''), 'قسيمة ')),
          'site', new.active)
  returning id into w_id;
  new.warehouse_id := w_id;
  return new;
end $$;
drop trigger if exists trg_building_before_insert on public.buildings;
create trigger trg_building_before_insert before insert on public.buildings
  for each row execute function public.building_before_insert();

-- Keep the site warehouse in sync with the building
create or replace function public.building_after_update()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update warehouses
     set code = 'SITE-' || new.code, name_ar = new.name_ar, name_en = new.name_en,
         location = concat_ws(' - ', new.area, nullif('ق ' || coalesce(new.block, ''), 'ق '), nullif('قسيمة ' || coalesce(new.plot_no, ''), 'قسيمة ')),
         active = new.active
   where id = new.warehouse_id;
  return new;
end $$;
drop trigger if exists trg_building_after_update on public.buildings;
create trigger trg_building_after_update after update on public.buildings
  for each row execute function public.building_after_update();

-- Deleting a building removes its warehouse (fails if the site already has movements)
create or replace function public.building_after_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  delete from warehouses where id = old.warehouse_id;
  return old;
end $$;
drop trigger if exists trg_building_after_delete on public.buildings;
create trigger trg_building_after_delete after delete on public.buildings
  for each row execute function public.building_after_delete();

create table if not exists public.categories (
  id          bigint generated always as identity primary key,
  name_ar     text not null,
  name_en     text,
  created_at  timestamptz not null default now()
);

create table if not exists public.items (
  id            bigint generated always as identity primary key,
  sku           text not null unique,
  name_ar       text not null,
  name_en       text,
  category_id   bigint references public.categories(id) on delete set null,
  unit          text not null default 'pcs',
  reorder_level numeric(14,3) not null default 0 check (reorder_level >= 0),
  unit_cost     numeric(14,3) not null default 0 check (unit_cost >= 0),
  active        boolean not null default true,
  created_at    timestamptz not null default now()
);

create table if not exists public.suppliers (
  id              bigint generated always as identity primary key,
  name            text not null,
  contact_person  text,
  phone           text,
  email           text,
  address         text,
  tax_number      text,
  active          boolean not null default true,
  created_at      timestamptz not null default now()
);

-- ---------- Stock ----------
create table if not exists public.stock (
  item_id       bigint not null references public.items(id) on delete cascade,
  warehouse_id  bigint not null references public.warehouses(id) on delete cascade,
  quantity      numeric(14,3) not null default 0 check (quantity >= 0),
  updated_at    timestamptz not null default now(),
  primary key (item_id, warehouse_id)
);

do $$ begin
  create type movement_type as enum ('receipt', 'issue', 'transfer_in', 'transfer_out', 'adjustment');
exception when duplicate_object then null; end $$;

create table if not exists public.stock_movements (
  id            bigint generated always as identity primary key,
  movement_type movement_type not null,
  item_id       bigint not null references public.items(id),
  warehouse_id  bigint not null references public.warehouses(id),
  quantity      numeric(14,3) not null check (quantity <> 0),  -- signed: + in, - out
  unit_cost     numeric(14,3),
  ref_type      text,          -- 'po', 'transfer', 'manual'
  ref_id        bigint,
  note          text,
  created_by    uuid default auth.uid() references public.profiles(id),
  created_at    timestamptz not null default now()
);
create index if not exists stock_movements_item_idx on public.stock_movements(item_id);
create index if not exists stock_movements_date_idx on public.stock_movements(created_at);

-- Every movement updates the stock balance; negative balances are rejected
create or replace function public.apply_stock_movement()
returns trigger language plpgsql security definer set search_path = public as $$
declare new_qty numeric;
begin
  if new.movement_type in ('receipt', 'transfer_in') and new.quantity < 0 then
    raise exception 'Quantity must be positive for %', new.movement_type;
  end if;
  if new.movement_type in ('issue', 'transfer_out') and new.quantity > 0 then
    new.quantity := -new.quantity;
  end if;

  insert into public.stock (item_id, warehouse_id, quantity)
  values (new.item_id, new.warehouse_id, 0)
  on conflict (item_id, warehouse_id) do nothing;

  select quantity + new.quantity into new_qty from public.stock
   where item_id = new.item_id and warehouse_id = new.warehouse_id for update;

  if new_qty < 0 then
    raise exception 'INSUFFICIENT_STOCK';
  end if;

  update public.stock
     set quantity = new_qty, updated_at = now()
   where item_id = new.item_id and warehouse_id = new.warehouse_id;
  return new;
end $$;

drop trigger if exists trg_apply_stock_movement on public.stock_movements;
create trigger trg_apply_stock_movement
  before insert on public.stock_movements
  for each row execute function public.apply_stock_movement();

-- ---------- Purchase requests ----------
-- Approval workflow (دورة الموافقات):
--  1) submitted   : قدّمه مقدم الطلب          -> بانتظار مدير المشتريات
--  2) priced      : أدخل مدير المشتريات المورد والأسعار -> بانتظار المدير العام
--     returned    : أعاده المدير العام للتعديل -> عند مدير المشتريات
--  3) gm_approved : وافق المدير العام          -> بانتظار الاعتماد النهائي من مدير المشتريات
--     rejected    : رفضه المدير العام
--  4) ordered     : اعتماد نهائي وصدر أمر الشراء
--     cancelled   : ألغاه مقدم الطلب قبل التسعير
do $$ begin
  create type pr_status as enum ('submitted', 'priced', 'returned', 'gm_approved', 'rejected', 'ordered', 'cancelled');
exception when duplicate_object then null; end $$;

create table if not exists public.purchase_requests (
  id            bigint generated always as identity primary key,
  number        text unique,
  warehouse_id  bigint references public.warehouses(id),
  supplier_id   bigint references public.suppliers(id),
  status        pr_status not null default 'submitted',
  needed_by     date,
  notes         text,
  last_comment  text,
  requested_by  uuid default auth.uid() references public.profiles(id),
  priced_by     uuid references public.profiles(id),
  priced_at     timestamptz,
  gm_by         uuid references public.profiles(id),
  gm_at         timestamptz,
  final_by      uuid references public.profiles(id),
  final_at      timestamptz,
  po_id         bigint,
  created_at    timestamptz not null default now()
);

-- Upgrade databases created by an earlier version of this script
alter type pr_status add value if not exists 'priced';
alter type pr_status add value if not exists 'returned';
alter type pr_status add value if not exists 'gm_approved';
alter type pr_status add value if not exists 'cancelled';
alter table public.purchase_requests add column if not exists supplier_id  bigint references public.suppliers(id);
alter table public.purchase_requests add column if not exists last_comment text;
alter table public.purchase_requests add column if not exists priced_by    uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists priced_at    timestamptz;
alter table public.purchase_requests add column if not exists gm_by        uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists gm_at        timestamptz;
alter table public.purchase_requests add column if not exists final_by     uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists final_at     timestamptz;
alter table public.purchase_requests add column if not exists po_id        bigint;

create table if not exists public.purchase_request_lines (
  id          bigint generated always as identity primary key,
  request_id  bigint not null references public.purchase_requests(id) on delete cascade,
  item_id     bigint not null references public.items(id),
  quantity    numeric(14,3) not null check (quantity > 0),
  unit_price  numeric(14,3) check (unit_price >= 0),
  note        text
);

alter table public.purchase_request_lines add column if not exists unit_price numeric(14,3) check (unit_price >= 0);
alter table public.purchase_request_lines add column if not exists unit text;   -- الوحدة لكل بند

create table if not exists public.purchase_request_events (
  id           bigint generated always as identity primary key,
  request_id   bigint not null references public.purchase_requests(id) on delete cascade,
  action       text not null,      -- submit, price, gm_approve, gm_reject, gm_return, final_approve, cancel
  from_status  pr_status,
  to_status    pr_status,
  comment      text,
  user_id      uuid default auth.uid() references public.profiles(id),
  created_at   timestamptz not null default now()
);
create index if not exists pr_events_req_idx on public.purchase_request_events(request_id);

-- ---------- Purchase orders ----------
do $$ begin
  create type po_status as enum ('draft', 'approved', 'sent', 'partially_received', 'received', 'cancelled');
exception when duplicate_object then null; end $$;

create table if not exists public.purchase_orders (
  id             bigint generated always as identity primary key,
  number         text unique,
  supplier_id    bigint not null references public.suppliers(id),
  warehouse_id   bigint not null references public.warehouses(id),
  request_id     bigint references public.purchase_requests(id),
  status         po_status not null default 'draft',
  order_date     date not null default current_date,
  expected_date  date,
  notes          text,
  created_by     uuid default auth.uid() references public.profiles(id),
  approved_by    uuid references public.profiles(id),
  created_at     timestamptz not null default now()
);

create table if not exists public.purchase_order_lines (
  id            bigint generated always as identity primary key,
  order_id      bigint not null references public.purchase_orders(id) on delete cascade,
  item_id       bigint not null references public.items(id),
  quantity      numeric(14,3) not null check (quantity > 0),
  unit_price    numeric(14,3) not null default 0 check (unit_price >= 0),
  received_qty  numeric(14,3) not null default 0 check (received_qty >= 0)
);
alter table public.purchase_order_lines add column if not exists unit text;     -- الوحدة لكل بند

-- Auto document numbers: PR-2026-00001 / PO-2026-00001
create or replace function public.set_doc_number()
returns trigger language plpgsql as $$
begin
  if new.number is null then
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(new.id::text, 5, '0');
  end if;
  return new;
end $$;

drop trigger if exists trg_pr_number on public.purchase_requests;
create trigger trg_pr_number before insert on public.purchase_requests
  for each row execute function public.set_doc_number('PR');
drop trigger if exists trg_po_number on public.purchase_orders;
create trigger trg_po_number before insert on public.purchase_orders
  for each row execute function public.set_doc_number('PO');

-- ---------- Business functions (RPC) ----------

-- Receive goods against a PO line
create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
  values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

-- Transfer between warehouses (atomic)
create or replace function public.transfer_stock(p_item bigint, p_from bigint, p_to bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t_id bigint;
begin
  if not has_perm('move') then raise exception 'NOT_ALLOWED'; end if;
  if p_from = p_to then raise exception 'SAME_WAREHOUSE'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, note)
  values ('transfer_out', p_item, p_from, -p_qty, 'transfer', p_note) returning id into t_id;
  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, ref_id, note)
  values ('transfer_in', p_item, p_to, p_qty, 'transfer', t_id, p_note);
  update stock_movements set ref_id = t_id where id = t_id;
end $$;

-- Change PO status with role rules
create or replace function public.set_po_status(p_id bigint, p_status po_status)
returns void language plpgsql security definer set search_path = public as $$
declare cur po_status;
begin
  select status into cur from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  if p_status = 'approved' then
    if not has_perm('approve') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'approved', approved_by = auth.uid() where id = p_id;
  elsif p_status = 'sent' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'approved' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'sent' where id = p_id;
  elsif p_status = 'cancelled' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur not in ('draft', 'approved', 'sent') then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'cancelled' where id = p_id;
  else
    raise exception 'INVALID_STATUS';
  end if;
end $$;

drop function if exists public.set_pr_status(bigint, pr_status);
drop function if exists public.pr_to_po(bigint, bigint);

-- Status changes on requests are only allowed through pr_action()
create or replace function public.guard_pr_update()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.pr_transition', true), '') <> 'on' and (
       new.status is distinct from old.status or new.requested_by is distinct from old.requested_by
    or new.gm_by is distinct from old.gm_by or new.final_by is distinct from old.final_by
    or new.po_id is distinct from old.po_id or new.number is distinct from old.number) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_guard_pr_update on public.purchase_requests;
create trigger trg_guard_pr_update before update on public.purchase_requests
  for each row execute function public.guard_pr_update();

-- Log the initial submission
create or replace function public.pr_after_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into purchase_request_events (request_id, action, to_status, user_id)
  values (new.id, 'submit', new.status, coalesce(new.requested_by, auth.uid()));
  return new;
end $$;
drop trigger if exists trg_pr_after_insert on public.purchase_requests;
create trigger trg_pr_after_insert after insert on public.purchase_requests
  for each row execute function public.pr_after_insert();

-- One function for every workflow step. Returns the new PO id on final approval.
create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if pr.supplier_id is null then raise exception 'NEED_SUPPLIER'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر الشراء
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
    values (pr.supplier_id, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
    returning id into po_new;
    insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
    select po_new, item_id, quantity, unit_price, unit from purchase_request_lines where request_id = p_id order by id;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;

-- ---------- Reporting views ----------
create or replace view public.v_stock with (security_invoker = true) as
select s.item_id, s.warehouse_id, s.quantity, s.updated_at,
       i.sku, i.name_ar as item_name_ar, i.name_en as item_name_en, i.unit, i.reorder_level, i.unit_cost,
       w.code as warehouse_code, w.name_ar as warehouse_name_ar, w.name_en as warehouse_name_en,
       c.name_ar as category_name_ar, c.name_en as category_name_en,
       s.quantity * i.unit_cost as stock_value,
       w.kind as warehouse_kind, b.id as building_id
  from stock s
  join items i on i.id = s.item_id
  join warehouses w on w.id = s.warehouse_id
  left join buildings b on b.warehouse_id = w.id
  left join categories c on c.id = i.category_id;

-- Purchase price history per item (from approved purchase orders; drafts & cancelled excluded)
-- آخر سعر شراء، أعلى سعر، أقل سعر، المتوسط الحسابي
create or replace view public.v_item_price_stats with (security_invoker = true) as
with p as (
  select l.item_id, l.unit_price, o.order_date, o.created_at, o.number, s.name as supplier_name
    from purchase_order_lines l
    join purchase_orders o on o.id = l.order_id
    left join suppliers s on s.id = o.supplier_id
   where o.status not in ('draft', 'cancelled') and l.unit_price > 0
)
select item_id,
       count(*)                       as purchases,
       (array_agg(unit_price    order by order_date desc, created_at desc))[1] as last_price,
       (array_agg(order_date    order by order_date desc, created_at desc))[1] as last_date,
       (array_agg(supplier_name order by order_date desc, created_at desc))[1] as last_supplier,
       (array_agg(number        order by order_date desc, created_at desc))[1] as last_po,
       max(unit_price)                as max_price,
       min(unit_price)                as min_price,
       round(avg(unit_price), 3)      as avg_price
  from p
 group by item_id;

-- Stock value & item count per building
create or replace view public.v_building_summary with (security_invoker = true) as
select b.id as building_id,
       coalesce(sum(s.quantity * i.unit_cost), 0) as stock_value,
       count(*) filter (where s.quantity > 0) as item_count
  from buildings b
  left join stock s on s.warehouse_id = b.warehouse_id
  left join items i on i.id = s.item_id
 group by b.id;

create or replace view public.v_item_totals with (security_invoker = true) as
select i.id as item_id, i.sku, i.name_ar, i.name_en, i.unit, i.reorder_level, i.unit_cost, i.active,
       coalesce(sum(s.quantity), 0) as total_qty,
       coalesce(sum(s.quantity), 0) * i.unit_cost as total_value,
       coalesce(sum(s.quantity), 0) <= i.reorder_level as below_reorder
  from items i
  left join stock s on s.item_id = i.id
 group by i.id;

-- ---------- Row Level Security ----------
alter table public.profiles               enable row level security;
alter table public.warehouses             enable row level security;
alter table public.buildings              enable row level security;
alter table public.categories             enable row level security;
alter table public.items                  enable row level security;
alter table public.suppliers              enable row level security;
alter table public.stock                  enable row level security;
alter table public.stock_movements        enable row level security;
alter table public.purchase_requests      enable row level security;
alter table public.purchase_request_lines enable row level security;
alter table public.purchase_request_events enable row level security;
alter table public.purchase_orders        enable row level security;
alter table public.purchase_order_lines   enable row level security;

-- helper macro: drop & create policies
do $$
declare t text;
begin
  -- Every active signed-in user can read everything
  foreach t in array array['profiles','warehouses','buildings','categories','items','suppliers','stock','stock_movements',
                           'purchase_orders','purchase_order_lines']
  loop
    execute format('drop policy if exists "read_all" on public.%I', t);
    execute format('create policy "read_all" on public.%I for select to authenticated using (public.my_role() is not null)', t);
  end loop;
end $$;

-- Profiles: admin manages roles; users may edit their own name only (role guarded by trigger)
drop policy if exists "admin_update_profiles" on public.profiles;
create policy "admin_update_profiles" on public.profiles for update to authenticated
  using (public.has_role(array['admin']::text[]) or id = auth.uid())
  with check (public.has_role(array['admin']::text[]) or id = auth.uid());

create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms)
     and not has_role(array['admin']::text[]) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;
drop trigger if exists trg_guard_profile_role on public.profiles;
create trigger trg_guard_profile_role before update on public.profiles
  for each row execute function public.guard_profile_role();

-- Master data write policies
do $$
declare r record;
begin
  for r in select * from (values
      ('warehouses', 'warehouses'),
      ('buildings',  'buildings'),
      ('categories', 'categories'),
      ('items',      'items'),
      ('suppliers',  'suppliers')
    ) as v(tbl, perm)
  loop
    execute format('drop policy if exists "write_insert" on public.%I', r.tbl);
    execute format('drop policy if exists "write_update" on public.%I', r.tbl);
    execute format('drop policy if exists "write_delete" on public.%I', r.tbl);
    execute format($p$create policy "write_insert" on public.%I for insert to authenticated
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm);
    execute format($p$create policy "write_update" on public.%I for update to authenticated
                     using (public.has_perm(%L))
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm, r.perm);
    execute format($p$create policy "write_delete" on public.%I for delete to authenticated
                     using (public.has_perm('delete'))$p$, r.tbl);
  end loop;
end $$;

-- Stock movements: storekeepers insert manual issue/adjustment/receipt; no edits or deletes (audit trail)
drop policy if exists "movements_insert" on public.stock_movements;
create policy "movements_insert" on public.stock_movements for insert to authenticated
  with check (public.has_perm('move')
              and movement_type in ('receipt','issue','adjustment')
              and created_by = auth.uid());

-- Purchase requests
-- Who sees a request: the person who submitted it, plus all staff except "requester" role
create or replace function public.can_see_pr(p_requested_by uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (has_perm('see_all_pr') or p_requested_by = auth.uid())
$$;
-- Who may edit a request's content (lines, supplier, notes) in its current status
create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text = 'submitted' and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and has_perm('price'))))
$$;

drop policy if exists "read_all" on public.purchase_requests;
drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated using (public.can_see_pr(requested_by));
drop policy if exists "read_all" on public.purchase_request_lines;
drop policy if exists "prl_read" on public.purchase_request_lines;
create policy "prl_read" on public.purchase_request_lines for select to authenticated
  using (exists (select 1 from public.purchase_requests r where r.id = request_id and public.can_see_pr(r.requested_by)));
drop policy if exists "pre_read" on public.purchase_request_events;
create policy "pre_read" on public.purchase_request_events for select to authenticated
  using (exists (select 1 from public.purchase_requests r where r.id = request_id and public.can_see_pr(r.requested_by)));

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check (public.has_perm('pr')
              and status = 'submitted' and requested_by = auth.uid());
drop policy if exists "pr_update" on public.purchase_requests;
create policy "pr_update" on public.purchase_requests for update to authenticated
  using (public.can_edit_pr(id)) with check (true);
drop policy if exists "pr_delete" on public.purchase_requests;
create policy "pr_delete" on public.purchase_requests for delete to authenticated
  using (status = 'submitted' and (requested_by = auth.uid() or public.has_perm('delete')));

drop policy if exists "prl_write" on public.purchase_request_lines;
create policy "prl_write" on public.purchase_request_lines for all to authenticated
  using (public.can_edit_pr(request_id)) with check (public.can_edit_pr(request_id));

-- Purchase orders: purchasing/admin create & edit while draft
drop policy if exists "po_insert" on public.purchase_orders;
create policy "po_insert" on public.purchase_orders for insert to authenticated
  with check (public.has_perm('po') and status = 'draft');
drop policy if exists "po_update" on public.purchase_orders;
create policy "po_update" on public.purchase_orders for update to authenticated
  using (status = 'draft' and public.has_perm('po'))
  with check (status = 'draft');
drop policy if exists "po_delete" on public.purchase_orders;
create policy "po_delete" on public.purchase_orders for delete to authenticated
  using (status = 'draft' and public.has_perm('po'));

drop policy if exists "pol_write" on public.purchase_order_lines;
create policy "pol_write" on public.purchase_order_lines for all to authenticated
  using (public.has_perm('po')
         and exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'))
  with check (public.has_perm('po')
         and exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'));

-- ---------- Grants ----------
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on all functions in schema public to authenticated;
revoke execute on function public.handle_new_user() from authenticated, anon, public;
revoke execute on function public.apply_stock_movement() from authenticated, anon, public;
revoke execute on function public.building_before_insert() from authenticated, anon, public;
revoke execute on function public.pr_after_insert() from authenticated, anon, public;
revoke execute on function public.building_after_update() from authenticated, anon, public;
revoke execute on function public.building_after_delete() from authenticated, anon, public;
-- Security hardening: nothing callable without signing in; trigger functions not callable through the API
alter function public.guard_pr_update() set search_path = public;
alter function public.set_doc_number() set search_path = public;
revoke execute on all functions in schema public from anon, public;
alter default privileges in schema public revoke execute on functions from anon, public;
revoke execute on function public.guard_profile_role() from authenticated;
revoke execute on function public.guard_pr_update() from authenticated;
revoke execute on function public.set_doc_number() from authenticated;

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
-- =====================================================================
--  وحدات القسيمة (شقق / أدوار / محلات ...) — building units
-- =====================================================================
create table if not exists public.building_units (
  id           bigint generated always as identity primary key,
  building_id  bigint not null references public.buildings(id) on delete cascade,
  unit_no      text not null,                         -- رقم الوحدة
  unit_type    text not null default 'apartment',     -- نوع الوحدة
  floor        text,                                  -- الدور
  notes        text,
  created_at   timestamptz not null default now()
);
create index if not exists building_units_building_idx on public.building_units(building_id);
-- رقم الوحدة + الدور (نفس الرقم مسموح في أدوار مختلفة)
create unique index if not exists building_units_no_floor_uniq
  on public.building_units (building_id, unit_no, coalesce(floor, ''));

alter table public.building_units enable row level security;
drop policy if exists "bu_read" on public.building_units;
create policy "bu_read" on public.building_units for select to authenticated using (public.my_role() is not null);
drop policy if exists "bu_insert" on public.building_units;
create policy "bu_insert" on public.building_units for insert to authenticated
  with check (public.has_perm('buildings'));
drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));
drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated
  using (public.has_perm('buildings'));

revoke all on public.building_units from anon, public;
grant select, insert, update, delete on public.building_units to authenticated;
-- =====================================================================
--  ربط الوحدات بالصرف وطلبات الشراء وأوامر الشراء (تقرير الوحدة)
-- =====================================================================
alter table public.stock_movements   add column if not exists unit_id bigint references public.building_units(id) on delete set null;
alter table public.purchase_requests add column if not exists unit_id bigint references public.building_units(id) on delete set null;
alter table public.purchase_orders   add column if not exists unit_id bigint references public.building_units(id) on delete set null;
create index if not exists stock_movements_unit_idx   on public.stock_movements(unit_id)   where unit_id is not null;
create index if not exists purchase_requests_unit_idx on public.purchase_requests(unit_id) where unit_id is not null;
create index if not exists purchase_orders_unit_idx   on public.purchase_orders(unit_id)   where unit_id is not null;

-- The unit must belong to the plot whose warehouse is used
create or replace function public.check_unit_warehouse()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_id is not null and not exists (
       select 1 from building_units u join buildings b on b.id = u.building_id
        where u.id = new.unit_id and b.warehouse_id = new.warehouse_id) then
    raise exception 'UNIT_MISMATCH';
  end if;
  return new;
end $$;

-- Purchase orders created from a request inherit its unit
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_id is null and new.request_id is not null then
    select unit_id into new.unit_id from purchase_requests where id = new.request_id;
  end if;
  return new;
end $$;

drop trigger if exists trg_po_inherit_unit on public.purchase_orders;
create trigger trg_po_inherit_unit before insert on public.purchase_orders
  for each row execute function public.po_inherit_unit();
drop trigger if exists trg_unit_wh_po on public.purchase_orders;
create trigger trg_unit_wh_po before insert or update of unit_id, warehouse_id on public.purchase_orders
  for each row execute function public.check_unit_warehouse();
drop trigger if exists trg_unit_wh_pr on public.purchase_requests;
create trigger trg_unit_wh_pr before insert or update of unit_id, warehouse_id on public.purchase_requests
  for each row execute function public.check_unit_warehouse();
drop trigger if exists trg_unit_wh_sm on public.stock_movements;
create trigger trg_unit_wh_sm before insert on public.stock_movements
  for each row execute function public.check_unit_warehouse();

revoke execute on function public.check_unit_warehouse() from anon, public;
revoke execute on function public.po_inherit_unit() from anon, public;
-- =====================================================================
--  تعديل / حذف طلبات وأوامر الشراء بعد اكتمالها — مدير النظام فقط
-- =====================================================================

-- PR: edit header + replace lines (status is kept)
create or replace function public.admin_update_pr(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;

  update purchase_requests set
    warehouse_id = (p_head->>'warehouse_id')::bigint,
    unit_id      = nullif(p_head->>'unit_id', '')::bigint,
    supplier_id  = nullif(p_head->>'supplier_id', '')::bigint,
    needed_by    = nullif(p_head->>'needed_by', '')::date,
    notes        = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  delete from purchase_request_lines where request_id = p_id;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price)
  select p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), nullif(l->>'unit_price', '')::numeric
    from jsonb_array_elements(p_lines) l;

  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'admin_edit', pr.status, pr.status, nullif(trim(p_head->>'comment'), ''));
end $$;

-- PR: delete (only when it has no purchase order)
create or replace function public.admin_delete_pr(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if exists (select 1 from purchase_orders where request_id = p_id) then raise exception 'PR_HAS_PO'; end if;
  delete from purchase_requests where id = p_id;
end $$;

-- PO: edit header + lines. Received quantities and stock are protected.
create or replace function public.admin_update_po(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare po record; l jsonb; old record; recv numeric; tot numeric; new_status po_status; keep bigint[] := '{}';
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;
  select coalesce(sum(received_qty), 0) into recv from purchase_order_lines where order_id = p_id;
  if recv > 0 and (p_head->>'warehouse_id')::bigint is distinct from po.warehouse_id then raise exception 'PO_RECEIVED_WH'; end if;

  update purchase_orders set
    supplier_id   = (p_head->>'supplier_id')::bigint,
    warehouse_id  = (p_head->>'warehouse_id')::bigint,
    unit_id       = nullif(p_head->>'unit_id', '')::bigint,
    order_date    = (p_head->>'order_date')::date,
    expected_date = nullif(p_head->>'expected_date', '')::date,
    notes         = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  -- existing line ids that are kept
  select coalesce(array_agg((x->>'id')::bigint), '{}') into keep
    from jsonb_array_elements(p_lines) x where nullif(x->>'id', '') is not null;
  if exists (select 1 from purchase_order_lines where order_id = p_id and received_qty > 0 and not (id = any(keep))) then
    raise exception 'LINE_RECEIVED';
  end if;
  delete from purchase_order_lines where order_id = p_id and not (id = any(keep));

  for l in select * from jsonb_array_elements(p_lines) loop
    if nullif(l->>'id', '') is null then
      insert into purchase_order_lines (order_id, item_id, quantity, unit, unit_price)
      values (p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), coalesce(nullif(l->>'unit_price', '')::numeric, 0));
    else
      select * into old from purchase_order_lines where id = (l->>'id')::bigint and order_id = p_id;
      if not found then raise exception 'PO line not found'; end if;
      if old.received_qty > 0 and (l->>'item_id')::bigint <> old.item_id then raise exception 'LINE_RECEIVED'; end if;
      if (l->>'quantity')::numeric < old.received_qty then raise exception 'QTY_BELOW_RECEIVED'; end if;
      update purchase_order_lines set item_id = (l->>'item_id')::bigint, quantity = (l->>'quantity')::numeric,
        unit = nullif(l->>'unit', ''), unit_price = coalesce(nullif(l->>'unit_price', '')::numeric, 0)
       where id = old.id;
      -- keep the received stock valued at the corrected price
      if old.received_qty > 0 and coalesce(nullif(l->>'unit_price', '')::numeric, 0) <> old.unit_price then
        update stock_movements set unit_cost = coalesce(nullif(l->>'unit_price', '')::numeric, 0)
         where ref_type = 'po' and ref_id = p_id and item_id = old.item_id and movement_type = 'receipt';
      end if;
    end if;
  end loop;

  -- receiving status follows the corrected quantities
  if po.status in ('sent', 'approved', 'partially_received', 'received') then
    select coalesce(sum(received_qty), 0), coalesce(sum(quantity), 0) into recv, tot from purchase_order_lines where order_id = p_id;
    new_status := case when recv = 0 then (case when po.status in ('partially_received', 'received') then 'sent' else po.status end)
                       when recv >= tot then 'received' else 'partially_received' end;
    if new_status <> po.status then update purchase_orders set status = new_status where id = p_id; end if;
  end if;
end $$;

-- PO: delete. Received stock is taken back out of the warehouse; the request goes back to final approval.
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  for r in select item_id, sum(received_qty) q, max(unit_price) c from purchase_order_lines
            where order_id = p_id and received_qty > 0 group by item_id loop
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('adjustment', r.item_id, po.warehouse_id, -r.q, r.c, 'po_delete', p_id, 'حذف أمر الشراء ' || po.number);
  end loop;

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'gm_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'gm_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;

revoke execute on function public.admin_update_pr(bigint, jsonb, jsonb) from anon, public;
revoke execute on function public.admin_delete_pr(bigint) from anon, public;
revoke execute on function public.admin_update_po(bigint, jsonb, jsonb) from anon, public;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_update_pr(bigint, jsonb, jsonb) to authenticated;
grant execute on function public.admin_delete_pr(bigint) to authenticated;
grant execute on function public.admin_update_po(bigint, jsonb, jsonb) to authenticated;
grant execute on function public.admin_delete_po(bigint) to authenticated;
-- =====================================================================
--  كفالات الوحدات — warranty per unit & item (e.g. water heater)
-- =====================================================================
create table if not exists public.unit_warranties (
  id           bigint generated always as identity primary key,
  unit_id      bigint not null references public.building_units(id) on delete cascade,
  item_id      bigint not null references public.items(id),
  supplier_id  bigint references public.suppliers(id),
  start_date   date not null,
  end_date     date not null,
  notes        text,
  created_at   timestamptz not null default now(),
  check (end_date >= start_date)
);
create index if not exists unit_warranties_unit_idx on public.unit_warranties(unit_id);
create index if not exists unit_warranties_item_idx on public.unit_warranties(item_id);

alter table public.unit_warranties enable row level security;
drop policy if exists "uw_read" on public.unit_warranties;
create policy "uw_read" on public.unit_warranties for select to authenticated using (public.my_role() is not null);
drop policy if exists "uw_insert" on public.unit_warranties;
create policy "uw_insert" on public.unit_warranties for insert to authenticated
  with check (public.has_perm('buildings'));
drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));
drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated
  using (public.has_perm('buildings'));
revoke all on public.unit_warranties from anon, public;
grant select, insert, update, delete on public.unit_warranties to authenticated;
-- =====================================================================
--  حذف أمر الشراء يحذف حركات استلامه (ويُرجع المخزون) بدل إضافة حركة تسوية
-- =====================================================================
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  -- take the received quantities back out of stock, then remove the receipt movements
  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type = 'po' and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'gm_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'gm_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
-- =====================================================================
--  إصلاح: حذف أمر الشراء بدون جدول مؤقت (Supabase يرفض DELETE بدون WHERE)
-- =====================================================================
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  -- item/warehouse pairs touched by this order
  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type = 'po' and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;

  -- stock lines left at zero with no other movements disappear from the stock page
  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'gm_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'gm_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
-- =====================================================================
--  نوع الطلب: صيانة / مقاولات
-- =====================================================================
alter table public.purchase_requests add column if not exists request_type text;
alter table public.purchase_orders   add column if not exists request_type text;
alter table public.purchase_requests drop constraint if exists purchase_requests_request_type_check;
alter table public.purchase_requests add constraint purchase_requests_request_type_check check (request_type in ('maintenance', 'contracting'));
alter table public.purchase_orders drop constraint if exists purchase_orders_request_type_check;
alter table public.purchase_orders add constraint purchase_orders_request_type_check check (request_type in ('maintenance', 'contracting'));

-- POs issued from a request inherit its unit and type
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.request_id is not null then
    if new.unit_id is null then select unit_id into new.unit_id from purchase_requests where id = new.request_id; end if;
    if new.request_type is null then select request_type into new.request_type from purchase_requests where id = new.request_id; end if;
  end if;
  return new;
end $$;

-- admin edits keep / change the type
create or replace function public.admin_set_request_type(p_kind text, p_id bigint, p_type text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then update purchase_requests set request_type = nullif(p_type, '') where id = p_id;
  elsif p_kind = 'po' then update purchase_orders set request_type = nullif(p_type, '') where id = p_id;
  end if;
end $$;
revoke execute on function public.admin_set_request_type(text, bigint, text) from anon, public;
grant execute on function public.admin_set_request_type(text, bigint, text) to authenticated;
-- =====================================================================
--  فاتورة المورد: رقم الفاتورة + ملف الفاتورة (Supabase Storage, private)
-- =====================================================================
alter table public.purchase_requests add column if not exists invoice_no   text;
alter table public.purchase_requests add column if not exists invoice_path text;
alter table public.purchase_requests add column if not exists invoice_name text;
alter table public.purchase_orders   add column if not exists invoice_no   text;
alter table public.purchase_orders   add column if not exists invoice_path text;
alter table public.purchase_orders   add column if not exists invoice_name text;

-- POs issued from a request inherit its unit, type and invoice
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select unit_id, request_type, invoice_no, invoice_path, invoice_name into pr from purchase_requests where id = new.request_id;
    new.unit_id      := coalesce(new.unit_id, pr.unit_id);
    new.request_type := coalesce(new.request_type, pr.request_type);
    new.invoice_no   := coalesce(new.invoice_no, pr.invoice_no);
    new.invoice_path := coalesce(new.invoice_path, pr.invoice_path);
    new.invoice_name := coalesce(new.invoice_name, pr.invoice_name);
  end if;
  return new;
end $$;

-- admin can set the invoice on any request / order
create or replace function public.admin_set_invoice(p_kind text, p_id bigint, p_no text, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set invoice_no = nullif(trim(p_no), ''), invoice_path = nullif(p_path, ''), invoice_name = nullif(p_name, '') where id = p_id;
  elsif p_kind = 'po' then
    update purchase_orders set invoice_no = nullif(trim(p_no), ''), invoice_path = nullif(p_path, ''), invoice_name = nullif(p_name, '') where id = p_id;
  end if;
end $$;
revoke execute on function public.admin_set_invoice(text, bigint, text, text, text) from anon, public;
grant execute on function public.admin_set_invoice(text, bigint, text, text, text) to authenticated;
-- Private bucket for supplier invoices (PDF / images, max 10 MB)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('invoices', 'invoices', false, 10485760, array['application/pdf', 'image/jpeg', 'image/png', 'image/webp', 'image/heic'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "invoices_read" on storage.objects;
create policy "invoices_read" on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.my_role() is not null);
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
-- =====================================================================
--  الدفع: نوع الدفع (كاش / كي نت / شيك / تحويل بنكي) + رقم الشيك + تم الدفع
-- =====================================================================
alter table public.purchase_requests add column if not exists payment_method text;
alter table public.purchase_requests add column if not exists cheque_no      text;
alter table public.purchase_requests add column if not exists paid           boolean not null default false;
alter table public.purchase_requests add column if not exists paid_at        timestamptz;
alter table public.purchase_orders   add column if not exists payment_method text;
alter table public.purchase_orders   add column if not exists cheque_no      text;
alter table public.purchase_orders   add column if not exists paid           boolean not null default false;
alter table public.purchase_orders   add column if not exists paid_at        timestamptz;
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));

-- POs issued from a request inherit unit, type, invoice and payment
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
    new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
    new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
    new.payment_method := coalesce(new.payment_method, pr.payment_method);
    new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
    if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
  end if;
  return new;
end $$;

-- Payment can be set by purchasing/admin at any stage; a request and its PO stay in step
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;
  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;
-- نوع الدفع: إضافة (رابط)
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link'));
-- =====================================================================
--  إثبات الدفع (ملف) — يُحفظ في مجلد invoices الخاص
-- =====================================================================
alter table public.purchase_requests add column if not exists proof_path text;
alter table public.purchase_requests add column if not exists proof_name text;
alter table public.purchase_orders   add column if not exists proof_path text;
alter table public.purchase_orders   add column if not exists proof_name text;

create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
    new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
    new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
    new.payment_method := coalesce(new.payment_method, pr.payment_method);
    new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
    new.proof_path     := coalesce(new.proof_path, pr.proof_path);
    new.proof_name     := coalesce(new.proof_name, pr.proof_name);
    if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
  end if;
  return new;
end $$;

-- purchasing/admin attach the proof at any stage; request and PO stay in step
create or replace function public.set_payment_proof(p_kind text, p_id bigint, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then pr_id := p_id; select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else po_id := p_id; select o.request_id into pr_id from purchase_orders o where o.id = p_id; end if;
  if pr_id is not null then update purchase_requests set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = pr_id; end if;
  if po_id is not null then update purchase_orders set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = po_id; end if;
end $$;
revoke execute on function public.set_payment_proof(text, bigint, text, text) from anon, public;
grant execute on function public.set_payment_proof(text, bigint, text, text) to authenticated;
-- =====================================================================
--  صورة / ملف الكفالة — في المجلد الخاص invoices تحت warranty/
-- =====================================================================
alter table public.unit_warranties add column if not exists doc_path text;
alter table public.unit_warranties add column if not exists doc_name text;

-- storekeepers may also upload warranty files (only under warranty/)
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_role(array['admin','purchasing']::text[])
              or (public.has_role(array['storekeeper']::text[]) and name like 'warranty/%')));
-- رقم واتساب لكل مستخدم (لروابط wa.me)
alter table public.profiles add column if not exists whatsapp text;

-- storekeepers may upload warranty files and PO PDFs (for WhatsApp links)
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_role(array['admin','purchasing']::text[])
              or (public.has_role(array['storekeeper']::text[]) and (name like 'warranty/%' or name like 'po_pdf/%'))));

-- Storage (invoices bucket) by permission
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')
              or (name like 'warranty/%' and public.has_perm('buildings'))
              or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))));
drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')));
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')));
-- =====================================================================
--  طلب عرض سعر فقط (RFQ) — بدون موافقات
--  1) مقدم الطلب يقدّم الأصناف والكميات  2) مدير المشتريات يرسل للموردين ويسجّل أسعارهم ويقارن ويعتمد الأفضل
-- =====================================================================
create table if not exists public.rfqs (
  id                   bigint generated always as identity primary key,
  number               text unique,
  warehouse_id         bigint references public.warehouses(id),
  unit_id              bigint references public.building_units(id) on delete set null,
  request_type         text check (request_type in ('maintenance', 'contracting')),
  needed_by            date,
  notes                text,
  status               text not null default 'open' check (status in ('open', 'closed')),
  chosen_supplier_id   bigint references public.suppliers(id),
  closed_at            timestamptz,
  pr_id                bigint references public.purchase_requests(id) on delete set null,
  created_by           uuid default auth.uid() references public.profiles(id),
  created_at           timestamptz not null default now()
);
create table if not exists public.rfq_lines (
  id        bigint generated always as identity primary key,
  rfq_id    bigint not null references public.rfqs(id) on delete cascade,
  item_id   bigint not null references public.items(id),
  quantity  numeric(14,3) not null check (quantity > 0),
  unit      text
);
create table if not exists public.rfq_suppliers (
  id             bigint generated always as identity primary key,
  rfq_id         bigint not null references public.rfqs(id) on delete cascade,
  supplier_id    bigint not null references public.suppliers(id),
  sent_at        timestamptz,
  quoted_at      timestamptz,
  delivery_days  integer check (delivery_days >= 0),
  quote_notes    text,
  unique (rfq_id, supplier_id)
);
create table if not exists public.rfq_quotes (
  id                bigint generated always as identity primary key,
  rfq_supplier_id   bigint not null references public.rfq_suppliers(id) on delete cascade,
  rfq_line_id       bigint not null references public.rfq_lines(id) on delete cascade,
  unit_price        numeric(14,3) not null check (unit_price >= 0),
  unique (rfq_supplier_id, rfq_line_id)
);
create index if not exists rfq_lines_rfq_idx on public.rfq_lines(rfq_id);
create index if not exists rfq_suppliers_rfq_idx on public.rfq_suppliers(rfq_id);
create index if not exists rfq_quotes_sup_idx on public.rfq_quotes(rfq_supplier_id);

drop trigger if exists trg_rfq_number on public.rfqs;
create trigger trg_rfq_number before insert on public.rfqs
  for each row execute function public.set_doc_number('RFQ');
drop trigger if exists trg_unit_wh_rfq on public.rfqs;
create trigger trg_unit_wh_rfq before insert or update of unit_id, warehouse_id on public.rfqs
  for each row execute function public.check_unit_warehouse();

-- permission "rfq" = handle quotations (default: purchasing). Submitting one needs "pr".
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

-- the creator may change his request while it is open and no supplier has been asked yet
create or replace function public.rfq_owner_can_edit(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and r.created_by = auth.uid() and r.status = 'open'
                 and not exists (select 1 from rfq_suppliers s where s.rfq_id = r.id))
$$;

alter table public.rfqs enable row level security;
alter table public.rfq_lines enable row level security;
alter table public.rfq_suppliers enable row level security;
alter table public.rfq_quotes enable row level security;
drop policy if exists "rfq_read" on public.rfqs;
drop policy if exists "rfq_write" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using (public.has_perm('rfq') or public.can_see_pr(created_by));
drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('rfq')) and created_by = auth.uid() and status = 'open');
drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.has_perm('rfq') or public.rfq_owner_can_edit(id)) with check (true);
drop policy if exists "rfq_delete" on public.rfqs;
create policy "rfq_delete" on public.rfqs for delete to authenticated
  using (public.has_perm('rfq') or public.has_perm('delete') or public.rfq_owner_can_edit(id));

drop policy if exists "rfq_read" on public.rfq_lines;
drop policy if exists "rfq_write" on public.rfq_lines;
create policy "rfq_read" on public.rfq_lines for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));
create policy "rfq_write" on public.rfq_lines for all to authenticated
  using (public.has_perm('rfq') or public.rfq_owner_can_edit(rfq_id))
  with check (public.has_perm('rfq') or public.rfq_owner_can_edit(rfq_id));

do $$
declare tb text;
begin
  foreach tb in array array['rfq_suppliers', 'rfq_quotes'] loop
    execute format('drop policy if exists "rfq_read" on public.%I', tb);
    execute format('drop policy if exists "rfq_write" on public.%I', tb);
    execute format('create policy "rfq_write" on public.%I for all to authenticated using (public.has_perm(''rfq'')) with check (public.has_perm(''rfq''))', tb);
  end loop;
end $$;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                 where s.id = rfq_supplier_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));

do $$
declare tb text;
begin
  foreach tb in array array['rfqs', 'rfq_lines', 'rfq_suppliers', 'rfq_quotes'] loop
    execute format('revoke all on public.%I from anon, public', tb);
    execute format('grant select, insert, update, delete on public.%I to authenticated', tb);
  end loop;
end $$;
revoke execute on function public.rfq_owner_can_edit(bigint) from anon, public;
grant execute on function public.rfq_owner_can_edit(bigint) to authenticated;

-- notifications: new request → purchasing; best offer chosen → the requester
create or replace function public.rfq_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text; wname text; sup text;
begin
  if tg_op = 'INSERT' then
    select coalesce(full_name, '') into who from profiles where id = new.created_by;
    select coalesce(name_ar, '') into wname from warehouses where id = new.warehouse_id;
    perform notify_roles(array['purchasing'], new.created_by, 'rfq_new',
      'طلب عرض سعر جديد', 'New request for quotation',
      new.number || ' — ' || who || case when wname <> '' then ' — ' || wname else '' end, '#/rfq/' || new.id);
  elsif new.status = 'closed' and old.status = 'open' and new.created_by is distinct from auth.uid() then
    select name into sup from suppliers where id = new.chosen_supplier_id;
    perform notify_users(array[new.created_by], 'rfq_done',
      'تم تسعير طلب عرض السعر', 'Quotation request completed',
      new.number || coalesce(' — ' || sup, ''), '#/rfq/' || new.id);
  end if;
  return new;
end $$;
drop trigger if exists trg_rfq_notify on public.rfqs;
create trigger trg_rfq_notify after insert or update of status on public.rfqs
  for each row execute function public.rfq_notify();
revoke execute on function public.rfq_notify() from anon, public, authenticated;

-- storage: RFQ PDFs for WhatsApp links
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')
              or (name like 'warranty/%' and public.has_perm('buildings'))
              or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))
              or (name like 'rfq_pdf/%' and public.has_perm('rfq'))));
-- خطوة المالية (١): القيم الجديدة — تُطبَّق وحدها قبل استخدامها
alter type app_role  add value if not exists 'finance';
alter type pr_status add value if not exists 'fin_approved' after 'gm_approved';
-- خطوة المالية (٢): موافقة المالية بين المدير العام والاعتماد النهائي
alter table public.purchase_requests add column if not exists fin_by uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists fin_at timestamptz;

create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

create or replace function public.guard_pr_update()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.pr_transition', true), '') <> 'on' and (
       new.status is distinct from old.status or new.requested_by is distinct from old.requested_by
    or new.gm_by is distinct from old.gm_by or new.fin_by is distinct from old.fin_by or new.final_by is distinct from old.final_by
    or new.po_id is distinct from old.po_id or new.number is distinct from old.number) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;

create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if pr.supplier_id is null then raise exception 'NEED_SUPPLIER'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not has_perm('finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر الشراء
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
    values (pr.supplier_id, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
    returning id into po_new;
    insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
    select po_new, item_id, quantity, unit_price, unit from purchase_request_lines where request_id = p_id order by id;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;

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
    perform notify_roles(array['finance'], who, 'pr_approved',
      'وافق المدير العام — بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
      pr.number || ' — ' || amount, link);

  elsif new.action = 'fin_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافقت المالية — بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'fin_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعادت المالية الطلب للتعديل', 'Finance returned the request for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'fin_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفضت المالية طلب الشراء', 'Finance rejected the purchase request',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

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

create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  -- item/warehouse pairs touched by this order
  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type = 'po' and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;

  -- stock lines left at zero with no other movements disappear from the stock page
  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'fin_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
-- =====================================================================
--  آخر ظهور للمستخدمين (يُحدَّث من الموقع كل دقيقة أثناء الاستخدام)
-- =====================================================================
alter table public.profiles add column if not exists last_seen_at timestamptz;

create or replace function public.touch_presence()
returns void language sql security definer set search_path = public as $$
  update profiles set last_seen_at = now() where id = auth.uid() and active
$$;
revoke execute on function public.touch_presence() from anon, public;
grant execute on function public.touch_presence() to authenticated;
-- =====================================================================
--  أصناف كل مورد — تُملأ تلقائياً من أوامر الشراء ويمكن تعديلها يدوياً
-- =====================================================================
create table if not exists public.supplier_items (
  id           bigint generated always as identity primary key,
  supplier_id  bigint not null references public.suppliers(id) on delete cascade,
  item_id      bigint not null references public.items(id) on delete cascade,
  last_price   numeric(14,3),
  last_date    date,
  created_at   timestamptz not null default now(),
  unique (supplier_id, item_id)
);
create index if not exists supplier_items_supplier_idx on public.supplier_items(supplier_id);

alter table public.supplier_items enable row level security;
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated using (public.my_role() is not null);
drop policy if exists "si_write" on public.supplier_items;
create policy "si_write" on public.supplier_items for all to authenticated
  using (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'))
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'));
revoke all on public.supplier_items from anon, public;
grant select, insert, update, delete on public.supplier_items to authenticated;

-- every purchase order line links its item to the order's supplier (with the latest price)
create or replace function public.po_line_supplier_item()
returns trigger language plpgsql security definer set search_path = public as $$
declare po record;
begin
  select supplier_id, order_date, status into po from purchase_orders where id = new.order_id;
  if po.supplier_id is null or po.status = 'cancelled' then return new; end if;
  insert into supplier_items (supplier_id, item_id, last_price, last_date)
  values (po.supplier_id, new.item_id, nullif(new.unit_price, 0), po.order_date)
  on conflict (supplier_id, item_id) do update
    set last_price = coalesce(excluded.last_price, supplier_items.last_price),
        last_date  = greatest(coalesce(supplier_items.last_date, excluded.last_date), excluded.last_date);
  return new;
end $$;
drop trigger if exists trg_po_line_supplier_item on public.purchase_order_lines;
create trigger trg_po_line_supplier_item after insert or update of item_id, unit_price on public.purchase_order_lines
  for each row execute function public.po_line_supplier_item();
revoke execute on function public.po_line_supplier_item() from anon, public, authenticated;

-- fill from past orders
insert into public.supplier_items (supplier_id, item_id, last_price, last_date)
select distinct on (o.supplier_id, l.item_id) o.supplier_id, l.item_id, nullif(l.unit_price, 0), o.order_date
  from public.purchase_order_lines l join public.purchase_orders o on o.id = l.order_id
 where o.supplier_id is not null and o.status <> 'cancelled'
 order by o.supplier_id, l.item_id, o.order_date desc, l.id desc
on conflict (supplier_id, item_id) do nothing;
-- طلب عرض السعر: الحفظ في عملية واحدة، ويرفض الطلب بدون أصناف
create or replace function public.save_rfq(p_id bigint, p_head jsonb, p_lines jsonb, p_sups jsonb default '[]'::jsonb)
returns bigint language plpgsql security invoker set search_path = public as $$
declare v_id bigint := p_id; v_n int;
begin
  select count(*) into v_n from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) l
   where nullif(l->>'item_id', '') is not null and coalesce((l->>'quantity')::numeric, 0) > 0;
  if v_n = 0 or v_n <> jsonb_array_length(coalesce(p_lines, '[]'::jsonb)) then
    raise exception 'RFQ_EMPTY';
  end if;

  if v_id is null then
    insert into rfqs (warehouse_id, unit_id, request_type, needed_by, notes, created_by)
    values ((p_head->>'warehouse_id')::bigint, nullif(p_head->>'unit_id', '')::bigint, nullif(p_head->>'request_type', ''),
            nullif(p_head->>'needed_by', '')::date, nullif(p_head->>'notes', ''), auth.uid())
    returning id into v_id;
  else
    update rfqs set warehouse_id = (p_head->>'warehouse_id')::bigint, unit_id = nullif(p_head->>'unit_id', '')::bigint,
           request_type = nullif(p_head->>'request_type', ''), needed_by = nullif(p_head->>'needed_by', '')::date,
           notes = nullif(p_head->>'notes', '')
     where id = v_id;
    if not found then raise exception 'NOT_ALLOWED'; end if;
    delete from rfq_lines where rfq_id = v_id;
  end if;

  insert into rfq_lines (rfq_id, item_id, quantity, unit)
  select v_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', '')
    from jsonb_array_elements(p_lines) l;

  insert into rfq_suppliers (rfq_id, supplier_id)
  select v_id, s::text::bigint from jsonb_array_elements(coalesce(p_sups, '[]'::jsonb)) s
  on conflict (rfq_id, supplier_id) do nothing;
  return v_id;
end $$;
revoke execute on function public.save_rfq(bigint, jsonb, jsonb, jsonb) from anon, public;
grant execute on function public.save_rfq(bigint, jsonb, jsonb, jsonb) to authenticated;

-- =====================================================================
--  النطاقات المسموحة للبريد: لا يُسمح بإنشاء حساب إلا ببريد من نطاق مسموح
--  (يُطبَّق داخل قاعدة البيانات على auth.users، والمدير يضيف النطاقات من صفحة المستخدمين)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.allowed_domains (
  domain      text primary key check (domain ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'),
  created_at  timestamptz not null default now(),
  created_by  uuid references auth.users(id) on delete set null default auth.uid()
);
insert into public.allowed_domains (domain, created_by) values ('grc2000.com', null), ('algazykw.com', null)
on conflict (domain) do nothing;

alter table public.allowed_domains enable row level security;
drop policy if exists allowed_domains_read on public.allowed_domains;
create policy allowed_domains_read on public.allowed_domains for select to authenticated using (true);
drop policy if exists allowed_domains_insert on public.allowed_domains;
create policy allowed_domains_insert on public.allowed_domains for insert to authenticated with check (public.my_role() = 'admin');
drop policy if exists allowed_domains_delete on public.allowed_domains;
create policy allowed_domains_delete on public.allowed_domains for delete to authenticated using (public.my_role() = 'admin');
revoke all on public.allowed_domains from anon;
grant select, insert, delete on public.allowed_domains to authenticated;

-- سؤال قبل التسجيل (لرسالة واضحة في شاشة التسجيل): يرجع نعم/لا فقط
create or replace function public.email_domain_allowed(p_email text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from allowed_domains where domain = lower(split_part(trim(p_email), '@', 2)))
$$;
revoke execute on function public.email_domain_allowed(text) from public;
grant execute on function public.email_domain_allowed(text) to anon, authenticated;

-- المنع الفعلي: أي حساب جديد (أو تغيير بريد) بنطاق غير مسموح يُرفض
create or replace function public.check_email_domain()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.email is not null and not exists (
    select 1 from allowed_domains where domain = lower(split_part(new.email, '@', 2))) then
    raise exception 'EMAIL_DOMAIN_NOT_ALLOWED';
  end if;
  return new;
end $$;
revoke execute on function public.check_email_domain() from authenticated, anon, public;

drop trigger if exists check_email_domain_ins on auth.users;
create trigger check_email_domain_ins
  before insert on auth.users
  for each row execute function public.check_email_domain();
drop trigger if exists check_email_domain_upd on auth.users;
create trigger check_email_domain_upd
  before update of email on auth.users
  for each row when (new.email is distinct from old.email)
  execute function public.check_email_domain();

-- =====================================================================
--  سجل النشاط (Audit log): كل إضافة أو تعديل أو حذف يقوم به أي مستخدم
--  يُسجَّل تلقائياً داخل قاعدة البيانات، ولا يراه إلا مدير النظام.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid references auth.users(id) on delete set null,
  user_name   text,            -- اسم المستخدم وقت الحركة (يبقى حتى لو تغيّر الاسم لاحقاً)
  action      text not null check (action in ('insert', 'update', 'delete')),
  table_name  text not null,
  record_id   text,
  label       text,            -- وصف مختصر للسجل: رقم الطلب، اسم الصنف...
  changed     text[],          -- الحقول التي تغيّرت (للتعديل فقط)
  old_data    jsonb,
  new_data    jsonb
);
create index if not exists audit_log_created_idx on public.audit_log (created_at desc);
create index if not exists audit_log_user_idx on public.audit_log (user_id, created_at desc);
create index if not exists audit_log_table_idx on public.audit_log (table_name, created_at desc);

alter table public.audit_log enable row level security;
drop policy if exists audit_log_admin_read on public.audit_log;
create policy audit_log_admin_read on public.audit_log for select to authenticated using (public.my_role() = 'admin');
-- لا أحد يضيف أو يعدّل أو يحذف من السجل يدوياً؛ الإضافة فقط عبر الـ trigger
revoke all on public.audit_log from anon, authenticated;
grant select on public.audit_log to authenticated;

create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  n jsonb := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
  r jsonb;
  ch text[];
  lbl text;
  par text;
  uname text;
begin
  -- لا نحفظ صورة التوقيع نفسها (كبيرة) بل نذكر أنها تغيّرت فقط
  if o ? 'signature' then o := o || jsonb_build_object('signature', case when o->>'signature' is null then null else '[signature]' end); end if;
  if n ? 'signature' then n := n || jsonb_build_object('signature', case when n->>'signature' is null then null else '[signature]' end); end if;

  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch
      from jsonb_object_keys(n) k
     where k not in ('last_seen_at', 'updated_at') and (n->k) is distinct from (o->k);
    if ch is null and to_jsonb(new) -> 'signature' is not distinct from to_jsonb(old) -> 'signature' then
      return null; -- لا تغيير حقيقي (مثل تحديث "آخر ظهور")
    end if;
    if ch is null then ch := array['signature']; end if;
  end if;

  r := coalesce(n, o);

  -- رقم المستند الأب للبنود
  par := case
    when r ? 'request_id' and tg_table_name = 'purchase_request_lines' then (select number from purchase_requests where id::text = r->>'request_id')
    when r ? 'order_id' then (select number from purchase_orders where id::text = r->>'order_id')
    when r ? 'rfq_id' and tg_table_name in ('rfq_lines', 'rfq_suppliers') then (select number from rfqs where id::text = r->>'rfq_id')
    when tg_table_name = 'rfq_quotes' then (select q.number from rfq_suppliers s join rfqs q on q.id = s.rfq_id where s.id::text = r->>'rfq_supplier_id')
    when tg_table_name = 'building_units' then (select coalesce(code, name_ar) from buildings where id::text = r->>'building_id')
  end;

  lbl := coalesce(
    r->>'number',
    case when r ? 'item_id' then (select coalesce(sku || ' ', '') || name_ar from items where id::text = r->>'item_id') end,
    case when r ? 'supplier_id' and tg_table_name in ('rfq_suppliers', 'supplier_items') then (select name from suppliers where id::text = r->>'supplier_id') end,
    case when r ? 'sku' then (r->>'sku') || ' ' || coalesce(r->>'name_ar', '') end,
    case when r ? 'code' then (r->>'code') || ' ' || coalesce(r->>'name_ar', '') end,
    r->>'name_ar', r->>'name', r->>'full_name', r->>'email', r->>'domain', r->>'unit_no');
  if par is not null and lbl is distinct from par then lbl := par || coalesce(' · ' || lbl, ''); end if;

  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();

  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname, lower(tg_op), tg_table_name, coalesce(r->>'id', r->>'domain'), left(lbl, 200), ch, o, n);
  return null;
end $$;
revoke execute on function public.audit_row() from authenticated, anon, public;

-- الجداول المراقبة (المخزون المحسوب والإشعارات غير مشمولة لأنها تتغيّر تلقائياً)
do $$
declare t text;
begin
  foreach t in array array[
    'profiles', 'allowed_domains', 'warehouses', 'categories', 'items', 'suppliers', 'supplier_items',
    'buildings', 'building_units', 'unit_warranties', 'stock_movements',
    'purchase_requests', 'purchase_request_lines', 'purchase_orders', 'purchase_order_lines',
    'rfqs', 'rfq_lines', 'rfq_suppliers', 'rfq_quotes']
  loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists trg_audit on public.%I', t);
      execute format('create trigger trg_audit after insert or update or delete on public.%I for each row execute function public.audit_row()', t);
    end if;
  end loop;
end $$;

-- =====================================================================
--  سجل النشاط: السماح لمدير النظام فقط بحذف حركات من السجل
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
drop policy if exists audit_log_admin_delete on public.audit_log;
create policy audit_log_admin_delete on public.audit_log for delete to authenticated using (public.my_role() = 'admin');
grant delete on public.audit_log to authenticated;
-- =====================================================================
--  الخلفية المتحركة للنظام (يرفع المدير الصور وتظهر لكل المستخدمين)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- إعدادات عامة للنظام (مفتاح ← قيمة)
create table if not exists public.app_settings (
  key text primary key,
  value jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.app_settings enable row level security;

drop policy if exists app_settings_read on public.app_settings;
create policy app_settings_read on public.app_settings for select to authenticated
  using (public.my_role() is not null);
drop policy if exists app_settings_admin_write on public.app_settings;
create policy app_settings_admin_write on public.app_settings for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
grant select, insert, update, delete on public.app_settings to authenticated;

-- حاوية خاصة لصور الخلفية (صور فقط، حتى 5 ميغابايت)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('backgrounds', 'backgrounds', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "backgrounds_read" on storage.objects;
create policy "backgrounds_read" on storage.objects for select to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() is not null);
drop policy if exists "backgrounds_insert" on storage.objects;
create policy "backgrounds_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'backgrounds' and public.my_role() = 'admin');
drop policy if exists "backgrounds_update" on storage.objects;
create policy "backgrounds_update" on storage.objects for update to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() = 'admin');
drop policy if exists "backgrounds_delete" on storage.objects;
create policy "backgrounds_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() = 'admin');

-- =====================================================================
--  فاتورة مرتجع المشتريات (Purchase return)
--  ترتبط بأمر شراء وتحمل رقم فاتورة المورد المسجّل فيه، وتخصم الكميات
--  المرتجعة من المخزون (لا يصبح الرصيد سالباً).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type public.movement_type add value if not exists 'return_out';  -- مرتجع للمورد

create table if not exists public.purchase_returns (
  id            bigint generated always as identity primary key,
  number        text unique,                       -- RET-2026-00001
  order_id      bigint not null references public.purchase_orders(id) on delete cascade,
  supplier_id   bigint not null references public.suppliers(id),
  warehouse_id  bigint not null references public.warehouses(id),
  invoice_no    text,                              -- رقم فاتورة المورد من أمر الشراء
  return_date   date not null default current_date,
  notes         text,
  created_by    uuid default auth.uid() references public.profiles(id),
  created_at    timestamptz not null default now()
);
create index if not exists purchase_returns_order_idx on public.purchase_returns(order_id);
create index if not exists purchase_returns_date_idx on public.purchase_returns(return_date);

create table if not exists public.purchase_return_lines (
  id          bigint generated always as identity primary key,
  return_id   bigint not null references public.purchase_returns(id) on delete cascade,
  po_line_id  bigint references public.purchase_order_lines(id) on delete set null,
  item_id     bigint not null references public.items(id),
  quantity    numeric(14,3) not null check (quantity > 0),
  unit_price  numeric(14,3) not null default 0,
  unit        text
);
create index if not exists purchase_return_lines_ret_idx on public.purchase_return_lines(return_id);
create index if not exists purchase_return_lines_pol_idx on public.purchase_return_lines(po_line_id);

drop trigger if exists trg_ret_number on public.purchase_returns;
create trigger trg_ret_number before insert on public.purchase_returns
  for each row execute function public.set_doc_number('RET');

-- القراءة للجميع؛ الإضافة فقط عبر الدالة create_purchase_return
alter table public.purchase_returns enable row level security;
alter table public.purchase_return_lines enable row level security;
drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated using (public.my_role() is not null);
drop policy if exists "read_all" on public.purchase_return_lines;
create policy "read_all" on public.purchase_return_lines for select to authenticated using (public.my_role() is not null);
revoke all on public.purchase_returns, public.purchase_return_lines from anon, public;
grant select on public.purchase_returns, public.purchase_return_lines to authenticated;

-- المرتجع يُخصم من الرصيد مثل الصرف
create or replace function public.apply_stock_movement()
returns trigger language plpgsql security definer set search_path = public as $$
declare new_qty numeric;
begin
  if new.movement_type in ('receipt', 'transfer_in') and new.quantity < 0 then
    raise exception 'Quantity must be positive for %', new.movement_type;
  end if;
  if new.movement_type::text in ('issue', 'transfer_out', 'return_out') and new.quantity > 0 then
    new.quantity := -new.quantity;
  end if;

  insert into public.stock (item_id, warehouse_id, quantity)
  values (new.item_id, new.warehouse_id, 0)
  on conflict (item_id, warehouse_id) do nothing;

  select quantity + new.quantity into new_qty from public.stock
   where item_id = new.item_id and warehouse_id = new.warehouse_id for update;

  if new_qty < 0 then
    raise exception 'INSUFFICIENT_STOCK';
  end if;

  update public.stock
     set quantity = new_qty, updated_at = now()
   where item_id = new.item_id and warehouse_id = new.warehouse_id;
  return new;
end $$;

-- إنشاء فاتورة مرتجع: p_lines = [{ "line_id": 1, "qty": 2 }, ...]
-- الكمية المرتجعة لا تتجاوز (المستلم − ما سبق إرجاعه) لكل بند
create or replace function public.create_purchase_return(p_order bigint, p_date date, p_notes text, p_lines jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare po record; l record; x jsonb; r_id bigint; r_no text; done numeric; qty numeric; n int := 0;
begin
  if not (has_perm('po') or has_perm('receive')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order for update;
  if not found then raise exception 'PO not found'; end if;

  insert into purchase_returns (order_id, supplier_id, warehouse_id, invoice_no, return_date, notes)
  values (po.id, po.supplier_id, po.warehouse_id, po.invoice_no, coalesce(p_date, current_date), nullif(trim(p_notes), ''))
  returning id, number into r_id, r_no;

  for x in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    qty := nullif(x->>'qty', '')::numeric;
    if qty is null or qty <= 0 then continue; end if;
    select * into l from purchase_order_lines where id = (x->>'line_id')::bigint and order_id = po.id for update;
    if not found then raise exception 'PO line not found'; end if;
    select coalesce(sum(quantity), 0) into done from purchase_return_lines where po_line_id = l.id;
    if qty > l.received_qty - done then raise exception 'OVER_RETURN'; end if;

    insert into purchase_return_lines (return_id, po_line_id, item_id, quantity, unit_price, unit)
    values (r_id, l.id, l.item_id, qty, l.unit_price, l.unit);
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('return_out', l.item_id, po.warehouse_id, -qty, l.unit_price, 'po_return', po.id,
            r_no || ' · ' || po.number || coalesce(' · ' || po.invoice_no, ''));
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;
  return r_id;
end $$;
revoke execute on function public.create_purchase_return(bigint, date, text, jsonb) from anon, public;
grant execute on function public.create_purchase_return(bigint, date, text, jsonb) to authenticated;

-- حذف أمر الشراء (المدير): يحسب المرتجعات أيضاً عند عكس حركات الاستلام
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return') and ref_id = p_id;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'fin_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;

-- سجل النشاط يشمل المرتجعات
drop trigger if exists trg_audit on public.purchase_returns;
create trigger trg_audit after insert or update or delete on public.purchase_returns
  for each row execute function public.audit_row();
drop trigger if exists trg_audit on public.purchase_return_lines;
create trigger trg_audit after insert or update or delete on public.purchase_return_lines
  for each row execute function public.audit_row();

-- =====================================================================
--  رصيدنا لدى المورد (Supplier balance / prepayment)
--  ندفع مبلغاً مقدّماً للمورد (إيداع) ونسحب منه على فترات (سحب يدوي
--  أو دفع أمر شراء بنوع الدفع "من رصيد المورد"). الرصيد لا يصبح سالباً.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.supplier_ledger (
  id             bigint generated always as identity primary key,
  supplier_id    bigint not null references public.suppliers(id),
  kind           text not null check (kind in ('deposit', 'withdraw')),
  amount         numeric(14,3) not null check (amount > 0),
  entry_date     date not null default current_date,
  order_id       bigint references public.purchase_orders(id) on delete cascade, -- السحب لدفع أمر شراء
  payment_method text,          -- طريقة دفع الإيداع للمورد
  cheque_no      text,
  notes          text,
  created_by     uuid default auth.uid() references public.profiles(id),
  created_at     timestamptz not null default now()
);
create index if not exists supplier_ledger_sup_idx on public.supplier_ledger (supplier_id, entry_date, id);
create unique index if not exists supplier_ledger_order_uq on public.supplier_ledger (order_id) where order_id is not null;

-- من يرى ويعدّل الرصيد: الموردون أو أوامر الشراء أو المالية
create or replace function public.can_supplier_balance()
returns boolean language sql stable security definer set search_path = public as $$
  select has_perm('suppliers') or has_perm('po') or has_perm('finance')
$$;
revoke execute on function public.can_supplier_balance() from anon, public;
grant execute on function public.can_supplier_balance() to authenticated;

alter table public.supplier_ledger enable row level security;
drop policy if exists "read_balance" on public.supplier_ledger;
create policy "read_balance" on public.supplier_ledger for select to authenticated using (public.can_supplier_balance());
revoke all on public.supplier_ledger from anon, public, authenticated;
grant select on public.supplier_ledger to authenticated;

create or replace view public.v_supplier_balance with (security_invoker = true) as
select supplier_id,
       sum(case when kind = 'deposit' then amount else 0 end) as deposits,
       sum(case when kind = 'withdraw' then amount else 0 end) as withdrawals,
       sum(case when kind = 'deposit' then amount else -amount end) as balance
  from public.supplier_ledger group by supplier_id;
grant select on public.v_supplier_balance to authenticated;

create or replace function public.supplier_balance_of(p_supplier bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when kind = 'deposit' then amount else -amount end), 0) from supplier_ledger where supplier_id = p_supplier
$$;
revoke execute on function public.supplier_balance_of(bigint) from anon, public;

-- إضافة حركة إيداع أو سحب يدوي
create or replace function public.supplier_ledger_add(p_supplier bigint, p_kind text, p_amount numeric, p_date date,
  p_method text, p_cheque text, p_notes text)
returns bigint language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; new_id bigint;
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  if p_kind not in ('deposit', 'withdraw') then raise exception 'BAD_KIND'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  perform 1 from suppliers where id = p_supplier for update;
  if not found then raise exception 'Supplier not found'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'withdraw' and supplier_balance_of(p_supplier) < p_amount then raise exception 'INSUFFICIENT_BALANCE'; end if;
  insert into supplier_ledger (supplier_id, kind, amount, entry_date, payment_method, cheque_no, notes)
  values (p_supplier, p_kind, round(p_amount, 3), coalesce(p_date, current_date), m, c, nullif(trim(p_notes), ''))
  returning id into new_id;
  return new_id;
end $$;
revoke execute on function public.supplier_ledger_add(bigint, text, numeric, date, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_add(bigint, text, numeric, date, text, text, text) to authenticated;

-- حذف حركة (المدير فقط)، بشرط ألا يصبح الرصيد سالباً
create or replace function public.supplier_ledger_delete(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare e record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into e from supplier_ledger where id = p_id;
  if not found then return; end if;
  perform 1 from suppliers where id = e.supplier_id for update;
  if e.kind = 'deposit' and supplier_balance_of(e.supplier_id) < e.amount then raise exception 'INSUFFICIENT_BALANCE'; end if;
  if e.order_id is not null then
    -- سحب مرتبط بدفع أمر شراء: يرجع أمر الشراء "لم يتم الدفع"
    update purchase_orders set paid = false, paid_at = null where id = e.order_id;
    update purchase_requests set paid = false, paid_at = null where po_id = e.order_id;
  end if;
  delete from supplier_ledger where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_delete(bigint) from anon, public;
grant execute on function public.supplier_ledger_delete(bigint) to authenticated;

-- نوع الدفع الجديد: من رصيد المورد
alter table public.purchase_requests drop constraint if exists purchase_requests_payment_method_check;
alter table public.purchase_requests add constraint purchase_requests_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance'));
alter table public.purchase_orders drop constraint if exists purchase_orders_payment_method_check;
alter table public.purchase_orders add constraint purchase_orders_payment_method_check check (payment_method in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance'));

-- الدفع: عند اختيار "من رصيد المورد" مع "تم الدفع" يُسحب إجمالي أمر الشراء من رصيد المورد،
-- وعند إلغاء الدفع أو تغيير النوع يُعاد المبلغ إلى الرصيد.
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint; po record; total numeric; done boolean := coalesce(p_paid, false);
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;

  if m = 'balance' and po_id is null then raise exception 'BALANCE_NEED_PO'; end if;
  if po_id is not null then
    select * into po from purchase_orders where id = po_id for update;
    perform 1 from suppliers where id = po.supplier_id for update;
    delete from supplier_ledger where order_id = po_id;  -- يُعاد أي مبلغ سُحب سابقاً لهذا الأمر
    if m = 'balance' and done then
      select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) into total from purchase_order_lines where order_id = po_id;
      if total <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
      if supplier_balance_of(po.supplier_id) < total then raise exception 'INSUFFICIENT_BALANCE'; end if;
      insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
      values (po.supplier_id, 'withdraw', round(total, 3), current_date, po_id, po.number);
    end if;
  end if;

  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;

-- سجل النشاط يشمل حركات رصيد المورد (ويظهر اسم المورد في الوصف)
create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  n jsonb := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
  r jsonb;
  ch text[];
  lbl text;
  par text;
  uname text;
begin
  -- لا نحفظ صورة التوقيع نفسها (كبيرة) بل نذكر أنها تغيّرت فقط
  if o ? 'signature' then o := o || jsonb_build_object('signature', case when o->>'signature' is null then null else '[signature]' end); end if;
  if n ? 'signature' then n := n || jsonb_build_object('signature', case when n->>'signature' is null then null else '[signature]' end); end if;

  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch
      from jsonb_object_keys(n) k
     where k not in ('last_seen_at', 'updated_at') and (n->k) is distinct from (o->k);
    if ch is null and to_jsonb(new) -> 'signature' is not distinct from to_jsonb(old) -> 'signature' then
      return null; -- لا تغيير حقيقي (مثل تحديث "آخر ظهور")
    end if;
    if ch is null then ch := array['signature']; end if;
  end if;

  r := coalesce(n, o);

  -- رقم المستند الأب للبنود
  par := case
    when r ? 'request_id' and tg_table_name = 'purchase_request_lines' then (select number from purchase_requests where id::text = r->>'request_id')
    when r ? 'order_id' then (select number from purchase_orders where id::text = r->>'order_id')
    when r ? 'rfq_id' and tg_table_name in ('rfq_lines', 'rfq_suppliers') then (select number from rfqs where id::text = r->>'rfq_id')
    when tg_table_name = 'rfq_quotes' then (select q.number from rfq_suppliers s join rfqs q on q.id = s.rfq_id where s.id::text = r->>'rfq_supplier_id')
    when tg_table_name = 'building_units' then (select coalesce(code, name_ar) from buildings where id::text = r->>'building_id')
  end;

  lbl := coalesce(
    r->>'number',
    case when r ? 'item_id' then (select coalesce(sku || ' ', '') || name_ar from items where id::text = r->>'item_id') end,
    case when r ? 'supplier_id' and tg_table_name in ('rfq_suppliers', 'supplier_items', 'supplier_ledger') then (select name from suppliers where id::text = r->>'supplier_id') end,
    case when r ? 'sku' then (r->>'sku') || ' ' || coalesce(r->>'name_ar', '') end,
    case when r ? 'code' then (r->>'code') || ' ' || coalesce(r->>'name_ar', '') end,
    r->>'name_ar', r->>'name', r->>'full_name', r->>'email', r->>'domain', r->>'unit_no');
  if par is not null and lbl is distinct from par then lbl := par || coalesce(' · ' || lbl, ''); end if;

  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();

  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname, lower(tg_op), tg_table_name, coalesce(r->>'id', r->>'domain'), left(lbl, 200), ch, o, n);
  return null;
end $$;
drop trigger if exists trg_audit on public.supplier_ledger;
create trigger trg_audit after insert or update or delete on public.supplier_ledger
  for each row execute function public.audit_row();

-- =====================================================================
--  رصيد المورد: تعديل حركة (المبلغ، التاريخ، نوع الدفع، الملاحظات)
--  + نوع الدفع "خصم من الرصيد" يمكن اختياره في طلب الشراء قبل أمر الشراء.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.supplier_ledger_update(p_id bigint, p_amount numeric, p_date date,
  p_method text, p_cheque text, p_notes text)
returns void language plpgsql security definer set search_path = public as $$
declare e record; m text := nullif(p_method, ''); c text; bal numeric;
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  select * into e from supplier_ledger where id = p_id;
  if not found then raise exception 'Entry not found'; end if;
  if e.order_id is not null then raise exception 'NOT_ALLOWED'; end if;  -- حركة دفع أمر شراء تُعدّل من الدفع في أمر الشراء
  perform 1 from suppliers where id = e.supplier_id for update;
  if e.kind = 'withdraw' then m := null; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  -- الرصيد بعد التعديل لا يصبح سالباً
  bal := supplier_balance_of(e.supplier_id) - (case when e.kind = 'deposit' then 1 else -1 end) * (e.amount - round(p_amount, 3));
  if bal < 0 then raise exception 'INSUFFICIENT_BALANCE'; end if;
  update supplier_ledger set amount = round(p_amount, 3), entry_date = coalesce(p_date, entry_date),
         payment_method = m, cheque_no = c, notes = nullif(trim(p_notes), '')
   where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_update(bigint, numeric, date, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_update(bigint, numeric, date, text, text, text) to authenticated;

-- الدفع: عند اختيار "من رصيد المورد" مع "تم الدفع" يُسحب إجمالي أمر الشراء من رصيد المورد،
-- وعند إلغاء الدفع أو تغيير النوع يُعاد المبلغ إلى الرصيد.
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint; po record; total numeric; done boolean := coalesce(p_paid, false);
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;

  -- طلب شراء بدون أمر شراء: يُحفظ نوع الدفع "خصم من الرصيد" فقط، والخصم يكون عند دفع أمر الشراء
  if m = 'balance' and po_id is null and done then raise exception 'BALANCE_NEED_PO'; end if;
  if po_id is not null then
    select * into po from purchase_orders where id = po_id for update;
    perform 1 from suppliers where id = po.supplier_id for update;
    delete from supplier_ledger where order_id = po_id;  -- يُعاد أي مبلغ سُحب سابقاً لهذا الأمر
    if m = 'balance' and done then
      select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) into total from purchase_order_lines where order_id = po_id;
      if total <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
      if supplier_balance_of(po.supplier_id) < total then raise exception 'INSUFFICIENT_BALANCE'; end if;
      insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
      values (po.supplier_id, 'withdraw', round(total, 3), current_date, po_id, po.number);
    end if;
  end if;

  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;


-- =====================================================================
--  رصيد المورد: صورة / ملف إثبات الدفع لكل حركة (إيداع أو سحب)
--  الملف في حاوية invoices تحت proof/sup/<رقم المورد>/
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.supplier_ledger add column if not exists proof_path text;
alter table public.supplier_ledger add column if not exists proof_name text;

create or replace function public.supplier_ledger_set_proof(p_id bigint, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  update supplier_ledger set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_set_proof(bigint, text, text) from anon, public;
grant execute on function public.supplier_ledger_set_proof(bigint, text, text) to authenticated;

-- رفع الملفات: نفس الصلاحيات السابقة + من يملك صلاحية رصيد المورد يرفع في proof/sup/
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (
    has_perm('price') or has_perm('po')
    or (name like 'warranty/%' and has_perm('buildings'))
    or (name like 'po_pdf/%' and (has_perm('receive') or has_perm('move')))
    or (name like 'rfq_pdf/%' and has_perm('rfq'))
    or (name like 'proof/sup/%' and public.can_supplier_balance())));


-- =====================================================================
--  النسخة الأسبوعية بالإيميل: كل أحد 8 صباحاً بتوقيت الكويت (05:00 UTC)
--  تستدعي قاعدة البيانات الدالة السحابية weekly-backup التي ترسل ملف Excel
--  بجميع البيانات إلى مدير النظام.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

-- سر مشترك بين الجدولة والدالة السحابية (يُنشأ مرة واحدة فقط)
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'backup_cron_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'backup_cron_secret');
  end if;
end $$;

create or replace function public.run_weekly_backup()
returns bigint language plpgsql security definer set search_path = public as $$
declare
  s text;
  rid bigint;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'backup_cron_secret';
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/weekly-backup',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-backup-secret', s),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000
  ) into rid;
  return rid;
end $$;
revoke execute on function public.run_weekly_backup() from anon, authenticated, public;

-- تتحقق الدالة السحابية من سر الجدولة (لمفتاح الخدمة فقط)
create or replace function public.backup_secret_ok(p text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from vault.decrypted_secrets where name = 'backup_cron_secret' and decrypted_secret = p);
$$;
revoke execute on function public.backup_secret_ok(text) from anon, authenticated, public;
grant execute on function public.backup_secret_ok(text) to service_role;

-- مفتاح Resend محفوظ في Vault باسم resend_api_key (يُضاف من لوحة Supabase أو بـ vault.create_secret)
create or replace function public.backup_resend_key()
returns text language sql security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'resend_api_key';
$$;
revoke execute on function public.backup_resend_key() from anon, authenticated, public;
grant execute on function public.backup_resend_key() to service_role;

-- الدالة السحابية تقرأ البيانات عبر هذه الدوال فقط (لمفتاح الخدمة فقط)
create or replace function public.backup_table(p_table text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  if not exists (select 1 from pg_tables where schemaname = 'public' and tablename = p_table) then
    raise exception 'BAD_TABLE';
  end if;
  execute format('select coalesce(jsonb_agg(to_jsonb(t) - ''signature''), ''[]''::jsonb) from public.%I t', p_table) into r;
  return r;
end $$;
revoke execute on function public.backup_table(text) from anon, authenticated, public;
grant execute on function public.backup_table(text) to service_role;

create or replace function public.backup_admin_emails()
returns text[] language sql security definer set search_path = public as $$
  select coalesce(array_agg(distinct email), '{}') from profiles where role = 'admin' and active and email is not null;
$$;
revoke execute on function public.backup_admin_emails() from anon, authenticated, public;
grant execute on function public.backup_admin_emails() to service_role;

create or replace function public.backup_is_admin(p_uid uuid)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from profiles where id = p_uid and role = 'admin' and active);
$$;
revoke execute on function public.backup_is_admin(uuid) from anon, authenticated, public;
grant execute on function public.backup_is_admin(uuid) to service_role;

create or replace function public.backup_save_status(p_value jsonb)
returns void language sql security definer set search_path = public as $$
  insert into app_settings (key, value, updated_at) values ('weekly_backup', p_value, now())
  on conflict (key) do update set value = excluded.value, updated_at = now();
$$;
revoke execute on function public.backup_save_status(jsonb) from anon, authenticated, public;
grant execute on function public.backup_save_status(jsonb) to service_role;

select cron.schedule('weekly-backup', '0 5 * * 0', 'select public.run_weekly_backup()');


-- =====================================================================
--  النسخة الأسبوعية بشكل واضح: كل ورقة بعناوين عربية، والأسماء بدل الأرقام
--  (الصنف، المورد، المخزن، القسيمة، الوحدة، المستخدم)، والحالات والتواريخ بالعربي.
--  الدالة السحابية weekly-backup تستدعي backup_sheets() (لمفتاح الخدمة فقط).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- ترجمة الرموز إلى العربية
create or replace function public.bk_lbl(p_kind text, p_code text)
returns text language sql immutable set search_path = public as $$
  select case
    when p_code is null then null
    when p_kind = 'pr' then case p_code
      when 'draft' then 'مسودة' when 'submitted' then 'بانتظار مدير المشتريات' when 'priced' then 'بانتظار المدير العام'
      when 'returned' then 'معاد للتعديل' when 'gm_approved' then 'بانتظار موافقة المالية' when 'fin_approved' then 'بانتظار الاعتماد النهائي'
      when 'approved' then 'معتمد' when 'rejected' then 'مرفوض' when 'ordered' then 'صدر أمر الشراء' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'po' then case p_code
      when 'draft' then 'مسودة' when 'approved' then 'معتمد' when 'sent' then 'مرسل للمورد'
      when 'partially_received' then 'مستلم جزئياً' when 'received' then 'مستلم بالكامل' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'mv' then case p_code
      when 'receipt' then 'إضافة / استلام' when 'issue' then 'صرف' when 'transfer_in' then 'تحويل وارد'
      when 'transfer_out' then 'تحويل صادر' when 'adjustment' then 'تسوية جرد' when 'return_out' then 'مرتجع للمورد' else p_code end
    when p_kind = 'role' then case p_code
      when 'admin' then 'مدير النظام' when 'general_manager' then 'المدير العام' when 'finance' then 'المالية'
      when 'purchasing' then 'مدير المشتريات' when 'storekeeper' then 'أمين مخزن' when 'requester' then 'مقدم طلب' when 'viewer' then 'مشاهد فقط' else p_code end
    when p_kind = 'bs' then case p_code
      when 'planned' then 'مخطط' when 'active' then 'قيد التنفيذ' when 'on_hold' then 'متوقف' when 'completed' then 'مكتمل' else p_code end
    when p_kind = 'rt' then case p_code when 'maintenance' then 'صيانة' when 'contracting' then 'مقاولات' else p_code end
    when p_kind = 'pm' then case p_code
      when 'cash' then 'كاش' when 'knet' then 'كي نت' when 'cheque' then 'شيك' when 'transfer' then 'تحويل بنكي'
      when 'link' then 'رابط' when 'balance' then 'خصم من الرصيد' else p_code end
    when p_kind = 'ev' then case p_code
      when 'submit' then 'قدّم الطلب' when 'price' then 'أدخل الأسعار وأرسل للمدير العام'
      when 'gm_approve' then 'وافق المدير العام' when 'gm_reject' then 'رفض المدير العام الطلب' when 'gm_return' then 'أعاد المدير العام الطلب للتعديل'
      when 'fin_approve' then 'وافقت المالية' when 'fin_reject' then 'رفضت المالية الطلب' when 'fin_return' then 'أعادت المالية الطلب للتعديل'
      when 'final_approve' then 'اعتماد نهائي وإصدار أمر الشراء' when 'cancel' then 'ألغى الطلب'
      when 'admin_edit' then 'تعديل من مدير النظام' when 'admin_po_deleted' then 'حذف أمر الشراء من مدير النظام' else p_code end
    when p_kind = 'rfq' then case p_code when 'open' then 'مفتوح' when 'closed' then 'مغلق' when 'cancelled' then 'ملغى' else p_code end
    when p_kind = 'led' then case p_code when 'deposit' then 'إيداع' when 'withdraw' then 'سحب' else p_code end
    when p_kind = 'au' then case p_code when 'insert' then 'إضافة' when 'update' then 'تعديل' when 'delete' then 'حذف' else p_code end
    when p_kind = 'tbl' then case p_code
      when 'purchase_requests' then 'طلبات الشراء' when 'purchase_request_lines' then 'بنود طلب الشراء'
      when 'purchase_orders' then 'أوامر الشراء' when 'purchase_order_lines' then 'بنود أمر الشراء'
      when 'purchase_returns' then 'فواتير المرتجع' when 'purchase_return_lines' then 'بنود فاتورة المرتجع'
      when 'rfqs' then 'طلبات عرض السعر' when 'rfq_lines' then 'بنود عرض السعر' when 'rfq_suppliers' then 'موردو عرض السعر'
      when 'rfq_quotes' then 'أسعار الموردين' when 'stock_movements' then 'حركات المخزن' when 'items' then 'الأصناف'
      when 'categories' then 'التصنيفات' when 'warehouses' then 'المخازن' when 'buildings' then 'القسائم'
      when 'building_units' then 'الوحدات' when 'unit_warranties' then 'الكفالات' when 'suppliers' then 'الموردون'
      when 'supplier_items' then 'أصناف الموردين' when 'profiles' then 'المستخدمون' when 'allowed_domains' then 'النطاقات المسموحة'
      when 'supplier_ledger' then 'رصيد الموردين' else p_code end
    else p_code end;
$$;

create or replace function public.bk_ts(t timestamptz)
returns text language sql stable as $$ select to_char(t at time zone 'Asia/Kuwait', 'YYYY-MM-DD HH24:MI') $$;
create or replace function public.bk_d(d date)
returns text language sql immutable as $$ select to_char(d, 'YYYY-MM-DD') $$;
create or replace function public.bk_yn(b boolean)
returns text language sql immutable as $$ select case when b then 'نعم' when not b then 'لا' end $$;

-- كل الأوراق: [{name, headers[], rows[[...]]}]
create or replace function public.backup_sheets()
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  res jsonb := '[]'::jsonb;
  r jsonb;
begin
  -- مساعدات أسماء
  create temp table if not exists _u on commit drop as select id, coalesce(nullif(full_name, ''), email) n from profiles;
  create temp table if not exists _w on commit drop as
    select w.id, case when w.kind = 'site' then coalesce(b.name_ar, w.name_ar) || ' (' || coalesce(b.code, w.code) || ')' else w.name_ar end n
    from warehouses w left join buildings b on b.warehouse_id = w.id;
  create temp table if not exists _bu on commit drop as select u.id, u.unit_no n, b.name_ar bn from building_units u join buildings b on b.id = u.building_id;

  -- الأصناف
  select coalesce(jsonb_agg(jsonb_build_array(i.sku, i.name_ar, i.name_en, c.name_ar, i.unit, i.reorder_level, i.unit_cost,
           (select coalesce(sum(s.quantity), 0) from stock s where s.item_id = i.id), bk_yn(i.active), bk_ts(i.created_at)) order by length(i.sku), i.sku), '[]')
    into r from items i left join categories c on c.id = i.category_id;
  res := res || jsonb_build_object('name', 'الأصناف', 'headers', jsonb_build_array('رمز الصنف', 'الاسم بالعربي', 'الاسم بالإنجليزي', 'التصنيف', 'الوحدة', 'حد إعادة الطلب', 'التكلفة (د.ك)', 'الرصيد الإجمالي', 'فعّال', 'تاريخ الإضافة'), 'rows', r);

  -- التصنيفات
  select coalesce(jsonb_agg(jsonb_build_array(c.name_ar, c.name_en, (select count(*) from items i where i.category_id = c.id)) order by c.name_ar), '[]')
    into r from categories c;
  res := res || jsonb_build_object('name', 'التصنيفات', 'headers', jsonb_build_array('التصنيف', 'الاسم بالإنجليزي', 'عدد الأصناف'), 'rows', r);

  -- المخازن
  select coalesce(jsonb_agg(jsonb_build_array(w.code, w.name_ar, case when w.kind = 'site' then 'مخزن قسيمة' else 'مخزن رئيسي' end, w.location, bk_yn(w.active)) order by w.kind, length(w.code), w.code), '[]')
    into r from warehouses w;
  res := res || jsonb_build_object('name', 'المخازن', 'headers', jsonb_build_array('الرمز', 'الاسم', 'النوع', 'الموقع', 'فعّال'), 'rows', r);

  -- المخزون
  select coalesce(jsonb_agg(jsonb_build_array(i.sku, i.name_ar, i.unit, w.n, s.quantity, i.unit_cost, round(s.quantity * coalesce(i.unit_cost, 0), 3), bk_ts(s.updated_at)) order by w.n, i.sku), '[]')
    into r from stock s join items i on i.id = s.item_id left join _w w on w.id = s.warehouse_id;
  res := res || jsonb_build_object('name', 'المخزون', 'headers', jsonb_build_array('رمز الصنف', 'الصنف', 'الوحدة', 'المخزن', 'الكمية', 'التكلفة (د.ك)', 'القيمة (د.ك)', 'آخر تحديث'), 'rows', r);

  -- حركات المخزن
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(m.created_at), bk_lbl('mv', m.movement_type::text), i.sku, i.name_ar, i.unit, w.n, bu.n, m.quantity, m.unit_cost,
           case when m.ref_type = 'po' then (select number from purchase_orders where id = m.ref_id) else m.ref_type || coalesce(' #' || m.ref_id, '') end,
           m.note, u.n) order by m.created_at), '[]')
    into r from stock_movements m left join items i on i.id = m.item_id left join _w w on w.id = m.warehouse_id
    left join _bu bu on bu.id = m.unit_id left join _u u on u.id = m.created_by;
  res := res || jsonb_build_object('name', 'حركات المخزن', 'headers', jsonb_build_array('التاريخ', 'نوع الحركة', 'رمز الصنف', 'الصنف', 'الوحدة', 'المخزن', 'الوحدة السكنية', 'الكمية', 'التكلفة (د.ك)', 'المرجع', 'ملاحظة', 'المستخدم'), 'rows', r);

  -- القسائم
  select coalesce(jsonb_agg(jsonb_build_array(b.code, b.name_ar, b.area, b.block, b.plot_no, b.client_name, b.engineer, b.guard_phone, bk_lbl('bs', b.status::text),
           (select count(*) from building_units u where u.building_id = b.id), b.notes) order by length(b.code), b.code), '[]')
    into r from buildings b;
  res := res || jsonb_build_object('name', 'القسائم', 'headers', jsonb_build_array('الرمز', 'الاسم', 'المنطقة', 'القطعة', 'رقم القسيمة', 'المالك / العميل', 'حارس البناية', 'هاتف الحارس', 'الحالة', 'عدد الوحدات', 'ملاحظات'), 'rows', r);

  -- الوحدات
  select coalesce(jsonb_agg(jsonb_build_array(b.code, b.name_ar, u.unit_no, u.unit_type, u.floor, u.notes) order by b.code, u.unit_no), '[]')
    into r from building_units u join buildings b on b.id = u.building_id;
  res := res || jsonb_build_object('name', 'الوحدات', 'headers', jsonb_build_array('رمز القسيمة', 'القسيمة', 'رقم الوحدة', 'نوع الوحدة', 'الدور', 'ملاحظات'), 'rows', r);

  -- الكفالات
  select coalesce(jsonb_agg(jsonb_build_array(bu.bn, bu.n, i.sku, i.name_ar, s.name, bk_d(k.start_date), bk_d(k.end_date),
           case when k.end_date >= current_date then 'سارية' else 'منتهية' end, bk_yn(k.doc_path is not null), k.notes) order by bu.bn, bu.n), '[]')
    into r from unit_warranties k left join _bu bu on bu.id = k.unit_id left join items i on i.id = k.item_id left join suppliers s on s.id = k.supplier_id;
  res := res || jsonb_build_object('name', 'الكفالات', 'headers', jsonb_build_array('القسيمة', 'الوحدة', 'رمز الصنف', 'الصنف', 'المورد', 'من تاريخ', 'إلى تاريخ', 'الحالة', 'توجد صورة', 'ملاحظات'), 'rows', r);

  -- الموردون
  select coalesce(jsonb_agg(jsonb_build_array(s.name, s.contact_person, s.phone, s.email, s.address,
           (select coalesce(sum(case when l.kind = 'deposit' then l.amount else -l.amount end), 0) from supplier_ledger l where l.supplier_id = s.id),
           bk_yn(s.active), bk_ts(s.created_at)) order by s.name), '[]')
    into r from suppliers s;
  res := res || jsonb_build_object('name', 'الموردون', 'headers', jsonb_build_array('المورد', 'المسؤول', 'الهاتف', 'البريد', 'العنوان', 'رصيدنا لدى المورد (د.ك)', 'فعّال', 'تاريخ الإضافة'), 'rows', r);

  -- أصناف الموردين
  select coalesce(jsonb_agg(jsonb_build_array(s.name, i.sku, i.name_ar, i.unit, x.last_price, bk_d(x.last_date)) order by s.name, i.sku), '[]')
    into r from supplier_items x join suppliers s on s.id = x.supplier_id join items i on i.id = x.item_id;
  res := res || jsonb_build_object('name', 'أصناف الموردين', 'headers', jsonb_build_array('المورد', 'رمز الصنف', 'الصنف', 'الوحدة', 'آخر سعر (د.ك)', 'آخر تاريخ'), 'rows', r);

  -- رصيد الموردين
  select coalesce(jsonb_agg(jsonb_build_array(bk_d(l.entry_date), s.name, bk_lbl('led', l.kind),
           case when l.kind = 'deposit' then l.amount end, case when l.kind = 'withdraw' then l.amount end,
           po.number, bk_lbl('pm', l.payment_method), l.cheque_no, l.notes, bk_yn(l.proof_path is not null), u.n) order by s.name, l.entry_date, l.id), '[]')
    into r from supplier_ledger l join suppliers s on s.id = l.supplier_id left join purchase_orders po on po.id = l.order_id left join _u u on u.id = l.created_by;
  res := res || jsonb_build_object('name', 'رصيد الموردين', 'headers', jsonb_build_array('التاريخ', 'المورد', 'النوع', 'إيداع (د.ك)', 'سحب (د.ك)', 'أمر الشراء', 'نوع الدفع', 'رقم الشيك', 'ملاحظات', 'يوجد إثبات', 'المستخدم'), 'rows', r);

  -- طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, bk_ts(p.created_at), bk_lbl('pr', p.status::text), bk_lbl('rt', p.request_type), w.n, bu.n, s.name, rq.n, bk_d(p.needed_by),
           (select count(*) from purchase_request_lines l where l.request_id = p.id),
           (select round(coalesce(sum(l.quantity * coalesce(l.unit_price, 0)), 0), 3) from purchase_request_lines l where l.request_id = p.id),
           po.number, pb.n, bk_ts(p.priced_at), gb.n, bk_ts(p.gm_at), fb.n, bk_ts(p.fin_at), xb.n, bk_ts(p.final_at), p.last_comment, p.notes) order by p.created_at), '[]')
    into r from purchase_requests p left join _w w on w.id = p.warehouse_id left join _bu bu on bu.id = p.unit_id left join suppliers s on s.id = p.supplier_id
    left join _u rq on rq.id = p.requested_by left join purchase_orders po on po.id = p.po_id
    left join _u pb on pb.id = p.priced_by left join _u gb on gb.id = p.gm_by left join _u fb on fb.id = p.fin_by left join _u xb on xb.id = p.final_by;
  res := res || jsonb_build_object('name', 'طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'التاريخ', 'الحالة', 'نوع الطلب', 'المخزن / القسيمة', 'الوحدة', 'المورد', 'مقدم الطلب', 'مطلوب بتاريخ', 'عدد البنود', 'الإجمالي (د.ك)', 'أمر الشراء', 'سعّره', 'تاريخ التسعير', 'المدير العام', 'تاريخ موافقة المدير العام', 'المالية', 'تاريخ موافقة المالية', 'الاعتماد النهائي', 'تاريخ الاعتماد', 'آخر تعليق', 'ملاحظات'), 'rows', r);

  -- بنود طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.unit_price,
           round(l.quantity * coalesce(l.unit_price, 0), 3), l.note) order by p.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by request_id order by id) rn from purchase_request_lines) l join purchase_requests p on p.id = l.request_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)', 'ملاحظة'), 'rows', r);

  -- مراحل طلبات الشراء
  select coalesce(jsonb_agg(jsonb_build_array(p.number, bk_ts(e.created_at), bk_lbl('ev', e.action), bk_lbl('pr', e.from_status::text), bk_lbl('pr', e.to_status::text), e.comment, u.n) order by p.created_at, e.created_at), '[]')
    into r from purchase_request_events e join purchase_requests p on p.id = e.request_id left join _u u on u.id = e.user_id;
  res := res || jsonb_build_object('name', 'مراحل طلبات الشراء', 'headers', jsonb_build_array('رقم الطلب', 'التاريخ', 'الإجراء', 'من حالة', 'إلى حالة', 'التعليق', 'المستخدم'), 'rows', r);

  -- أوامر الشراء
  select coalesce(jsonb_agg(jsonb_build_array(o.number, bk_d(o.order_date), bk_lbl('po', o.status::text), bk_lbl('rt', o.request_type), s.name, w.n, bu.n, pr.number,
           (select count(*) from purchase_order_lines l where l.order_id = o.id),
           (select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_order_lines l where l.order_id = o.id),
           bk_d(o.expected_date), o.invoice_no, bk_lbl('pm', o.payment_method), o.cheque_no,
           case when o.paid then 'تم الدفع' else 'لم يتم الدفع' end, bk_ts(o.paid_at), bk_yn(o.invoice_path is not null), bk_yn(o.proof_path is not null),
           cb.n, ab.n, o.notes) order by o.created_at), '[]')
    into r from purchase_orders o left join suppliers s on s.id = o.supplier_id left join _w w on w.id = o.warehouse_id left join _bu bu on bu.id = o.unit_id
    left join purchase_requests pr on pr.id = o.request_id left join _u cb on cb.id = o.created_by left join _u ab on ab.id = o.approved_by;
  res := res || jsonb_build_object('name', 'أوامر الشراء', 'headers', jsonb_build_array('رقم الأمر', 'التاريخ', 'الحالة', 'نوع الطلب', 'المورد', 'المخزن / القسيمة', 'الوحدة', 'طلب الشراء', 'عدد البنود', 'الإجمالي (د.ك)', 'تاريخ التوريد المتوقع', 'رقم فاتورة المورد', 'نوع الدفع', 'رقم الشيك', 'حالة الدفع', 'تاريخ الدفع', 'توجد فاتورة', 'يوجد إثبات دفع', 'أنشأه', 'اعتمده', 'ملاحظات'), 'rows', r);

  -- بنود أوامر الشراء
  select coalesce(jsonb_agg(jsonb_build_array(o.number, s.name, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.received_qty,
           l.unit_price, round(l.quantity * l.unit_price, 3)) order by o.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by order_id order by id) rn from purchase_order_lines) l join purchase_orders o on o.id = l.order_id left join suppliers s on s.id = o.supplier_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود أوامر الشراء', 'headers', jsonb_build_array('رقم الأمر', 'المورد', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'الكمية المستلمة', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- المرتجعات
  select coalesce(jsonb_agg(jsonb_build_array(x.number, bk_d(x.return_date), o.number, s.name, w.n, x.invoice_no,
           (select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_return_lines l where l.return_id = x.id), x.notes, u.n) order by x.created_at), '[]')
    into r from purchase_returns x left join purchase_orders o on o.id = x.order_id left join suppliers s on s.id = x.supplier_id
    left join _w w on w.id = x.warehouse_id left join _u u on u.id = x.created_by;
  res := res || jsonb_build_object('name', 'المرتجعات', 'headers', jsonb_build_array('رقم المرتجع', 'التاريخ', 'أمر الشراء', 'المورد', 'المخزن', 'رقم الفاتورة', 'الإجمالي (د.ك)', 'ملاحظات', 'المستخدم'), 'rows', r);

  -- بنود المرتجعات
  select coalesce(jsonb_agg(jsonb_build_array(x.number, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, l.unit_price, round(l.quantity * l.unit_price, 3)) order by x.created_at, l.id), '[]')
    into r from purchase_return_lines l join purchase_returns x on x.id = l.return_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود المرتجعات', 'headers', jsonb_build_array('رقم المرتجع', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- طلبات عرض السعر
  select coalesce(jsonb_agg(jsonb_build_array(q.number, bk_ts(q.created_at), bk_lbl('rfq', q.status), bk_lbl('rt', q.request_type), w.n, bu.n, bk_d(q.needed_by),
           (select count(*) from rfq_lines l where l.rfq_id = q.id), (select count(*) from rfq_suppliers x where x.rfq_id = q.id),
           s.name, pr.number, bk_ts(q.closed_at), u.n, q.notes) order by q.created_at), '[]')
    into r from rfqs q left join _w w on w.id = q.warehouse_id left join _bu bu on bu.id = q.unit_id left join suppliers s on s.id = q.chosen_supplier_id
    left join purchase_requests pr on pr.id = q.pr_id left join _u u on u.id = q.created_by;
  res := res || jsonb_build_object('name', 'طلبات عرض السعر', 'headers', jsonb_build_array('الرقم', 'التاريخ', 'الحالة', 'نوع الطلب', 'المخزن / القسيمة', 'الوحدة', 'آخر موعد للرد', 'عدد الأصناف', 'عدد الموردين', 'المورد المختار', 'طلب الشراء', 'تاريخ الإغلاق', 'مقدم الطلب', 'ملاحظات'), 'rows', r);

  -- بنود عرض السعر
  select coalesce(jsonb_agg(jsonb_build_array(q.number, l.rn, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity) order by q.created_at, l.id), '[]')
    into r from (select *, row_number() over (partition by rfq_id order by id) rn from rfq_lines) l join rfqs q on q.id = l.rfq_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'بنود عرض السعر', 'headers', jsonb_build_array('رقم الطلب', 'رقم البند', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية'), 'rows', r);

  -- عروض الموردين (لكل مورد في كل طلب)
  select coalesce(jsonb_agg(jsonb_build_array(q.number, s.name, bk_ts(x.sent_at), bk_ts(x.quoted_at), x.delivery_days,
           (select round(coalesce(sum(qt.unit_price * l.quantity), 0), 3) from rfq_quotes qt join rfq_lines l on l.id = qt.rfq_line_id where qt.rfq_supplier_id = x.id),
           bk_yn(q.chosen_supplier_id = x.supplier_id), x.quote_notes) order by q.created_at, s.name), '[]')
    into r from rfq_suppliers x join rfqs q on q.id = x.rfq_id left join suppliers s on s.id = x.supplier_id;
  res := res || jsonb_build_object('name', 'موردو عرض السعر', 'headers', jsonb_build_array('رقم الطلب', 'المورد', 'تاريخ الإرسال', 'تاريخ الرد', 'مدة التوريد (أيام)', 'إجمالي العرض (د.ك)', 'المختار', 'ملاحظات'), 'rows', r);

  -- أسعار الموردين لكل صنف
  select coalesce(jsonb_agg(jsonb_build_array(q.number, s.name, i.sku, i.name_ar, coalesce(l.unit, i.unit), l.quantity, qt.unit_price, round(qt.unit_price * l.quantity, 3)) order by q.created_at, s.name, l.id), '[]')
    into r from rfq_quotes qt join rfq_suppliers x on x.id = qt.rfq_supplier_id join rfqs q on q.id = x.rfq_id join rfq_lines l on l.id = qt.rfq_line_id
    left join suppliers s on s.id = x.supplier_id left join items i on i.id = l.item_id;
  res := res || jsonb_build_object('name', 'أسعار الموردين', 'headers', jsonb_build_array('رقم الطلب', 'المورد', 'رمز الصنف', 'الصنف', 'الوحدة', 'الكمية', 'سعر الوحدة (د.ك)', 'الإجمالي (د.ك)'), 'rows', r);

  -- المستخدمون
  select coalesce(jsonb_agg(jsonb_build_array(p.full_name, p.email, bk_lbl('role', p.role::text), bk_yn(p.active), p.whatsapp, bk_yn(p.signature is not null),
           bk_ts(p.last_seen_at), bk_ts(p.created_at),
           nullif((select string_agg(k || ': ' || case when v::text = 'true' then 'مسموح' else 'ممنوع' end, '، ') from jsonb_each(coalesce(p.perms, '{}')) e(k, v)), '')) order by p.created_at), '[]')
    into r from profiles p;
  res := res || jsonb_build_object('name', 'المستخدمون', 'headers', jsonb_build_array('الاسم', 'البريد', 'الدور', 'فعّال', 'الواتساب', 'يوجد توقيع', 'آخر ظهور', 'تاريخ التسجيل', 'صلاحيات خاصة'), 'rows', r);

  -- النطاقات المسموحة
  select coalesce(jsonb_agg(jsonb_build_array(d.domain, bk_ts(d.created_at), u.n) order by d.domain), '[]')
    into r from allowed_domains d left join _u u on u.id = d.created_by;
  res := res || jsonb_build_object('name', 'النطاقات المسموحة', 'headers', jsonb_build_array('النطاق', 'تاريخ الإضافة', 'أضافه'), 'rows', r);

  -- سجل النشاط
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(a.created_at), coalesce(a.user_name, u.n, 'النظام'), bk_lbl('au', a.action), bk_lbl('tbl', a.table_name), a.label,
           case when a.action = 'update' then
             (select string_agg(f || ': ' || coalesce(a.old_data ->> f, '—') || ' ← ' || coalesce(a.new_data ->> f, '—'), ' | ') from unnest(a.changed) f)
           end) order by a.created_at desc), '[]')
    into r from audit_log a left join _u u on u.id = a.user_id;
  res := res || jsonb_build_object('name', 'سجل النشاط', 'headers', jsonb_build_array('التاريخ', 'المستخدم', 'العملية', 'القسم', 'السجل', 'التغييرات (قبل ← بعد)'), 'rows', r);

  -- الإشعارات
  select coalesce(jsonb_agg(jsonb_build_array(bk_ts(n.created_at), u.n, n.title_ar, n.body, case when n.read_at is null then 'غير مقروء' else 'مقروء' end) order by n.created_at desc), '[]')
    into r from notifications n left join _u u on u.id = n.user_id;
  res := res || jsonb_build_object('name', 'الإشعارات', 'headers', jsonb_build_array('التاريخ', 'المستلم', 'العنوان', 'النص', 'الحالة'), 'rows', r);

  return res;
end $$;
revoke execute on function public.backup_sheets() from anon, authenticated, public;
grant execute on function public.backup_sheets() to service_role;

-- =====================================================================
--  إضافة صنف جديد من داخل البنود (طلب الشراء / أمر الشراء / عرض السعر)
--  تمنع تكرار الرمز وتكرار اسم الصنف، والرمز التالي يُعطى تلقائياً إذا تُرك فارغاً
-- =====================================================================
create or replace function public.item_norm_name(p text)
returns text language sql immutable set search_path = public as $$
  select trim(regexp_replace(regexp_replace(regexp_replace(
    translate(regexp_replace(lower(coalesce(p, '')), '[ً-ْـ]', '', 'g'),
              'أإآٱةى٠١٢٣٤٥٦٧٨٩×', 'ااااهي0123456789*'),
    '(\d)\s*[xX]\s*(\d)', '\1*\2', 'g'), '\s*\*\s*', '*', 'g'), '\s+', ' ', 'g'))
$$;

create or replace function public.quick_add_item(p_name text, p_unit text, p_sku text default null)
returns public.items language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_dup  public.items;
  v_row  public.items;
begin
  if not (public.has_perm('pr') or public.has_perm('items') or public.has_perm('rfq')
          or public.has_perm('price') or public.has_perm('po')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'ITEM_NAME_REQUIRED'; end if;
  -- one at a time, so two users can't add the same name/code together
  lock table public.items in share row exclusive mode;
  select * into v_dup from public.items where public.item_norm_name(name_ar) = public.item_norm_name(v_name) limit 1;
  if found then raise exception 'DUP_ITEM_NAME:%', v_dup.sku; end if;
  if v_sku is null then
    select (coalesce(max(case when sku ~ '^\d+$' then sku::bigint end), 0) + 1)::text into v_sku from public.items;
  elsif exists (select 1 from public.items where lower(sku) = lower(v_sku)) then
    raise exception 'DUP_ITEM_SKU';
  end if;
  insert into public.items (sku, name_ar, unit)
    values (v_sku, v_name, coalesce(nullif(trim(p_unit), ''), 'حبة'))
    returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.quick_add_item(text, text, text) from anon, public;
grant execute on function public.quick_add_item(text, text, text) to authenticated;

-- =====================================================================
--  وحدات القياس الإضافية (غير الوحدات الثابتة في التطبيق) — تُضاف من قائمة الوحدة في البنود
--  يمنع تكرار اسم الوحدة (مع الوحدات الثابتة ومع المضافة)
-- =====================================================================
create table if not exists public.measure_units (
  id          bigint generated always as identity primary key,
  name_ar     text not null,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index if not exists measure_units_name_uq on public.measure_units (public.item_norm_name(name_ar));

alter table public.measure_units enable row level security;
drop policy if exists "mu_read" on public.measure_units;
create policy "mu_read" on public.measure_units for select to authenticated using (public.my_role() is not null);
drop policy if exists "mu_delete" on public.measure_units;
create policy "mu_delete" on public.measure_units for delete to authenticated using (public.has_perm('delete'));
grant select, delete on public.measure_units to authenticated;

create or replace function public.add_measure_unit(p_name text)
returns public.measure_units language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  public.measure_units;
begin
  if not (public.has_perm('pr') or public.has_perm('items') or public.has_perm('rfq')
          or public.has_perm('price') or public.has_perm('po')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'UNIT_NAME_REQUIRED'; end if;
  -- the fixed units in the app (js/app.js UNITS)
  if public.item_norm_name(v_name) in (select public.item_norm_name(x) from unnest(array[
       'حبة','كيس','متر','كرتون','علبة','ربطة','لفة','برميل','درام','طبلية','درب','طن','كيلو','نساف',
       'Piece','Bag','Meter','Carton','Box','Bundle','Roll','Barrel','Drum','Pallet','Darb','Ton','Kilo','Truckload']) x)
     or exists (select 1 from public.measure_units where public.item_norm_name(name_ar) = public.item_norm_name(v_name)) then
    raise exception 'DUP_UNIT';
  end if;
  insert into public.measure_units (name_ar) values (v_name) returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.add_measure_unit(text) from anon, public;
grant execute on function public.add_measure_unit(text) to authenticated;
-- =====================================================================
--  تحذير تكرار طلب الصنف لنفس الوحدة — repeat-request warning
--  Returns the earlier requests / orders of the same items for the same
--  unit in the last p_days days (security definer: a requester sees only
--  his own requests, but must still be warned about the others).
--  Safe to run more than once; changes no data.
-- =====================================================================
create or replace function public.unit_item_history(
  p_unit bigint, p_items bigint[], p_days int default 90,
  p_skip_pr bigint default null, p_skip_po bigint default null)
returns table (kind text, doc_id bigint, number text, doc_date date, item_id bigint, quantity numeric)
language sql stable security definer set search_path = public as $$
  select * from (
    -- open / approved requests (an ordered request is covered by its order)
    select 'pr'::text, r.id, r.number, r.created_at::date, l.item_id, sum(l.quantity)
    from purchase_requests r join purchase_request_lines l on l.request_id = r.id
    where public.my_role() is not null
      and r.unit_id = p_unit and l.item_id = any (p_items)
      and r.status::text not in ('rejected', 'cancelled', 'ordered')
      and r.created_at >= now() - make_interval(days => greatest(coalesce(p_days, 90), 1))
      and r.id is distinct from p_skip_pr
    group by r.id, r.number, r.created_at, l.item_id
    union all
    -- purchase orders (direct or from a request)
    select 'po'::text, o.id, o.number, o.order_date, l.item_id, sum(l.quantity)
    from purchase_orders o join purchase_order_lines l on l.order_id = o.id
    where public.my_role() is not null
      and o.unit_id = p_unit and l.item_id = any (p_items)
      and o.status::text <> 'cancelled'
      and o.order_date >= current_date - greatest(coalesce(p_days, 90), 1)
      and o.id is distinct from p_skip_po
      and (p_skip_pr is null or o.request_id is distinct from p_skip_pr)
    group by o.id, o.number, o.order_date, l.item_id
  ) h
  order by 4 desc;
$$;
revoke execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) from anon, public;
grant execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) to authenticated;
-- =====================================================================
--  الأصناف الأساسية للوحدة — basic items installed in each unit
--  (e.g. water heater / سخان, A/C compressor / كمبرسر) with quantity & notes.
--  Safe to run more than once; deletes no data.
-- =====================================================================
create table if not exists public.unit_items (
  id          bigint generated always as identity primary key,
  unit_id     bigint not null references public.building_units(id) on delete cascade,
  item_id     bigint not null references public.items(id),
  quantity    numeric(14,3) not null default 1 check (quantity > 0),
  notes       text,
  created_at  timestamptz not null default now(),
  unique (unit_id, item_id)
);
create index if not exists unit_items_unit_idx on public.unit_items(unit_id);
create index if not exists unit_items_item_idx on public.unit_items(item_id);

alter table public.unit_items enable row level security;
drop policy if exists "ui_read" on public.unit_items;
create policy "ui_read" on public.unit_items for select to authenticated using (public.my_role() is not null);
drop policy if exists "ui_insert" on public.unit_items;
create policy "ui_insert" on public.unit_items for insert to authenticated
  with check (public.has_perm('buildings'));
drop policy if exists "ui_update" on public.unit_items;
create policy "ui_update" on public.unit_items for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));
drop policy if exists "ui_delete" on public.unit_items;
create policy "ui_delete" on public.unit_items for delete to authenticated
  using (public.has_perm('buildings'));
revoke all on public.unit_items from anon, public;
grant select, insert, update, delete on public.unit_items to authenticated;

-- سجل النشاط (audit log) — only if the audit function exists
do $$
begin
  if to_regprocedure('public.audit_row()') is not null then
    drop trigger if exists trg_audit on public.unit_items;
    create trigger trg_audit after insert or update or delete on public.unit_items
      for each row execute function public.audit_row();
  end if;
end $$;
-- =====================================================================
--  تعديل وحذف حركات المخزن — مدير النظام فقط
--  التعديل: الكمية، وسعر الوحدة، والملاحظة، والتاريخ (الصنف والمخزن ثابتان).
--  الرصيد يُعاد حسابه تلقائياً ولا يصبح سالباً.
--  التحويل بين المخازن يُعدَّل أو يُحذف بطرفيه (الصادر والوارد) معاً.
--  استلام أمر الشراء: تُحدَّث الكمية المستلمة في بند أمر الشراء وحالته.
--  مرتجع المورد لا يُعدَّل من هنا لأنه مرتبط بفاتورة المرتجع.
--  لا يحذف أي بيانات عند تشغيله، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- تغيير رصيد صنف في مخزن بمقدار delta مع منع الرصيد السالب
create or replace function public._mv_shift_stock(p_item bigint, p_wh bigint, p_delta numeric)
returns void language plpgsql security definer set search_path = public as $$
declare cur numeric;
begin
  if coalesce(p_delta, 0) = 0 then return; end if;
  insert into stock (item_id, warehouse_id, quantity) values (p_item, p_wh, 0)
  on conflict (item_id, warehouse_id) do nothing;
  select quantity into cur from stock where item_id = p_item and warehouse_id = p_wh for update;
  if cur + p_delta < 0 then raise exception 'INSUFFICIENT_STOCK'; end if;
  update stock set quantity = cur + p_delta, updated_at = now() where item_id = p_item and warehouse_id = p_wh;
end $$;
revoke execute on function public._mv_shift_stock(bigint, bigint, numeric) from anon, public, authenticated;

-- تعديل الكمية المستلمة لصنف في أمر شراء بمقدار delta (للحركات المرتبطة بالاستلام)
create or replace function public._mv_po_received(p_po bigint, p_item bigint, p_delta numeric)
returns void language plpgsql security definer set search_path = public as $$
declare l record; left_ numeric := p_delta; step numeric; ret numeric;
begin
  if coalesce(p_delta, 0) = 0 or not exists (select 1 from purchase_orders where id = p_po) then return; end if;
  if p_delta > 0 then
    for l in select * from purchase_order_lines where order_id = p_po and item_id = p_item order by id for update loop
      step := least(left_, l.quantity - l.received_qty);
      if step > 0 then
        update purchase_order_lines set received_qty = received_qty + step where id = l.id;
        left_ := left_ - step;
      end if;
      exit when left_ <= 0;
    end loop;
    if left_ > 0 then raise exception 'OVER_RECEIPT'; end if;
  else
    left_ := -p_delta;
    for l in select * from purchase_order_lines where order_id = p_po and item_id = p_item order by id desc for update loop
      select coalesce(sum(quantity), 0) into ret from purchase_return_lines where po_line_id = l.id;
      step := least(left_, l.received_qty - ret);
      if step > 0 then
        update purchase_order_lines set received_qty = received_qty - step where id = l.id;
        left_ := left_ - step;
      end if;
      exit when left_ <= 0;
    end loop;
    if left_ > 0 then raise exception 'MV_BELOW_RETURNED'; end if;
  end if;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = p_po and received_qty < quantity) then 'received'::po_status
         when exists (select 1 from purchase_order_lines where order_id = p_po and received_qty > 0) then 'partially_received'::po_status
         else 'approved'::po_status end
  where id = p_po and status in ('approved', 'sent', 'partially_received', 'received');
end $$;
revoke execute on function public._mv_po_received(bigint, bigint, numeric) from anon, public, authenticated;

-- تعديل حركة
create or replace function public.admin_update_movement(p_id bigint, p_qty numeric, p_unit_cost numeric default null,
                                                        p_note text default null, p_date timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record; new_q numeric;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;
  if p_qty is null or p_qty = 0 then raise exception 'Quantity must not be zero'; end if;
  if m.movement_type <> 'adjustment' and p_qty < 0 then raise exception 'Quantity must be positive'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity desc  -- الوارد أولاً حتى لا يمنع الصادرُ الرصيدَ دون داعٍ
            for update loop
    new_q := case when r.movement_type::text in ('issue', 'transfer_out', 'return_out') then -abs(p_qty)
                  when r.movement_type = 'adjustment' then p_qty
                  else abs(p_qty) end;
    perform _mv_shift_stock(r.item_id, r.warehouse_id, new_q - r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, new_q - r.quantity); end if;
    update stock_movements
       set quantity   = new_q,
           unit_cost  = case when r.id = p_id then p_unit_cost else unit_cost end,
           note       = nullif(trim(p_note), ''),
           created_at = coalesce(p_date, created_at)
     where id = r.id;
  end loop;
end $$;
revoke execute on function public.admin_update_movement(bigint, numeric, numeric, text, timestamptz) from anon, public;
grant execute on function public.admin_update_movement(bigint, numeric, numeric, text, timestamptz) to authenticated;

-- حذف حركة (ويُعكس أثرها على الرصيد)
create or replace function public.admin_delete_movement(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity asc  -- عكس الصادر أولاً (يُرجع الكمية) ثم عكس الوارد
            for update loop
    perform _mv_shift_stock(r.item_id, r.warehouse_id, -r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, -r.quantity); end if;
    delete from stock_movements where id = r.id;
  end loop;
end $$;
revoke execute on function public.admin_delete_movement(bigint) from anon, public;
grant execute on function public.admin_delete_movement(bigint) to authenticated;
-- =====================================================================
--  حذف حركة المخزن (المدير): يحذف معها سطر الرصيد الذي أنشأته
--  إذا أصبح رصيده صفراً ولم تبقَ عليه أي حركة أخرى.
--  ويُنظّف أسطر الرصيد الصفرية التي بقيت من حذف سابق ولا حركات عليها.
-- =====================================================================
create or replace function public.admin_delete_movement(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; r record; keys jsonb := '[]'::jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into m from stock_movements where id = p_id for update;
  if not found then raise exception 'MV_NOT_FOUND'; end if;
  if m.ref_type = 'po_return' then raise exception 'MV_LINKED_RETURN'; end if;

  for r in select * from stock_movements
            where id = p_id or (m.ref_type = 'transfer' and ref_type = 'transfer' and ref_id = m.ref_id and m.ref_id is not null)
            order by quantity asc
            for update loop
    perform _mv_shift_stock(r.item_id, r.warehouse_id, -r.quantity);
    if r.ref_type = 'po' and r.ref_id is not null then perform _mv_po_received(r.ref_id, r.item_id, -r.quantity); end if;
    delete from stock_movements where id = r.id;
    keys := keys || jsonb_build_array(jsonb_build_array(r.item_id, r.warehouse_id));
  end loop;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements x where x.item_id = s.item_id and x.warehouse_id = s.warehouse_id);
end $$;
revoke execute on function public.admin_delete_movement(bigint) from anon, public;
grant execute on function public.admin_delete_movement(bigint) to authenticated;

-- أسطر رصيد صفرية بلا أي حركة (بقايا حذف سابق)
delete from public.stock s
 where s.quantity = 0
   and not exists (select 1 from public.stock_movements x where x.item_id = s.item_id and x.warehouse_id = s.warehouse_id);

-- =====================================================================
--  ربط الحساب بقسيمة (حارس / أمين مخزن القسيمة)
--  - profiles.building_ids: القسائم المسموحة للحساب (يضبطها المدير من 🔐 الصلاحيات).
--  - إذا كانت فارغة: لا تقييد (كما كان سابقاً). المدير لا يُقيَّد أبداً.
--  - إذا حُدّدت قسائم: لا يرى الحساب إلا بيانات قسائمه ومخازنها:
--    القسائم، والوحدات، والكفالات، والمخزون، والحركات، وطلبات الشراء،
--    وطلبات عرض السعر، وأوامر الشراء، ومرتجعات الشراء، والإشعارات.
--  - المخازن الرئيسية تبقى ظاهرة بالاسم فقط (للتوريد والإرجاع)، بدون أرصدتها.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

alter table public.profiles add column if not exists building_ids bigint[] not null default '{}';

-- القسائم المسموحة لمستخدم (null = بلا تقييد)
create or replace function public.user_buildings(p_uid uuid)
returns bigint[] language sql stable security definer set search_path = public as $$
  select case when p.role::text = 'admin' or coalesce(cardinality(p.building_ids), 0) = 0 then null
              else p.building_ids end
    from profiles p where p.id = p_uid
$$;
create or replace function public.my_buildings()
returns bigint[] language sql stable security definer set search_path = public as $$
  select public.user_buildings(auth.uid())
$$;

create or replace function public.user_wh_ok(p_uid uuid, p_wh bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.user_buildings(p_uid) is null
      or exists (select 1 from buildings b where b.warehouse_id = p_wh and b.id = any (public.user_buildings(p_uid)))
$$;
create or replace function public.bld_ok(p_building bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_buildings() is null or p_building = any (public.my_buildings())
$$;
create or replace function public.wh_ok(p_wh bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select public.user_wh_ok(auth.uid(), p_wh)
$$;
revoke execute on function public.user_buildings(uuid) from anon, public;
revoke execute on function public.user_wh_ok(uuid, bigint) from anon, public;
grant execute on function public.my_buildings(), public.bld_ok(bigint), public.wh_ok(bigint) to authenticated;

-- المدير وحده يغيّر قسائم الحساب
create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms
      or new.building_ids is distinct from old.building_ids)
     and not has_role(array['admin']::text[]) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;

-- ---------- سياسات القراءة ----------
drop policy if exists "read_all" on public.buildings;
create policy "read_all" on public.buildings for select to authenticated
  using (public.my_role() is not null and public.bld_ok(id));

drop policy if exists "read_all" on public.warehouses;
create policy "read_all" on public.warehouses for select to authenticated
  using (public.my_role() is not null and (kind <> 'site' or public.wh_ok(id)));

drop policy if exists "read_all" on public.stock;
create policy "read_all" on public.stock for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));

drop policy if exists "read_all" on public.stock_movements;
create policy "read_all" on public.stock_movements for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));

drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by) and (public.wh_ok(warehouse_id) or requested_by = auth.uid()));
-- أسطر الطلب وسجله: تتبع الطلب نفسه (سياسة الطلب تُطبَّق داخل exists)

drop policy if exists "read_all" on public.purchase_orders;
create policy "read_all" on public.purchase_orders for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_order_lines;
create policy "read_all" on public.purchase_order_lines for select to authenticated
  using (exists (select 1 from public.purchase_orders o where o.id = purchase_order_lines.order_id));

drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.has_perm('rfq') or public.can_see_pr(created_by)) and (public.wh_ok(warehouse_id) or created_by = auth.uid()));

drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_return_lines;
create policy "read_all" on public.purchase_return_lines for select to authenticated
  using (exists (select 1 from public.purchase_returns r where r.id = purchase_return_lines.return_id));

drop policy if exists "bu_read" on public.building_units;
create policy "bu_read" on public.building_units for select to authenticated
  using (public.my_role() is not null and public.bld_ok(building_id));
drop policy if exists "uw_read" on public.unit_warranties;
create policy "uw_read" on public.unit_warranties for select to authenticated
  using (exists (select 1 from public.building_units u where u.id = unit_warranties.unit_id));
drop policy if exists "ui_read" on public.unit_items;
create policy "ui_read" on public.unit_items for select to authenticated
  using (exists (select 1 from public.building_units u where u.id = unit_items.unit_id));

-- ---------- سياسات الإضافة ----------
drop policy if exists "movements_insert" on public.stock_movements;
create policy "movements_insert" on public.stock_movements for insert to authenticated
  with check (public.has_perm('move') and movement_type in ('receipt', 'issue', 'adjustment')
              and created_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check (public.has_perm('pr') and status = 'submitted' and requested_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('rfq')) and created_by = auth.uid() and status = 'open' and public.wh_ok(warehouse_id));

-- ---------- الدوال ----------
-- التحويل: يجب أن يكون أحد الطرفين مخزن قسيمة الحساب (توريد إليها أو إرجاع منها)
create or replace function public.transfer_stock(p_item bigint, p_from bigint, p_to bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t_id bigint;
begin
  if not has_perm('move') then raise exception 'NOT_ALLOWED'; end if;
  if not (wh_ok(p_from) or wh_ok(p_to)) then raise exception 'NOT_ALLOWED'; end if;
  if p_from = p_to then raise exception 'SAME_WAREHOUSE'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, note)
  values ('transfer_out', p_item, p_from, -p_qty, 'transfer', p_note) returning id into t_id;
  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, ref_id, note)
  values ('transfer_in', p_item, p_to, p_qty, 'transfer', t_id, p_note);
  update stock_movements set ref_id = t_id where id = t_id;
end $$;

-- الاستلام: فقط أوامر شراء قسيمة الحساب
create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
  values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

-- ---------- الإشعارات: لا تصل لحساب القسيمة إلا إشعارات قسيمته ----------
create or replace function public.notification_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare doc_id bigint; wh bigint; found_doc boolean := true;
begin
  if public.user_buildings(new.user_id) is null or new.link is null then return new; end if;
  if new.link like '#/reports/low%' then return null; end if;  -- حد الطلب يخص المخزون كله
  doc_id := nullif(substring(new.link from '^#/(?:requests|orders|rfq)/(\d+)'), '')::bigint;
  if doc_id is null then return new; end if;
  if new.link like '#/requests/%' then
    select warehouse_id into wh from purchase_requests where id = doc_id and requested_by is distinct from new.user_id;
    found_doc := found;
  elsif new.link like '#/orders/%' then
    select warehouse_id into wh from purchase_orders where id = doc_id;
    found_doc := found;
  else
    select warehouse_id into wh from rfqs where id = doc_id and created_by is distinct from new.user_id;
    found_doc := found;
  end if;
  if found_doc and not public.user_wh_ok(new.user_id, wh) then return null; end if;
  return new;
end $$;
revoke execute on function public.notification_scope() from anon, public, authenticated;
drop trigger if exists trg_notification_scope on public.notifications;
create trigger trg_notification_scope before insert on public.notifications
  for each row execute function public.notification_scope();

-- =====================================================================
--  استلام الطلبية دفعة واحدة (حارس البناية / أمين المخزن)
--  يستلم كل البنود معاً، ويمنع الكمية الأكبر من المتبقي في أمر الشراء،
--  ثم يرسل إشعاراً للمدير: نواقص بكل بند، أو استلام كامل.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.receive_po_batch(p_order_id bigint, p_lines jsonb, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  po record; l record; n int := 0; qty numeric; rem numeric; got int := 0;
  short text[] := '{}'; who text; body text;
begin
  if not has_perm('receive') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order_id for update;
  if not found then raise exception 'PO not found'; end if;
  if not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('approved', 'sent', 'partially_received') then raise exception 'PO_NOT_RECEIVABLE'; end if;

  for l in select pol.*, i.name_ar, coalesce(nullif(pol.unit, ''), i.unit) as u
             from purchase_order_lines pol join items i on i.id = pol.item_id
            where pol.order_id = p_order_id order by pol.id loop
    n := n + 1;
    rem := l.quantity - l.received_qty;
    if rem <= 0 then continue; end if;
    select coalesce(max((x->>'qty')::numeric), 0) into qty
      from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) x where (x->>'line_id')::bigint = l.id;
    if qty < 0 then raise exception 'Quantity must be positive'; end if;
    if qty > rem then raise exception 'OVER_RECEIPT: البند % — المتبقي %', n, rem; end if;
    if qty > 0 then
      perform receive_po_line(l.id, qty, p_note);
      got := got + 1;
    end if;
    if qty < rem then
      short := short || ('البند ' || n || ' (' || l.name_ar || ') ناقص ' || to_char(rem - qty, 'FM999,999,990.###') || ' ' || coalesce(l.u, ''));
    end if;
  end loop;
  if got = 0 then raise exception 'NOTHING_RECEIVED'; end if;

  select coalesce(full_name, '') into who from profiles where id = auth.uid();
  if array_length(short, 1) > 0 then
    body := po.number || ' — استلمها: ' || who || E'\n' || array_to_string(short, E'\n');
    perform notify_roles(array['admin'], null, 'po_shortage',
      'استلام ناقص لأمر الشراء ' || po.number, 'Short receipt on ' || po.number, body, '#/orders/' || po.id);
  else
    -- المدير الذي وصله إشعار الاستلام الكامل من التريغر القديم في نفس العملية لا يتكرر له
    perform notify_users(array(select p.id from profiles p where p.active and p.role::text = 'admin'
        and not exists (select 1 from notifications nn where nn.user_id = p.id and nn.kind = 'po_received'
                          and nn.link = '#/orders/' || po.id and nn.created_at = now())),
      'po_received', 'تم استلام أمر الشراء ' || po.number || ' بالكامل', po.number || ' fully received',
      po.number || ' — استلمها: ' || who, '#/orders/' || po.id);
  end if;
end $$;
revoke execute on function public.receive_po_batch(bigint, jsonb, text) from public, anon;
grant execute on function public.receive_po_batch(bigint, jsonb, text) to authenticated;

-- حد إعادة الطلب الافتراضي = 20، وتعبئة الأصناف التي حدّها صفر بالقيمة 20 (لا يحذف بيانات)
alter table public.items alter column reorder_level set default 20;
-- (التحديث لمرة واحدة للأصناف الحالية موجود في reorder_default_20.sql حتى لا يغيّر إعادة التشغيل حداً صفرياً مقصوداً)

-- =====================================================================
--  فصل طلبات الوحدات عن طلبات المخزن
--  في مرحلة التسعير يحدد مدير المشتريات وجهة الطلب داخل القسيمة:
--    direct_unit = false : لمخزن القسيمة (يُخزَّن عند الاستلام كما كان)
--    direct_unit = true  : لوحدة في القسيمة بدون تخزين؛ عند الاستلام يُسجَّل
--                          الاستلام ثم يُصرف فوراً للوحدة، فلا يتغير رصيد المخزن
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists direct_unit boolean not null default false;
alter table public.purchase_orders   add column if not exists direct_unit boolean not null default false;

-- الطلب المباشر للوحدة يحتاج وحدة؛ وأمر الشراء يرث الوجهة من طلب الشراء
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'purchase_orders' and tg_op = 'INSERT' then
    if new.request_id is not null then
      select coalesce(new.unit_id, r.unit_id), new.direct_unit or r.direct_unit
        into new.unit_id, new.direct_unit
        from purchase_requests r where r.id = new.request_id;
    end if;
  end if;
  if new.direct_unit and new.unit_id is null then raise exception 'DIRECT_NEEDS_UNIT'; end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;
drop trigger if exists trg_direct_unit_pr on public.purchase_requests;
create trigger trg_direct_unit_pr before insert or update on public.purchase_requests
  for each row execute function public.direct_unit_check();
drop trigger if exists trg_direct_unit_po on public.purchase_orders;
create trigger trg_direct_unit_po before insert or update on public.purchase_orders
  for each row execute function public.direct_unit_check();

-- الاستلام: إذا كان أمر الشراء لوحدة، يُصرف المستلم فوراً لتلك الوحدة
create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
  values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));

  if po.direct_unit and po.unit_id is not null then
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note, unit_id)
    values ('issue', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po_unit', po.id, coalesce(p_note, po.number), po.unit_id);
  end if;

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

-- حذف أمر الشراء (المدير): يحذف أيضاً حركات الصرف التلقائي للوحدة
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return', 'po_unit') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'fin_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;

-- =====================================================================
--  طلب الشراء للوحدة لا يُخزَّن ولا يؤثر على المخازن
--  الوحدات ليس لها مخازن؛ المخزن للقسيمة فقط. استلام أمر شراء الوحدة
--  (direct_unit) يُحدّث الكمية المستلمة وحالة أمر الشراء فقط، بدون أي
--  حركة مخزن، وكذلك المرتجع منه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  -- طلب الوحدة لا يُخزَّن ولا يؤثر على المخزن: يُسجَّل الاستلام في أمر الشراء فقط
  if not po.direct_unit then
    insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));
  end if;

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

create or replace function public.create_purchase_return(p_order bigint, p_date date, p_notes text, p_lines jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare po record; l record; x jsonb; r_id bigint; r_no text; done numeric; qty numeric; n int := 0;
begin
  if not (has_perm('po') or has_perm('receive')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order for update;
  if not found then raise exception 'PO not found'; end if;

  insert into purchase_returns (order_id, supplier_id, warehouse_id, invoice_no, return_date, notes)
  values (po.id, po.supplier_id, po.warehouse_id, po.invoice_no, coalesce(p_date, current_date), nullif(trim(p_notes), ''))
  returning id, number into r_id, r_no;

  for x in select * from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) loop
    qty := nullif(x->>'qty', '')::numeric;
    if qty is null or qty <= 0 then continue; end if;
    select * into l from purchase_order_lines where id = (x->>'line_id')::bigint and order_id = po.id for update;
    if not found then raise exception 'PO line not found'; end if;
    select coalesce(sum(quantity), 0) into done from purchase_return_lines where po_line_id = l.id;
    if qty > l.received_qty - done then raise exception 'OVER_RETURN'; end if;

    insert into purchase_return_lines (return_id, po_line_id, item_id, quantity, unit_price, unit)
    values (r_id, l.id, l.item_id, qty, l.unit_price, l.unit);
    if not po.direct_unit then  -- مرتجع طلب الوحدة لا يمس المخزن
      insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
      values ('return_out', l.item_id, po.warehouse_id, -qty, l.unit_price, 'po_return', po.id,
              r_no || ' · ' || po.number || coalesce(' · ' || po.invoice_no, ''));
    end if;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'NO_LINES'; end if;
  return r_id;
end $$;
revoke execute on function public.create_purchase_return(bigint, date, text, jsonb) from anon, public;
grant execute on function public.create_purchase_return(bigint, date, text, jsonb) to authenticated;

-- =====================================================================
--  طلب الشراء على القسيمة لا يُخزَّن إلا إذا اختار مدير المشتريات "مخزن القسيمة"
--    القسيمة بدون وحدة  : الطلب للقسيمة نفسها، بدون تخزين
--    القسيمة مع وحدة    : الطلب للوحدة، بدون تخزين
--    مخزن القسيمة       : يُخزَّن عند الاستلام (يختاره مدير المشتريات عند التسعير)
--  العمود direct_unit يعني: "بدون تخزين" (للقسيمة نفسها أو لوحدة).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare is_site boolean;
begin
  if tg_op = 'INSERT' then
    if tg_table_name = 'purchase_orders' then
      if new.request_id is not null then
        select coalesce(new.unit_id, r.unit_id), r.direct_unit into new.unit_id, new.direct_unit
          from purchase_requests r where r.id = new.request_id;
      else
        select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
        if is_site then new.direct_unit := true; end if;
      end if;
    else
      select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
      if is_site then new.direct_unit := true; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;

-- =====================================================================
--  زر "طلب شراء للمخزن": الشاشة ترسل direct_unit صراحةً عند إنشاء الطلب
--  (على القسيمة = بدون تخزين، وطلب الشراء للمخزن = تخزين)،
--  فلا تفرض قاعدة البيانات "بدون تخزين" على طلب الشراء. أمر الشراء المباشر
--  على القسيمة (بدون طلب) يبقى بدون تخزين.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare is_site boolean;
begin
  if tg_op = 'INSERT' and tg_table_name = 'purchase_orders' then
    if new.request_id is not null then
      select coalesce(new.unit_id, r.unit_id), r.direct_unit into new.unit_id, new.direct_unit
        from purchase_requests r where r.id = new.request_id;
    else
      select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
      if is_site then new.direct_unit := true; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;

-- =====================================================================
--  طلب شراء للمخزن (من صفحة حركات المخزن): بدون موافقات.
--  ينشئه مدير المشتريات كأمر شراء ويُعتمد فوراً، ويُخزَّن عند الاستلام
--  (حتى لو كان المخزن مخزن قسيمة).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.store_po_approve(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record;
begin
  if not (has_perm('po') and has_perm('price')) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  if po.status <> 'draft' or po.request_id is not null then raise exception 'INVALID_STATUS'; end if;
  if not exists (select 1 from purchase_order_lines where order_id = p_id) then raise exception 'NEED_LINES'; end if;
  update purchase_orders set status = 'approved', approved_by = auth.uid(), direct_unit = false, unit_id = null
   where id = p_id;
end $$;
revoke execute on function public.store_po_approve(bigint) from anon, public;
grant execute on function public.store_po_approve(bigint) to authenticated;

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

-- =====================================================================
--  دور جديد: حارس القسيمة (guard)
--  صلاحياته الافتراضية مثل "مشاهد فقط"، ويضبطها المدير من 🔐 الصلاحيات
--  (ومنها القسائم التي يراها هذا الحساب).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'guard';

-- اسم الدور بالعربي في النسخة الأسبوعية
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''guard''' in d) = 0 then
    d := replace(d, 'when ''viewer'' then ''مشاهد فقط''',
                    'when ''viewer'' then ''مشاهد فقط'' when ''guard'' then ''حارس القسيمة''');
    execute d;
  end if;
end $$;

-- ===== pr_numbering.sql =====
-- ترقيم طلبات الشراء: عدّاد مستقل يبدأ من 1 (PR-سنة-00001، 00002، ...)
-- لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.

create sequence if not exists public.pr_number_seq start 1;

create or replace function public.set_doc_number()
returns trigger language plpgsql set search_path = public as $$
declare n bigint;
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      n := nextval('public.pr_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from authenticated;

-- إعادة ترقيم الطلبات الحالية بالترتيب (مرة واحدة فقط)
do $$
declare r record; i int := 0; old_no text; new_no text;
begin
  if exists (select 1 from public.app_settings where key = 'pr_renumbered') then return; end if;
  perform set_config('app.pr_transition', 'on', true);
  for r in select id, number, created_at from public.purchase_requests order by created_at, id loop
    i := i + 1;
    old_no := r.number;
    new_no := 'PR-' || to_char(r.created_at, 'YYYY') || '-' || lpad(i::text, 5, '0');
    if old_no is distinct from new_no then
      update public.purchase_requests set number = new_no where id = r.id;
      update public.notifications set body = replace(body, old_no, new_no)
        where link = '#/requests/' || r.id and body like '%' || old_no || '%';
    end if;
  end loop;
  perform setval('public.pr_number_seq', greatest(i, 1), i > 0);
  insert into public.app_settings(key, value) values ('pr_renumbered', '"done"'::jsonb);
end $$;


-- =====================================================================
--  تذكير بالموافقة المتأخرة — Approval reminder
--  أي شخص يرى طلب الشراء يستطيع إرسال تذكير (إشعار في الجرس) لصاحب
--  المرحلة الحالية: مدير المشتريات أو المدير العام أو المالية.
--  التذكير يُسجَّل في سجل الموافقات، ولا يتكرر لنفس الطلب أكثر من مرة كل ساعة.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns int language plpgsql security definer set search_path = public as $$
declare
  r record; roles text[]; title_ar text; title_en text; since timestamptz;
  days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
  targets uuid[];
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;

  case r.status::text
    when 'submitted' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء بانتظار التسعير'; title_en := 'Reminder: purchase request waiting for pricing';
    when 'returned' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
    when 'priced' then roles := array['general_manager'];
      title_ar := 'تذكير: طلب شراء بانتظار موافقتك'; title_en := 'Reminder: purchase request awaiting your approval';
    when 'gm_approved' then roles := array['finance'];
      title_ar := 'تذكير: طلب شراء بانتظار موافقة المالية'; title_en := 'Reminder: purchase request awaiting finance approval';
    when 'fin_approved' then roles := array['purchasing'];
      title_ar := 'تذكير: طلب شراء بانتظار الاعتماد النهائي'; title_en := 'Reminder: purchase request awaiting final approval';
    else raise exception 'INVALID_STATUS';
  end case;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;

  -- منذ متى ينتظر الطلب في مرحلته الحالية
  select max(created_at) into since from purchase_request_events
   where request_id = p_id and action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);
  days := floor(extract(epoch from now() - since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;

  select coalesce(full_name, '') into me from profiles where id = auth.uid();

  select array_agg(id) into targets from profiles
   where active and role::text = any(roles) and id is distinct from auth.uid();
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from auth.uid();
  end if;
  if targets is null then return 0; end if;

  perform notify_users(targets, 'pr_remind', title_ar, title_en,
    r.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''),
    '#/requests/' || p_id);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);

  return coalesce(array_length(targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from public, anon;
grant execute on function public.pr_remind(bigint, text) to authenticated;

-- ===== po_numbering.sql =====
-- ترقيم أوامر الشراء: عدّاد مستقل يبدأ من 1 (PO-سنة-00001، 00002، ...)
-- لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.

create sequence if not exists public.pr_number_seq start 1;
create sequence if not exists public.po_number_seq start 1;

create or replace function public.set_doc_number()
returns trigger language plpgsql set search_path = public as $$
declare n bigint;
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      n := nextval('public.pr_number_seq');
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from authenticated;

-- إعادة ترقيم أوامر الشراء الحالية بالترتيب (مرة واحدة فقط)
do $$
declare r record; i int := 0; old_no text; new_no text;
begin
  if exists (select 1 from public.app_settings where key = 'po_renumbered') then return; end if;
  for r in select id, number, created_at from public.purchase_orders order by created_at, id loop
    i := i + 1;
    old_no := r.number;
    new_no := 'PO-' || to_char(r.created_at, 'YYYY') || '-' || lpad(i::text, 5, '0');
    if old_no is distinct from new_no then
      update public.purchase_orders set number = new_no where id = r.id;
      update public.notifications set body = replace(body, old_no, new_no)
        where link = '#/orders/' || r.id and body like '%' || old_no || '%';
    end if;
  end loop;
  perform setval('public.po_number_seq', greatest(i, 1), i > 0);
  insert into public.app_settings(key, value) values ('po_renumbered', '"done"'::jsonb);
end $$;

-- =====================================================================
--  لوكيشن القسيمة: رابط خرائط جوجل (أو إحداثيات) لكل قسيمة
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.buildings add column if not exists location_url text;

-- =====================================================================
--  مورد لكل صنف في طلب الشراء
--  في مرحلة التسعير يحدد مدير المشتريات مورداً لكل بند (اختياري).
--  البند بدون مورد يتبع مورد الطلب.
--  عند الاعتماد النهائي يُنشأ أمر شراء منفصل لكل مورد بأصنافه فقط.
--  الفاتورة والدفع المسجّلان على الطلب ينتقلان لأمر شراء مورد الطلب فقط.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_request_lines add column if not exists supplier_id bigint references public.suppliers(id);
create index if not exists pr_lines_supplier_idx on public.purchase_request_lines(supplier_id);

create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    -- كل بند يحتاج مورداً: مورده الخاص أو مورد الطلب
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is null) then
      raise exception 'NEED_SUPPLIER';
    end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not has_perm('finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب أولاً، ثم باقي الموردين بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid
               from purchase_request_lines l where l.request_id = p_id
              group by 1
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;
revoke execute on function public.pr_action(bigint, text, text) from anon, public;
grant execute on function public.pr_action(bigint, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة والدفع لأمر مورد الطلب فقط
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;

-- تعديل الطلب من مدير النظام: يحفظ مورد كل بند
create or replace function public.admin_update_pr(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;

  update purchase_requests set
    warehouse_id = (p_head->>'warehouse_id')::bigint,
    unit_id      = nullif(p_head->>'unit_id', '')::bigint,
    supplier_id  = nullif(p_head->>'supplier_id', '')::bigint,
    needed_by    = nullif(p_head->>'needed_by', '')::date,
    notes        = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  delete from purchase_request_lines where request_id = p_id;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, supplier_id)
  select p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), nullif(l->>'unit_price', '')::numeric,
         nullif(l->>'supplier_id', '')::bigint
    from jsonb_array_elements(p_lines) l;

  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'admin_edit', pr.status, pr.status, nullif(trim(p_head->>'comment'), ''));
end $$;
revoke execute on function public.admin_update_pr(bigint, jsonb, jsonb) from anon, public;
grant execute on function public.admin_update_pr(bigint, jsonb, jsonb) to authenticated;

-- حذف أمر الشراء (المدير): إذا بقي للطلب أوامر شراء أخرى (موردون آخرون) يبقى الطلب "صدر أمر الشراء"
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb; other bigint;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return', 'po_unit') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    select id into other from purchase_orders where request_id = po.request_id and id <> p_id order by id limit 1;
    perform set_config('app.pr_transition', 'on', true);
    if other is null then
      update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
       where id = po.request_id and po_id = p_id;
    else
      update purchase_requests set po_id = other where id = po.request_id and po_id = p_id;
    end if;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', case when other is null then 'fin_approved' else 'ordered' end::pr_status, po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;

-- =====================================================================
--  فصل الصلاحيات: رؤية / إدخال / تحكم
--  لكل قسم من البيانات الأساسية (القسائم، الأصناف، التصنيفات، المخازن، الموردون):
--    رؤية  = view_<القسم>      (كما هي)
--    إدخال = <القسم>           (إضافة سجل جديد فقط)
--    تحكم  = <القسم>_edit      (تعديل السجلات الموجودة، وحذف الوحدات والكفالات وأصناف الوحدة)
--  حذف القسيمة/الصنف/المورد/المخزن/التصنيف يبقى بصلاحية «الحذف» العامة كما هو.
--  الافتراضي لصلاحية التحكم = نفس صلاحية الإدخال للحساب (الدور أو التخصيص)،
--  لذلك لا يتغيّر شيء لأي مستخدم حالي حتى يغيّره المدير من 🔐 الصلاحيات.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- الافتراضي حسب الدور: <القسم>_edit يتبع <القسم>
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key like '%\_edit' then public.role_perm_default(p_role, left(p_key, -5))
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

-- صلاحية الحساب: إذا لم تُخصَّص <القسم>_edit تتبع تخصيص <القسم> (إن وُجد) ثم الدور
create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean,
                              case when p_key like '%\_edit' then (p.perms ->> left(p_key, -5))::boolean end,
                              public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = auth.uid() and p.active), false)
$$;
revoke execute on function public.has_perm(text) from anon, public;
grant execute on function public.has_perm(text) to authenticated;

-- البيانات الأساسية: الإضافة بصلاحية الإدخال، والتعديل بصلاحية التحكم
do $$
declare r record;
begin
  for r in select * from (values
      ('warehouses', 'warehouses'),
      ('buildings',  'buildings'),
      ('categories', 'categories'),
      ('items',      'items'),
      ('suppliers',  'suppliers')
    ) as v(tbl, perm)
  loop
    execute format('drop policy if exists "write_update" on public.%I', r.tbl);
    execute format($p$create policy "write_update" on public.%I for update to authenticated
                     using (public.has_perm(%L))
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm || '_edit', r.perm || '_edit');
  end loop;
end $$;

-- وحدات القسيمة وأصناف الوحدة: الإضافة إدخال، والتعديل والحذف تحكم
drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated
  using (public.has_perm('buildings_edit'))
  with check (public.has_perm('buildings_edit'));
drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated
  using (public.has_perm('buildings_edit'));

drop policy if exists "ui_update" on public.unit_items;
create policy "ui_update" on public.unit_items for update to authenticated
  using (public.has_perm('buildings_edit'))
  with check (public.has_perm('buildings_edit'));
drop policy if exists "ui_delete" on public.unit_items;
create policy "ui_delete" on public.unit_items for delete to authenticated
  using (public.has_perm('buildings_edit'));

-- الكفالات: التعديل والحذف تحكم. صاحب الإدخال يستطيع فقط رفع صورة لكفالة ليس لها صورة بعد
drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_perm('buildings_edit') or (public.has_perm('buildings') and doc_path is null))
  with check (public.has_perm('buildings_edit') or public.has_perm('buildings'));
drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated
  using (public.has_perm('buildings_edit'));

create or replace function public.uw_entry_only_doc()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or has_perm('buildings_edit') then return new; end if;
  if (new.unit_id, new.item_id, new.supplier_id, new.start_date, new.end_date, new.notes)
     is distinct from (old.unit_id, old.item_id, old.supplier_id, old.start_date, old.end_date, old.notes) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_uw_entry_only_doc on public.unit_warranties;
create trigger trg_uw_entry_only_doc before update on public.unit_warranties
  for each row execute function public.uw_entry_only_doc();

-- أصناف المورد: الإضافة إدخال، والتعديل والحذف تحكم (أو أوامر الشراء / التسعير كما كانت)
drop policy if exists "si_write" on public.supplier_items;
drop policy if exists "si_insert" on public.supplier_items;
create policy "si_insert" on public.supplier_items for insert to authenticated
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'));
drop policy if exists "si_update" on public.supplier_items;
create policy "si_update" on public.supplier_items for update to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'))
  with check (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'));
drop policy if exists "si_delete" on public.supplier_items;
create policy "si_delete" on public.supplier_items for delete to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'));

-- =====================================================================
--  إثبات الدفع: أكثر من ملف (طلب الشراء، أمر الشراء، حركة رصيد المورد)
--  العمود proof_files قائمة [{path, name}]، ويبقى proof_path / proof_name = أول ملف
--  لا يحذف أي بيانات (الملفات القديمة تُنقل للقائمة)، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists proof_files jsonb not null default '[]'::jsonb;
alter table public.purchase_orders   add column if not exists proof_files jsonb not null default '[]'::jsonb;
alter table public.supplier_ledger   add column if not exists proof_files jsonb not null default '[]'::jsonb;

update public.purchase_requests set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;
update public.purchase_orders set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;
update public.supplier_ledger set proof_files = jsonb_build_array(jsonb_build_object('path', proof_path, 'name', proof_name))
 where proof_path is not null and proof_files = '[]'::jsonb;

-- list after adding (p_add) or removing (p_remove) one file
create or replace function public.proof_list_edit(cur jsonb, p_add text, p_name text, p_remove text)
returns jsonb language sql immutable set search_path = public as $$
  select case
    when nullif(p_add, '') is not null then
      case when exists (select 1 from jsonb_array_elements(coalesce(cur, '[]'::jsonb)) e where e->>'path' = p_add) then coalesce(cur, '[]'::jsonb)
      else coalesce(cur, '[]'::jsonb) || jsonb_build_array(jsonb_build_object('path', p_add, 'name', nullif(p_name, ''))) end
    else coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(coalesce(cur, '[]'::jsonb)) with ordinality t(e, i)
                    where e->>'path' is distinct from p_remove), '[]'::jsonb)
  end
$$;
revoke execute on function public.proof_list_edit(jsonb, text, text, text) from anon, public;

-- طلب الشراء / أمر الشراء: إضافة ملف أو إزالته من القائمة (الطلب وأمره يبقيان متطابقين)
create or replace function public.edit_payment_proof(p_kind text, p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
declare pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then pr_id := p_id; select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else po_id := p_id; select o.request_id into pr_id from purchase_orders o where o.id = p_id; end if;
  if pr_id is not null then
    update purchase_requests set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = pr_id;
    update purchase_requests set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = po_id;
    update purchase_orders set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = po_id;
  end if;
end $$;
revoke execute on function public.edit_payment_proof(text, bigint, text, text, text) from anon, public;
grant execute on function public.edit_payment_proof(text, bigint, text, text, text) to authenticated;

-- رصيد المورد: إضافة ملف أو إزالته من حركة
create or replace function public.supplier_ledger_edit_proof(p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_supplier_balance() then raise exception 'NOT_ALLOWED'; end if;
  update supplier_ledger set proof_files = proof_list_edit(proof_files, p_add, p_name, p_remove) where id = p_id;
  update supplier_ledger set proof_path = proof_files->0->>'path', proof_name = proof_files->0->>'name' where id = p_id;
end $$;
revoke execute on function public.supplier_ledger_edit_proof(bigint, text, text, text) from anon, public;
grant execute on function public.supplier_ledger_edit_proof(bigint, text, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة والدفع (وكل ملفات الإثبات) لأمر مورد الطلب فقط
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if coalesce(new.proof_files, '[]'::jsonb) = '[]'::jsonb then new.proof_files := coalesce(pr.proof_files, '[]'::jsonb); end if;
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;

-- =====================================================================
--  فاتورة المورد: أكثر من ملف (طلب الشراء وأمر الشراء)
--  العمود invoice_files قائمة [{path, name}]، ويبقى invoice_path / invoice_name = أول ملف
--  لا يحذف أي بيانات (الملفات القديمة تُنقل للقائمة)، ويمكن تشغيله أكثر من مرة.
--  يعتمد على الدالة proof_list_edit من payment_proof_multi.sql
-- =====================================================================
alter table public.purchase_requests add column if not exists invoice_files jsonb not null default '[]'::jsonb;
alter table public.purchase_orders   add column if not exists invoice_files jsonb not null default '[]'::jsonb;

update public.purchase_requests set invoice_files = jsonb_build_array(jsonb_build_object('path', invoice_path, 'name', invoice_name))
 where invoice_path is not null and invoice_files = '[]'::jsonb;
update public.purchase_orders set invoice_files = jsonb_build_array(jsonb_build_object('path', invoice_path, 'name', invoice_name))
 where invoice_path is not null and invoice_files = '[]'::jsonb;

-- إضافة ملف فاتورة أو إزالته (من يسعّر الطلب، أو من يملك أوامر الشراء، أو المدير)
create or replace function public.edit_invoice_files(p_kind text, p_id bigint, p_add text, p_name text, p_remove text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set invoice_files = proof_list_edit(invoice_files, p_add, p_name, p_remove) where id = p_id;
    update purchase_requests set invoice_path = invoice_files->0->>'path', invoice_name = invoice_files->0->>'name' where id = p_id;
  elsif p_kind = 'po' then
    update purchase_orders set invoice_files = proof_list_edit(invoice_files, p_add, p_name, p_remove) where id = p_id;
    update purchase_orders set invoice_path = invoice_files->0->>'path', invoice_name = invoice_files->0->>'name' where id = p_id;
  end if;
end $$;
revoke execute on function public.edit_invoice_files(text, bigint, text, text, text) from anon, public;
grant execute on function public.edit_invoice_files(text, bigint, text, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة (كل ملفاتها) والدفع (كل ملفات الإثبات) لأمر مورد الطلب فقط
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      if coalesce(new.invoice_files, '[]'::jsonb) = '[]'::jsonb then new.invoice_files := coalesce(pr.invoice_files, '[]'::jsonb); end if;
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if coalesce(new.proof_files, '[]'::jsonb) = '[]'::jsonb then new.proof_files := coalesce(pr.proof_files, '[]'::jsonb); end if;
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;

-- ===================== invoice_unique.sql =====================
-- منع تكرار رقم فاتورة المورد: نفس الرقم لا يُستخدم مرتين لنفس المورد
-- (بين أوامر الشراء وطلبات الشراء). المقارنة تتجاهل المسافات وحالة الأحرف.
-- يُستثنى: أمر الشراء الملغى، والطلب الملغى أو المرفوض، والطلب مع أمر الشراء الصادر منه (يحملان نفس الفاتورة).

create or replace function public.invoice_key(p text)
returns text language sql immutable as $$
  select nullif(upper(regexp_replace(coalesce(p, ''), '\s', '', 'g')), '')
$$;

-- يرجع رقم المستند الذي يستخدم نفس رقم الفاتورة لنفس المورد، أو null
create or replace function public.invoice_dup(p_supplier bigint, p_no text, p_kind text, p_id bigint, p_request bigint default null)
returns text language plpgsql stable security definer set search_path = public as $$
declare k text := invoice_key(p_no); hit text;
begin
  if k is null or p_supplier is null then return null; end if;
  select o.number into hit from purchase_orders o
   where o.supplier_id = p_supplier and invoice_key(o.invoice_no) = k and o.status <> 'cancelled'
     and not (p_kind = 'po' and o.id = p_id)
     and not (p_kind = 'pr' and o.request_id is not distinct from p_id and p_id is not null)
   order by o.id limit 1;
  if hit is not null then return hit; end if;
  select r.number into hit from purchase_requests r
   where r.supplier_id = p_supplier and invoice_key(r.invoice_no) = k and r.status not in ('cancelled', 'rejected')
     and not (p_kind = 'pr' and r.id = p_id)
     and not (p_kind = 'po' and r.id is not distinct from p_request and p_request is not null)
   order by r.id limit 1;
  return hit;
end $$;
revoke execute on function public.invoice_dup(bigint, text, text, bigint, bigint) from anon, public;
grant execute on function public.invoice_dup(bigint, text, text, bigint, bigint) to authenticated;

create or replace function public.po_invoice_unique()
returns trigger language plpgsql security definer set search_path = public as $$
declare hit text;
begin
  if new.status = 'cancelled' or invoice_key(new.invoice_no) is null then return new; end if;
  if tg_op = 'UPDATE' and invoice_key(new.invoice_no) is not distinct from invoice_key(old.invoice_no)
     and new.supplier_id is not distinct from old.supplier_id and old.status <> 'cancelled' then return new; end if;
  hit := invoice_dup(new.supplier_id, new.invoice_no, 'po', new.id, new.request_id);
  if hit is not null then raise exception 'DUP_INVOICE:%', hit; end if;
  return new;
end $$;
revoke execute on function public.po_invoice_unique() from anon, public, authenticated;

create or replace function public.pr_invoice_unique()
returns trigger language plpgsql security definer set search_path = public as $$
declare hit text;
begin
  if new.status in ('cancelled', 'rejected') or invoice_key(new.invoice_no) is null then return new; end if;
  if tg_op = 'UPDATE' and invoice_key(new.invoice_no) is not distinct from invoice_key(old.invoice_no)
     and new.supplier_id is not distinct from old.supplier_id and old.status not in ('cancelled', 'rejected') then return new; end if;
  hit := invoice_dup(new.supplier_id, new.invoice_no, 'pr', new.id);
  if hit is not null then raise exception 'DUP_INVOICE:%', hit; end if;
  return new;
end $$;
revoke execute on function public.pr_invoice_unique() from anon, public, authenticated;

-- الاسم يبدأ بـ zz ليعمل بعد trg_po_inherit_unit (الذي ينسخ رقم الفاتورة من الطلب)
drop trigger if exists trg_zz_po_invoice_unique on public.purchase_orders;
create trigger trg_zz_po_invoice_unique before insert or update on public.purchase_orders
  for each row execute function public.po_invoice_unique();
drop trigger if exists trg_zz_pr_invoice_unique on public.purchase_requests;
create trigger trg_zz_pr_invoice_unique before insert or update on public.purchase_requests
  for each row execute function public.pr_invoice_unique();

-- =====================================================================
--  أمر الشراء: تاريخ الاستلام بدل تاريخ التوريد المتوقع
--  العمود received_date يُعبّأ تلقائياً عند اكتمال استلام الأمر (الحالة: مستلم بالكامل)
--  بتوقيت الكويت، ويُفرَّغ إذا رجع الأمر لحالة غير مستلم بالكامل (مثلاً بعد تعديل الكميات).
--  الأوامر المستلمة سابقاً: يُؤخذ تاريخ آخر حركة استلام لها، أو من سجل النشاط، أو تاريخ إنشائها.
--  لا يحذف أي بيانات (عمود تاريخ التوريد المتوقع يبقى كما هو)، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists received_date date;

create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
    end if;
  else
    new.received_date := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

drop trigger if exists trg_po_received_date on public.purchase_orders;
create trigger trg_po_received_date before update of status on public.purchase_orders
  for each row execute function public.po_set_received_date();

-- تعبئة الأوامر المستلمة سابقاً
update public.purchase_orders o set received_date = coalesce(
  (select max((m.created_at at time zone 'Asia/Kuwait')::date) from public.stock_movements m
    where m.ref_type = 'po' and m.ref_id = o.id and m.movement_type = 'receipt'),
  (select max((a.created_at at time zone 'Asia/Kuwait')::date) from public.audit_log a
    where a.table_name = 'purchase_orders' and a.record_id = o.id::text and a.new_data->>'status' = 'received'),
  (o.created_at at time zone 'Asia/Kuwait')::date)
 where o.status = 'received' and o.received_date is null;


-- =====================================================================
--  خصم المورد على أمر الشراء (مبلغ بالدينار على الأمر كله)
--  الصافي = إجمالي البنود − الخصم، ويُستخدم في الدفع من رصيد المورد وفي تصدير التكاليف.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists discount numeric(14,3) not null default 0;
do $$ begin
  alter table public.purchase_orders add constraint purchase_orders_discount_check check (discount >= 0);
exception when duplicate_object then null; end $$;

-- حفظ الخصم: مدير المشتريات (أو المدير) في أي مرحلة ما عدا الملغي.
-- لا يزيد عن إجمالي البنود، ولا يتغيّر بعد الدفع من رصيد المورد (ألغِ الدفع أولاً).
create or replace function public.set_po_discount(p_id bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare po record; total numeric; d numeric := round(coalesce(p_amount, 0), 3);
begin
  if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if d = po.discount then return; end if;
  if po.status = 'cancelled' then raise exception 'NOT_ALLOWED'; end if;
  if d < 0 then raise exception 'DISCOUNT_INVALID'; end if;
  select coalesce(sum(quantity * unit_price), 0) into total from purchase_order_lines where order_id = p_id;
  if d > round(total, 3) then raise exception 'DISCOUNT_OVER_TOTAL'; end if;
  if po.paid and po.payment_method = 'balance' then raise exception 'DISCOUNT_PAID_BALANCE'; end if;
  update purchase_orders set discount = d where id = p_id;
end $$;
revoke execute on function public.set_po_discount(bigint, numeric) from anon, public;
grant execute on function public.set_po_discount(bigint, numeric) to authenticated;

-- الدفع من رصيد المورد: يُسحب الصافي بعد الخصم
create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint; po record; total numeric; done boolean := coalesce(p_paid, false);
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;

  -- طلب شراء بدون أمر شراء: يُحفظ نوع الدفع "خصم من الرصيد" فقط، والخصم يكون عند دفع أمر الشراء
  if m = 'balance' and po_id is null and done then raise exception 'BALANCE_NEED_PO'; end if;
  if po_id is not null then
    select * into po from purchase_orders where id = po_id for update;
    perform 1 from suppliers where id = po.supplier_id for update;
    delete from supplier_ledger where order_id = po_id;  -- يُعاد أي مبلغ سُحب سابقاً لهذا الأمر
    if m = 'balance' and done then
      select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(po.discount, 0) into total from purchase_order_lines where order_id = po_id;
      if total <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
      if supplier_balance_of(po.supplier_id) < total then raise exception 'INSUFFICIENT_BALANCE'; end if;
      insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
      values (po.supplier_id, 'withdraw', round(total, 3), current_date, po_id, po.number);
    end if;
  end if;

  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when done then coalesce(case when paid then paid_at end, now()) end,
      paid = done
     where id = po_id;
  end if;
end $$;
revoke execute on function public.set_payment(text, bigint, text, text, boolean) from anon, public;
grant execute on function public.set_payment(text, bigint, text, text, boolean) to authenticated;

-- تصدير نظام التكاليف (إن كان الربط مفعّلاً): عمود discount = المرتجعات + خصم المورد
do $do$ begin
  if to_regclass('public.costing_export_secret') is null then return; end if;
  execute $fn$
create or replace function public.export_expenses_for_costing(p_token text)
returns table (
  id bigint, ref text, exp_date date, building text, unit text, kind text, category text, vendor text,
  description text, invoice_no text, amount numeric, discount numeric, items jsonb,
  purchase_id bigint, pay_method text, created_at timestamptz,
  entered_by text, approved_by text, notes text
)
language plpgsql stable security definer set search_path = public as $$
begin
  if p_token is null or p_token is distinct from (select s.token from public.costing_export_secret s where s.id = 1) then
    raise exception 'invalid token';
  end if;
  return query
  with lines as (
    select l.order_id, l.item_id, l.quantity, l.unit_price, l.unit,
           l.quantity * l.unit_price as value,
           i.name_ar as item_name, c.name_ar as cat_name
      from public.purchase_order_lines l
      join public.items i on i.id = l.item_id
      left join public.categories c on c.id = i.category_id
  ),
  ret as (
    select r.order_id, sum(rl.quantity * rl.unit_price) as value
      from public.purchase_returns r join public.purchase_return_lines rl on rl.return_id = r.id
     group by r.order_id
  )
  select 10000000000 + o.id,
         o.number,
         coalesce((o.paid_at at time zone 'Asia/Kuwait')::date, o.order_date),
         coalesce(b.name_ar, w.name_ar),
         bu.unit_no,
         'items'::text,
         (select l.cat_name from lines l where l.order_id = o.id and l.cat_name is not null
            group by l.cat_name order by sum(l.value) desc limit 1),
         s.name,
         'أمر شراء ' || coalesce(o.number, o.id::text),
         o.invoice_no,
         round((select sum(l.value) from lines l where l.order_id = o.id), 3),
         round(coalesce(ret.value, 0) + coalesce(o.discount, 0), 3),
         (select jsonb_agg(jsonb_build_object('item', l.item_name, 'category', l.cat_name, 'qty', l.quantity,
                   'unit', l.unit, 'price', l.unit_price, 'total', round(l.value, 3)) order by l.value desc)
            from lines l where l.order_id = o.id),
         null::bigint,
         o.payment_method,
         o.created_at,
         coalesce(pc.full_name, pc.email),
         coalesce(pa.full_name, pa.email),
         o.notes
    from public.purchase_orders o
    join public.warehouses w on w.id = o.warehouse_id
    left join public.buildings b on b.warehouse_id = o.warehouse_id
    left join public.building_units bu on bu.id = o.unit_id
    left join public.suppliers s on s.id = o.supplier_id
    left join ret on ret.order_id = o.id
    left join public.profiles pc on pc.id = o.created_by
    left join public.profiles pa on pa.id = o.approved_by
   where o.paid and o.status <> 'cancelled'
     and exists (select 1 from lines l where l.order_id = o.id and l.value > 0)
   order by 1;
end $$;
$fn$;
end $do$;


-- =====================================================================
--  خصم المورد في تسعير طلب الشراء (مبلغ بالدينار)
--  يُكتب عند التسعير على بنود مورد الطلب، ويراه المدير العام والمالية،
--  وينتقل إلى أمر شراء مورد الطلب عند الاعتماد النهائي.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists discount numeric(14,3) not null default 0;
do $$ begin
  alter table public.purchase_requests add constraint purchase_requests_discount_check check (discount >= 0);
exception when duplicate_object then null; end $$;

create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    -- كل بند يحتاج مورداً: مورده الخاص أو مورد الطلب
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is null) then
      raise exception 'NEED_SUPPLIER';
    end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    -- الخصم لا يزيد عن إجمالي بنود مورد الطلب
    if coalesce(pr.discount, 0) > (select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0), 3) from purchase_request_lines
                                    where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is not distinct from pr.supplier_id) then
      raise exception 'DISCOUNT_OVER_TOTAL';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not has_perm('finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب أولاً، ثم باقي الموردين بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid
               from purchase_request_lines l where l.request_id = p_id
              group by 1
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
    -- خصم المورد ينتقل إلى أمر شراء مورد الطلب (أول أمر)
    if coalesce(pr.discount, 0) > 0 then
      if pr.discount > (select round(coalesce(sum(quantity * unit_price), 0), 3) from purchase_order_lines where order_id = po_new) then
        raise exception 'DISCOUNT_OVER_TOTAL';
      end if;
      update purchase_orders set discount = pr.discount where id = po_new;
    end if;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;
revoke execute on function public.pr_action(bigint, text, text) from anon, public;
grant execute on function public.pr_action(bigint, text, text) to authenticated;


-- =====================================================================
--  إشعارات الموافقات: قيمة الطلب بعد خصم المورد (إن وُجد)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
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
  -- القيمة بعد خصم المورد، مع ذكر الخصم إن وُجد
  amount := to_char(coalesce(total, 0) - coalesce(pr.discount, 0), 'FM999,999,999,990.000') || ' د.ك'
    || case when coalesce(pr.discount, 0) > 0 then ' (بعد خصم ' || to_char(pr.discount, 'FM999,999,999,990.000') || ' د.ك)' else '' end;

  if new.action = 'submit' then
    perform notify_roles(array['purchasing'], who, 'pr_submitted',
      'طلب شراء جديد بانتظار التسعير', 'New purchase request to price',
      pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);

  elsif new.action = 'price' then
    perform notify_roles(array['general_manager'], who, 'pr_priced',
      'طلب شراء بانتظار موافقتك', 'Purchase request awaiting your approval',
      pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_approve' then
    perform notify_roles(array['finance'], who, 'pr_approved',
      'وافق المدير العام — بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
      pr.number || ' — ' || amount, link);

  elsif new.action = 'fin_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافقت المالية — بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'fin_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعادت المالية الطلب للتعديل', 'Finance returned the request for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'fin_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفضت المالية طلب الشراء', 'Finance rejected the purchase request',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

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

-- =====================================================================
--  حفظ طلب الشراء كمسودة قبل تقديمه
--  المسودة يراها مقدم الطلب فقط، ويعدّل بنودها أو يحذفها، ثم يقدّمها
--  (pr_action 'submit') فتصل لمدير المشتريات كطلب جديد مع الإشعار.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type pr_status add value if not exists 'draft' before 'submitted';

-- سجل الإنشاء: المسودة تُسجَّل "حُفظ كمسودة" بدون إشعار، والتقديم المباشر كما هو
create or replace function public.pr_after_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into purchase_request_events (request_id, action, to_status, user_id)
  values (new.id, case when new.status::text = 'draft' then 'draft' else 'submit' end, new.status, coalesce(new.requested_by, auth.uid()));
  return new;
end $$;
revoke execute on function public.pr_after_insert() from authenticated, anon, public;

-- المسودة لا يراها إلا صاحبها
drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by) and (public.wh_ok(warehouse_id) or requested_by = auth.uid())
         and (status::text <> 'draft' or requested_by = auth.uid()));

-- الإضافة: طلب مقدَّم أو مسودة
drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('pr_store'))
              and status::text in ('submitted', 'draft') and requested_by = auth.uid());

-- التعديل: صاحب المسودة يعدّلها ويعدّل بنودها
create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text in ('draft', 'submitted') and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and has_perm('price'))))
$$;

-- الحذف: صاحب المسودة يحذفها
drop policy if exists "pr_delete" on public.purchase_requests;
create policy "pr_delete" on public.purchase_requests for delete to authenticated
  using ((status::text = 'submitted' and (requested_by = auth.uid() or public.has_perm('delete')))
      or (status::text = 'draft' and requested_by = auth.uid()));

-- تحذير تكرار الطلب لا يحسب المسودات
create or replace function public.unit_item_history(
  p_unit bigint, p_items bigint[], p_days int default 90,
  p_skip_pr bigint default null, p_skip_po bigint default null)
returns table (kind text, doc_id bigint, number text, doc_date date, item_id bigint, quantity numeric)
language sql stable security definer set search_path = public as $$
  select * from (
    -- open / approved requests (an ordered request is covered by its order)
    select 'pr'::text, r.id, r.number, r.created_at::date, l.item_id, sum(l.quantity)
    from purchase_requests r join purchase_request_lines l on l.request_id = r.id
    where public.my_role() is not null
      and r.unit_id = p_unit and l.item_id = any (p_items)
      and r.status::text not in ('rejected', 'cancelled', 'ordered', 'draft')
      and r.created_at >= now() - make_interval(days => greatest(coalesce(p_days, 90), 1))
      and r.id is distinct from p_skip_pr
    group by r.id, r.number, r.created_at, l.item_id
    union all
    -- purchase orders (direct or from a request)
    select 'po'::text, o.id, o.number, o.order_date, l.item_id, sum(l.quantity)
    from purchase_orders o join purchase_order_lines l on l.order_id = o.id
    where public.my_role() is not null
      and o.unit_id = p_unit and l.item_id = any (p_items)
      and o.status::text <> 'cancelled'
      and o.order_date >= current_date - greatest(coalesce(p_days, 90), 1)
      and o.id is distinct from p_skip_po
      and (p_skip_pr is null or o.request_id is distinct from p_skip_pr)
    group by o.id, o.number, o.order_date, l.item_id
  ) h
  order by 4 desc;
$$;
revoke execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) from anon, public;
grant execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) to authenticated;

-- تقديم المسودة: إجراء "submit" في دالة الموافقات (يرسل إشعار "طلب جديد" لمدير المشتريات)
create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    -- كل بند يحتاج مورداً: مورده الخاص أو مورد الطلب
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is null) then
      raise exception 'NEED_SUPPLIER';
    end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    -- الخصم لا يزيد عن إجمالي بنود مورد الطلب
    if coalesce(pr.discount, 0) > (select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0), 3) from purchase_request_lines
                                    where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is not distinct from pr.supplier_id) then
      raise exception 'DISCOUNT_OVER_TOTAL';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not has_perm('finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب أولاً، ثم باقي الموردين بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid
               from purchase_request_lines l where l.request_id = p_id
              group by 1
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
    -- خصم المورد ينتقل إلى أمر شراء مورد الطلب (أول أمر)
    if coalesce(pr.discount, 0) > 0 then
      if pr.discount > (select round(coalesce(sum(quantity * unit_price), 0), 3) from purchase_order_lines where order_id = po_new) then
        raise exception 'DISCOUNT_OVER_TOTAL';
      end if;
      update purchase_orders set discount = pr.discount where id = po_new;
    end if;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'submit' then                   -- مقدم الطلب: تقديم المسودة
    if pr.status::text <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by is distinct from auth.uid() then raise exception 'NOT_ALLOWED'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    nxt := 'submitted';
    perform set_config('app.pr_transition', 'on', true);
    -- تاريخ الطلب = تاريخ تقديمه
    update purchase_requests set status = nxt, created_at = now() where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;
revoke execute on function public.pr_action(bigint, text, text) from anon, public;
grant execute on function public.pr_action(bigint, text, text) to authenticated;

-- =====================================================================
--  دوران جديدان: مدير قسم العقار (property_manager) ومسؤول العقار (property_officer)
--  صلاحياتهما الافتراضية مثل "مشاهد فقط"، ويضبطها المدير من 🔐 الصلاحيات
--  (ومنها القسائم التي يراها هذا الحساب).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'property_manager';
alter type app_role add value if not exists 'property_officer';

-- اسم الدور بالعربي في النسخة الأسبوعية
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''property_manager''' in d) = 0 then
    d := replace(d, 'when ''viewer'' then ''مشاهد فقط''',
                    'when ''viewer'' then ''مشاهد فقط'' when ''property_manager'' then ''مدير قسم العقار'' when ''property_officer'' then ''مسؤول العقار''');
    execute d;
  end if;
end $$;

-- =====================================================================
--  أنواع الوحدات الإضافية (غير الأنواع الثابتة في التطبيق) — تُضاف من قائمة "نوع الوحدة" في نافذة الوحدة
--  يُحفظ اسم النوع نفسه في building_units.unit_type، ويمنع تكرار الاسم (مع الأنواع الثابتة ومع المضافة)
--  لا يحذف أي بيانات
-- =====================================================================
create table if not exists public.unit_types (
  id          bigint generated always as identity primary key,
  name_ar     text not null,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create unique index if not exists unit_types_name_uq on public.unit_types (public.item_norm_name(name_ar));

alter table public.unit_types enable row level security;
drop policy if exists "ut_read" on public.unit_types;
create policy "ut_read" on public.unit_types for select to authenticated using (public.my_role() is not null);
drop policy if exists "ut_delete" on public.unit_types;
create policy "ut_delete" on public.unit_types for delete to authenticated using (public.has_perm('delete'));
grant select, delete on public.unit_types to authenticated;

create or replace function public.add_unit_type(p_name text)
returns public.unit_types language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  public.unit_types;
begin
  if not (public.has_perm('buildings') or public.has_perm('buildings_edit')) then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'UNIT_TYPE_REQUIRED'; end if;
  -- the fixed unit types in the app (js/app.js UNIT_TYPES + their labels)
  if public.item_norm_name(v_name) in (select public.item_norm_name(x) from unnest(array[
       'apartment','floor','shop','office','basement','annex','roof','other',
       'شقة','دور','محل','مكتب','سرداب','ملحق','سطح','أخرى',
       'Apartment','Full floor','Shop','Office','Basement','Annex','Roof','Other']) x)
     or exists (select 1 from public.unit_types where public.item_norm_name(name_ar) = public.item_norm_name(v_name)) then
    raise exception 'DUP_UNIT_TYPE';
  end if;
  insert into public.unit_types (name_ar) values (v_name) returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.add_unit_type(text) from anon, public;
grant execute on function public.add_unit_type(text) to authenticated;

-- ===================== pr_numbering_gapless.sql =====================
-- ترقيم طلبات الشراء بدون فجوات
-- 1) رقم الطلب الجديد = أكبر رقم موجود في نفس السنة + 1
--    (security definer: يرى كل الطلبات مهما كانت صلاحية المستخدم، وإلا يحسب الرقم
--     من الطلبات الظاهرة له فقط فيعطي رقماً مكرراً)
--    (حذف آخر طلب لا يحرق رقمه، والطلب التالي يأخذ نفس الرقم)
-- 2) إعادة ترقيم الطلبات الحالية بالترتيب 1، 2، 3 ... حسب تاريخ الإنشاء
--    (تسد الفجوات الناتجة عن الطلبات المحذوفة) وتحديث نص الإشعارات.
-- لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.

create or replace function public.set_doc_number()
returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint; yr text := to_char(now(), 'YYYY');
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      -- قفل لمنع رقمين متطابقين عند إنشاء طلبين في نفس اللحظة
      perform pg_advisory_xact_lock(hashtext('pr_number'));
      select coalesce(max(substring(number from '^PR-' || yr || '-(\d+)$')::bigint), 0) + 1
        into n from public.purchase_requests where number like 'PR-' || yr || '-%';
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || yr || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from public, anon, authenticated;

do $$
declare r record; i int := 0; yr text := ''; old_no text; new_no text;
begin
  -- بعد فصل الترقيم حسب النوع (pr_type_numbering.sql) لا يُعاد الترقيم القديم
  if exists (select 1 from public.purchase_requests where number ~ '^(MNT|CONT)-') then return; end if;
  perform pg_advisory_xact_lock(hashtext('pr_number'));
  perform set_config('app.pr_transition', 'on', true);
  for r in select id, number, created_at from public.purchase_requests order by created_at, id loop
    if to_char(r.created_at, 'YYYY') <> yr then yr := to_char(r.created_at, 'YYYY'); i := 0; end if;
    i := i + 1;
    old_no := r.number;
    new_no := 'PR-' || yr || '-' || lpad(i::text, 5, '0');
    if old_no is distinct from new_no then
      update public.purchase_requests set number = new_no where id = r.id;
      update public.notifications set body = replace(body, old_no, new_no)
        where link = '#/requests/' || r.id and body like '%' || old_no || '%';
    end if;
  end loop;
end $$;

-- =====================================================================
--  اعتماد موظفي دليل GRG قبل أن يسجّلوا (grg_approvals)
--  المدير يعتمد الموظف من صفحة المستخدمين: بصلاحيات يختارها، أو بدون صلاحيات.
--  عند تسجيل الموظف بنفس البريد يأخذ حسابه الدور والصلاحيات المعتمدة تلقائياً،
--  ويُسمح له بالتسجيل حتى لو كان نطاق بريده غير موجود في النطاقات المسموحة.
--  لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.
-- =====================================================================

create table if not exists public.grg_approvals (
  email        text primary key check (email = lower(trim(email)) and email like '%@%'),
  full_name    text,
  whatsapp     text,
  role         app_role not null default 'viewer',
  perms        jsonb not null default '{}'::jsonb,
  building_ids bigint[] not null default '{}'::bigint[],
  approved_by  uuid default auth.uid(),
  approved_at  timestamptz not null default now(),
  used_at      timestamptz
);

alter table public.grg_approvals enable row level security;

drop policy if exists grg_approvals_admin on public.grg_approvals;
create policy grg_approvals_admin on public.grg_approvals
  for all using (my_role() = 'admin'::app_role) with check (my_role() = 'admin'::app_role);

grant select, insert, update, delete on public.grg_approvals to authenticated;
-- edge functions grg-activate / grg-login read this table with the service role
grant select, insert, update, delete on public.grg_approvals to service_role;
grant select on public.profiles to service_role;

-- approved e-mails may sign up even when their domain is not in allowed_domains
create or replace function public.email_domain_allowed(p_email text)
returns boolean
language sql
stable security definer
set search_path = public
as $$
  select exists (select 1 from allowed_domains where domain = lower(split_part(trim(p_email), '@', 2)))
      or exists (select 1 from grg_approvals where email = lower(trim(p_email)));
$$;

create or replace function public.check_email_domain()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.email is not null
     and not exists (select 1 from allowed_domains where domain = lower(split_part(new.email, '@', 2)))
     and not exists (select 1 from grg_approvals where email = lower(trim(new.email))) then
    raise exception 'EMAIL_DOMAIN_NOT_ALLOWED';
  end if;
  return new;
end $$;

-- new account: take the approved role / permissions when the e-mail was approved
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.grg_approvals;
begin
  select * into a from public.grg_approvals where email = lower(trim(new.email));
  insert into public.profiles (id, email, full_name, role, perms, building_ids, whatsapp)
  values (
    new.id,
    new.email,
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), a.full_name, split_part(new.email, '@', 1)),
    case when not exists (select 1 from public.profiles) then 'admin'::app_role
         when a.email is not null then a.role
         else 'viewer'::app_role end,
    coalesce(a.perms, '{}'::jsonb),
    coalesce(a.building_ids, '{}'::bigint[]),
    a.whatsapp
  );
  if a.email is not null then
    update public.grg_approvals set used_at = now() where email = a.email;
  end if;
  return new;
end $$;

-- =====================================================================
--  دليل GRG: من له دخول عندنا (account_requested) — يُضاف إلى نهاية schema.sql
--  • من صار account_requested = false أو انتهت خدمته في الدليل: يُوقف دخوله (active = false)
--    ويُعلَّم grg_suspended حتى يعود دخوله تلقائياً إذا فعّله مالك GRG من جديد.
--  • يُحفظ رقم الموبايل القادم من الدليل في profiles.mobile (الدخول من تطبيق GRG يطابق به).
--  • مدير النظام لا يُوقف أبداً. الاستثناءات الأخرى في app_settings('grg_access').
--  • تُشغَّل كل 5 دقائق من الخادم (pg_cron → دالة grg-sync)، ومن صفحة المستخدمين.
--  لا يحذف أي بيانات.
-- =====================================================================
alter table public.profiles add column if not exists grg_suspended boolean not null default false;

-- the GRG sync (service role, flag on for this transaction only) may change active
create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms
      or new.building_ids is distinct from old.building_ids)
     and not has_role(array['admin']::text[])
     and not (coalesce(current_setting('app.grg_sync', true), '') = 'on'
              and new.role is not distinct from old.role and new.perms is not distinct from old.perms
              and new.building_ids is not distinct from old.building_ids) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;

insert into public.app_settings (key, value)
values ('grg_access', '{"enforce": true, "exempt_roles": ["admin", "general_manager"], "suspend_missing": false}'::jsonb)
on conflict (key) do nothing;

-- p_emps: the whole directory list as GRG sends it
create or replace function public.grg_apply_access(p_emps jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  cfg jsonb := coalesce((select value from public.app_settings where key = 'grg_access'), '{}'::jsonb);
  exempt text[] := array(select jsonb_array_elements_text(coalesce(cfg -> 'exempt_roles', '[]'::jsonb))) || array['admin'];
  p record; e jsonb; n int; ok boolean;
  stopped jsonb := '[]'; restored jsonb := '[]'; mobiles int := 0;
begin
  if p_emps is null or jsonb_array_length(p_emps) = 0 then return jsonb_build_object('skipped', true); end if;
  perform set_config('app.grg_sync', 'on', true);
  for p in select * from public.profiles loop
    e := null;
    select x into e from jsonb_array_elements(p_emps) x
     where nullif(trim(x ->> 'email'), '') is not null and lower(trim(x ->> 'email')) = lower(p.email) limit 1;
    if e is null and public.costing_mobile(coalesce(p.mobile, p.whatsapp)) is not null then
      select count(*) into n from jsonb_array_elements(p_emps) x
       where public.costing_mobile(x ->> 'mobile') = public.costing_mobile(coalesce(p.mobile, p.whatsapp));
      if n = 1 then
        select x into e from jsonb_array_elements(p_emps) x
         where public.costing_mobile(x ->> 'mobile') = public.costing_mobile(coalesce(p.mobile, p.whatsapp));
      end if;
    end if;
    -- keep the directory's mobile (login from the GRG app matches by it)
    if e is not null and public.costing_mobile(e ->> 'mobile') is not null and p.mobile is distinct from (e ->> 'mobile') then
      update public.profiles set mobile = e ->> 'mobile' where id = p.id;
      mobiles := mobiles + 1;
    end if;
    if not coalesce((cfg ->> 'enforce')::boolean, false) or p.role::text = any (exempt) then continue; end if;
    if e is null and not coalesce((cfg ->> 'suspend_missing')::boolean, false) then continue; end if;
    ok := e is not null and coalesce((e ->> 'account_requested')::boolean, false)
          and coalesce(e ->> 'status', 'active') <> 'terminated' and nullif(e ->> 'end_date', '') is null;
    if not ok and p.active then
      update public.profiles set active = false, grg_suspended = true where id = p.id;
      stopped := stopped || to_jsonb(p.email);
    elsif ok and not p.active and p.grg_suspended then
      update public.profiles set active = true, grg_suspended = false where id = p.id;
      restored := restored || to_jsonb(p.email);
    end if;
  end loop;
  return jsonb_build_object('stopped', stopped, 'restored', restored, 'mobiles', mobiles);
end $$;
revoke all on function public.grg_apply_access(jsonb) from public, anon, authenticated;
grant execute on function public.grg_apply_access(jsonb) to service_role;

-- secret the 5-minute job sends to the grg-sync function
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'grg_sync_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'grg_sync_secret');
  end if;
end $$;
create or replace function public.grg_sync_secret()
returns text language sql security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'grg_sync_secret'
$$;
revoke all on function public.grg_sync_secret() from public, anon, authenticated;
grant execute on function public.grg_sync_secret() to service_role;

select cron.unschedule('grg-sync') where exists (select 1 from cron.job where jobname = 'grg-sync');
select cron.schedule('grg-sync', '*/5 * * * *', $c$
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/grg-sync',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-grg-sync', public.grg_sync_secret()),
    body := '{}'::jsonb)
$c$);

-- =====================================================================
--  فصل طلبات الصيانة عن طلبات المقاولات
--  • طلبات المقاولات: نفس المراحل ونفس الصلاحيات الحالية (pr, see_all_pr, price, gm, finance).
--  • طلبات الصيانة: بند مستقل وصلاحيات مستقلة، والمراحل:
--      مقدم الطلب ← مسؤول مشتريات الصيانة (التسعير) ← مسؤول العقار ← المدير العام ← المالية
--      ← مسؤول مشتريات الصيانة (الاعتماد النهائي وإصدار أمر الشراء)
--  • دور جديد: مسؤول مشتريات الصيانة (maint_purchasing)، وحالة جديدة prop_approved (وافق مسؤول العقار).
--  • صلاحيات الصيانة: view_mrequests, mpr, see_all_mpr, mprice, mprop, mgm, mfinance
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role  add value if not exists 'maint_purchasing';
alter type pr_status add value if not exists 'prop_approved' after 'priced';

alter table public.purchase_requests add column if not exists prop_by uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists prop_at timestamptz;

-- ---------------------------------------------------------------------
--  الصلاحيات الافتراضية للأدوار (نفس القواعد في js/app.js → permDefault)
-- ---------------------------------------------------------------------
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key like '%\_edit' then public.role_perm_default(p_role, left(p_key, -5))
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'see_all_mpr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq', 'pr_store') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    -- طلبات الصيانة
    when p_key = 'mpr' then p_role in ('maint_purchasing', 'requester')
    when p_key = 'mprice' then p_role in ('maint_purchasing')
    when p_key = 'mprop' then p_role in ('property_officer')
    when p_key = 'mgm' then p_role in ('general_manager')
    when p_key = 'mfinance' then p_role in ('finance')
    else false
  end
$$;

-- صلاحية حساب معيّن (لإرسال الإشعارات حسب الصلاحية)
create or replace function public.user_perm(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean,
                              case when p_key like '%\_edit' then (p.perms ->> left(p_key, -5))::boolean end,
                              public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = p_uid and p.active), false)
$$;
revoke execute on function public.user_perm(uuid, text) from anon, public, authenticated;

-- مفتاح الصلاحية حسب نوع الطلب: الصيانة لها مفاتيحها الخاصة
create or replace function public.pr_key(p_type text, p_key text)
returns text language sql immutable as $$
  select case when p_type = 'maintenance' then case p_key
      when 'pr' then 'mpr' when 'see_all_pr' then 'see_all_mpr' when 'price' then 'mprice'
      when 'gm' then 'mgm' when 'finance' then 'mfinance' else p_key end
    else p_key end
$$;
create or replace function public.pr_perm(p_type text, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_perm(public.pr_key(p_type, p_key))
$$;
revoke execute on function public.pr_perm(text, text) from anon, public;
grant execute on function public.pr_perm(text, text) to authenticated;

-- ---------------------------------------------------------------------
--  الرؤية والتعديل والإضافة حسب نوع الطلب
-- ---------------------------------------------------------------------
create or replace function public.can_see_pr(p_requested_by uuid, p_type text)
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (public.pr_perm(p_type, 'see_all_pr') or p_requested_by = auth.uid())
$$;
revoke execute on function public.can_see_pr(uuid, text) from anon, public;
grant execute on function public.can_see_pr(uuid, text) to authenticated;

create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text in ('draft', 'submitted') and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and public.pr_perm(r.request_type, 'price'))))
$$;

drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by, request_type) and (public.wh_ok(warehouse_id) or requested_by = auth.uid())
         and (status::text <> 'draft' or requested_by = auth.uid()));

drop policy if exists "prl_read" on public.purchase_request_lines;
create policy "prl_read" on public.purchase_request_lines for select to authenticated
  using (exists (select 1 from public.purchase_requests r
                  where r.id = purchase_request_lines.request_id and public.can_see_pr(r.requested_by, r.request_type)));

drop policy if exists "pre_read" on public.purchase_request_events;
create policy "pre_read" on public.purchase_request_events for select to authenticated
  using (exists (select 1 from public.purchase_requests r
                  where r.id = purchase_request_events.request_id and public.can_see_pr(r.requested_by, r.request_type)));

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.has_perm('pr_store'))
              and status::text in ('submitted', 'draft') and requested_by = auth.uid());

create or replace function public.pr_store_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if new.direct_unit and not pr_perm(new.request_type, 'pr') then raise exception 'NOT_ALLOWED'; end if;
  if not new.direct_unit and not (has_perm('pr_store') or pr_perm(new.request_type, 'price')) then raise exception 'NOT_ALLOWED'; end if;
  return new;
end $$;

-- لا تتغيّر الحالة أو الموافقات إلا عبر pr_action، ونوع الطلب لا يغيّره إلا صاحب المسودة (بصلاحية النوع الجديد) أو المدير
create or replace function public.guard_pr_update()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.pr_transition', true), '') <> 'on' and (
       new.status is distinct from old.status or new.requested_by is distinct from old.requested_by
    or new.gm_by is distinct from old.gm_by or new.fin_by is distinct from old.fin_by or new.final_by is distinct from old.final_by
    or new.prop_by is distinct from old.prop_by
    or new.po_id is distinct from old.po_id or new.number is distinct from old.number
    or (new.request_type is distinct from old.request_type
        and (old.status::text <> 'draft' or not public.pr_perm(new.request_type, 'pr')))) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;

-- المدير: تغيير نوع الطلب (لا يُغيَّر أثناء مراحل الموافقة لأن لكل نوع مراحله)
create or replace function public.admin_set_request_type(p_kind text, p_id bigint, p_type text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    if exists (select 1 from purchase_requests where id = p_id
                and status::text in ('priced', 'prop_approved', 'gm_approved', 'fin_approved')
                and request_type is distinct from nullif(p_type, '')) then
      raise exception 'INVALID_STATUS';
    end if;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set request_type = nullif(p_type, '') where id = p_id;
    perform set_config('app.pr_transition', 'off', true);
  elsif p_kind = 'po' then update purchase_orders set request_type = nullif(p_type, '') where id = p_id;
  end if;
end $$;
revoke execute on function public.admin_set_request_type(text, bigint, text) from anon, public;
grant execute on function public.admin_set_request_type(text, bigint, text) to authenticated;

-- ---------------------------------------------------------------------
--  دورة الموافقات
-- ---------------------------------------------------------------------
create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
  maint boolean; gm_from text;
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  maint := pr.request_type is not distinct from 'maintenance';

  if p_action = 'price' then                       -- المشتريات: إرسال للمرحلة التالية (المدير العام، أو مسؤول العقار للصيانة)
    if not pr_perm(pr.request_type, 'price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    -- كل بند يحتاج مورداً: مورده الخاص أو مورد الطلب
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is null) then
      raise exception 'NEED_SUPPLIER';
    end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    -- الخصم لا يزيد عن إجمالي بنود مورد الطلب
    if coalesce(pr.discount, 0) > (select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0), 3) from purchase_request_lines
                                    where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is not distinct from pr.supplier_id) then
      raise exception 'DISCOUNT_OVER_TOTAL';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('prop_approve', 'prop_reject', 'prop_return') then   -- مسؤول العقار (طلبات الصيانة)
    if not maint then raise exception 'INVALID_STATUS'; end if;
    if not has_perm('mprop') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'prop_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'prop_approve' then 'prop_approved' when 'prop_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, prop_by = auth.uid(), prop_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not pr_perm(pr.request_type, 'gm') then raise exception 'NOT_ALLOWED'; end if;
    gm_from := case when maint then 'prop_approved' else 'priced' end;
    if pr.status::text <> gm_from then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not pr_perm(pr.request_type, 'finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not pr_perm(pr.request_type, 'price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب أولاً، ثم باقي الموردين بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid
               from purchase_request_lines l where l.request_id = p_id
              group by 1
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
    -- خصم المورد ينتقل إلى أمر شراء مورد الطلب (أول أمر)
    if coalesce(pr.discount, 0) > 0 then
      if pr.discount > (select round(coalesce(sum(quantity * unit_price), 0), 3) from purchase_order_lines where order_id = po_new) then
        raise exception 'DISCOUNT_OVER_TOTAL';
      end if;
      update purchase_orders set discount = pr.discount where id = po_new;
    end if;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'submit' then                   -- مقدم الطلب: تقديم المسودة
    if pr.status::text <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by is distinct from auth.uid() then raise exception 'NOT_ALLOWED'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    nxt := 'submitted';
    perform set_config('app.pr_transition', 'on', true);
    -- تاريخ الطلب = تاريخ تقديمه
    update purchase_requests set status = nxt, created_at = now() where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;
revoke execute on function public.pr_action(bigint, text, text) from anon, public;
grant execute on function public.pr_action(bigint, text, text) to authenticated;

-- ---------------------------------------------------------------------
--  الإشعارات: طلبات الصيانة تصل لأصحاب صلاحية المرحلة (لا الدور)
-- ---------------------------------------------------------------------
create or replace function public.notify_perm(p_key text, p_exclude uuid, p_kind text, p_title_ar text, p_title_en text, p_body text, p_link text)
returns void language plpgsql security definer set search_path = public as $$
declare targets uuid[];
begin
  select array_agg(id) into targets from profiles
   where active and role::text <> 'admin' and public.user_perm(id, p_key) and id is distinct from p_exclude;
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from p_exclude;
  end if;
  if targets is not null then
    perform notify_users(targets, p_kind, p_title_ar, p_title_en, p_body, p_link);
  end if;
end $$;
revoke execute on function public.notify_perm(text, uuid, text, text, text, text, text) from public, anon, authenticated;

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
  -- القيمة بعد خصم المورد، مع ذكر الخصم إن وُجد
  amount := to_char(coalesce(total, 0) - coalesce(pr.discount, 0), 'FM999,999,999,990.000') || ' د.ك'
    || case when coalesce(pr.discount, 0) > 0 then ' (بعد خصم ' || to_char(pr.discount, 'FM999,999,999,990.000') || ' د.ك)' else '' end;

  -- ===== طلبات الصيانة =====
  if pr.request_type is not distinct from 'maintenance' then
    link := '#/mrequests/' || new.request_id;
    if new.action = 'submit' then
      perform notify_perm('mprice', who, 'pr_submitted',
        'طلب صيانة جديد بانتظار التسعير', 'New maintenance request to price',
        pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);
    elsif new.action = 'price' then
      perform notify_perm('mprop', who, 'pr_priced',
        'طلب صيانة بانتظار موافقتك', 'Maintenance request awaiting your approval',
        pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);
    elsif new.action = 'prop_approve' then
      perform notify_perm('mgm', who, 'pr_approved',
        'وافق مسؤول العقار — طلب صيانة بانتظار موافقتك', 'Approved by property officer — awaiting your approval',
        pr.number || ' — ' || amount, link);
    elsif new.action = 'gm_approve' then
      perform notify_perm('mfinance', who, 'pr_approved',
        'وافق المدير العام — طلب صيانة بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
        pr.number || ' — ' || amount, link);
    elsif new.action = 'fin_approve' then
      perform notify_perm('mprice', who, 'pr_approved',
        'وافقت المالية — طلب صيانة بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
        pr.number || ' — ' || amount, link);
      perform notify_users(requester, 'pr_approved',
        'تمت الموافقة على طلب الصيانة', 'Your maintenance request was approved', pr.number, link);
    elsif new.action in ('prop_return', 'gm_return', 'fin_return') then
      perform notify_perm('mprice', who, 'pr_returned',
        case new.action when 'prop_return' then 'أعاد مسؤول العقار طلب الصيانة للتعديل'
                        when 'gm_return' then 'أعاد المدير العام طلب الصيانة للتعديل'
                        else 'أعادت المالية طلب الصيانة للتعديل' end,
        'Maintenance request returned for changes',
        pr.number || coalesce(' — ' || new.comment, ''), link);
    elsif new.action in ('prop_reject', 'gm_reject', 'fin_reject') then
      perform notify_perm('mprice', who, 'pr_rejected',
        case new.action when 'prop_reject' then 'رفض مسؤول العقار طلب الصيانة'
                        when 'gm_reject' then 'رفض المدير العام طلب الصيانة'
                        else 'رفضت المالية طلب الصيانة' end,
        'Maintenance request rejected',
        pr.number || coalesce(' — ' || new.comment, ''), link);
      perform notify_users(requester, 'pr_rejected',
        'رُفض طلب الصيانة', 'Your maintenance request was rejected',
        pr.number || coalesce(' — ' || new.comment, ''), link);
    elsif new.action = 'final_approve' then
      select o.id, o.number, coalesce(s.name, '') as supplier into po
        from purchase_orders o left join suppliers s on s.id = o.supplier_id where o.id = pr.po_id;
      if found then
        perform notify_users(requester, 'po_issued',
          'صدر أمر الشراء لطلب الصيانة', 'A purchase order was issued for your maintenance request',
          pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
        perform notify_roles(array['storekeeper'], who, 'po_issued',
          'أمر شراء جديد — استعد للاستلام', 'New purchase order — prepare to receive',
          po.number || ' — ' || po.supplier || case when pr.wname <> '' then ' — ' || pr.wname else '' end, '#/orders/' || po.id);
      end if;
    end if;
    return new;
  end if;

  -- ===== طلبات المقاولات (كما هي) =====
  if new.action = 'submit' then
    perform notify_roles(array['purchasing'], who, 'pr_submitted',
      'طلب شراء جديد بانتظار التسعير', 'New purchase request to price',
      pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);

  elsif new.action = 'price' then
    perform notify_roles(array['general_manager'], who, 'pr_priced',
      'طلب شراء بانتظار موافقتك', 'Purchase request awaiting your approval',
      pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_approve' then
    perform notify_roles(array['finance'], who, 'pr_approved',
      'وافق المدير العام — بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
      pr.number || ' — ' || amount, link);

  elsif new.action = 'fin_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافقت المالية — بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'fin_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعادت المالية الطلب للتعديل', 'Finance returned the request for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'fin_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفضت المالية طلب الشراء', 'Finance rejected the purchase request',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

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

-- ---------------------------------------------------------------------
--  التذكير: يصل لصاحب المرحلة الحالية حسب نوع الطلب
-- ---------------------------------------------------------------------
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; roles text[]; pkey text; title_ar text; title_en text; since timestamptz;
  days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
  targets uuid[]; maint boolean; link text;
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  maint := r.request_type is not distinct from 'maintenance';
  link := case when maint then '#/mrequests/' else '#/requests/' end || p_id;

  if maint then
    case r.status::text
      when 'submitted' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة بانتظار التسعير'; title_en := 'Reminder: maintenance request waiting for pricing';
      when 'returned' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
      when 'priced' then pkey := 'mprop';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقة مسؤول العقار'; title_en := 'Reminder: maintenance request awaiting property officer';
      when 'prop_approved' then pkey := 'mgm';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقتك'; title_en := 'Reminder: maintenance request awaiting your approval';
      when 'gm_approved' then pkey := 'mfinance';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقة المالية'; title_en := 'Reminder: maintenance request awaiting finance approval';
      when 'fin_approved' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة بانتظار الاعتماد النهائي'; title_en := 'Reminder: maintenance request awaiting final approval';
      else raise exception 'INVALID_STATUS';
    end case;
  else
    case r.status::text
      when 'submitted' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء بانتظار التسعير'; title_en := 'Reminder: purchase request waiting for pricing';
      when 'returned' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
      when 'priced' then roles := array['general_manager'];
        title_ar := 'تذكير: طلب شراء بانتظار موافقتك'; title_en := 'Reminder: purchase request awaiting your approval';
      when 'gm_approved' then roles := array['finance'];
        title_ar := 'تذكير: طلب شراء بانتظار موافقة المالية'; title_en := 'Reminder: purchase request awaiting finance approval';
      when 'fin_approved' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء بانتظار الاعتماد النهائي'; title_en := 'Reminder: purchase request awaiting final approval';
      else raise exception 'INVALID_STATUS';
    end case;
  end if;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;

  -- منذ متى ينتظر الطلب في مرحلته الحالية
  select max(created_at) into since from purchase_request_events
   where request_id = p_id and action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);
  days := floor(extract(epoch from now() - since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;

  select coalesce(full_name, '') into me from profiles where id = auth.uid();

  if maint then
    select array_agg(id) into targets from profiles
     where active and role::text <> 'admin' and public.user_perm(id, pkey) and id is distinct from auth.uid();
  else
    select array_agg(id) into targets from profiles
     where active and role::text = any(roles) and id is distinct from auth.uid();
  end if;
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from auth.uid();
  end if;
  if targets is null then return 0; end if;

  perform notify_users(targets, 'pr_remind', title_ar, title_en,
    r.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''), link);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);

  return coalesce(array_length(targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from anon, public;
grant execute on function public.pr_remind(bigint, text) to authenticated;

-- ---------------------------------------------------------------------
--  مسؤول مشتريات الصيانة: الفواتير والدفع وإضافة الأصناف والوحدات مثل مدير المشتريات
-- ---------------------------------------------------------------------
do $$
declare f text; d text;
begin
  foreach f in array array['public.set_payment(text,bigint,text,text,boolean)', 'public.set_payment_proof(text,bigint,text,text)',
                           'public.edit_payment_proof(text,bigint,text,text,text)', 'public.edit_invoice_files(text,bigint,text,text,text)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('has_perm(''mprice'')' in d) = 0 then
      execute replace(d, 'has_perm(''price'') or has_perm(''po'')', 'has_perm(''price'') or has_perm(''mprice'') or has_perm(''po'')');
    end if;
  end loop;
  foreach f in array array['public.quick_add_item(text,text,text)', 'public.add_measure_unit(text)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('has_perm(''mpr'')' in d) = 0 then
      execute replace(d, 'public.has_perm(''pr'') or', 'public.has_perm(''pr'') or public.has_perm(''mpr'') or public.has_perm(''mprice'') or');
    end if;
  end loop;
end $$;

drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')));
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')));
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')
    or (name like 'warranty/%' and public.has_perm('buildings'))
    or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))
    or (name like 'rfq_pdf/%' and public.has_perm('rfq'))
    or (name like 'proof/sup/%' and public.can_supplier_balance())));

drop policy if exists "si_insert" on public.supplier_items;
create policy "si_insert" on public.supplier_items for insert to authenticated
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));
drop policy if exists "si_update" on public.supplier_items;
create policy "si_update" on public.supplier_items for update to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'))
  with check (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));
drop policy if exists "si_delete" on public.supplier_items;
create policy "si_delete" on public.supplier_items for delete to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));

-- ---------------------------------------------------------------------
--  ربط نظام التكاليف: صندوق الموافقات فيه لطلبات المقاولات فقط (مراحل الصيانة من الموقع)
-- ---------------------------------------------------------------------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.costing_pr_inbox(text,text,text)'::regprocedure);
  if position('maintenance' in d) = 0 then
    execute replace(d, 'where public.can_see_pr(r.requested_by) and',
                       'where r.request_type is distinct from ''maintenance'' and public.can_see_pr(r.requested_by) and');
  end if;
end $$;

-- ---------------------------------------------------------------------
--  الأسماء بالعربي في النسخة الأسبوعية
-- ---------------------------------------------------------------------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''prop_approved''' in d) = 0 then
    d := replace(d, 'when ''fin_approved'' then ''بانتظار الاعتماد النهائي''',
                    'when ''fin_approved'' then ''بانتظار الاعتماد النهائي'' when ''prop_approved'' then ''وافق مسؤول العقار''');
    d := replace(d, 'when ''property_officer'' then ''مسؤول العقار''',
                    'when ''property_officer'' then ''مسؤول العقار'' when ''maint_purchasing'' then ''مسؤول مشتريات الصيانة''');
    d := replace(d, 'when ''fin_approve'' then ''وافقت المالية''',
                    'when ''fin_approve'' then ''وافقت المالية'' when ''prop_approve'' then ''وافق مسؤول العقار'' when ''prop_reject'' then ''رفض مسؤول العقار الطلب'' when ''prop_return'' then ''أعاد مسؤول العقار الطلب للتعديل''');
    execute d;
  end if;
end $$;

-- =====================================================================
--  طلبات الصيانة: مرحلة الموافقة بعد التسعير لـ "مسؤول قسم العقار" (الدور property_manager)
--  بدل "مسؤول العقار" (property_officer). يغيّر الصلاحية الافتراضية mprop والأسماء فقط.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare d text;
begin
  d := pg_get_functiondef('public.role_perm_default(text,text)'::regprocedure);
  if position('when p_key = ''mprop'' then p_role in (''property_officer'')' in d) > 0 then
    execute replace(d, 'when p_key = ''mprop'' then p_role in (''property_officer'')', 'when p_key = ''mprop'' then p_role in (''property_manager'')');
  end if;

  foreach d in array array[pg_get_functiondef('public.pr_event_notify()'::regprocedure), pg_get_functiondef('public.pr_remind(bigint,text)'::regprocedure)] loop
    if position('مسؤول قسم العقار' in d) = 0 then
      execute replace(replace(d, 'مسؤول العقار', 'مسؤول قسم العقار'), 'property officer', 'property department manager');
    end if;
  end loop;

  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('وافق مسؤول قسم العقار' in d) = 0 then
    d := replace(d, 'when ''prop_approved'' then ''وافق مسؤول العقار''', 'when ''prop_approved'' then ''وافق مسؤول قسم العقار''');
    d := replace(d, 'when ''prop_approve'' then ''وافق مسؤول العقار''', 'when ''prop_approve'' then ''وافق مسؤول قسم العقار''');
    d := replace(d, 'when ''prop_reject'' then ''رفض مسؤول العقار الطلب''', 'when ''prop_reject'' then ''رفض مسؤول قسم العقار الطلب''');
    d := replace(d, 'when ''prop_return'' then ''أعاد مسؤول العقار الطلب للتعديل''', 'when ''prop_return'' then ''أعاد مسؤول قسم العقار الطلب للتعديل''');
    execute d;
  end if;
end $$;

-- =====================================================================
--  إضافة صنف جديد من داخل الطلب: لمن عنده «إدخال» في قسم الأصناف فقط (has_perm('items'))
--  قبل: كان يكفي إنشاء الطلب (pr) أو rfq أو التسعير أو أوامر الشراء
--  لا يحذف أي بيانات — يستبدل الدالة فقط
-- =====================================================================
create or replace function public.quick_add_item(p_name text, p_unit text, p_sku text default null)
returns public.items language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_dup  public.items;
  v_row  public.items;
begin
  if not public.has_perm('items') then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'ITEM_NAME_REQUIRED'; end if;
  -- one at a time, so two users can't add the same name/code together
  lock table public.items in share row exclusive mode;
  select * into v_dup from public.items where public.item_norm_name(name_ar) = public.item_norm_name(v_name) limit 1;
  if found then raise exception 'DUP_ITEM_NAME:%', v_dup.sku; end if;
  if v_sku is null then
    select (coalesce(max(case when sku ~ '^\d+$' then sku::bigint end), 0) + 1)::text into v_sku from public.items;
  elsif exists (select 1 from public.items where lower(sku) = lower(v_sku)) then
    raise exception 'DUP_ITEM_SKU';
  end if;
  insert into public.items (sku, name_ar, unit)
    values (v_sku, v_name, coalesce(nullif(trim(p_unit), ''), 'حبة'))
    returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.quick_add_item(text, text, text) from anon, public;
grant execute on function public.quick_add_item(text, text, text) to authenticated;

-- =====================================================================
--  أمر الشراء: وقت الاستلام مع تاريخه
--  العمود received_at (تاريخ ووقت) يُعبّأ تلقائياً مع received_date عند اكتمال استلام الأمر،
--  ويُفرَّغ معه إذا رجع الأمر لحالة غير مستلم بالكامل.
--  الأوامر المستلمة سابقاً: يُؤخذ وقت آخر حركة استلام لها، أو من سجل النشاط؛ وإن لم يوجد يبقى فارغاً
--  (فيظهر التاريخ وحده). لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists received_at timestamptz;

create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
      new.received_at := now();
    end if;
  else
    new.received_date := null;
    new.received_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

-- تعبئة وقت الاستلام للأوامر المستلمة سابقاً (فقط إذا كان يطابق تاريخ الاستلام المسجّل)
update public.purchase_orders o set received_at = x.at
  from (
    select o2.id, coalesce(
      (select max(m.created_at) from public.stock_movements m
        where m.ref_type = 'po' and m.ref_id = o2.id and m.movement_type = 'receipt'),
      (select max(a.created_at) from public.audit_log a
        where a.table_name = 'purchase_orders' and a.record_id = o2.id::text and a.new_data->>'status' = 'received'
          and (a.old_data->>'status') is distinct from 'received')) as at
    from public.purchase_orders o2 where o2.status = 'received' and o2.received_at is null
  ) x
 where o.id = x.id and x.at is not null
   and (x.at at time zone 'Asia/Kuwait')::date = o.received_date;

-- =====================================================================
--  رمز الصنف التلقائي: أول رقم فارغ في التسلسل
--  عند إضافة صنف بدون رمز يُعطى أول رقم غير مستخدم (مثلاً رقم صنف محذوف)،
--  وإن لم يوجد فراغ يُعطى الرقم التالي بعد آخر رقم. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.quick_add_item(p_name text, p_unit text, p_sku text default null)
returns public.items language plpgsql security definer set search_path = public as $$
declare
  v_name text := trim(coalesce(p_name, ''));
  v_sku  text := nullif(trim(coalesce(p_sku, '')), '');
  v_dup  public.items;
  v_row  public.items;
begin
  if not public.has_perm('items') then
    raise exception 'NOT_ALLOWED';
  end if;
  if v_name = '' then raise exception 'ITEM_NAME_REQUIRED'; end if;
  -- one at a time, so two users can't add the same name/code together
  lock table public.items in share row exclusive mode;
  select * into v_dup from public.items where public.item_norm_name(name_ar) = public.item_norm_name(v_name) limit 1;
  if found then raise exception 'DUP_ITEM_NAME:%', v_dup.sku; end if;
  if v_sku is null then
    select min(n)::text into v_sku
      from generate_series(1::bigint, (select coalesce(max(case when sku ~ '^\d{1,15}$' then sku::bigint end), 0) + 1 from public.items)) n
      where not exists (select 1 from public.items where sku ~ '^\d{1,15}$' and sku::bigint = n);
  elsif exists (select 1 from public.items where lower(sku) = lower(v_sku)) then
    raise exception 'DUP_ITEM_SKU';
  end if;
  insert into public.items (sku, name_ar, unit)
    values (v_sku, v_name, coalesce(nullif(trim(p_unit), ''), 'حبة'))
    returning * into v_row;
  return v_row;
end $$;
revoke execute on function public.quick_add_item(text, text, text) from anon, public;
grant execute on function public.quick_add_item(text, text, text) to authenticated;

-- =====================================================================
--  تنبيه يصل والموقع مغلق (Web Push) + تذكير تلقائي بالطلب المتأخر
--
--  ١) التنبيه: كل صف يُضاف إلى notifications (بأي طريقة: notify_users / notify_roles / notify_perm)
--     يُرسل تلقائياً إلى أجهزة صاحبه عبر دالة الخادم push-send. لا يلزم أي ربط لتنبيه جديد.
--  ٢) التذكير: كل يوم دوام الساعة 9 صباحاً و12 ظهراً، من عنده طلب ينتظر إجراءه يصله تذكير.
--     أيام العطلة في app_settings 'approval_reminders'.
--
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

-- ---------- أجهزة الموظفين ----------
create table if not exists public.push_subscriptions (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  endpoint   text not null unique,
  p256dh     text not null,
  auth       text not null,
  lang       text not null default 'ar',
  created_at timestamptz not null default now(),
  last_ok_at timestamptz,
  last_error text
);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions(user_id);
-- لا وصول مباشر من الموقع: التسجيل عبر push_subscribe فقط
alter table public.push_subscriptions enable row level security;
revoke all on public.push_subscriptions from anon, authenticated;
grant select, update, delete on public.push_subscriptions to service_role;

-- ---------- المفاتيح (في vault) ----------
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'push_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'push_secret');
  end if;
end $$;
create or replace function public.push_secret()
returns text language sql security definer set search_path = public as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'push_secret'
$$;
create or replace function public.push_vapid()
returns jsonb language sql security definer set search_path = public as $$
  select decrypted_secret::jsonb from vault.decrypted_secrets where name = 'push_vapid'
$$;
-- تُولَّد المفاتيح داخل دالة الخادم أول مرة وتُحفظ هنا، ولا تُستبدل بعدها
create or replace function public.push_vapid_init(p_keys jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext('push_vapid'));
  if not exists (select 1 from vault.secrets where name = 'push_vapid') then
    perform vault.create_secret(p_keys::text, 'push_vapid');
  end if;
  return public.push_vapid();
end $$;
revoke all on function public.push_secret() from public, anon, authenticated;
revoke all on function public.push_vapid() from public, anon, authenticated;
revoke all on function public.push_vapid_init(jsonb) from public, anon, authenticated;
grant execute on function public.push_secret() to service_role;
grant execute on function public.push_vapid() to service_role;
grant execute on function public.push_vapid_init(jsonb) to service_role;

-- المفتاح العام فقط، يحتاجه المتصفح للتسجيل
create or replace function public.push_public_key()
returns text language sql security definer set search_path = public as $$
  select public.push_vapid() ->> 'publicKey'
$$;
revoke all on function public.push_public_key() from public, anon;
grant execute on function public.push_public_key() to authenticated;

create or replace function public.push_post(p_body jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/push-send',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', public.push_secret()),
    body := p_body,
    timeout_milliseconds := 30000);
end $$;
revoke all on function public.push_post(jsonb) from public, anon, authenticated;

-- ---------- تسجيل جهاز المستخدم الحالي ----------
create or replace function public.push_subscribe(p_endpoint text, p_p256dh text, p_auth text, p_lang text default 'ar', p_test boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare sid bigint;
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  -- خدمات التنبيه المعروفة فقط، حتى لا يُستخدم الخادم للاتصال بعناوين أخرى
  if length(p_endpoint) > 2000 or length(p_p256dh) > 200 or length(p_auth) > 100
     or p_endpoint !~ '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*push\.services\.mozilla\.com|([a-z0-9-]+\.)*notify\.windows\.com)/' then
    raise exception 'NOT_ALLOWED';
  end if;
  insert into push_subscriptions (user_id, endpoint, p256dh, auth, lang)
  values (auth.uid(), p_endpoint, p_p256dh, p_auth, case when p_lang = 'en' then 'en' else 'ar' end)
  on conflict (endpoint) do update
    set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, lang = excluded.lang
  returning id into sid;
  if p_test then perform push_post(jsonb_build_object('test', sid)); end if;
end $$;
revoke all on function public.push_subscribe(text, text, text, text, boolean) from public, anon;
grant execute on function public.push_subscribe(text, text, text, text, boolean) to authenticated;

-- ---------- ما ترسله دالة الخادم ----------
create or replace function public.push_batch(p_ids bigint[])
returns table (sub_id bigint, endpoint text, p256dh text, auth text, lang text,
               notif_id bigint, title_ar text, title_en text, body text, link text)
language sql security definer set search_path = public as $$
  select s.id, s.endpoint, s.p256dh, s.auth, s.lang, n.id, n.title_ar, n.title_en, n.body, n.link
    from notifications n
    join profiles p on p.id = n.user_id and p.active
    join push_subscriptions s on s.user_id = n.user_id
   where n.id = any(p_ids) and n.read_at is null
$$;
revoke all on function public.push_batch(bigint[]) from public, anon, authenticated;
grant execute on function public.push_batch(bigint[]) to service_role;

-- ---------- كل تنبيه جديد يُرسل للأجهزة ----------
create or replace function public.notifications_push()
returns trigger language plpgsql security definer set search_path = public as $$
declare ids bigint[];
begin
  select array_agg(n.id) into ids from new_rows n
   where exists (select 1 from push_subscriptions s where s.user_id = n.user_id);
  if ids is not null then perform push_post(jsonb_build_object('ids', to_jsonb(ids))); end if;
  return null;
exception when others then
  raise warning 'notifications_push: %', sqlerrm;  -- تعذّر الإرسال لا يوقف الموافقة نفسها
  return null;
end $$;
revoke all on function public.notifications_push() from public, anon, authenticated;
drop trigger if exists trg_notifications_push on public.notifications;
create trigger trg_notifications_push after insert on public.notifications
  referencing new table as new_rows for each statement execute function public.notifications_push();

-- =====================================================================
--  وقت الدوام (بتوقيت الكويت)
--  weekend: أيام العطلة (1 = الاثنين … 5 = الجمعة، 6 = السبت، 7 = الأحد). holidays: تواريخ العطل الرسمية.
-- =====================================================================
insert into public.app_settings (key, value) values ('approval_reminders',
  '{"enabled": true, "start": "08:00", "end": "17:00", "weekend": [5], "holidays": []}')
on conflict (key) do nothing;

create or replace function public.in_work_hours(p_at timestamptz default now())
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select not (v -> 'weekend') @> to_jsonb(extract(isodow from k)::int)
                      and not (v -> 'holidays') @> to_jsonb(to_char(k, 'YYYY-MM-DD'))
                      and k::time >= (v ->> 'start')::time and k::time < (v ->> 'end')::time
                     from (select value v, p_at at time zone 'Asia/Kuwait' k from app_settings where key = 'approval_reminders') x), false)
$$;
revoke all on function public.in_work_hours(timestamptz) from public, anon, authenticated;

-- =====================================================================
--  من ينتظره الطلب الآن ومنذ متى (يستخدمها التذكير اليدوي والتلقائي)
-- =====================================================================
create or replace function public.pr_waiting(p_id bigint, p_exclude uuid default null)
returns table (number text, title_ar text, title_en text, link text, since timestamptz, targets uuid[])
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare r record; maint boolean; pkey text; prole text; step_ar text; step_en text;
begin
  select * into r from purchase_requests p where p.id = p_id;
  if not found then return; end if;
  maint := r.request_type is not distinct from 'maintenance';
  case r.status::text
    when 'submitted' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'بانتظار التسعير'; step_en := 'request waiting for pricing';
    when 'returned' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'مُعاد بانتظار التعديل'; step_en := 'returned request waiting for changes';
    when 'priced' then pkey := 'mprop'; prole := 'general_manager';
      step_ar := case when maint then 'بانتظار موافقة مسؤول قسم العقار' else 'بانتظار موافقتك' end;
      step_en := case when maint then 'request awaiting property department manager' else 'request awaiting your approval' end;
    when 'prop_approved' then
      if not maint then return; end if;
      pkey := 'mgm'; step_ar := 'بانتظار موافقتك'; step_en := 'request awaiting your approval';
    when 'gm_approved' then pkey := 'mfinance'; prole := 'finance';
      step_ar := 'بانتظار موافقة المالية'; step_en := 'request awaiting finance approval';
    when 'fin_approved' then pkey := 'mprice'; prole := 'purchasing';
      step_ar := 'بانتظار الاعتماد النهائي'; step_en := 'request awaiting final approval';
    else return;
  end case;

  number := r.number;
  title_ar := 'تذكير: ' || case when maint then 'طلب صيانة ' else 'طلب شراء ' end || step_ar;
  title_en := 'Reminder: ' || case when maint then 'maintenance ' else 'purchase ' end || step_en;
  link := case when maint then '#/mrequests/' else '#/requests/' end || p_id;
  select max(e.created_at) into since from purchase_request_events e
   where e.request_id = p_id and e.action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);

  select array_agg(p.id) into targets from profiles p
   where p.active and p.id is distinct from p_exclude
     and case when maint then p.role::text <> 'admin' and public.user_perm(p.id, pkey) else p.role::text = prole end;
  if targets is null then
    select array_agg(p.id) into targets from profiles p
     where p.active and p.role::text = 'admin' and p.id is distinct from p_exclude;
  end if;
  return next;
end $$;
revoke all on function public.pr_waiting(bigint, uuid) from public, anon, authenticated;

-- ---------- التذكير اليدوي: نفس السلوك السابق ----------
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; w record; days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  select * into w from pr_waiting(p_id, auth.uid());
  if not found then raise exception 'INVALID_STATUS'; end if;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;
  if w.targets is null then return 0; end if;

  days := floor(extract(epoch from now() - w.since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;
  select coalesce(full_name, '') into me from profiles where id = auth.uid();
  perform notify_users(w.targets, 'pr_remind', w.title_ar, w.title_en,
    w.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''), w.link);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);
  return coalesce(array_length(w.targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from anon, public;
grant execute on function public.pr_remind(bigint, text) to authenticated;

-- ---------- التذكير التلقائي ----------
-- كل يوم دوام الساعة 9 صباحاً و12 ظهراً: كل طلب ما زال ينتظر إجراءً يُذكَّر به صاحب المرحلة.
-- من عنده أكثر من طلب يصله تنبيه واحد يجمعها (المقاولات في تنبيه والصيانة في تنبيه، لأن لكل منهما صفحة).
create or replace function public.pr_remind_auto(p_now timestamptz default now())
returns integer language plpgsql security definer set search_path = public as $$
declare g record; sent int := 0;
begin
  if not coalesce((select (value ->> 'enabled')::boolean from app_settings where key = 'approval_reminders'), false)
     or not in_work_hours(p_now) then return 0; end if;
  for g in
    select u.uid, split_part(w.link, '/', 2) as page, count(*)::int as n,
           min(w.title_ar) as title_ar, min(w.title_en) as title_en, min(w.link) as link,
           string_agg(w.number || ' — ينتظر منذ ' || case when d.days < 1 then 'اليوم' when d.days = 1 then 'أمس' when d.days = 2 then 'يومين'
             when d.days <= 10 then d.days || ' أيام' else d.days || ' يوماً' end, '، ' order by w.since) as body
      from purchase_requests r
      cross join lateral pr_waiting(r.id) w
      cross join lateral (select (p_now at time zone 'Asia/Kuwait')::date - (w.since at time zone 'Asia/Kuwait')::date as days) d
      cross join lateral unnest(w.targets) as u(uid)
     where r.status::text in ('submitted', 'returned', 'priced', 'prop_approved', 'gm_approved', 'fin_approved')
       and (user_wh_ok(u.uid, r.warehouse_id) or r.requested_by = u.uid)  -- حساب القسيمة: طلبات قسيمته فقط
     group by 1, 2
  loop
    begin
      if g.n = 1 then
        perform notify_users(array[g.uid], 'pr_remind', g.title_ar, g.title_en, g.body || ' — تذكير تلقائي', g.link);
      else
        perform notify_users(array[g.uid], 'pr_remind',
          'تذكير: ' || case when g.n = 2 then 'طلبان' when g.n <= 10 then g.n || ' طلبات' else g.n || ' طلباً' end
            || case when g.page = 'mrequests' then ' صيانة' else '' end || ' بانتظار إجرائك',
          'Reminder: ' || g.n || case when g.page = 'mrequests' then ' maintenance' else '' end || ' requests awaiting your action',
          g.body, '#/' || g.page);
      end if;
      sent := sent + 1;
    exception when others then
      raise warning 'pr_remind_auto %: %', g.uid, sqlerrm;  -- موظف واحد لا يوقف الباقي
    end;
  end loop;
  return sent;
end $$;
revoke all on function public.pr_remind_auto(timestamptz) from public, anon, authenticated;

-- 06:00 و09:00 بالتوقيت العالمي = 9 صباحاً و12 ظهراً بتوقيت الكويت
select cron.unschedule('pr-remind-auto') where exists (select 1 from cron.job where jobname = 'pr-remind-auto');
select cron.schedule('pr-remind-auto', '0 6,9 * * *', 'select public.pr_remind_auto()');

--  موعد سداد الفاتورة — Invoice due date + reminder before it
--  موعد السداد يُسجَّل في خانات الدفع (طلب الشراء وأمر الشراء)، وينتقل من الطلب إلى أمره.
--  كل يوم الساعة 8 صباحاً بتوقيت الكويت يصل إشعار في الجرس عن كل فاتورة غير مدفوعة:
--    مرة قبل الموعد بثلاثة أيام، ومرة يوم الموعد.
--  يصل إلى المالية ومدير المشتريات ومدير النظام. تغيير الموعد يعيد التنبيه للموعد الجديد.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists due_date date;
alter table public.purchase_orders   add column if not exists due_date date;

-- التنبيهات المرسلة: يمنع تكرار نفس التنبيه لنفس الموعد
create table if not exists public.invoice_due_alerts (
  order_id bigint not null references public.purchase_orders(id) on delete cascade,
  due_date date   not null,
  stage    text   not null check (stage in ('soon', 'due')),
  sent_at  timestamptz not null default now(),
  primary key (order_id, due_date, stage)
);
alter table public.invoice_due_alerts enable row level security;   -- internal: no policies
revoke all on public.invoice_due_alerts from anon, authenticated;

-- نفس صلاحية تسجيل الدفع؛ الطلب وأمر الشراء الصادر منه يبقيان متطابقين
create or replace function public.set_due_date(p_kind text, p_id bigint, p_date date)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (has_perm('price') or has_perm('mprice') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    update purchase_requests set due_date = p_date where id = p_id;
    update purchase_orders set due_date = p_date
     where id = (select r.po_id from purchase_requests r where r.id = p_id);
  elsif p_kind = 'po' then
    update purchase_orders set due_date = p_date where id = p_id;
    update purchase_requests set due_date = p_date where po_id = p_id;
  else
    raise exception 'NOT_ALLOWED';
  end if;
end $$;
revoke execute on function public.set_due_date(text, bigint, date) from public, anon;
grant execute on function public.set_due_date(text, bigint, date) to authenticated;

-- أمر الشراء الصادر من طلب يأخذ موعد السداد (لنفس مورد الطلب فقط، مثل بيانات الدفع)
create or replace function public.po_inherit_due_date()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.request_id is not null and new.due_date is null then
    select r.due_date into new.due_date from purchase_requests r
     where r.id = new.request_id and (r.supplier_id is null or r.supplier_id = new.supplier_id);
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_due_date() from public, anon, authenticated;
drop trigger if exists trg_po_inherit_due_date on public.purchase_orders;
create trigger trg_po_inherit_due_date before insert on public.purchase_orders
  for each row execute function public.po_inherit_due_date();

-- إرسال تنبيهات اليوم؛ ترجع عدد الفواتير التي أُرسل عنها تنبيه
create or replace function public.invoice_due_notify()
returns int language plpgsql security definer set search_path = public as $$
declare
  o record; v_today date := (now() at time zone 'Asia/Kuwait')::date;
  d int; v_stage text; ar text; en text; left_txt text; sent int := 0;
begin
  for o in
    select p.id, p.number, p.invoice_no, p.due_date, coalesce(s.name, '') as supplier,
           coalesce((select sum(l.quantity * coalesce(l.unit_price, 0)) from purchase_order_lines l where l.order_id = p.id), 0)
             - coalesce(p.discount, 0)
             - coalesce((select sum(rl.quantity * coalesce(rl.unit_price, 0)) from purchase_returns r
                           join purchase_return_lines rl on rl.return_id = r.id where r.order_id = p.id), 0) as amount
      from purchase_orders p left join suppliers s on s.id = p.supplier_id
     where not p.paid and p.due_date <= v_today + 3 and p.status::text not in ('draft', 'cancelled')
     order by p.due_date, p.id
  loop
    d := o.due_date - v_today;
    v_stage := case when d > 0 then 'soon' else 'due' end;
    insert into invoice_due_alerts (order_id, due_date, stage) values (o.id, o.due_date, v_stage)
      on conflict do nothing;
    if not found then continue; end if;
    if d > 0 then
      ar := 'اقترب موعد سداد فاتورة'; en := 'Invoice payment due soon';
      left_txt := case d when 1 then 'غداً' when 2 then 'بعد يومين' else 'بعد ' || d || ' أيام' end;
    elsif d = 0 then
      ar := 'موعد سداد فاتورة اليوم'; en := 'Invoice payment due today'; left_txt := 'اليوم';
    else
      ar := 'فاتورة تجاوزت موعد السداد'; en := 'Invoice payment overdue'; left_txt := 'متأخرة';
    end if;
    perform notify_roles(array['admin', 'finance', 'purchasing'], null, 'invoice_due', ar, en,
      o.supplier || coalesce(' — فاتورة ' || nullif(o.invoice_no, ''), '') || ' — ' || o.number
        || ' — ' || to_char(o.amount, 'FM999,999,999,990.000') || ' د.ك'
        || ' — ' || to_char(o.due_date, 'DD/MM/YYYY') || ' (' || left_txt || ')',
      '#/orders/' || o.id);
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.invoice_due_notify() from public, anon, authenticated;

-- يومياً الساعة 8 صباحاً بتوقيت الكويت (05:00 UTC)
create extension if not exists pg_cron;
select cron.schedule('invoice-due-notify', '0 5 * * *', 'select public.invoice_due_notify()');

-- =====================================================================
--  النسخة اليومية بالإيميل مع صور الفواتير: كل يوم 8 صباحاً بتوقيت الكويت (05:00 UTC)
--  بدل النسخة الأسبوعية. كل يوم: ملف Excel بكل البيانات + الملفات الجديدة
--  (الفواتير، إثباتات الدفع، الكفالات، ملفات PDF). يوم الأحد: كل الملفات من جديد.
--  إذا كبر الحجم تُقسم الملفات على أكثر من رسالة.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- ما أُرسل من الملفات (etag يكشف تغيّر محتوى الملف). لا وصول لأي مستخدم.
create table if not exists public.backup_files (
  path    text primary key,
  etag    text,
  sent_at timestamptz not null default now()
);
alter table public.backup_files enable row level security;
revoke all on public.backup_files from anon, authenticated;
grant select, insert, update on public.backup_files to service_role;

-- كل ملفات الحاوية الخاصة invoices باسم واضح ورقم المستند
create or replace function public.backup_file_list()
returns jsonb language sql stable security definer set search_path = public as $$
  with o as (
    select name path, metadata ->> 'eTag' etag, coalesce((metadata ->> 'size')::bigint, 0) size, created_at,
           regexp_replace(name, '^.*/', '') base,
           case when name like 'proof/%' then 'proof/' || split_part(name, '/', 2) else split_part(name, '/', 1) end k,
           case when name like 'proof/%' then split_part(name, '/', 3) else split_part(name, '/', 2) end ref
    from storage.objects where bucket_id = 'invoices' and metadata is not null
  ), x as (
    select o.*,
      case k when 'pr' then 'فواتير طلبات الشراء' when 'po' then 'فواتير أوامر الشراء'
             when 'proof/pr' then 'إثبات الدفع' when 'proof/po' then 'إثبات الدفع' when 'proof/sup' then 'إثبات رصيد الموردين'
             when 'warranty' then 'الكفالات' when 'po_pdf' then 'ملفات أوامر الشراء' when 'rfq_pdf' then 'ملفات عروض السعر'
             else 'أخرى' end kind,
      coalesce(case
        when k in ('pr', 'proof/pr') then (select p.number || coalesce(' (' || po.number || ')', '') from purchase_requests p left join purchase_orders po on po.id = p.po_id where p.id::text = ref)
        when k in ('po', 'proof/po', 'po_pdf') then (select number from purchase_orders where id::text = ref)
        when k = 'rfq_pdf' then (select number from rfqs where id::text = ref)
        when k = 'proof/sup' then (select name from suppliers where id::text = ref)
      end, ref) doc
    from o
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'path', x.path, 'etag', x.etag, 'size', x.size, 'kind', x.kind, 'doc', x.doc, 'date', bk_ts(x.created_at),
      'file', x.kind || '/' || regexp_replace(x.doc, '[\\/:*?"<>|]', '-', 'g') || ' - ' || x.ref || '_' || x.base,
      'sent_at', case when f.etag is not distinct from x.etag then f.sent_at end) order by x.created_at, x.path), '[]')
  from x left join backup_files f on f.path = x.path;
$$;
revoke execute on function public.backup_file_list() from anon, authenticated, public;
grant execute on function public.backup_file_list() to service_role;

-- تسجيل ما وصل فعلاً لخدمة الإيميل
create or replace function public.backup_mark_files(p_files jsonb)
returns void language sql security definer set search_path = public as $$
  insert into backup_files (path, etag, sent_at)
  select f ->> 'path', f ->> 'etag', now() from jsonb_array_elements(p_files) f
  on conflict (path) do update set etag = excluded.etag, sent_at = excluded.sent_at;
$$;
revoke execute on function public.backup_mark_files(jsonb) from anon, authenticated, public;
grant execute on function public.backup_mark_files(jsonb) to service_role;

-- استدعاء الدالة السحابية (p_body فارغ = بداية نسخة، وإلا فهو الجزء التالي من نفس النسخة)
create or replace function public.run_daily_backup(p_body jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  s text;
  rid bigint;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'backup_cron_secret';
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/weekly-backup',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-backup-secret', s),
    body := p_body,
    timeout_milliseconds := 120000
  ) into rid;
  return rid;
end $$;
revoke execute on function public.run_daily_backup(jsonb) from anon, authenticated, public;
grant execute on function public.run_daily_backup(jsonb) to service_role;

-- الجدولة: يومياً بدل الأسبوعية
select cron.unschedule(jobid) from cron.job where jobname = 'weekly-backup';
select cron.schedule('daily-backup', '0 5 * * *', 'select public.run_daily_backup()');

-- =====================================================================
--  ميزانية القسيمة (اختيارية) وتنبيه قبل تجاوزها
--  • مدير النظام وحده يحدد المبلغ أو يغيّره أو يزيله.
--  • المصروف = صافي أوامر الشراء (بعد الخصم، بدون المسودة والملغاة) كما في صفحة القسيمة.
--  • تنبيه عند وصول المصروف إلى 80٪ من الميزانية، وعند تجاوزها،
--    وعند تسعير طلب شراء سيجعل المصروف يتجاوز الميزانية (قبل الشراء).
--  • التنبيه لا يمنع أي عملية: أي خطأ فيه لا يوقف حفظ الأمر أو الطلب.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.building_budgets (
  building_id  bigint primary key references public.buildings(id) on delete cascade,
  amount       numeric(14,3) not null check (amount > 0),
  alert_level  int not null default 0,          -- آخر تنبيه أُرسل: 0 لا شيء، 80 اقتراب، 100 تجاوز
  updated_by   uuid references public.profiles(id) on delete set null,
  updated_at   timestamptz not null default now()
);
alter table public.building_budgets enable row level security;
drop policy if exists "budget_read" on public.building_budgets;
create policy "budget_read" on public.building_budgets for select to authenticated
  using (public.my_role() is not null and public.has_perm('view_orders') and public.bld_ok(building_id));
-- الكتابة عبر الدالة set_building_budget فقط
revoke all on public.building_budgets from anon, authenticated;
grant select on public.building_budgets to authenticated;

-- مصروف القسيمة (مخزن القسيمة)
create or replace function public.building_spent(p_wh bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - o.discount), 0)
    from purchase_orders o
   where o.warehouse_id = p_wh and o.status not in ('draft', 'cancelled')
$$;

create or replace function public.budget_money(p numeric)
returns text language sql immutable set search_path = public as $$
  select to_char(coalesce(p, 0), 'FM999,999,999,990.000') || ' د.ك'
$$;

-- من يصله التنبيه: أصحاب الأدوار المحددة، بشرط أن يحق لهم رؤية أوامر الشراء وهذه القسيمة
create or replace function public.budget_targets(p_wh bigint, p_roles text[], p_exclude uuid)
returns uuid[] language sql stable security definer set search_path = public as $$
  select array_agg(id) from profiles
   where active and role::text = any(p_roles) and id is distinct from p_exclude
     and user_perm(id, 'view_orders') and user_wh_ok(id, p_wh)
$$;

-- مقارنة المصروف بالميزانية وإرسال التنبيه مرة واحدة لكل مستوى
create or replace function public.budget_check(p_wh bigint, p_exclude uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare b record; spent numeric; lvl int; targets uuid[];
begin
  select g.building_id, g.amount, g.alert_level, x.code, x.name_ar into b
    from building_budgets g join buildings x on x.id = g.building_id
   where x.warehouse_id = p_wh for update of g;
  if not found then return; end if;
  spent := building_spent(p_wh);
  lvl := case when spent > b.amount then 100 when spent >= b.amount * 0.8 then 80 else 0 end;
  if lvl = b.alert_level then return; end if;
  update building_budgets set alert_level = lvl where building_id = b.building_id;
  if lvl < b.alert_level then return; end if;
  targets := budget_targets(p_wh, array['admin', 'general_manager', 'purchasing', 'maint_purchasing'], p_exclude);
  if targets is null then return; end if;
  if lvl = 100 then
    perform notify_users(targets, 'budget_over', 'تجاوزت القسيمة ميزانيتها', 'Plot is over its budget',
      b.code || ' — ' || b.name_ar || ' — المصروف ' || budget_money(spent) || ' من ' || budget_money(b.amount)
        || ' — الزيادة ' || budget_money(spent - b.amount), '#/buildings/' || b.building_id);
  else
    perform notify_users(targets, 'budget_near', 'اقتربت القسيمة من حد ميزانيتها', 'Plot is close to its budget',
      b.code || ' — ' || b.name_ar || ' — المصروف ' || budget_money(spent) || ' من ' || budget_money(b.amount)
        || ' (' || floor(spent * 100 / b.amount) || '٪) — المتبقي ' || budget_money(b.amount - spent), '#/buildings/' || b.building_id);
  end if;
end $$;

-- أي تغيير في أوامر الشراء: الفحص في نهاية العملية، بعد حفظ البنود والخصم
create or replace function public.budget_po_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare wh bigint;
begin
  begin
    if tg_table_name = 'purchase_order_lines' then
      select warehouse_id into wh from purchase_orders
       where id = case when tg_op = 'DELETE' then old.order_id else new.order_id end;
      if wh is not null then perform budget_check(wh); end if;
    else
      if tg_op <> 'INSERT' then perform budget_check(old.warehouse_id); end if;
      if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.warehouse_id is distinct from old.warehouse_id) then
        perform budget_check(new.warehouse_id);
      end if;
    end if;
  exception when others then
    raise warning 'budget_po_check: %', sqlerrm;   -- التنبيه لا يمنع الشراء
  end;
  return null;
end $$;
drop trigger if exists trg_budget_po on public.purchase_orders;
create constraint trigger trg_budget_po after insert or delete or update of status, discount, warehouse_id on public.purchase_orders
  deferrable initially deferred for each row execute function public.budget_po_check();
drop trigger if exists trg_budget_pol on public.purchase_order_lines;
create constraint trigger trg_budget_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.budget_po_check();

-- عند تسعير طلب شراء: تنبيه المدير العام ومدير النظام إن كان سيتجاوز الميزانية
create or replace function public.budget_pr_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record; b record; net numeric; spent numeric; targets uuid[];
begin
  begin
    select id, number, warehouse_id, request_type, discount into pr from purchase_requests where id = new.request_id;
    select g.amount, x.code, x.name_ar into b
      from building_budgets g join buildings x on x.id = g.building_id where x.warehouse_id = pr.warehouse_id;
    if not found then return null; end if;
    select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(pr.discount, 0) into net
      from purchase_request_lines where request_id = pr.id;
    spent := building_spent(pr.warehouse_id);
    if spent + net <= b.amount then return null; end if;
    targets := budget_targets(pr.warehouse_id, array['admin', 'general_manager'], new.user_id);
    if targets is null then return null; end if;
    perform notify_users(targets, 'budget_pr', 'طلب شراء سيتجاوز ميزانية القسيمة', 'Purchase request would exceed the plot budget',
      pr.number || ' — ' || b.code || ' — ' || b.name_ar || ' — قيمة الطلب ' || budget_money(net)
        || case when spent > b.amount then ' — الميزانية متجاوزة بـ ' || budget_money(spent - b.amount)
                else ' — المتبقي من الميزانية ' || budget_money(b.amount - spent) end,
      case when pr.request_type is not distinct from 'maintenance' then '#/mrequests/' else '#/requests/' end || pr.id);
  exception when others then
    raise warning 'budget_pr_check: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists trg_budget_pr on public.purchase_request_events;
create trigger trg_budget_pr after insert on public.purchase_request_events
  for each row when (new.action = 'price') execute function public.budget_pr_check();

-- تحديد الميزانية أو تغييرها أو إزالتها (مبلغ فارغ = بدون ميزانية): مدير النظام فقط
create or replace function public.set_building_budget(p_building bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare b record; old_amount numeric; v numeric := round(p_amount, 3); uname text;
begin
  if my_role() is distinct from 'admin' then raise exception 'NOT_ALLOWED'; end if;
  select id, code, name_ar, warehouse_id into b from buildings where id = p_building;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if v is not null and v <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  select amount into old_amount from building_budgets where building_id = p_building for update;
  if v is not distinct from old_amount then return; end if;
  if v is null then
    delete from building_budgets where building_id = p_building;
  else
    insert into building_budgets (building_id, amount, updated_by) values (p_building, v, auth.uid())
    on conflict (building_id) do update
      set amount = excluded.amount, alert_level = 0, updated_by = excluded.updated_by, updated_at = now();
    -- إن كان المصروف الحالي قريباً من المبلغ الجديد أو أعلى منه يُنبَّه الباقون فوراً
    perform budget_check(b.warehouse_id, auth.uid());
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname,
          case when old_amount is null then 'insert' when v is null then 'delete' else 'update' end,
          'building_budgets', p_building::text, left(b.code || ' ' || b.name_ar, 200),
          case when old_amount is not null and v is not null then array['budget'] end,
          case when old_amount is not null then jsonb_build_object('budget', old_amount) end,
          case when v is not null then jsonb_build_object('budget', v) end);
end $$;

revoke execute on function public.building_spent(bigint) from public, anon, authenticated;
revoke execute on function public.budget_money(numeric) from public, anon, authenticated;
revoke execute on function public.budget_targets(bigint, text[], uuid) from public, anon, authenticated;
revoke execute on function public.budget_check(bigint, uuid) from public, anon, authenticated;
revoke execute on function public.budget_po_check() from public, anon, authenticated;
revoke execute on function public.budget_pr_check() from public, anon, authenticated;
revoke execute on function public.set_building_budget(bigint, numeric) from public, anon;
grant execute on function public.set_building_budget(bigint, numeric) to authenticated;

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

-- =====================================================================
--  منع قراءة أوامر الشراء وملفاتها من قاعدة البيانات لمن أُخفيت عنه
--  • كان إخفاء صفحة أوامر الشراء يخفيها من الشاشة فقط؛ الآن تمنعها قاعدة البيانات أيضاً:
--    الأوامر وبنودها والمرتجعات وملفات الفواتير وإثباتات الدفع.
--  • يقرأها: من له صفحة أوامر الشراء، أو عمله يحتاجها (التسعير، إصدار الأوامر، حسابات
--    الموردين)، أو أُعطي تقريراً مبنياً عليها.
--  • مقدم الطلب يبقى يفتح ملفات طلبه هو، كما في صفحة طلبه.
--  • دوال ربط GRG والتنبيهات والميزانية والنسخ الاحتياطي لا تتأثر.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.can_read_po()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (
       has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance()
    or (has_perm('view_reports') and (
            has_perm('view_rep_item') or has_perm('view_rep_consumption') or has_perm('view_rep_units')
         or has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_returns')
         or has_perm('view_rep_transport') or has_perm('view_rep_monthly'))))
$$;
revoke execute on function public.can_read_po() from public, anon;
grant execute on function public.can_read_po() to authenticated;

drop policy if exists "read_all" on public.purchase_orders;
create policy "read_all" on public.purchase_orders for select to authenticated
  using ((select public.can_read_po()) and public.wh_ok(warehouse_id));
drop policy if exists "read_all" on public.purchase_returns;
create policy "read_all" on public.purchase_returns for select to authenticated
  using ((select public.can_read_po()) and public.wh_ok(warehouse_id));
-- البنود (purchase_order_lines, purchase_return_lines) تتبع الأمر والمرتجع في قواعدها الحالية

-- هل الملف مرفق بطلب شراء يحق للحساب رؤيته؟ (نفس شرط رؤية الطلب)
create or replace function public.pr_file_ok(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from purchase_requests r
     where (r.invoice_path = p_name or r.proof_path = p_name
            or r.invoice_files @> jsonb_build_array(jsonb_build_object('path', p_name))
            or r.proof_files @> jsonb_build_array(jsonb_build_object('path', p_name)))
       and can_see_pr(r.requested_by, r.request_type)
       and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid()))
$$;
revoke execute on function public.pr_file_ok(text) from public, anon;
grant execute on function public.pr_file_ok(text) to authenticated;

drop policy if exists "invoices_read" on storage.objects;
create policy "invoices_read" on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.my_role() is not null and case
    when name like 'proof/sup/%' then public.can_supplier_balance()
    when name like 'po/%' or name like 'po\_pdf/%' or name like 'pr/%' or name like 'proof/%'
      then (select public.can_read_po()) or public.pr_file_ok(name)
    else true end);

-- أسعار الشراء لكل صنف (آخر/أعلى/أقل/متوسط) تبقى تظهر في صفحة الأصناف والتسعير كما كانت
create or replace function public.item_price_stats()
returns table (item_id bigint, purchases bigint, last_price numeric, last_date date, last_supplier text, last_po text,
               max_price numeric, min_price numeric, avg_price numeric)
language sql stable security definer set search_path = public as $$
  with p as (
    select l.item_id, l.unit_price, o.order_date, o.created_at, o.number, s.name as supplier_name
      from purchase_order_lines l
      join purchase_orders o on o.id = l.order_id
      left join suppliers s on s.id = o.supplier_id
     where my_role() is not null and wh_ok(o.warehouse_id)
       and o.status not in ('draft', 'cancelled') and l.unit_price > 0)
  select p.item_id, count(*),
         (array_agg(p.unit_price order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.order_date order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.supplier_name order by p.order_date desc, p.created_at desc))[1],
         (array_agg(p.number order by p.order_date desc, p.created_at desc))[1],
         max(p.unit_price), min(p.unit_price), round(avg(p.unit_price), 3)
    from p group by p.item_id
$$;
revoke execute on function public.item_price_stats() from public, anon;
grant execute on function public.item_price_stats() to authenticated;
create or replace view public.v_item_price_stats with (security_invoker = true) as
  select item_id, purchases, last_price, last_date, last_supplier, last_po, max_price, min_price, avg_price
    from public.item_price_stats();

-- مجموع مصروف القسائم ووحداتها لصفحة القسائم: مجاميع فقط بدون تفاصيل الأوامر
create or replace function public.plot_spending()
returns table (warehouse_id bigint, unit_id bigint, orders bigint, spent numeric)
language sql stable security definer set search_path = public as $$
  select o.warehouse_id, o.unit_id, count(*),
         sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - coalesce(o.discount, 0))
    from purchase_orders o
   where (has_perm('view_buildings') or can_read_po()) and wh_ok(o.warehouse_id) and o.status not in ('draft', 'cancelled')
   group by o.warehouse_id, o.unit_id
$$;
revoke execute on function public.plot_spending() from public, anon;
grant execute on function public.plot_spending() to authenticated;

-- =====================================================================
--  ربط GRG: طلبات الصيانة في قائمة الموافقات
--  • costing_pr_inbox: كانت تستثني طلبات الصيانة؛ الآن تعرضها لصاحب المرحلة حسب صلاحيات الصيانة:
--    مسؤول قسم العقار (priced) ← المدير العام (prop_approved) ← المالية (gm_approved) ← الاعتماد النهائي (fin_approved)
--  • costing_pr_action: تقبل قرارات مسؤول قسم العقار prop_approve / prop_return / prop_reject
--  • costing_whoami: تضيف صلاحيات الصيانة إلى perms
--  طلبات المقاولات كما هي. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.costing_pr_inbox(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return coalesce((
    select jsonb_agg(x order by x ->> 'created_at') from (
      select jsonb_build_object(
        'id', r.id, 'number', r.number, 'status', r.status, 'created_at', r.created_at, 'needed_by', r.needed_by,
        'building', coalesce(b.name_ar, w.name_ar), 'unit', bu.unit_no, 'supplier', s.name,
        'requested_by', coalesce(pq.full_name, pq.email), 'type', r.request_type,
        'notes', r.notes, 'last_comment', r.last_comment,
        'total', (select round(sum(l.quantity * coalesce(l.unit_price, 0)), 3) from public.purchase_request_lines l where l.request_id = r.id),
        'lines', (select jsonb_agg(jsonb_build_object('item', i.name_ar, 'qty', l.quantity, 'unit', coalesce(l.unit, i.unit),
                    'price', l.unit_price, 'note', l.note) order by l.id)
                    from public.purchase_request_lines l join public.items i on i.id = l.item_id where l.request_id = r.id),
        'history', (select jsonb_agg(jsonb_build_object('action', e.action, 'by', coalesce(pe.full_name, pe.email), 'at', e.created_at, 'comment', e.comment) order by e.id)
                    from public.purchase_request_events e left join public.profiles pe on pe.id = e.user_id where e.request_id = r.id),
        'actions', case
          when r.status::text = 'priced' and r.request_type is not distinct from 'maintenance'
            then to_jsonb(array['prop_approve', 'prop_return', 'prop_reject'])
          when r.status::text in ('priced', 'prop_approved') then to_jsonb(array['gm_approve', 'gm_return', 'gm_reject'])
          when r.status::text = 'gm_approved' then to_jsonb(array['fin_approve', 'fin_return', 'fin_reject'])
          when r.status::text = 'fin_approved' then to_jsonb(array['final_approve']) end
      ) as x
      from public.purchase_requests r
      left join public.warehouses w on w.id = r.warehouse_id
      left join public.buildings b on b.warehouse_id = r.warehouse_id
      left join public.building_units bu on bu.id = r.unit_id
      left join public.suppliers s on s.id = r.supplier_id
      left join public.profiles pq on pq.id = r.requested_by
      where public.can_see_pr(r.requested_by, r.request_type) and (public.wh_ok(r.warehouse_id) or r.requested_by = v)
        and case when r.request_type is not distinct from 'maintenance' then
               (r.status::text = 'priced' and has_perm('mprop'))
            or (r.status::text = 'prop_approved' and has_perm('mgm'))
            or (r.status::text = 'gm_approved' and has_perm('mfinance'))
            or (r.status::text = 'fin_approved' and has_perm('mprice'))
          else (r.status::text = 'priced' and has_perm('gm'))
            or (r.status::text = 'gm_approved' and has_perm('finance'))
            or (r.status::text = 'fin_approved' and has_perm('price')) end
    ) q), '[]'::jsonb);
end $$;

create or replace function public.costing_pr_action(p_token text, p_email text, p_id bigint, p_action text, p_comment text default null, p_mobile text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile); po bigint;
begin
  if p_action not in ('prop_approve', 'prop_return', 'prop_reject', 'gm_approve', 'gm_return', 'gm_reject',
                      'fin_approve', 'fin_return', 'fin_reject', 'final_approve') then
    raise exception 'INVALID_ACTION';
  end if;
  if not exists (select 1 from public.purchase_requests r where r.id = p_id
                 and public.can_see_pr(r.requested_by, r.request_type) and (public.wh_ok(r.warehouse_id) or r.requested_by = v)) then
    raise exception 'NOT_ALLOWED';
  end if;
  po := public.pr_action(p_id, p_action, p_comment);
  return jsonb_build_object('ok', true, 'status', (select status from public.purchase_requests where id = p_id),
    'po', (select number from public.purchase_orders where id = po));
end $$;

create or replace function public.costing_whoami(p_token text, p_email text, p_mobile text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v uuid := public.costing_as(p_token, p_email, p_mobile);
begin
  return (select jsonb_build_object('name', coalesce(p.full_name, p.email), 'role', p.role,
            'gm', has_perm('gm'), 'finance', has_perm('finance'), 'price', has_perm('price'),
            'pr', has_perm('pr'), 'receive', has_perm('receive'), 'move', has_perm('move'),
            'perms', (select jsonb_object_agg(k, has_perm(k)) from unnest(array[
              'view_dashboard', 'view_stock', 'view_movements', 'view_buildings', 'view_items', 'view_categories', 'view_warehouses',
              'view_requests', 'view_mrequests', 'view_orders', 'view_suppliers', 'view_reports',
              'view_rep_valuation', 'view_rep_low', 'view_rep_consumption', 'view_rep_units', 'view_rep_movements',
              'view_rep_purchases', 'view_rep_payments', 'view_rep_returns', 'view_rep_suppliers',
              'pr', 'pr_store', 'see_all_pr', 'rfq', 'price', 'gm', 'finance', 'po', 'approve',
              'mpr', 'see_all_mpr', 'mprice', 'mprop', 'mgm', 'mfinance',
              'receive', 'move', 'warehouses', 'buildings', 'items', 'categories', 'suppliers', 'delete']) k),
            'building_ids', to_jsonb(coalesce(p.building_ids, '{}')))
          from public.profiles p where p.id = v);
end $$;

-- =====================================================================
--  ترقيم مستقل لكل نوع من طلبات الشراء
--    الصيانة:   MNT-سنة-00001  (تسلسل خاص يبدأ من 1)
--    المقاولات: CONT-سنة-00001 (تسلسل خاص يبدأ من 1)
--  يسري على الطلبات الجديدة فقط، والطلبات القديمة تبقى بأرقامها PR كما هي.
--  أوامر الشراء PO وعروض الأسعار RFQ لا تتغير.
--  لا يحذف أي بيانات. يمكن تشغيله أكثر من مرة.
-- =====================================================================

-- الرقم التالي لنوع الطلب = أكبر رقم موجود لنفس النوع في نفس السنة + 1
create or replace function public.next_pr_number(p_type text)
returns text language plpgsql security definer set search_path = public as $$
declare n bigint; yr text := to_char(now(), 'YYYY');
        maint boolean := p_type is not distinct from 'maintenance';
begin
  -- قفل لمنع رقمين متطابقين عند إنشاء طلبين في نفس اللحظة
  perform pg_advisory_xact_lock(hashtext('pr_number'));
  select coalesce(max(substring(number from '-(\d+)$')::bigint), 0) + 1 into n
    from public.purchase_requests
   where number ~ (case when maint then '^MNT-' else '^CONT-' end || yr || '-\d+$');
  return case when maint then 'MNT-' else 'CONT-' end || yr || '-' || lpad(n::text, 5, '0');
end $$;
revoke execute on function public.next_pr_number(text) from public, anon, authenticated;

create or replace function public.set_doc_number()
returns trigger language plpgsql security definer set search_path = public as $$
declare n bigint;
begin
  if new.number is null then
    if TG_ARGV[0] = 'PR' then
      new.number := public.next_pr_number(new.request_type);
      return new;
    elsif TG_ARGV[0] = 'PO' then
      n := nextval('public.po_number_seq');
    else
      n := new.id;
    end if;
    new.number := TG_ARGV[0] || '-' || to_char(now(), 'YYYY') || '-' || lpad(n::text, 5, '0');
  end if;
  return new;
end $$;
revoke execute on function public.set_doc_number() from public, anon, authenticated;

-- إذا غُيّر نوع الطلب بين صيانة ومقاولات يأخذ رقماً من تسلسل نوعه الجديد، ويتحدّث نص إشعاراته.
-- الطلبات القديمة (PR) لا يتغير رقمها أبداً.
-- (يعمل بعد trg_guard_pr_update حسب ترتيب الأسماء، فلا يتأثر منع تغيير الرقم يدوياً)
create or replace function public.pr_renumber_on_type()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.number ~ '^(MNT|CONT)-'
     and (new.request_type is not distinct from 'maintenance') <> (old.request_type is not distinct from 'maintenance') then
    new.number := public.next_pr_number(new.request_type);
    update public.notifications set body = replace(body, old.number, new.number)
     where (link in ('#/requests/' || new.id, '#/mrequests/' || new.id)
            or link in (select '#/orders/' || o.id from public.purchase_orders o where o.request_id = new.id))
       and body like '%' || old.number || '%';
  end if;
  return new;
end $$;
revoke execute on function public.pr_renumber_on_type() from public, anon, authenticated;
drop trigger if exists trg_pr_renumber on public.purchase_requests;
create trigger trg_pr_renumber before update of request_type on public.purchase_requests
  for each row execute function public.pr_renumber_on_type();

-- =====================================================================
--  السعر قبل التفاوض (اختياري) لكل بند عند تسعير طلب الشراء
--  • list_price على بنود الطلب، وينتقل تلقائياً إلى بنود أمر الشراء عند إصداره.
--  • إذا عدّله المدير بعد صدور الأمر يتحدّث في الأمر أيضاً.
--  • منه يُحسب التوفير في تقرير أداء المشتريات. لا يغيّر أي سعر أو مجموع.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_request_lines add column if not exists list_price numeric(14,3) check (list_price >= 0);
alter table public.purchase_order_lines   add column if not exists list_price numeric(14,3) check (list_price >= 0);

-- عند إصدار أمر الشراء: يأخذ البند السعر قبل التفاوض من بند الطلب المطابق
create or replace function public.po_line_list_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.list_price is null then
    select l.list_price into new.list_price
      from purchase_orders o
      join purchase_requests r on r.id = o.request_id
      join purchase_request_lines l on l.request_id = r.id
     where o.id = new.order_id and l.item_id = new.item_id and l.quantity = new.quantity and l.unit_price = new.unit_price
       and coalesce(l.supplier_id, r.supplier_id) = o.supplier_id and l.list_price is not null
     order by l.id limit 1;
  end if;
  return new;
end $$;
revoke execute on function public.po_line_list_price() from public, anon, authenticated;
drop trigger if exists trg_po_line_list_price on public.purchase_order_lines;
create trigger trg_po_line_list_price before insert on public.purchase_order_lines
  for each row execute function public.po_line_list_price();

-- تعديل المدير للطلب بعد صدور الأمر
create or replace function public.pr_line_list_price()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update purchase_order_lines pl set list_price = new.list_price
    from purchase_orders o join purchase_requests r on r.id = o.request_id
   where o.request_id = new.request_id and pl.order_id = o.id
     and pl.item_id = new.item_id and pl.quantity = new.quantity and pl.unit_price = new.unit_price
     and coalesce(new.supplier_id, r.supplier_id) = o.supplier_id
     and pl.list_price is distinct from new.list_price;
  return null;
end $$;
revoke execute on function public.pr_line_list_price() from public, anon, authenticated;
drop trigger if exists trg_pr_line_list_price on public.purchase_request_lines;
create trigger trg_pr_line_list_price after insert or update of list_price on public.purchase_request_lines
  for each row execute function public.pr_line_list_price();

-- تعديل المدير للطلب يحفظ السعر قبل التفاوض (تعديل الدالة الموجودة في مكانها)
do $do$
declare
  d text := pg_get_functiondef('public.admin_update_pr(bigint,jsonb,jsonb)'::regprocedure);
  o text[] := array[
    'unit_price, supplier_id)', 'unit_price, supplier_id, list_price)',
    $q$nullif(l->>'supplier_id', '')::bigint$q$, $q$nullif(l->>'supplier_id', '')::bigint, nullif(l->>'list_price', '')::numeric$q$
  ];
  i int;
begin
  if position('list_price' in d) > 0 then return; end if;
  for i in 1 .. array_length(o, 1) by 2 loop
    if (length(d) - length(replace(d, o[i], ''))) <> length(o[i]) then
      raise exception 'admin_update_pr: لم يُعثر على الموضع %', i;
    end if;
    d := replace(d, o[i], o[i + 1]);
  end loop;
  execute d;
end $do$;

-- =====================================================================
--  طلب عرض سعر: رابط لكل مورد يكتب فيه أسعاره بنفسه، بدون حساب
--  • لكل مورد في كل طلب رابط سري خاص (244 بت عشوائية) محفوظ في جدول لا يقرؤه إلا من له صلاحية "rfq".
--  • الزائر (anon) لا يصل إلى أي جدول. له دالتان فقط: عرض أصناف طلبه، وإرسال أسعاره.
--    لا يرى أسعار غيره ولا أسماءهم ولا المخزن أو الملاحظات أو الأسعار السابقة.
--  • الرابط يتوقف عند إغلاق الطلب، أو بعد آخر موعد للرد، أو عند حذف المورد من الطلب.
--  • اختيار العرض يحوّله إلى طلب شراء في عملية واحدة، والفرق عن أغلى عرض يدخل في «كم وفّرنا».
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.rfq_links (
  rfq_supplier_id  bigint primary key references public.rfq_suppliers(id) on delete cascade,
  token            text not null unique,
  created_by       uuid references public.profiles(id) on delete set null,
  created_at       timestamptz not null default now(),
  opened_at        timestamptz,
  submits          integer not null default 0
);
alter table public.rfq_links enable row level security;
revoke all on public.rfq_links from anon, authenticated, public;
grant select on public.rfq_links to authenticated;
drop policy if exists "rfq_links_read" on public.rfq_links;
create policy "rfq_links_read" on public.rfq_links for select to authenticated
  using (public.has_perm('rfq') and exists (select 1 from public.rfq_suppliers s join public.rfqs q on q.id = s.rfq_id where s.id = rfq_supplier_id));

-- رابط المورد: يُنشأ أول مرة، ثم يرجع نفسه
create or replace function public.rfq_link_make(p_rfq_supplier bigint)
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; r record;
begin
  if not has_perm('rfq') then raise exception 'NOT_ALLOWED'; end if;
  select q.status, q.needed_by into r from rfq_suppliers s join rfqs q on q.id = s.rfq_id
   where s.id = p_rfq_supplier and (wh_ok(q.warehouse_id) or q.created_by = auth.uid());
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  insert into rfq_links (rfq_supplier_id, token, created_by)
  values (p_rfq_supplier, replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), auth.uid())
  on conflict (rfq_supplier_id) do nothing;
  select token into v_token from rfq_links where rfq_supplier_id = p_rfq_supplier;
  return v_token;
end $$;

-- المورد: عرض أصناف طلبه (بدون حساب)
create or replace function public.rfq_quote_open(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if p_token is null or length(p_token) <> 64 then return jsonb_build_object('state', 'invalid'); end if;
  select s.id, s.rfq_id, s.delivery_days, s.quote_notes, s.quoted_at, q.number, q.status, q.needed_by, p.name into r
    from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id
    join rfqs q on q.id = s.rfq_id join suppliers p on p.id = s.supplier_id
   where k.token = p_token;
  if not found then return jsonb_build_object('state', 'invalid'); end if;
  if r.status <> 'open' then return jsonb_build_object('state', 'closed'); end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then return jsonb_build_object('state', 'expired'); end if;
  update rfq_links set opened_at = now() where token = p_token and opened_at is null;
  return jsonb_build_object(
    'state', 'open', 'number', r.number, 'supplier', r.name, 'reply_by', r.needed_by,
    'days', r.delivery_days, 'notes', r.quote_notes,
    'lines', (select jsonb_agg(jsonb_build_object('id', l.id, 'name_ar', i.name_ar, 'name_en', i.name_en, 'qty', l.quantity,
                                                  'unit', coalesce(l.unit, i.unit), 'price', qq.unit_price) order by l.id)
                from rfq_lines l join items i on i.id = l.item_id
                left join rfq_quotes qq on qq.rfq_line_id = l.id and qq.rfq_supplier_id = r.id
               where l.rfq_id = r.rfq_id));
end $$;

-- المورد: إرسال الأسعار أو تعديلها ما دام الرابط مفتوحاً. p_prices = {"رقم البند": السعر}
create or replace function public.rfq_quote_submit(p_token text, p_prices jsonb, p_days integer default null, p_notes text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_rfq bigint; v_note text := nullif(left(trim(p_notes), 500), ''); v_n int; v_who uuid[]; v_total numeric;
begin
  if p_token is null or length(p_token) <> 64 then raise exception 'RFQ_LINK_INVALID'; end if;
  if jsonb_typeof(p_prices) is distinct from 'object' then raise exception 'RFQ_BAD_PRICES'; end if;
  select s.rfq_id into v_rfq from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id where k.token = p_token;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  -- يمنع التعارض مع اختيار الفائز في اللحظة نفسها
  perform 1 from rfqs where id = v_rfq for share;
  select s.id, s.quoted_at, k.submits, k.created_by, q.id as rfq, q.number, q.status, q.needed_by, p.name into r
    from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id
    join rfqs q on q.id = s.rfq_id join suppliers p on p.id = s.supplier_id
   where k.token = p_token for update of k, s;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  if r.submits >= 50 then raise exception 'RFQ_TOO_MANY'; end if;
  if p_days < 0 or p_days > 365 then raise exception 'RFQ_BAD_PRICES'; end if;

  select count(*) into v_n from jsonb_object_keys(p_prices);
  if v_n = 0
     or exists (select 1 from jsonb_each(p_prices) e where jsonb_typeof(e.value) <> 'number')
     or exists (select 1 from jsonb_each_text(p_prices) e where round(e.value::numeric, 3) not between 0.001 and 9999999)
     or exists (select 1 from jsonb_object_keys(p_prices) k
                 where not exists (select 1 from rfq_lines l where l.rfq_id = r.rfq and l.id::text = k)) then
    raise exception 'RFQ_BAD_PRICES';
  end if;

  delete from rfq_quotes where rfq_supplier_id = r.id;
  insert into rfq_quotes (rfq_supplier_id, rfq_line_id, unit_price)
  select r.id, e.key::bigint, round(e.value::numeric, 3) from jsonb_each_text(p_prices) e;
  update rfq_suppliers set quoted_at = now(), sent_at = coalesce(sent_at, now()), delivery_days = p_days, quote_notes = v_note where id = r.id;
  update rfq_links set submits = submits + 1 where rfq_supplier_id = r.id;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = r.id;

  -- تنبيه المشتريات ومن أرسل الرابط (مرة كل 10 دقائق على الأكثر لنفس المورد)
  if r.quoted_at is null or r.quoted_at < now() - interval '10 minutes' then
    select array_agg(id) into v_who from profiles where active and (role::text = 'purchasing' or id = r.created_by);
    if v_who is null then select array_agg(id) into v_who from profiles where active and role::text = 'admin'; end if;
    if v_who is not null then
      perform notify_users(v_who, 'rfq_quote',
        case when r.quoted_at is null then 'وصل عرض سعر جديد' else 'مورد عدّل عرض سعره' end,
        case when r.quoted_at is null then 'New supplier quotation' else 'A supplier changed the quotation' end,
        r.number || ' — ' || r.name, '#/rfq/' || r.rfq);
    end if;
  end if;
  return jsonb_build_object('state', 'sent', 'total', v_total);
end $$;

-- اختيار عرض مورد: يغلق الطلب وينشئ طلب الشراء بأسعاره في عملية واحدة، بصلاحيات المستخدم نفسه.
-- p_total: المجموع الذي رآه المستخدم؛ إذا عدّل المورد سعره في هذه الأثناء يُرفض الاختيار ليراجع السعر الجديد.
-- التوفير = أغلى عرض كامل − العرض المختار. يُوزَّع على «السعر قبل التفاوض» للبنود الأرخص بحيث لا يزيد مجموعه عن هذا الفرق.
create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint; v_lines int; v_max_rs bigint; v_max numeric; v_pos numeric; v_f numeric := 0;
begin
  if not has_perm('rfq') then raise exception 'NOT_ALLOWED'; end if;
  select * into r from rfqs where id = p_rfq for update;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if r.pr_id is not null then raise exception 'RFQ_HAS_PR'; end if;
  select id into v_rs from rfq_suppliers where rfq_id = p_rfq and supplier_id = p_supplier;
  select count(*) into v_lines from rfq_lines where rfq_id = p_rfq;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = v_rs;
  if v_total is null then raise exception 'NEED_PRICES'; end if;
  if abs(v_total - p_total) > 0.0005 then raise exception 'RFQ_CHANGED'; end if;

  -- أغلى عرض مكتمل (بشرط أن يكون العرض المختار مكتملاً أيضاً)
  if (select count(*) from rfq_quotes where rfq_supplier_id = v_rs) = v_lines then
    select s.id, sum(qq.unit_price * l.quantity) into v_max_rs, v_max
      from rfq_suppliers s join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     where s.rfq_id = p_rfq group by s.id having count(*) = v_lines order by 2 desc, 1 limit 1;
    select sum(greatest(m.unit_price - w.unit_price, 0) * l.quantity) into v_pos
      from rfq_lines l join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
      join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs where l.rfq_id = p_rfq;
    if v_max > v_total and v_pos > 0 then v_f := least(1, (v_max - v_total) / v_pos); end if;
  end if;

  insert into purchase_requests (warehouse_id, unit_id, request_type, needed_by, direct_unit, notes, supplier_id, requested_by)
  values (r.warehouse_id, r.unit_id, coalesce(nullif(p_type, ''), r.request_type), r.needed_by,
          coalesce((select kind::text = 'site' from warehouses where id = r.warehouse_id), false),
          concat_ws(' — ', r.notes, 'من طلب عرض السعر ' || r.number), p_supplier, auth.uid())
  returning id into v_pr;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, list_price)
  select v_pr, l.item_id, l.quantity, l.unit, w.unit_price,
         nullif(w.unit_price + trunc(greatest(m.unit_price - w.unit_price, 0) * v_f, 3), w.unit_price)
    from rfq_lines l left join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
    left join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs
   where l.rfq_id = p_rfq order by l.id;
  update rfqs set status = 'closed', chosen_supplier_id = p_supplier, pr_id = v_pr, closed_at = coalesce(closed_at, now()) where id = p_rfq;
  return v_pr;
end $$;

revoke execute on function public.rfq_link_make(bigint) from anon, public;
revoke execute on function public.rfq_award(bigint, bigint, numeric, text) from anon, public;
grant execute on function public.rfq_link_make(bigint) to authenticated;
grant execute on function public.rfq_award(bigint, bigint, numeric, text) to authenticated;
revoke execute on function public.rfq_quote_open(text) from public, authenticated;
revoke execute on function public.rfq_quote_submit(text, jsonb, integer, text) from public, authenticated;
grant execute on function public.rfq_quote_open(text) to anon;
grant execute on function public.rfq_quote_submit(text, jsonb, integer, text) to anon;

-- =====================================================================
--  طلب عرض سعر للصيانة
--  • طلب عرض السعر من نوع «صيانة» يتبع صلاحيات الصيانة: يقدّمه من له mpr، ويراه من له see_all_mpr،
--    ويرسله ويسعّره ويختار الفائز مسؤول مشتريات الصيانة (mprice). العرض الفائز يصير طلب صيانة برقم MNT وبمراحل الصيانة.
--  • طلبات المقاولات (وما لا نوع له) تبقى بصلاحياتها نفسها: pr و see_all_pr و rfq.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد rfq_link.sql
-- =====================================================================
create or replace function public.pr_key(p_type text, p_key text)
returns text language sql immutable as $$
  select case when p_type = 'maintenance' then case p_key
      when 'pr' then 'mpr' when 'see_all_pr' then 'see_all_mpr' when 'price' then 'mprice' when 'rfq' then 'mprice'
      when 'gm' then 'mgm' when 'finance' then 'mfinance' else p_key end
    else p_key end
$$;

-- هل يدير المستخدم عروض هذا الطلب؟ (حسب نوعه)
create or replace function public.rfq_can(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and pr_perm(r.request_type, 'rfq'))
$$;
revoke execute on function public.rfq_can(bigint) from anon, public;
grant execute on function public.rfq_can(bigint) to authenticated;

drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.pr_perm(request_type, 'rfq') or public.can_see_pr(created_by, request_type)) and (public.wh_ok(warehouse_id) or created_by = auth.uid()));
drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.pr_perm(request_type, 'rfq')) and created_by = auth.uid() and status = 'open' and public.wh_ok(warehouse_id));
drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.rfq_owner_can_edit(id))
  with check (public.pr_perm(request_type, 'rfq') or public.pr_perm(request_type, 'pr'));
drop policy if exists "rfq_delete" on public.rfqs;
create policy "rfq_delete" on public.rfqs for delete to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.has_perm('delete') or public.rfq_owner_can_edit(id));

drop policy if exists "rfq_read" on public.rfq_lines;
create policy "rfq_read" on public.rfq_lines for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_lines;
create policy "rfq_write" on public.rfq_lines for all to authenticated
  using (public.rfq_can(rfq_id) or public.rfq_owner_can_edit(rfq_id))
  with check (public.rfq_can(rfq_id) or public.rfq_owner_can_edit(rfq_id));

drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_suppliers;
create policy "rfq_write" on public.rfq_suppliers for all to authenticated
  using (public.rfq_can(rfq_id)) with check (public.rfq_can(rfq_id));

drop policy if exists "rfq_read" on public.rfq_quotes;
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                 where s.id = rfq_supplier_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_quotes;
create policy "rfq_write" on public.rfq_quotes for all to authenticated
  using (exists (select 1 from public.rfq_suppliers s where s.id = rfq_supplier_id and public.rfq_can(s.rfq_id)))
  with check (exists (select 1 from public.rfq_suppliers s where s.id = rfq_supplier_id and public.rfq_can(s.rfq_id)));

drop policy if exists "rfq_links_read" on public.rfq_links;
create policy "rfq_links_read" on public.rfq_links for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs q on q.id = s.rfq_id
                 where s.id = rfq_supplier_id and public.pr_perm(q.request_type, 'rfq')));

-- الإشعارات: طلب عرض سعر للصيانة يصل لمسؤول مشتريات الصيانة
create or replace function public.rfq_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text; wname text; sup text; v_body text;
begin
  if tg_op = 'INSERT' then
    select coalesce(full_name, '') into who from profiles where id = new.created_by;
    select coalesce(name_ar, '') into wname from warehouses where id = new.warehouse_id;
    v_body := new.number || ' — ' || who || case when wname <> '' then ' — ' || wname else '' end;
    if new.request_type = 'maintenance' then
      perform notify_perm('mprice', new.created_by, 'rfq_new', 'طلب عرض سعر جديد للصيانة', 'New maintenance request for quotation', v_body, '#/rfq/' || new.id);
    else
      perform notify_roles(array['purchasing'], new.created_by, 'rfq_new', 'طلب عرض سعر جديد', 'New request for quotation', v_body, '#/rfq/' || new.id);
    end if;
  elsif new.status = 'closed' and old.status = 'open' and new.created_by is distinct from auth.uid() then
    select name into sup from suppliers where id = new.chosen_supplier_id;
    perform notify_users(array[new.created_by], 'rfq_done',
      'تم تسعير طلب عرض السعر', 'Quotation request completed',
      new.number || coalesce(' — ' || sup, ''), '#/rfq/' || new.id);
  end if;
  return new;
end $$;
revoke execute on function public.rfq_notify() from anon, public, authenticated;

-- الدوال التالية كما في rfq_link.sql، مع الصلاحية والإشعار حسب نوع الطلب
create or replace function public.rfq_link_make(p_rfq_supplier bigint)
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; r record;
begin
  select q.status, q.needed_by into r from rfq_suppliers s join rfqs q on q.id = s.rfq_id
   where s.id = p_rfq_supplier and pr_perm(q.request_type, 'rfq') and (wh_ok(q.warehouse_id) or q.created_by = auth.uid());
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  insert into rfq_links (rfq_supplier_id, token, created_by)
  values (p_rfq_supplier, replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), auth.uid())
  on conflict (rfq_supplier_id) do nothing;
  select token into v_token from rfq_links where rfq_supplier_id = p_rfq_supplier;
  return v_token;
end $$;

create or replace function public.rfq_quote_submit(p_token text, p_prices jsonb, p_days integer default null, p_notes text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_rfq bigint; v_note text := nullif(left(trim(p_notes), 500), ''); v_n int; v_who uuid[]; v_total numeric;
begin
  if p_token is null or length(p_token) <> 64 then raise exception 'RFQ_LINK_INVALID'; end if;
  if jsonb_typeof(p_prices) is distinct from 'object' then raise exception 'RFQ_BAD_PRICES'; end if;
  select s.rfq_id into v_rfq from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id where k.token = p_token;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  -- يمنع التعارض مع اختيار الفائز في اللحظة نفسها
  perform 1 from rfqs where id = v_rfq for share;
  select s.id, s.quoted_at, k.submits, k.created_by, q.id as rfq, q.number, q.status, q.needed_by, q.request_type, p.name into r
    from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id
    join rfqs q on q.id = s.rfq_id join suppliers p on p.id = s.supplier_id
   where k.token = p_token for update of k, s;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  if r.submits >= 50 then raise exception 'RFQ_TOO_MANY'; end if;
  if p_days < 0 or p_days > 365 then raise exception 'RFQ_BAD_PRICES'; end if;

  select count(*) into v_n from jsonb_object_keys(p_prices);
  if v_n = 0
     or exists (select 1 from jsonb_each(p_prices) e where jsonb_typeof(e.value) <> 'number')
     or exists (select 1 from jsonb_each_text(p_prices) e where round(e.value::numeric, 3) not between 0.001 and 9999999)
     or exists (select 1 from jsonb_object_keys(p_prices) k
                 where not exists (select 1 from rfq_lines l where l.rfq_id = r.rfq and l.id::text = k)) then
    raise exception 'RFQ_BAD_PRICES';
  end if;

  delete from rfq_quotes where rfq_supplier_id = r.id;
  insert into rfq_quotes (rfq_supplier_id, rfq_line_id, unit_price)
  select r.id, e.key::bigint, round(e.value::numeric, 3) from jsonb_each_text(p_prices) e;
  update rfq_suppliers set quoted_at = now(), sent_at = coalesce(sent_at, now()), delivery_days = p_days, quote_notes = v_note where id = r.id;
  update rfq_links set submits = submits + 1 where rfq_supplier_id = r.id;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = r.id;

  -- تنبيه المشتريات ومن أرسل الرابط (مرة كل 10 دقائق على الأكثر لنفس المورد)
  if r.quoted_at is null or r.quoted_at < now() - interval '10 minutes' then
    select array_agg(id) into v_who from profiles where active and (id = r.created_by
       or case when r.request_type = 'maintenance' then role::text <> 'admin' and user_perm(id, 'mprice') else role::text = 'purchasing' end);
    if v_who is null then select array_agg(id) into v_who from profiles where active and role::text = 'admin'; end if;
    if v_who is not null then
      perform notify_users(v_who, 'rfq_quote',
        case when r.quoted_at is null then 'وصل عرض سعر جديد' else 'مورد عدّل عرض سعره' end,
        case when r.quoted_at is null then 'New supplier quotation' else 'A supplier changed the quotation' end,
        r.number || ' — ' || r.name, '#/rfq/' || r.rfq);
    end if;
  end if;
  return jsonb_build_object('state', 'sent', 'total', v_total);
end $$;

create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint; v_lines int; v_max_rs bigint; v_max numeric; v_pos numeric; v_f numeric := 0;
begin
  select * into r from rfqs where id = p_rfq for update;
  if not found or not pr_perm(r.request_type, 'rfq') then raise exception 'NOT_ALLOWED'; end if;
  if r.pr_id is not null then raise exception 'RFQ_HAS_PR'; end if;
  select id into v_rs from rfq_suppliers where rfq_id = p_rfq and supplier_id = p_supplier;
  select count(*) into v_lines from rfq_lines where rfq_id = p_rfq;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = v_rs;
  if v_total is null then raise exception 'NEED_PRICES'; end if;
  if abs(v_total - p_total) > 0.0005 then raise exception 'RFQ_CHANGED'; end if;

  -- أغلى عرض مكتمل (بشرط أن يكون العرض المختار مكتملاً أيضاً)
  if (select count(*) from rfq_quotes where rfq_supplier_id = v_rs) = v_lines then
    select s.id, sum(qq.unit_price * l.quantity) into v_max_rs, v_max
      from rfq_suppliers s join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     where s.rfq_id = p_rfq group by s.id having count(*) = v_lines order by 2 desc, 1 limit 1;
    select sum(greatest(m.unit_price - w.unit_price, 0) * l.quantity) into v_pos
      from rfq_lines l join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
      join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs where l.rfq_id = p_rfq;
    if v_max > v_total and v_pos > 0 then v_f := least(1, (v_max - v_total) / v_pos); end if;
  end if;

  insert into purchase_requests (warehouse_id, unit_id, request_type, needed_by, direct_unit, notes, supplier_id, requested_by)
  values (r.warehouse_id, r.unit_id, case when r.request_type = 'maintenance' then r.request_type else coalesce(nullif(p_type, ''), r.request_type) end, r.needed_by,
          coalesce((select kind::text = 'site' from warehouses where id = r.warehouse_id), false),
          concat_ws(' — ', r.notes, 'من طلب عرض السعر ' || r.number), p_supplier, auth.uid())
  returning id into v_pr;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, list_price)
  select v_pr, l.item_id, l.quantity, l.unit, w.unit_price,
         nullif(w.unit_price + trunc(greatest(m.unit_price - w.unit_price, 0) * v_f, 3), w.unit_price)
    from rfq_lines l left join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
    left join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs
   where l.rfq_id = p_rfq order by l.id;
  update rfqs set status = 'closed', chosen_supplier_id = p_supplier, pr_id = v_pr, closed_at = coalesce(closed_at, now()) where id = p_rfq;
  return v_pr;
end $$;

-- =====================================================================
--  تصحيح إشعارات الصيانة (بعد فصلها عن المقاولات)
--  1) حساب مربوط بقسائم محددة لا تصله إشعارات طلبات صيانة قسائم أخرى (كان المنع لطلبات المقاولات فقط)
--  2) إشعار «تم استلام أمر الشراء بالكامل» لأمر الصيانة يذهب لمسؤول مشتريات الصيانة بدل مدير المشتريات
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد maintenance_rfq.sql
-- =====================================================================
create or replace function public.notification_scope()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare doc_id bigint; wh bigint; found_doc boolean := true;
begin
  if public.user_buildings(new.user_id) is null or new.link is null then return new; end if;
  if new.link like '#/reports/low%' then return null; end if;  -- حد الطلب يخص المخزون كله
  doc_id := nullif(substring(new.link from '^#/(?:m?requests|orders|rfq)/(\d+)'), '')::bigint;
  if doc_id is null then return new; end if;
  if new.link ~ '^#/m?requests/' then
    select warehouse_id into wh from purchase_requests where id = doc_id and requested_by is distinct from new.user_id;
    found_doc := found;
  elsif new.link like '#/orders/%' then
    select warehouse_id into wh from purchase_orders where id = doc_id;
    found_doc := found;
  else
    select warehouse_id into wh from rfqs where id = doc_id and created_by is distinct from new.user_id;
    found_doc := found;
  end if;
  if found_doc and not public.user_wh_ok(new.user_id, wh) then return null; end if;
  return new;
end $function$;

create or replace function public.po_received_notify()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare req uuid; sup text; buyer text := case when new.request_type is not distinct from 'maintenance' then 'maint_purchasing' else 'purchasing' end;
begin
  if new.status = 'received' and old.status is distinct from 'received' then
    select coalesce(name, '') into sup from suppliers where id = new.supplier_id;
    perform notify_roles(array[buyer], auth.uid(), 'po_received',
      'تم استلام أمر الشراء بالكامل', 'Purchase order fully received',
      new.number || ' — ' || sup, '#/orders/' || new.id);
    select requested_by into req from purchase_requests where id = new.request_id;
    if req is not null and req is distinct from auth.uid()
       and not exists (select 1 from profiles where id = req and role::text = buyer) then
      perform notify_users(array[req], 'po_received',
        'وصلت المواد المطلوبة', 'Your requested materials were received',
        new.number || ' — ' || sup, '#/orders/' || new.id);
    end if;
  end if;
  return new;
end $function$;

-- =====================================================================
--  الصلاحيات المقترحة للموظفين + تطبيقها بضغطة واحدة من صفحة المستخدمين
--  • perm_proposals: اقتراح واحد لكل حساب (الدور والصلاحيات والقسائم). وجود الاقتراح لا يغيّر أي صلاحية.
--    لا يراه إلا مدير النظام، ولا يكتبه الموقع. أسماء الموظفين وصلاحياتهم هنا فقط، وليست في الكود.
--  • apply_perm_proposals: يطبّق ما راجعه مدير النظام على الشاشة بالضبط، كله أو لا شيء.
--    يعمل بصلاحية المستخدم نفسه، فتبقى سياسات profiles وحارس الدور (guard_profile_role) كما هي.
--  • لا يمكن اقتراح دور مدير النظام، ولا تغيير حساب مدير النظام من هنا.
--  لا يحذف أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.perm_proposals (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  role       public.app_role not null check (role::text <> 'admin'),
  perms      jsonb not null default '{}'::jsonb check (jsonb_typeof(perms) = 'object'),
  building_ids bigint[],   -- القسائم المقترحة، وفارغ (null) = تبقى قسائمه كما هي
  note       text,
  created_at timestamptz not null default now()
);
alter table public.perm_proposals enable row level security;
revoke all on public.perm_proposals from anon, authenticated;
grant select, delete on public.perm_proposals to authenticated;

drop policy if exists "admin_read_perm_proposals" on public.perm_proposals;
create policy "admin_read_perm_proposals" on public.perm_proposals for select to authenticated
  using (public.has_role(array['admin']::text[]));
drop policy if exists "admin_delete_perm_proposals" on public.perm_proposals;
create policy "admin_delete_perm_proposals" on public.perm_proposals for delete to authenticated
  using (public.has_role(array['admin']::text[]));

-- p_items: [{user_id, from_role, from_perms, from_buildings, role, perms, building_ids}] = ما عُرض على الشاشة قبل الضغط
create or replace function public.apply_perm_proposals(p_items jsonb)
returns int language plpgsql security invoker set search_path = public as $$
declare i record; n int := 0;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  for i in select * from jsonb_to_recordset(p_items)
             as x(user_id uuid, from_role text, from_perms jsonb, from_buildings bigint[], role text, perms jsonb, building_ids bigint[]) loop
    -- تغيّر الاقتراح بعد فتح الشاشة
    if not exists (select 1 from perm_proposals p where p.user_id = i.user_id and p.role::text = i.role and p.perms = i.perms
                    and p.building_ids is not distinct from i.building_ids) then
      raise exception 'PERM_CHANGED';
    end if;
    update profiles f set role = i.role::app_role, perms = i.perms, building_ids = coalesce(i.building_ids, f.building_ids)
     where f.id = i.user_id and f.role::text <> 'admin' and f.role::text = i.from_role and f.perms = i.from_perms
       and f.building_ids = i.from_buildings;
    -- تغيّرت صلاحيات الموظف بعد فتح الشاشة
    if not found then raise exception 'PERM_CHANGED'; end if;
    delete from perm_proposals p where p.user_id = i.user_id;
    -- مسؤول العقار بدون قسائم يرى كل القسائم: لا يُطبَّق حتى تُحدَّد قسائمه
    if exists (select 1 from profiles f where f.id = i.user_id and f.role::text = 'property_officer' and cardinality(f.building_ids) = 0) then
      raise exception 'NEED_PLOTS';
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.apply_perm_proposals(jsonb) from public, anon;
grant execute on function public.apply_perm_proposals(jsonb) to authenticated;

-- =====================================================================
--  الحساب المربوط بقسائم (مثل مسؤول العقار): الإضافة والتعديل لقسائمه فقط
--  • طلب الشراء (صيانة أو مقاولات): لا يُقدَّم ولا يُنقل إلا لمخزن قسيمة من قسائمه.
--    كان هذا الشرط موجوداً في building_scope.sql وسقط عند إضافة المسودات.
--  • طلب عرض السعر: لا يُنقل بالتعديل إلى قسيمة ليست له.
--  • سجل طلبات الصنف للوحدة: لقسائمه فقط.
--  الحساب غير المربوط بقسائم لا يتأثر. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.has_perm('pr_store'))
              and status::text in ('submitted', 'draft') and requested_by = auth.uid() and public.wh_ok(warehouse_id));

drop policy if exists "pr_update" on public.purchase_requests;
create policy "pr_update" on public.purchase_requests for update to authenticated
  using (public.can_edit_pr(id)) with check (public.wh_ok(warehouse_id));

drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.rfq_owner_can_edit(id))
  with check ((public.pr_perm(request_type, 'rfq') or public.pr_perm(request_type, 'pr')) and public.wh_ok(warehouse_id));

create or replace function public.unit_item_history(
  p_unit bigint, p_items bigint[], p_days int default 90,
  p_skip_pr bigint default null, p_skip_po bigint default null)
returns table (kind text, doc_id bigint, number text, doc_date date, item_id bigint, quantity numeric)
language sql stable security definer set search_path = public as $$
  select * from (
    -- open / approved requests (an ordered request is covered by its order)
    select 'pr'::text, r.id, r.number, r.created_at::date, l.item_id, sum(l.quantity)
    from purchase_requests r join purchase_request_lines l on l.request_id = r.id
    where public.my_role() is not null
      and public.wh_ok(r.warehouse_id)
      and r.unit_id = p_unit and l.item_id = any (p_items)
      and r.status::text not in ('rejected', 'cancelled', 'ordered', 'draft')
      and r.created_at >= now() - make_interval(days => greatest(coalesce(p_days, 90), 1))
      and r.id is distinct from p_skip_pr
    group by r.id, r.number, r.created_at, l.item_id
    union all
    -- purchase orders (direct or from a request)
    select 'po'::text, o.id, o.number, o.order_date, l.item_id, sum(l.quantity)
    from purchase_orders o join purchase_order_lines l on l.order_id = o.id
    where public.my_role() is not null
      and public.wh_ok(o.warehouse_id)
      and o.unit_id = p_unit and l.item_id = any (p_items)
      and o.status::text <> 'cancelled'
      and o.order_date >= current_date - greatest(coalesce(p_days, 90), 1)
      and o.id is distinct from p_skip_po
      and (p_skip_pr is null or o.request_id is distinct from p_skip_pr)
    group by o.id, o.number, o.order_date, l.item_id
  ) h
  order by 4 desc;
$$;
revoke execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) from anon, public;
grant execute on function public.unit_item_history(bigint, bigint[], int, bigint, bigint) to authenticated;

-- =====================================================================
--  صلاحية «السعر والمورد في طلبات الصيانة» (view_mprices)
--  • الافتراضي: مسموح للجميع كما كان. إذا أوقفها المدير عن حساب، لا يصله السعر ولا المورد:
--    في طلب الصيانة وبنوده، وعروض أسعاره، وملفات فواتيره، وإشعاراته، وسجل الأسعار، ومصروف القسيمة.
--  • الطلب المُسعّر لا يُقرأ من الجدول لهذا الحساب، بل من maint_requests_masked بعد حذف هذه الخانات.
--  • من يسعّر أو يوافق على طلبات الصيانة يرى السعر دائماً، لأن عمله يحتاجه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد plot_scope_requests.sql
-- =====================================================================
create or replace function public.user_mprice_hidden(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not (user_perm(p_uid, 'view_mprices') or user_perm(p_uid, 'mprice') or user_perm(p_uid, 'mprop')
              or user_perm(p_uid, 'mgm') or user_perm(p_uid, 'mfinance'))
$$;
revoke execute on function public.user_mprice_hidden(uuid) from public, anon, authenticated;
create or replace function public.mprice_hidden()
returns boolean language sql stable security definer set search_path = public as $$
  select user_mprice_hidden(auth.uid())
$$;
revoke execute on function public.mprice_hidden() from public, anon;
grant execute on function public.mprice_hidden() to authenticated;

-- هل في بنود الطلب سعر أو مورد؟
create or replace function public.pr_lines_priced(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_request_lines where request_id = p_id
                  and (unit_price is not null or list_price is not null or supplier_id is not null))
$$;
revoke execute on function public.pr_lines_priced(bigint) from public, anon;
grant execute on function public.pr_lines_priced(bigint) to authenticated;

-- ---------- طلب الصيانة ----------
-- البنود والسجل يتبعان سياسة الطلب (exists)
drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by, request_type) and (public.wh_ok(warehouse_id) or requested_by = auth.uid())
         and (status::text <> 'draft' or requested_by = auth.uid())
         and (request_type is distinct from 'maintenance' or not (select public.mprice_hidden())
              or (supplier_id is null and priced_at is null and invoice_no is null and not public.pr_lines_priced(id))));

-- نفس الطلبات التي يحق للحساب رؤيتها، بدون السعر والمورد والفاتورة والدفع
create or replace function public.maint_requests_masked(p_id bigint default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) from (
    select r.created_at,
      (to_jsonb(r) - array['supplier_id', 'discount', 'invoice_no', 'invoice_path', 'invoice_name', 'invoice_files', 'payment_method',
                           'cheque_no', 'paid', 'paid_at', 'due_date', 'proof_path', 'proof_name', 'proof_files', 'last_comment'])
      || jsonb_build_object(
        'last_comment', case when r.status::text in ('returned', 'rejected') then r.last_comment end,
        'suppliers', null,
        'warehouses', (select jsonb_build_object('code', w.code, 'name_ar', w.name_ar, 'name_en', w.name_en, 'kind', w.kind) from warehouses w where w.id = r.warehouse_id),
        'requester', (select jsonb_build_object('full_name', p.full_name) from profiles p where p.id = r.requested_by),
        'purchase_request_lines', coalesce((select jsonb_agg((to_jsonb(l) - array['unit_price', 'list_price', 'supplier_id'])
              || jsonb_build_object('items', jsonb_build_object('sku', i.sku, 'name_ar', i.name_ar, 'name_en', i.name_en, 'unit', i.unit)) order by l.id)
            from purchase_request_lines l join items i on i.id = l.item_id where l.request_id = r.id), '[]'::jsonb),
        'purchase_request_events', coalesce((select jsonb_agg((to_jsonb(e) - 'comment')
              -- تعليق التسعير والموافقات قد يذكر السعر أو المورد
              || jsonb_build_object('comment', case when e.action like '%\_return' or e.action like '%\_reject' or e.action in ('cancel', 'remind') then e.comment end,
                   'profiles', (select jsonb_build_object('full_name', p.full_name, 'role', p.role) from profiles p where p.id = e.user_id)) order by e.id)
            from purchase_request_events e where e.request_id = r.id), '[]'::jsonb)) as j
      from purchase_requests r
     where r.request_type = 'maintenance' and (p_id is null or r.id = p_id)
       and can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid())) x
$$;
revoke execute on function public.maint_requests_masked(bigint) from public, anon;
grant execute on function public.maint_requests_masked(bigint) to authenticated;

-- ---------- عروض الأسعار ----------
-- بعد اختيار المورد يتابع الحساب طلب الصيانة نفسه بدل طلب العرض
drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.pr_perm(request_type, 'rfq') or public.can_see_pr(created_by, request_type)) and (public.wh_ok(warehouse_id) or created_by = auth.uid())
         and (request_type is distinct from 'maintenance' or chosen_supplier_id is null or not (select public.mprice_hidden())));
drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))
                    and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));
drop policy if exists "rfq_read" on public.rfq_quotes;
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                  where s.id = rfq_supplier_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))
                    and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));

-- ---------- ملفات الفاتورة وإثبات الدفع ----------
create or replace function public.pr_file_ok(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from purchase_requests r
     where (r.invoice_path = p_name or r.proof_path = p_name
            or r.invoice_files @> jsonb_build_array(jsonb_build_object('path', p_name))
            or r.proof_files @> jsonb_build_array(jsonb_build_object('path', p_name)))
       and can_see_pr(r.requested_by, r.request_type)
       and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid())
       and (r.request_type is distinct from 'maintenance' or not mprice_hidden()))
$$;

-- ---------- أماكن أخرى يُعرف منها السعر أو المورد ----------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.item_price_stats()'::regprocedure);
  if position('mprice_hidden' in d) = 0 then
    if position('where my_role() is not null and wh_ok' in d) = 0 then raise exception 'item_price_stats: unexpected definition'; end if;
    execute replace(d, 'where my_role() is not null and wh_ok', 'where my_role() is not null and not mprice_hidden() and wh_ok');
  end if;
  d := pg_get_functiondef('public.plot_spending()'::regprocedure);
  if position('mprice_hidden' in d) = 0 then
    if position('and wh_ok(o.warehouse_id)' in d) = 0 then raise exception 'plot_spending: unexpected definition'; end if;
    execute replace(d, 'and wh_ok(o.warehouse_id)', 'and not mprice_hidden() and wh_ok(o.warehouse_id)');
  end if;
  -- دالة ربط GRG معرّفة في costing_link.sql، وليست في schema.sql
  d := coalesce(pg_get_functiondef(to_regprocedure('public.costing_pr_mine(text,text,text)')), 'mprice_hidden');
  if position('mprice_hidden' in d) = 0 then
    if position('''total'', (select' in d) = 0 then raise exception 'costing_pr_mine: unexpected definition'; end if;
    execute replace(replace(d, '''total'', (select', '''total'', case when r.request_type is distinct from ''maintenance'' or not mprice_hidden() then (select'),
                    'where l.request_id = r.id),
      ''lines''', 'where l.request_id = r.id) end,
      ''lines''');
  end if;
end $$;
-- آخر سعر لكل مورد
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated
  using (public.my_role() is not null and not (select public.mprice_hidden()));
-- الحركات تحمل سعر الشراء
drop policy if exists "read_all" on public.stock_movements;
create policy "read_all" on public.stock_movements for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id) and not (select public.mprice_hidden()));

-- ---------- الإشعارات: رقم الطلب فقط، ويفتح طلب الصيانة ----------
create or replace function public.notification_price_mask()
returns trigger language plpgsql security definer set search_path = public as $$
declare doc bigint; r record;
begin
  doc := nullif(substring(new.link from '^#/(?:mrequests|orders|rfq)/(\d+)'), '')::bigint;
  if doc is null or not user_mprice_hidden(new.user_id) then return new; end if;
  if new.link like '#/orders/%' then
    select p.id, p.number into r from purchase_orders o join purchase_requests p on p.id = o.request_id
     where o.id = doc and p.request_type = 'maintenance';
    if found then new.body := r.number; new.link := '#/mrequests/' || r.id; end if;
  elsif new.link like '#/rfq/%' then
    select q.number, q.pr_id into r from rfqs q where q.id = doc and q.request_type = 'maintenance' and q.chosen_supplier_id is not null;
    if found then new.body := r.number; new.link := '#/mrequests' || coalesce('/' || r.pr_id, ''); end if;
  elsif new.body like '%د.ك%' then
    new.body := split_part(new.body, ' — ', 1);
  end if;
  return new;
end $$;
revoke execute on function public.notification_price_mask() from public, anon, authenticated;
-- بعد trg_notification_scope (الترتيب أبجدي)
drop trigger if exists trg_notification_zprice on public.notifications;
create trigger trg_notification_zprice before insert on public.notifications
  for each row execute function public.notification_price_mask();

-- =====================================================================
--  تقرير «مصروف القسائم» بصلاحية مستقلة (view_rep_plots)
--  مجاميع كل قسيمة فقط: صيانة، ومقاولات، ومرتجع. بدون موردين ولا أسعار مواد ولا أرقام أوامر،
--  ولا يفتح أوامر الشراء ولا أي تقرير آخر (لا يدخل في can_read_po).
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد maintenance_price_hide.sql
-- =====================================================================
create or replace function public.plot_spending_report(p_from date default null, p_to date default null)
returns table (warehouse_id bigint, orders bigint, maintenance numeric, contracting numeric, untyped numeric, returned numeric)
language sql stable security definer set search_path = public as $$
  with ok as (
    select b.warehouse_id as wid from buildings b
     where has_perm('view_reports') and has_perm('view_rep_plots') and not mprice_hidden() and wh_ok(b.warehouse_id)
  ), o as (
    select x.warehouse_id as wid, x.request_type as rt,
           coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id), 0) - coalesce(x.discount, 0) as v
      from purchase_orders x
     where x.warehouse_id in (select wid from ok) and x.status not in ('draft', 'cancelled')
       and (p_from is null or x.order_date >= p_from) and (p_to is null or x.order_date <= p_to)
  ), r as (
    select x.warehouse_id as wid, sum(l.quantity * l.unit_price) as v
      from purchase_returns x join purchase_return_lines l on l.return_id = x.id
     where x.warehouse_id in (select wid from ok)
       and (p_from is null or x.return_date >= p_from) and (p_to is null or x.return_date <= p_to)
     group by x.warehouse_id
  ), s as (
    select wid, count(*) as n, coalesce(sum(v) filter (where rt = 'maintenance'), 0) as m,
           coalesce(sum(v) filter (where rt = 'contracting'), 0) as c, coalesce(sum(v) filter (where rt is null), 0) as u
      from o group by wid
  )
  select ok.wid, coalesce(s.n, 0), coalesce(s.m, 0), coalesce(s.c, 0), coalesce(s.u, 0), coalesce(r.v, 0)
    from ok left join s on s.wid = ok.wid left join r on r.wid = ok.wid
   where s.wid is not null or r.wid is not null
$$;
revoke execute on function public.plot_spending_report(date, date) from public, anon;
grant execute on function public.plot_spending_report(date, date) to authenticated;

-- =====================================================================
--  صلاحية «المورد وتفاصيل أوامر الشراء في التقارير» (view_po_details)
--  • الافتراضي: مسموح للجميع كما كان. إذا أوقفها المدير عن حساب، فتقريرا «الاستهلاك حسب القسيمة»
--    و«تقرير الوحدات» لا يفتحان له جدول أوامر الشراء: تصله المجاميع، وأوامر الصيانة بلا مورد،
--    ولا تصله أرقام أوامر المقاولات ولا مورّدوها، ولا اسم المورد في سجل الأسعار.
--  • من له صفحة أوامر الشراء أو التسعير أو حسابات الموردين لا يتأثر، لأن عمله يحتاجها.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد plot_spending_report.sql
-- =====================================================================
create or replace function public.can_read_po()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (
       has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance()
    or (has_perm('view_reports') and has_perm('view_po_details') and (
            has_perm('view_rep_item') or has_perm('view_rep_consumption') or has_perm('view_rep_units')
         or has_perm('view_rep_purchases') or has_perm('view_rep_payments') or has_perm('view_rep_returns')
         or has_perm('view_rep_transport') or has_perm('view_rep_monthly'))))
$$;
revoke execute on function public.can_read_po() from public, anon;
grant execute on function public.can_read_po() to authenticated;

create or replace function public.po_details_hidden()
returns boolean language sql stable security definer set search_path = public as $$
  select not (has_perm('view_po_details') or has_perm('view_orders') or has_perm('price') or has_perm('mprice') or can_supplier_balance())
$$;
revoke execute on function public.po_details_hidden() from public, anon;
grant execute on function public.po_details_hidden() to authenticated;

-- المواد المسلّمة مباشرة للقسائم: كميات وقيم لكل صنف، بدون رقم الأمر ولا المورد
-- (نفس حساب directDeliveries في js/app.js)
create or replace function public.report_direct_deliveries(p_from date, p_to date, p_wh bigint[])
returns table (warehouse_id bigint, unit_id bigint, item_id bigint, sup numeric, "supVal" numeric, ret numeric, "retVal" numeric)
language sql stable security definer set search_path = public as $$
  with ok as (
    select w as wid from unnest(p_wh) w
     where has_perm('view_reports') and (has_perm('view_rep_consumption') or has_perm('view_rep_units'))
       and not mprice_hidden() and wh_ok(w)
  ), o as (
    select x.id, x.warehouse_id as wid, x.unit_id as uid, coalesce(x.discount, 0) as disc,
           (select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id) as gross
      from purchase_orders x
     where x.direct_unit and x.status not in ('draft', 'cancelled') and x.warehouse_id in (select wid from ok)
       and (p_from is null or coalesce(x.received_date, x.order_date) >= p_from)
       and (p_to is null or coalesce(x.received_date, x.order_date) <= p_to)
  ), a as (
    select o.wid, o.uid, l.item_id as iid, l.received_qty as s,
           l.received_qty * l.unit_price * case when coalesce(o.gross, 0) = 0 then 1 else (o.gross - o.disc) / o.gross end as sv, 0::numeric as r, 0::numeric as rv
      from o join purchase_order_lines l on l.order_id = o.id where coalesce(l.received_qty, 0) <> 0
    union all
    select x.warehouse_id, p.unit_id, l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
      from purchase_returns x join purchase_orders p on p.id = x.order_id and p.direct_unit
      join purchase_return_lines l on l.return_id = x.id
     where x.warehouse_id in (select wid from ok)
       and (p_from is null or x.return_date >= p_from) and (p_to is null or x.return_date <= p_to)
  )
  select wid, uid, iid, sum(s), sum(sv), sum(r), sum(rv) from a group by wid, uid, iid
$$;
revoke execute on function public.report_direct_deliveries(date, date, bigint[]) from public, anon;
grant execute on function public.report_direct_deliveries(date, date, bigint[]) to authenticated;

-- أوامر قسيمة لتقرير الوحدات: أوامر الصيانة سطراً سطراً بلا مورد، والباقي عدد ومجموع لكل وحدة
create or replace function public.report_unit_orders(p_wh bigint, p_from date, p_to date)
returns table (unit_id bigint, request_type text, number text, order_date date, status text, n bigint, total numeric)
language sql stable security definer set search_path = public as $$
  with o as (
    select x.unit_id as uid, x.request_type as rt, x.number as num, x.order_date as d, x.status::text as st,
           coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = x.id), 0) - coalesce(x.discount, 0) as v
      from purchase_orders x
     where has_perm('view_reports') and has_perm('view_rep_units') and not mprice_hidden() and wh_ok(p_wh)
       and x.warehouse_id = p_wh and x.status not in ('draft', 'cancelled')
       and (p_from is null or x.order_date >= p_from) and (p_to is null or x.order_date <= p_to)
  )
  select uid, rt, num, d, st, 1::bigint, v from o where rt = 'maintenance'
  union all
  select uid, rt, null, null, null, count(*), sum(v) from o where rt is distinct from 'maintenance' group by uid, rt
$$;
revoke execute on function public.report_unit_orders(bigint, date, date) from public, anon;
grant execute on function public.report_unit_orders(bigint, date, date) to authenticated;

-- أماكن أخرى يُعرف منها المورد أو رقم أمر المقاولات
do $$
declare d text;
begin
  d := pg_get_functiondef('public.item_price_stats()'::regprocedure);
  if position('po_details_hidden' in d) = 0 then
    if position('o.number, s.name as supplier_name' in d) = 0 then raise exception 'item_price_stats: unexpected definition'; end if;
    execute replace(d, 'o.number, s.name as supplier_name',
      'case when not po_details_hidden() then o.number end as number, case when not po_details_hidden() then s.name end as supplier_name');
  end if;
  d := pg_get_functiondef('public.unit_item_history(bigint,bigint[],integer,bigint,bigint)'::regprocedure);
  if position('po_details_hidden' in d) = 0 then
    if position('and o.unit_id = p_unit' in d) = 0 then raise exception 'unit_item_history: unexpected definition'; end if;
    execute replace(d, 'and o.unit_id = p_unit', 'and (o.request_type = ''maintenance'' or not public.po_details_hidden()) and o.unit_id = p_unit');
  end if;
end $$;
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated
  using (public.my_role() is not null and not (select public.mprice_hidden()) and not (select public.po_details_hidden()));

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

-- =====================================================================
--  إخفاء السعر والتكلفة والموردين عمّن أُوقفت عنه
--  1) «يطلب عروض أسعار» (mrfq) لم تعد تُظهر السعر والمورد في طلبات الصيانة. صاحبها يختار الموردين ويرسل لهم، ولا يصله السعر.
--  2) تكلفة الصنف وقيمة المخزون لا تصلان لمن أُخفي عنه السعر (mprice_hidden).
--     عمود items.unit_cost لا يُقرأ من الجدول مباشرة، بل من item_costs().
--     أي عمود جديد في items يحتاج: grant select (العمود) on public.items to authenticated;
--  3) الموردون: يقرؤهم من يحتاجهم في عمله فقط، وغيره يرى المورد المكتوب في مستند يراه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد perm_split.sql
--  يُنشر الموقع الجديد قبل القسم الأخير (سحب قراءة العمود)
-- =====================================================================

-- 1) السعر والمورد في طلبات الصيانة
create or replace function public.user_mprice_hidden(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from unnest(array['view_mprices', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'minvoice', 'mpay']) k
                      where user_perm(p_uid, k))
$$;
revoke execute on function public.user_mprice_hidden(uuid) from public, anon, authenticated;

drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id
    and (public.pr_perm(r.request_type, 'rfq') or (public.can_see_pr(r.created_by, r.request_type)
         and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))))));

-- عروض الأسعار نفسها: لا تُقرأ ولا تُكتب لمن أُخفي عنه السعر
drop policy if exists "rfq_write" on public.rfq_quotes;
create policy "rfq_write" on public.rfq_quotes for all to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id where s.id = rfq_supplier_id
    and public.rfq_can(s.rfq_id) and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))))
  with check (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id where s.id = rfq_supplier_id
    and public.rfq_can(s.rfq_id) and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));

-- 2) تكلفة الأصناف
create or replace function public.item_costs()
returns table (item_id bigint, unit_cost numeric) language sql stable security definer set search_path = public as $$
  select i.id, i.unit_cost from items i where my_role() is not null and not mprice_hidden()
$$;
revoke execute on function public.item_costs() from public, anon;
grant execute on function public.item_costs() to authenticated;

create or replace view public.v_stock with (security_invoker = true) as
  select s.item_id, s.warehouse_id, s.quantity, s.updated_at, i.sku, i.name_ar as item_name_ar, i.name_en as item_name_en,
         i.unit, i.reorder_level, c2.unit_cost::numeric(14,3) as unit_cost, w.code as warehouse_code, w.name_ar as warehouse_name_ar, w.name_en as warehouse_name_en,
         c.name_ar as category_name_ar, c.name_en as category_name_en, s.quantity * c2.unit_cost as stock_value,
         w.kind as warehouse_kind, b.id as building_id
    from public.stock s
    join public.items i on i.id = s.item_id
    join public.warehouses w on w.id = s.warehouse_id
    left join public.item_costs() c2 on c2.item_id = i.id
    left join public.buildings b on b.warehouse_id = w.id
    left join public.categories c on c.id = i.category_id;

create or replace view public.v_building_summary with (security_invoker = true) as
  select b.id as building_id, coalesce(sum(s.quantity * c.unit_cost), 0) as stock_value,
         count(*) filter (where s.quantity > 0) as item_count
    from public.buildings b
    left join public.stock s on s.warehouse_id = b.warehouse_id
    left join public.item_costs() c on c.item_id = s.item_id
   group by b.id;

create or replace view public.v_item_totals with (security_invoker = true) as
  select i.id as item_id, i.sku, i.name_ar, i.name_en, i.unit, i.reorder_level, c.unit_cost::numeric(14,3) as unit_cost, i.active,
         coalesce(sum(s.quantity), 0) as total_qty, coalesce(sum(s.quantity), 0) * c.unit_cost as total_value,
         coalesce(sum(s.quantity), 0) <= i.reorder_level as below_reorder
    from public.items i
    left join public.stock s on s.item_id = i.id
    left join public.item_costs() c on c.item_id = i.id
   group by i.id, c.unit_cost;

-- استيراد الأصناف من Excel: يضيف الجديد ويعدّل الموجود بصلاحيات صاحب الحساب
create or replace function public.items_import(p_rows jsonb)
returns void language plpgsql security invoker set search_path = public as $$
begin
  update items i set name_ar = x.name_ar, name_en = x.name_en, category_id = x.category_id, unit = x.unit,
         reorder_level = x.reorder_level, active = x.active
    from jsonb_to_recordset(p_rows) as x(sku text, name_ar text, name_en text, category_id bigint, unit text, reorder_level numeric, active boolean)
   where i.sku = x.sku;
  -- بدون خانة التكلفة في السطر تبقى تكلفة الصنف كما هي
  update items i set unit_cost = x.unit_cost
    from jsonb_to_recordset(p_rows) as x(sku text, unit_cost numeric)
   where i.sku = x.sku and x.unit_cost is not null;
  insert into items (sku, name_ar, name_en, category_id, unit, reorder_level, unit_cost, active)
  select x.sku, x.name_ar, x.name_en, x.category_id, x.unit, x.reorder_level, coalesce(x.unit_cost, 0), x.active
    from jsonb_to_recordset(p_rows) as x(sku text, name_ar text, name_en text, category_id bigint, unit text, reorder_level numeric, unit_cost numeric, active boolean)
   where not exists (select 1 from items i where i.sku = x.sku);
end $$;
revoke execute on function public.items_import(jsonb) from public, anon;
grant execute on function public.items_import(jsonb) to authenticated;

-- 3) الموردون
create or replace function public.supplier_reader()
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (can_read_po() or exists (select 1 from unnest(array['view_suppliers', 'suppliers', 'suppliers_edit',
    'del_suppliers', 'sup_pay', 'po_edit', 'rfq', 'mrfq', 'warranty_add', 'warranty_edit']) k where has_perm(k)))
$$;
revoke execute on function public.supplier_reader() from public, anon;
grant execute on function public.supplier_reader() to authenticated;

drop policy if exists "read_all" on public.suppliers;
create policy "read_all" on public.suppliers for select to authenticated
  using ((select public.supplier_reader()) or ((select public.my_role()) is not null and (
       id in (select r.supplier_id from public.purchase_requests r)
    or id in (select l.supplier_id from public.purchase_request_lines l)
    or id in (select w.supplier_id from public.unit_warranties w))));

-- 4) سحب قراءة عمود التكلفة من الجدول (بعد نشر الموقع الجديد)
do $$
declare cols text;
begin
  select string_agg(quote_ident(attname), ', ' order by attnum) into cols from pg_attribute
   where attrelid = 'public.items'::regclass and attnum > 0 and not attisdropped and attname <> 'unit_cost';
  revoke select on public.items from anon, authenticated;
  execute format('grant select (%s) on public.items to authenticated', cols);
end $$;

notify pgrst, 'reload schema';

-- =====================================================================
--  الدفع من رصيدنا لدى المورد يطرح المرتجع
--  1) الدفع بعد المرتجع: يُسحب من الرصيد صافي الأمر بعد الخصم وبعد كل مرتجعاته.
--  2) المرتجع بعد الدفع من الرصيد: تعود قيمة المرتجع إلى الرصيد (تنقص حركة السحب نفسها، وتُزال إذا أُرجع كل المبلغ).
--  الأوامر المدفوعة بطرق أخرى لا تتأثر. لا يغيّر أي حركة سابقة، ويمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد purchase_returns.sql و po_discount.sql
-- =====================================================================
create or replace function public.po_returns_value(p_order bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(l.quantity * l.unit_price), 0)
    from purchase_returns r join purchase_return_lines l on l.return_id = r.id where r.order_id = p_order
$$;
revoke execute on function public.po_returns_value(bigint) from public, anon, authenticated;

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.swap('public.set_payment(text,bigint,text,text,boolean)',
  '- coalesce(po.discount, 0) into total from purchase_order_lines',
  '- coalesce(po.discount, 0) - po_returns_value(po_id) into total from purchase_order_lines');

select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
$a$,
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
  -- أمر مدفوع من رصيد المورد: تعود قيمة هذا المرتجع إلى الرصيد
  if po.paid and po.payment_method = 'balance' then
    perform 1 from suppliers where id = po.supplier_id for update;
    select round(coalesce(sum(quantity * unit_price), 0), 3) into done from purchase_return_lines where return_id = r_id;
    delete from supplier_ledger where order_id = po.id and amount <= done;
    update supplier_ledger set amount = amount - done, notes = concat_ws(' — ', notes, 'بعد طرح المرتجع ' || r_no) where order_id = po.id;
  end if;
$a$);

-- =====================================================================
--  تنبيهات طلبات المقاولات تتبع الصلاحية التي أعطاها المدير للحساب، وليس اسم الدور (كما في الصيانة)
--    التسعير والإرجاع والرفض ← price     موافقة المدير العام ← gm     المالية ← finance     الاعتماد النهائي ← price_final
--    طلب عرض سعر وعروض الموردين ← rfq     الاستعداد للاستلام ← receive (للنوعين)
--    اكتمال الاستلام ← price_final أو mprice_final للصيانة
--  إذا لم تكن الصلاحية عند أي حساب يصل التنبيه لمدير النظام كما كان.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد perm_split.sql
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_old in d) > 0 then execute replace(d, p_old, p_new);
  elsif position(p_new in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
end $$;

select pg_temp.swap('public.pr_event_notify()', format('notify_roles(array[''purchasing''], who, ''%s''', k), format('notify_perm(''%s'', who, ''%s''', p, k))
  from (values ('pr_submitted', 'price'), ('pr_returned', 'price'), ('pr_rejected', 'price'), ('pr_approved', 'price_final')) v(k, p);
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''general_manager''], who', 'notify_perm(''gm'', who');
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''finance''], who', 'notify_perm(''finance'', who');
select pg_temp.swap('public.pr_event_notify()', 'notify_roles(array[''storekeeper''], who', 'notify_perm(''receive'', who');

-- التذكير اليدوي والتلقائي
select pg_temp.swap('public.pr_waiting(bigint,uuid)', format('pkey := ''%s''; prole := ''%s''', m, r), format('pkey := ''%s''; prole := ''%s''', m, c))
  from (values ('mprice', 'purchasing', 'price'), ('mprop', 'general_manager', 'gm'), ('mprice_final', 'purchasing', 'price_final')) v(m, r, c);
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  'case when maint then p.role::text <> ''admin'' and public.user_perm(p.id, pkey) else p.role::text = prole end',
  'p.role::text <> ''admin'' and public.user_perm(p.id, case when maint then pkey else prole end)');

-- عروض الأسعار
select pg_temp.swap('public.rfq_notify()', 'notify_roles(array[''purchasing''], new.created_by', 'notify_perm(''rfq'', new.created_by');
select pg_temp.swap(oid::regprocedure,
  'case when r.request_type = ''maintenance'' then role::text <> ''admin'' and user_perm(id, ''mrfq'') else role::text = ''purchasing'' end',
  '(role::text <> ''admin'' and user_perm(id, case when r.request_type = ''maintenance'' then ''mrfq'' else ''rfq'' end))')
  from pg_proc where pronamespace = 'public'::regnamespace and proname = 'rfq_quote_submit';

-- اكتمال الاستلام
select pg_temp.swap('public.po_received_notify()', 'then ''maint_purchasing'' else ''purchasing'' end', 'then ''mprice_final'' else ''price_final'' end');
select pg_temp.swap('public.po_received_notify()', 'notify_roles(array[buyer], auth.uid()', 'notify_perm(buyer, auth.uid()');
select pg_temp.swap('public.po_received_notify()', 'where id = req and role::text = buyer)', 'where id = req and role::text <> ''admin'' and user_perm(id, buyer))');

-- =====================================================================
--  المبلغ المسحوب من رصيد المورد يتبع أمر الشراء
--  1) إلغاء أمر مدفوع من الرصيد: يعود المبلغ إلى الرصيد، ويرجع الأمر وطلبه "لم يتم الدفع".
--  2) تعديل أمر مدفوع من الرصيد (الكميات أو الأسعار أو الخصم أو المورد): يتعدّل المبلغ المسحوب معه.
--     إذا كان الرصيد لا يكفي يُرفض التعديل كله ولا يصبح الرصيد سالباً.
--  الأوامر المدفوعة بطرق أخرى لا تتأثر. لا يغيّر أي حركة سابقة، ويمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد balance_pay_returns.sql
-- =====================================================================
create or replace function public.po_balance_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare po record; led record; net numeric; oid_ bigint;
begin
  if tg_table_name = 'purchase_order_lines' then
    oid_ := case when tg_op = 'DELETE' then old.order_id else new.order_id end;
  else
    oid_ := new.id;
  end if;
  select * into po from purchase_orders where id = oid_;
  if not found or not po.paid or po.payment_method is distinct from 'balance' or po.status = 'cancelled' then return null; end if;
  -- تعديل المسودة يحذف البنود ثم يضيفها: لا حساب قبل عودة البنود
  if not exists (select 1 from purchase_order_lines where order_id = oid_) then return null; end if;

  select * into led from supplier_ledger where order_id = oid_;
  perform 1 from suppliers where id in (po.supplier_id, led.supplier_id) order by id for update;
  select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(po.discount, 0) - po_returns_value(oid_), 3)
    into net from purchase_order_lines where order_id = oid_;
  if net is not distinct from led.amount and po.supplier_id is not distinct from led.supplier_id then return null; end if;

  if net <= 0 then
    delete from supplier_ledger where order_id = oid_;
    return null;
  end if;
  if (supplier_balance_of(po.supplier_id) + (case when led.supplier_id = po.supplier_id then led.amount else 0 end)) < net then
    raise exception 'INSUFFICIENT_BALANCE';
  end if;
  if led.id is null then
    insert into supplier_ledger (supplier_id, kind, amount, entry_date, order_id, notes)
    values (po.supplier_id, 'withdraw', net, current_date, oid_, po.number);
  else
    update supplier_ledger set supplier_id = po.supplier_id, amount = net where id = led.id;
  end if;
  return null;
end $$;
revoke execute on function public.po_balance_sync() from public, anon, authenticated;

-- مؤجّلة لنهاية العملية حتى تكتمل كل البنود
drop trigger if exists trg_balance_pol on public.purchase_order_lines;
create constraint trigger trg_balance_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.po_balance_sync();
drop trigger if exists trg_balance_po on public.purchase_orders;
create constraint trigger trg_balance_po after update of supplier_id, discount on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_balance_sync();

create or replace function public.set_po_status(p_id bigint, p_status po_status)
returns void language plpgsql security definer set search_path = public as $$
declare cur po_status; po record;
begin
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  cur := po.status;

  if p_status = 'approved' then
    if not has_perm('approve') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'approved', approved_by = auth.uid() where id = p_id;
  elsif p_status = 'sent' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'approved' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'sent' where id = p_id;
  elsif p_status = 'cancelled' then
    if not has_perm('po_del') then raise exception 'NOT_ALLOWED'; end if;
    if cur not in ('draft', 'approved', 'sent') then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'cancelled' where id = p_id;
    if po.paid and po.payment_method = 'balance' then  -- يعود المبلغ إلى رصيدنا لدى المورد
      perform 1 from suppliers where id = po.supplier_id for update;
      delete from supplier_ledger where order_id = p_id;
      update purchase_orders set paid = false, paid_at = null where id = p_id;
      update purchase_requests set paid = false, paid_at = null where po_id = p_id;
    end if;
  else
    raise exception 'INVALID_STATUS';
  end if;
end $$;

-- =====================================================================
--  تكلفة الصنف في جدول محمي، مع السماح بطلب العمود القديم
--  برنامج GRG يطلب items(unit_cost) مباشرة، وكان الطلب يُرفض كله بعد إخفاء التكلفة فتعطل تقريران فيه.
--  1) تنتقل التكلفة إلى جدول item_cost_store الذي لا يقرؤه أي حساب مباشرة، والموقع يقرؤها عن طريق item_costs كما هو.
--  2) يبقى العمود items.unit_cost موجوداً وفارغاً دائماً، فتنجح قراءته ولا تظهر منه أي تكلفة لأحد.
--  3) أي كتابة على العمود (تعديل صنف، استيراد، استلام أمر شراء) تُحفظ تلقائياً في الجدول المحمي.
--  لا تضيع أي تكلفة: يُتحقق من نقل كل القيم قبل تفريغ العمود. يمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد hide_costs_suppliers.sql
-- =====================================================================
create table if not exists public.item_cost_store (
  item_id   bigint primary key references public.items(id) on delete cascade deferrable initially deferred,
  unit_cost numeric(14,3) not null default 0
);
alter table public.item_cost_store enable row level security;
revoke all on public.item_cost_store from anon, authenticated;

alter table public.items alter column unit_cost drop not null, alter column unit_cost drop default;
alter table public.items disable trigger user;
insert into public.item_cost_store (item_id, unit_cost)
select id, unit_cost from public.items where unit_cost is not null
on conflict (item_id) do update set unit_cost = excluded.unit_cost;
do $$
begin
  if exists (select 1 from public.items i left join public.item_cost_store c on c.item_id = i.id
              where i.unit_cost is not null and c.unit_cost is distinct from i.unit_cost) then
    raise exception 'COST_COPY_MISMATCH';
  end if;
end $$;
set constraints all immediate;
update public.items set unit_cost = null where unit_cost is not null;
alter table public.items enable trigger user;

create or replace function public.item_cost_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_cost is not null then
    insert into item_cost_store as s (item_id, unit_cost) values (new.id, new.unit_cost)
    on conflict (item_id) do update set unit_cost = excluded.unit_cost where s.unit_cost is distinct from excluded.unit_cost;
    new.unit_cost := null;
  end if;
  return new;
end $$;
revoke execute on function public.item_cost_move() from public, anon, authenticated;
drop trigger if exists trg_item_cost_move on public.items;
create trigger trg_item_cost_move before insert or update of unit_cost on public.items
  for each row execute function public.item_cost_move();

-- سجل تعديلات التكلفة يبقى كما كان
drop trigger if exists trg_audit on public.item_cost_store;
create trigger trg_audit after update on public.item_cost_store
  for each row execute function public.audit_row();

create or replace function public.item_costs()
returns table (item_id bigint, unit_cost numeric) language sql stable security definer set search_path = public as $$
  select i.id, coalesce(c.unit_cost, 0) from items i left join item_cost_store c on c.item_id = i.id
   where my_role() is not null and not mprice_hidden()
$$;

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.swap('public.backup_sheets()', 'i.reorder_level, i.unit_cost,',
  'i.reorder_level, (select c.unit_cost from item_cost_store c where c.item_id = i.id),');
select pg_temp.swap('public.backup_sheets()', 's.quantity, i.unit_cost, round(s.quantity * coalesce(i.unit_cost, 0), 3)',
  's.quantity, (select c.unit_cost from item_cost_store c where c.item_id = i.id), round(s.quantity * coalesce((select c.unit_cost from item_cost_store c where c.item_id = i.id), 0), 3)');

grant select on public.items to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
--  التوفير = (متوسط عروض الموردين − العرض المختار) + خصم المورد
--  • مثال: ثلاثة عروض 20 و30 و40، المتوسط 30. اختيار عرض 20 يوفّر 10، ثم يُضاف خصم المورد في التقرير.
--  • يدخل في المتوسط كل مورد سعّر كل الأصناف، مهما كان عددهم. من لم يقدّم سعراً لا يدخل في الجمع ولا في العدد.
--  • عرض واحد فقط، أو عرض مختار ليس أقل من المتوسط = لا توفير.
--  • يُحفظ الفرق على أمر الشراء (rfq_saving) عند إصداره للمورد المختار نفسه.
--  • «السعر قبل التفاوض» (list_price) لم يعد يدخل في التوفير. الأسعار المسجّلة سابقاً باقية كما هي.
--  لا يغيّر أي طلب موجود، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists rfq_saving numeric(14,3) not null default 0 check (rfq_saving >= 0);

create or replace function public.po_rfq_saving()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  with q as (select id, chosen_supplier_id from rfqs where pr_id = new.request_id and chosen_supplier_id = new.supplier_id order by id desc limit 1),
  offers as (
    select s.supplier_id, sum(qq.unit_price * l.quantity) as total
      from q join rfq_suppliers s on s.rfq_id = q.id join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     group by s.id, s.supplier_id having count(*) = (select count(*) from rfq_lines x join q on x.rfq_id = q.id))
  select coalesce(greatest(round(avg(total) - max(total) filter (where supplier_id = new.supplier_id), 3), 0), 0) into new.rfq_saving from offers;
  return new;
end $$;
revoke execute on function public.po_rfq_saving() from public, anon, authenticated;
drop trigger if exists trg_po_rfq_saving on public.purchase_orders;
create trigger trg_po_rfq_saving before insert on public.purchase_orders
  for each row execute function public.po_rfq_saving();

-- اختيار عرض مورد: كما كان، بدون تعبئة «السعر قبل التفاوض»
create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint;
begin
  select * into r from rfqs where id = p_rfq for update;
  if not found or not pr_perm(r.request_type, 'rfq') then raise exception 'NOT_ALLOWED'; end if;
  if r.pr_id is not null then raise exception 'RFQ_HAS_PR'; end if;
  select id into v_rs from rfq_suppliers where rfq_id = p_rfq and supplier_id = p_supplier;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = v_rs;
  if v_total is null then raise exception 'NEED_PRICES'; end if;
  if abs(v_total - p_total) > 0.0005 then raise exception 'RFQ_CHANGED'; end if;

  insert into purchase_requests (warehouse_id, unit_id, request_type, needed_by, direct_unit, notes, supplier_id, requested_by)
  values (r.warehouse_id, r.unit_id, case when r.request_type = 'maintenance' then r.request_type else coalesce(nullif(p_type, ''), r.request_type) end, r.needed_by,
          coalesce((select kind::text = 'site' from warehouses where id = r.warehouse_id), false),
          concat_ws(' — ', r.notes, 'من طلب عرض السعر ' || r.number), p_supplier, auth.uid())
  returning id into v_pr;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price)
  select v_pr, l.item_id, l.quantity, l.unit, w.unit_price
    from rfq_lines l left join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
   where l.rfq_id = p_rfq order by l.id;
  update rfqs set status = 'closed', chosen_supplier_id = p_supplier, pr_id = v_pr, closed_at = coalesce(closed_at, now()) where id = p_rfq;
  return v_pr;
end $$;

notify pgrst, 'reload schema';

-- =====================================================================
--  وقت تقديم الطلب على أمر الشراء (requested_at): منه يبدأ مؤقت السرعة في تقرير «أداء المشتريات»
--  • يُنسخ من طلب الشراء عند إصدار الأمر، وتُعبّأ الأوامر السابقة مرة واحدة.
--  • محفوظ على الأمر لأن بعض من يرى أوامر الشراء لا يرى طلبات الشراء.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists requested_at timestamptz;

create or replace function public.po_requested_at()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.requested_at := (select created_at from purchase_requests where id = new.request_id);
  return new;
end $$;
revoke execute on function public.po_requested_at() from public, anon, authenticated;
drop trigger if exists trg_po_requested_at on public.purchase_orders;
create trigger trg_po_requested_at before insert on public.purchase_orders
  for each row execute function public.po_requested_at();

-- الأوامر السابقة (بدون تشغيل التنبيهات والفحوصات، لأن العمود الجديد وحده يتغيّر)
do $$ begin
  alter table public.purchase_orders disable trigger user;
  update public.purchase_orders o set requested_at = r.created_at
    from public.purchase_requests r where r.id = o.request_id and o.requested_at is null;
  alter table public.purchase_orders enable trigger user;
end $$;

notify pgrst, 'reload schema';

-- =====================================================================
--  سبب التأخير: خانة اختيارية في صفحة الطلب يكتب فيها الموظف سبب تأخر الطلب، وتظهر في تقرير «أداء المشتريات»
--  • تُحفظ كحدث (delay_note) في سجل الطلب باسم كاتبها ووقتها. لا تغيّر حالة الطلب ولا ترسل تنبيهاً.
--  • يكتبها كل من يستطيع رؤية الطلب.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function public.pr_delay_note(p_id bigint, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare r record; v_note text := nullif(left(btrim(coalesce(p_note, '')), 500), '');
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found or not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  if r.status::text in ('draft', 'cancelled', 'rejected') then raise exception 'INVALID_STATUS'; end if;
  if v_note is null then raise exception 'NEED_COMMENT'; end if;
  insert into purchase_request_events (request_id, action, from_status, to_status, comment) values (p_id, 'delay_note', null, null, v_note);
end $$;
revoke execute on function public.pr_delay_note(bigint, text) from public, anon;
grant execute on function public.pr_delay_note(bigint, text) to authenticated;

-- كتابة السبب لا تصفّر مدة الانتظار في التذكيرات، وتظهر باسمها في النسخة الاحتياطية
do $do$
declare f record; d text;
begin
  for f in select * from (values
    ('public.pr_waiting(bigint,uuid)', $q$('remind', 'admin_edit')$q$, $q$('remind', 'admin_edit', 'delay_note')$q$),
    ('public.bk_lbl(text,text)', $q$when 'cancel' then 'ألغى الطلب'$q$, $q$when 'cancel' then 'ألغى الطلب' when 'delay_note' then 'كتب سبب التأخير'$q$)) x(fn, old, new) loop
    d := pg_get_functiondef(f.fn::regprocedure);
    continue when position('delay_note' in d) > 0;
    if position(f.old in d) = 0 then raise exception 'NOT_FOUND in %', f.fn; end if;
    execute replace(d, f.old, f.new);
  end loop;
end $do$;

notify pgrst, 'reload schema';

-- =====================================================================
--  تقييم الموردين + «متى وصلت المواد فعلاً»
--  1) purchase_orders.arrived_at: وقت وصول المواد الفعلي، يكتبه المستلم (اختياري). إن بقي فارغاً يُحسب من وقت تسجيل الاستلام.
--     الدوال الحالية receive_po_line و receive_po_batch لم تتغيّر (يستخدمها برنامج التكاليف أيضاً)، والدوال الجديدة تستدعيها.
--  2) supplier_ratings(): لكل مورد نسبة «ننصح به»، نصفها للسرعة ونصفها للسعر والخصم:
--     • السرعة: من إصدار أمر الشراء إلى وصول المواد بأيام العمل. تبدأ من 100 وتنقص 20 عن كل يوم عمل.
--     • السعر: عرض المورد مقارنة بمتوسط العروض + نسبة خصمه. المساوي للمتوسط بلا خصم = 70، وكل 1% أرخص أو خصم = نقطتان، وكل 1% أغلى = ناقص نقطتين.
--     • بدون عروض أسعار تُحسب النسبة من السرعة وحدها. أقل من 3 طلبات = تقييم مبدئي.
--     • لا يُقاس طلب سُجّل استلامه خلال 15 دقيقة من إصدار أمره ولم يُكتب وقت وصوله، ولا طلب وصلت مواده قبل إصدار أمره.
--  لا يغيّر أي بيانات موجودة، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_orders add column if not exists arrived_at timestamptz;

-- وقت الوصول يخص آخر استلام: أي استلام جديد أو تراجع عن الاستلام يفرّغه، ثم تكتبه دوال الاستلام أدناه إن وُجد
create or replace function public.po_set_received_date()
returns trigger language plpgsql as $$
begin
  if new.status = 'received' then
    if old.status is distinct from 'received' or new.received_date is null then
      new.received_date := (now() at time zone 'Asia/Kuwait')::date;
      new.received_at := now();
      new.arrived_at := null;
    end if;
  else
    new.received_date := null;
    new.received_at := null;
    new.arrived_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.po_set_received_date() from anon, public, authenticated;

create or replace function public.set_po_arrived(p_order_id bigint, p_at timestamptz)
returns void language plpgsql security definer set search_path = public as $$
declare po record;
begin
  if not has_perm('receive') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_order_id for update;
  if not found or not wh_ok(po.warehouse_id) then raise exception 'NOT_ALLOWED'; end if;
  if po.status not in ('partially_received', 'received') then raise exception 'INVALID_STATUS'; end if;
  if p_at > coalesce(po.received_at, ((po.received_date + 1)::timestamp at time zone 'Asia/Kuwait'), now()) then
    raise exception 'ARRIVED_LATE';
  end if;
  update purchase_orders set arrived_at = p_at where id = p_order_id;
end $$;
revoke execute on function public.set_po_arrived(bigint, timestamptz) from public, anon;
grant execute on function public.set_po_arrived(bigint, timestamptz) to authenticated;

-- الاستلام مع وقت الوصول، في عملية واحدة
create or replace function public.receive_po_batch_at(p_order_id bigint, p_lines jsonb, p_note text default null, p_arrived timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform receive_po_batch(p_order_id, p_lines, p_note);
  if p_arrived is not null then perform set_po_arrived(p_order_id, p_arrived); end if;
end $$;
revoke execute on function public.receive_po_batch_at(bigint, jsonb, text, timestamptz) from public, anon;
grant execute on function public.receive_po_batch_at(bigint, jsonb, text, timestamptz) to authenticated;

create or replace function public.receive_po_line_at(p_line_id bigint, p_qty numeric, p_note text default null, p_arrived timestamptz default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform receive_po_line(p_line_id, p_qty, p_note);
  if p_arrived is not null then
    perform set_po_arrived((select order_id from purchase_order_lines where id = p_line_id), p_arrived);
  end if;
end $$;
revoke execute on function public.receive_po_line_at(bigint, numeric, text, timestamptz) from public, anon;
grant execute on function public.receive_po_line_at(bigint, numeric, text, timestamptz) to authenticated;

-- أيام العمل (بالكسور) بين وقتين، بإعدادات الدوام نفسها في تقرير أداء المشتريات والتذكيرات
create or replace function public.work_days(p_from timestamptz, p_to timestamptz)
returns numeric language sql stable security definer set search_path = public as $$
  with c as (
    select coalesce(v->>'start', '08:00')::time as s, coalesce(v->>'end', '17:00')::time as e,
           coalesce(v->'weekend', '[5]') as we, coalesce(v->'holidays', '[]') as ho
      from (select (select value from app_settings where key = 'approval_reminders') as v) x)
  select coalesce(sum(greatest(extract(epoch from
           least(p_to, (d + c.e) at time zone 'Asia/Kuwait') - greatest(p_from, (d + c.s) at time zone 'Asia/Kuwait')), 0)
           / extract(epoch from c.e - c.s)), 0)::numeric
    from c, generate_series((p_from at time zone 'Asia/Kuwait')::date::timestamp, (p_to at time zone 'Asia/Kuwait')::date::timestamp, interval '1 day') d
   where not c.we @> to_jsonb(extract(isodow from d)::int) and not c.ho @> to_jsonb(to_char(d, 'YYYY-MM-DD'))
$$;
revoke execute on function public.work_days(timestamptz, timestamptz) from public, anon, authenticated;

-- أرقام العروض والخصم لا تصل لمن أُخفي عنه السعر، والنسبة نفسها واحدة للجميع
create or replace function public.supplier_ratings()
returns table (supplier_id bigint, score int, preliminary boolean, rate text, speed_score int, price_score int,
               orders int, avg_days numeric, day_minutes int, unmeasured int, offers int, offer_pct numeric, discount_pct numeric)
language sql stable security definer set search_path = public as $$
  with o as (
    select p.*, case when p.request_id is not null then p.created_at   -- يصدر الأمر عند الاعتماد النهائي للطلب
                else (select min(a.created_at) from audit_log a where a.table_name = 'purchase_orders' and a.record_id = p.id::text
                        and a.new_data->>'status' = 'approved') end as started,
           coalesce(p.arrived_at, p.received_at) as ended,
           (select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_order_lines l where l.order_id = p.id) as gross
      from purchase_orders p where p.status not in ('draft', 'cancelled')),
  timed as (
    select o.supplier_id, x.days, o.status = 'received' as done, o.status = 'received' and o.ended is not null as exact
      from o cross join lateral (select case
        when o.started is null then null
        when o.status <> 'received' then (select w from work_days(o.started, now()) w where w > 2)   -- لم يكتمل وصوله وتجاوز يومي عمل
        when o.ended is null then   -- تاريخ بدون وقت
          case when o.received_date <= (o.started at time zone 'Asia/Kuwait')::date then 0.5
               else work_days(((o.started at time zone 'Asia/Kuwait')::date + 1)::timestamp at time zone 'Asia/Kuwait',
                              (o.received_date + 1)::timestamp at time zone 'Asia/Kuwait') end
        when o.ended < o.started or (o.arrived_at is null and o.ended < o.started + interval '15 minutes') then null
        else work_days(o.started, o.ended) end as days) x),
  speed as (
    select t.supplier_id, count(t.days)::int as n, avg(t.days) as d, avg(t.days) filter (where t.exact or t.days > 2) as shown,
           avg(greatest(0, 100 - 20 * t.days)) filter (where t.days is not null) as pts
      from timed t group by 1),
  disc as (select o.supplier_id, 100 * sum(coalesce(o.discount, 0)) / nullif(sum(o.gross), 0) as pct from o group by 1),
  offer as (   -- العروض التي سعّرت كل الأصناف
    select s.rfq_id, s.supplier_id, sum(qq.unit_price * l.quantity) as total
      from rfq_suppliers s join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     group by s.id, s.rfq_id, s.supplier_id having count(*) = (select count(*) from rfq_lines x where x.rfq_id = s.rfq_id)),
  versus as (
    select f.supplier_id, 100 * (a.av - f.total) / a.av as pct
      from offer f join (select rfq_id, avg(total) as av from offer group by 1 having count(*) > 1) a on a.rfq_id = f.rfq_id where a.av > 0),
  price as (select v.supplier_id, count(*)::int as n, avg(v.pct) as pct from versus v group by 1),
  pts as (
    select s.id, sp.n as sn, sp.d, sp.shown, case when sp.n > 0 then sp.pts end as sp, pr.n as pn, pr.pct as opct, di.pct as dpct,
           case when pr.n > 0 then least(100, greatest(0, 70 + 2 * (pr.pct + coalesce(di.pct, 0)))) end as pp
      from suppliers s left join speed sp on sp.supplier_id = s.id left join price pr on pr.supplier_id = s.id left join disc di on di.supplier_id = s.id)
  select p.id, round(case when p.sp is null then p.pp when p.pp is null then p.sp else (p.sp + p.pp) / 2 end)::int,
         greatest(coalesce(p.sn, 0), coalesce(p.pn, 0)) < 3,
         case when p.sp is null then null when p.d <= 1 then 'fast' when p.d <= 2 then 'mid' else 'slow' end,
         round(p.sp)::int, round(p.pp)::int, coalesce(p.sn, 0), round(p.shown, 4),
         (select (extract(epoch from coalesce(v->>'end', '17:00')::time - coalesce(v->>'start', '08:00')::time) / 60)::int
            from (select (select value from app_settings where key = 'approval_reminders') as v) c),
         (select count(*)::int from timed t where t.supplier_id = p.id and t.done and t.days is null),
         coalesce(p.pn, 0), case when not mprice_hidden() then round(p.opct, 1) end, case when not mprice_hidden() then round(p.dpct, 1) end
    from pts p
   where supplier_reader() and (p.sn is not null or p.pn is not null)
$$;
revoke execute on function public.supplier_ratings() from public, anon;
grant execute on function public.supplier_ratings() to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
--  سد ثغرات فحص الحماية (٢٦ ديسمبر ٢٠٢٦)
--  ١) الحساب الجديد يبدأ موقوفاً حتى يفعّله مدير النظام (إلا من اعتمده المدير مسبقاً)
--  ٢) صور التواقيع في جدول مستقل، وتظهر فقط مع المستند الذي يراه الموظف
--  ٣) اسم الموظف وجواله، ومن أنشأ المستند ومن اعتمده: لا يكتبها الموظف بنفسه
--  ٤) ملفات الفواتير والدفع لا تُحذف ولا تُستبدل، ولا يفتحها إلا من يرى مستندها
--  ٥) الموظف المحدد بقسائم لا يعمل خارجها
--  يمكن تشغيله أكثر من مرة. يُشغَّل بعد supplier_rating.sql
-- =====================================================================

-- ---------------------------------------------------------------------
--  ١) الحسابات الجديدة
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  a public.grg_approvals;
  v_first boolean := not exists (select 1 from public.profiles);
  v_on boolean;
begin
  select * into a from public.grg_approvals where email = lower(trim(new.email));
  -- اعتماد لم يُستخدم بعد: يدخل مباشرة. غير ذلك ينتظر التفعيل
  v_on := v_first or (a.email is not null and a.used_at is null);
  insert into public.profiles (id, email, full_name, role, perms, building_ids, whatsapp, active)
  values (
    new.id,
    new.email,
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), a.full_name, split_part(new.email, '@', 1)),
    case when v_first then 'admin'::app_role
         when a.email is not null then a.role
         else 'viewer'::app_role end,
    coalesce(a.perms, '{}'::jsonb),
    coalesce(a.building_ids, '{}'::bigint[]),
    a.whatsapp,
    v_on
  );
  if a.email is not null then
    update public.grg_approvals set used_at = now() where email = a.email;
  end if;
  if not v_on then
    perform notify_roles(array['admin'], null, 'user_pending', 'حساب جديد ينتظر تفعيلك', 'A new account is waiting for activation',
      coalesce(nullif(left(new.raw_user_meta_data->>'full_name', 100), ''), '') || ' — ' || new.email, '#/users');
  end if;
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- ---------------------------------------------------------------------
--  ٢) التواقيع
-- ---------------------------------------------------------------------
create table if not exists public.profile_signatures (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  signature text not null check (signature like 'data:image/png;base64,%' and length(signature) < 400000),
  updated_at timestamptz not null default now()
);
alter table public.profile_signatures enable row level security;
revoke all on public.profile_signatures from anon, authenticated;
grant select on public.profile_signatures to authenticated;
drop policy if exists sig_read on public.profile_signatures;
create policy sig_read on public.profile_signatures for select to authenticated
  using (public.my_role() is not null and (user_id = auth.uid() or public.my_role() = 'admin'));

-- أي توقيع يُكتب في profiles (من نسخة قديمة مفتوحة من الموقع) يُنقل إلى الجدول المستقل
create or replace function public.profile_signature_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.signature is not null then
    insert into profile_signatures (user_id, signature) values (new.id, new.signature)
    on conflict (user_id) do update set signature = excluded.signature, updated_at = now();
    new.signature := null;
  end if;
  return new;
end $$;
revoke execute on function public.profile_signature_move() from public, anon, authenticated;
drop trigger if exists trg_zz_signature_move on public.profiles;
create trigger trg_zz_signature_move before update of signature on public.profiles
  for each row execute function public.profile_signature_move();
update public.profiles set signature = signature where signature is not null;

create or replace function public.set_signature(p_user uuid, p_signature text)
returns void language plpgsql security definer set search_path = public as $$
declare uname text; lbl text;
begin
  if my_role() is null or p_user is null or (p_user <> auth.uid() and my_role() <> 'admin') then raise exception 'NOT_ALLOWED'; end if;
  if p_signature is null then
    delete from profile_signatures where user_id = p_user;
  else
    insert into profile_signatures (user_id, signature) values (p_user, p_signature)
    on conflict (user_id) do update set signature = excluded.signature, updated_at = now();
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  select coalesce(nullif(full_name, ''), email) into lbl from profiles where id = p_user;
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, new_data)
  values (auth.uid(), uname, 'update', 'profiles', p_user::text, left(lbl, 200), array['signature'],
          jsonb_build_object('signature', case when p_signature is not null then '[signature]' end));
end $$;
revoke execute on function public.set_signature(uuid, text) from public, anon;
grant execute on function public.set_signature(uuid, text) to authenticated;

-- تواقيع مستند واحد: pr طلب شراء، po أمر شراء، ret مرتجع — لمن يرى المستند نفسه
create or replace function public.doc_signatures(p_kind text, p_id bigint)
returns table (user_id uuid, signature text)
language sql stable security definer set search_path = public as $$
  with o as (
    select x.id, x.request_id, x.created_by, x.approved_by, x.status from purchase_orders x
     where p_kind = 'po' and x.id = p_id and my_role() is not null and can_read_po() and wh_ok(x.warehouse_id)
  ), r as (
    select x.id from purchase_requests x
     where my_role() is not null and can_see_pr(x.requested_by, x.request_type)
       and (wh_ok(x.warehouse_id) or x.requested_by = auth.uid())
       and ((p_kind = 'pr' and x.id = p_id) or x.id in (select request_id from o))
  ), who as (
    select created_by as uid from o
    union select approved_by from o where status <> 'draft'
    union select e.user_id from purchase_request_events e where e.request_id in (select id from r)
    union select t.created_by from purchase_returns t
           where p_kind = 'ret' and t.id = p_id and my_role() is not null and can_read_po() and wh_ok(t.warehouse_id)
  )
  select s.user_id, s.signature from profile_signatures s where s.user_id in (select uid from who)
$$;
revoke execute on function public.doc_signatures(text, bigint) from public, anon;
grant execute on function public.doc_signatures(text, bigint) to authenticated;

-- ---------------------------------------------------------------------
--  ٣) بيانات لا يكتبها الموظف بنفسه
-- ---------------------------------------------------------------------
create or replace function public.guard_profile_self()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not has_role(array['admin'])
     and (new.full_name is distinct from old.full_name or new.whatsapp is distinct from old.whatsapp
          or new.grg_suspended is distinct from old.grg_suspended or new.created_at is distinct from old.created_at) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
revoke execute on function public.guard_profile_self() from public, anon, authenticated;
drop trigger if exists trg_guard_profile_self on public.profiles;
create trigger trg_guard_profile_self before update on public.profiles
  for each row execute function public.guard_profile_self();

-- الدوال الداخلية (الاعتماد وإصدار الأمر) تكتب هذه الحقول، والموظف لا يكتبها مباشرة
create or replace function public.guard_po_people()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'INSERT' then
    new.created_by := auth.uid(); new.approved_by := null; new.request_id := null; new.number := null;
  elsif (new.created_by, new.approved_by, new.request_id, new.number)
        is distinct from (old.created_by, old.approved_by, old.request_id, old.number) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_a_guard_people on public.purchase_orders;
create trigger trg_a_guard_people before insert or update on public.purchase_orders
  for each row execute function public.guard_po_people();

create or replace function public.guard_pr_people()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'INSERT' then
    new.priced_by := null; new.priced_at := null; new.prop_by := null; new.prop_at := null; new.gm_by := null; new.gm_at := null;
    new.fin_by := null; new.fin_at := null; new.final_by := null; new.final_at := null; new.po_id := null; new.number := null;
  elsif (new.priced_by, new.priced_at, new.prop_at, new.gm_at, new.fin_at, new.final_at)
        is distinct from (old.priced_by, old.priced_at, old.prop_at, old.gm_at, old.fin_at, old.final_at) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_a_guard_people on public.purchase_requests;
create trigger trg_a_guard_people before insert or update on public.purchase_requests
  for each row execute function public.guard_pr_people();

-- ---------------------------------------------------------------------
--  ٤) الملفات (الموقع لا يحذف ولا يستبدل أي ملف، فالحذف لمدير النظام فقط)
-- ---------------------------------------------------------------------
-- المسار: po/رقم/.. ، po_pdf/رقم/.. ، pr/رقم/.. ، proof/po/رقم/.. ، proof/pr/رقم/.. ، proof/sup/رقم/.. ، warranty/رقم/.. ، rfq_pdf/رقم/..
create or replace function public.doc_file_ok(p_name text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare p text[] := string_to_array(p_name, '/'); k text := p[1]; n text := p[2]; v bigint;
begin
  if my_role() is null then return false; end if;
  if my_role() = 'admin' then return true; end if;
  if k = 'proof' then k := p[2]; n := p[3]; if k = 'sup' then return can_supplier_balance(); end if; end if;
  if n !~ '^\d{1,15}$' or n is null then return false; end if;
  v := n::bigint;
  if k in ('po', 'po_pdf') then
    return (can_read_po() and exists (select 1 from purchase_orders o where o.id = v and wh_ok(o.warehouse_id))) or pr_file_ok(p_name);
  elsif k = 'pr' then
    return (can_read_po() and exists (select 1 from purchase_requests r where r.id = v and wh_ok(r.warehouse_id))) or pr_file_ok(p_name);
  elsif k = 'warranty' then
    return exists (select 1 from unnest(array['view_buildings', 'warranty_add', 'warranty_edit', 'mpr', 'mprice', 'view_mrequests']) x where has_perm(x))
       and exists (select 1 from unit_warranties w join building_units u on u.id = w.unit_id where w.id = v and bld_ok(u.building_id));
  elsif k = 'rfq_pdf' then
    return exists (select 1 from rfqs q where q.id = v and (wh_ok(q.warehouse_id) or q.created_by = auth.uid())
                    and (pr_perm(q.request_type, 'rfq') or can_see_pr(q.created_by, q.request_type))
                    and (q.request_type is distinct from 'maintenance' or not mprice_hidden()));
  end if;
  return false;
end $$;
revoke execute on function public.doc_file_ok(text) from public, anon;
grant execute on function public.doc_file_ok(text) to authenticated;

drop policy if exists invoices_read on storage.objects;
create policy invoices_read on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.doc_file_ok(name));
drop policy if exists invoices_update on storage.objects;
drop policy if exists invoices_delete on storage.objects;
create policy invoices_delete on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and public.my_role() = 'admin');

-- ---------------------------------------------------------------------
--  ٥) حدود القسائم
-- ---------------------------------------------------------------------
create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text in ('draft', 'submitted') and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and public.pr_perm(r.request_type, 'price') and public.wh_ok(r.warehouse_id))))
$$;

create or replace function public.rfq_can(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and pr_perm(r.request_type, 'rfq') and (wh_ok(r.warehouse_id) or r.created_by = auth.uid()))
$$;

alter policy po_insert on public.purchase_orders
  with check (has_perm('po') and status = 'draft'::po_status and wh_ok(warehouse_id));
alter policy po_update on public.purchase_orders
  using (status = 'draft'::po_status and has_perm('po_edit') and wh_ok(warehouse_id))
  with check (status = 'draft'::po_status and wh_ok(warehouse_id));
alter policy po_delete on public.purchase_orders
  using (status = 'draft'::po_status and wh_ok(warehouse_id)
         and (has_perm('po_del') or (has_perm('po') and created_by = auth.uid() and po_is_empty(id))));
alter policy pr_delete on public.purchase_requests
  using ((status::text = 'submitted' and (requested_by = auth.uid() or (pr_perm(request_type, 'del_pr') and wh_ok(warehouse_id))))
         or (status::text = 'draft' and requested_by = auth.uid()));
alter policy rfq_update on public.rfqs
  using ((pr_perm(request_type, 'rfq') and (wh_ok(warehouse_id) or created_by = auth.uid())) or rfq_owner_can_edit(id));
alter policy rfq_delete on public.rfqs
  using (((pr_perm(request_type, 'rfq') or pr_perm(request_type, 'del_pr')) and (wh_ok(warehouse_id) or created_by = auth.uid())) or rfq_owner_can_edit(id));

alter policy write_update on public.buildings using (has_perm('buildings_edit') and bld_ok(id)) with check (has_perm('buildings_edit') and bld_ok(id));
alter policy write_delete on public.buildings using (has_perm('del_buildings') and bld_ok(id));
alter policy bu_insert on public.building_units with check (has_perm('units_add') and bld_ok(building_id));
alter policy bu_update on public.building_units using (has_perm('units_edit') and bld_ok(building_id)) with check (has_perm('units_edit') and bld_ok(building_id));
alter policy bu_delete on public.building_units using (has_perm('units_edit') and bld_ok(building_id));
alter policy ui_insert on public.unit_items with check (has_perm('units_add') and exists (select 1 from building_units u where u.id = unit_id));
alter policy ui_update on public.unit_items using (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id))
  with check (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy ui_delete on public.unit_items using (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_insert on public.unit_warranties with check (has_perm('warranty_add') and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_update on public.unit_warranties
  using ((has_perm('warranty_edit') or (has_perm('warranty_add') and doc_path is null)) and exists (select 1 from building_units u where u.id = unit_id))
  with check ((has_perm('warranty_edit') or has_perm('warranty_add')) and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_delete on public.unit_warranties using (has_perm('warranty_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy write_update on public.warehouses using (has_perm('warehouses_edit') and (kind <> 'site' or wh_ok(id)))
  with check (has_perm('warehouses_edit') and (kind <> 'site' or wh_ok(id)));
alter policy write_delete on public.warehouses using (has_perm('del_warehouses') and (kind <> 'site' or wh_ok(id)));

-- سطر الفحص يُضاف داخل الدوال الموجودة، ويتوقف كل شيء إذا كانت الدالة غير متوقعة
create or replace function pg_temp.fn_patch(p_fn text, p_mark text, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn::regprocedure);
begin
  if position(p_mark in d) > 0 then return; end if;
  if (length(d) - length(replace(d, p_old, ''))) / length(p_old) <> 1 then raise exception 'unexpected definition: %', p_fn; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.fn_patch('public.pr_action(bigint,text,text)', 'wh_ok(pr.warehouse_id)',
  'if not found then raise exception ''PR not found''; end if;',
  'if not found then raise exception ''PR not found''; end if;
  if not (wh_ok(pr.warehouse_id) or pr.requested_by is not distinct from auth.uid()) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.set_po_status(bigint,po_status)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''PO not found''; end if;',
  'if not found then raise exception ''PO not found''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.set_po_discount(bigint,numeric)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''NOT_FOUND''; end if;',
  'if not found then raise exception ''NOT_FOUND''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.create_purchase_return(bigint,date,text,jsonb)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''PO not found''; end if;',
  'if not found then raise exception ''PO not found''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
-- النقل: من مخزن قسائمه أو من المخزن الرئيسي، وإليهما فقط
select pg_temp.fn_patch('public.transfer_stock(bigint,bigint,bigint,numeric,text)', 'w.kind = ''site''',
  'if p_from = p_to then',
  'if exists (select 1 from warehouses w where w.id in (p_from, p_to) and w.kind = ''site'' and not wh_ok(w.id)) then raise exception ''NOT_ALLOWED''; end if;
  if p_from = p_to then');
-- عمود «له توقيع» في النسخة الاحتياطية
select pg_temp.fn_patch('public.backup_sheets()', 'profile_signatures',
  'bk_yn(p.signature is not null)', 'bk_yn(exists (select 1 from profile_signatures sg where sg.user_id = p.id))');

-- =====================================================================
--  إصلاح الحسابات (٢٦ ديسمبر ٢٠٢٦)
--  ١) paid_amount: المبلغ المدفوع فعلاً لأمر الشراء، ولا يتغير إذا عُدّل الأمر أو أُلغي أو أُرجع منه بعد الدفع
--  ٢) المرتجع يحمل حصته من خصم المورد، فلا ترجع قيمة أكبر مما دُفع
--  ٣) مصروف القسيمة والميزانية بعد طرح المرتجع
--  ٤) تكلفة الصنف = متوسط سعر الشراء بعد الخصم، وكل حركة تحفظ تكلفتها وقت حدوثها
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد supplier_rating.sql
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- ---------------------------------------------------------------------
--  المرتجع وخصم المورد
-- ---------------------------------------------------------------------
alter table public.purchase_returns add column if not exists discount numeric(14,3) not null default 0 check (discount >= 0);

create or replace function public.po_returns_value(p_order bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum((select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_return_lines l where l.return_id = r.id) - r.discount), 0)
    from purchase_returns r where r.order_id = p_order
$$;
revoke execute on function public.po_returns_value(bigint) from public, anon, authenticated;

-- حصة المرتجع من خصم الأمر: بنسبة ما أُرجع، وآخر مرتجع يأخذ الباقي بالضبط
create or replace function public.po_return_discount(p_return bigint)
returns numeric language sql stable security definer set search_path = public as $$
  with r as (select id, order_id from purchase_returns where id = p_return),
  g as (select coalesce(sum(l.quantity * l.unit_price), 0) as v from purchase_order_lines l join r on l.order_id = r.order_id),
  a as (select coalesce(sum(l.quantity * l.unit_price), 0) as total, coalesce(sum(l.quantity * l.unit_price) filter (where x.id = r.id), 0) as this
          from r join purchase_returns x on x.order_id = r.order_id join purchase_return_lines l on l.return_id = x.id),
  p as (select coalesce(sum(x.discount), 0) as v from r join purchase_returns x on x.order_id = r.order_id and x.id <> r.id)
  select case when g.v > 0 then least(round(a.this, 3), greatest(0, round(o.discount * least(a.total / g.v, 1), 3) - p.v)) else 0 end
    from r join purchase_orders o on o.id = r.order_id, g, a, p
$$;
revoke execute on function public.po_return_discount(bigint) from public, anon, authenticated;

-- تكلفة وحدة البند بعد خصم الأمر (فارغة إذا كان بلا سعر)
create or replace function public.po_line_cost(p_line bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select case when l.unit_price > 0 then round(l.unit_price * (g.v - o.discount) / g.v, 6) end
    from purchase_order_lines l join purchase_orders o on o.id = l.order_id,
         lateral (select sum(x.quantity * x.unit_price) as v from purchase_order_lines x where x.order_id = o.id) g
   where l.id = p_line
$$;
revoke execute on function public.po_line_cost(bigint) from public, anon, authenticated;

select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
$a$,
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
  update purchase_returns set discount = po_return_discount(r_id) where id = r_id;
$a$);
select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$select round(coalesce(sum(quantity * unit_price), 0), 3) into done from$a$,
  $a$select round(coalesce(sum(quantity * unit_price), 0), 3) - (select discount from purchase_returns where id = r_id) into done from$a$);
select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$po.warehouse_id, -qty, l.unit_price, 'po_return'$a$, $a$po.warehouse_id, -qty, po_line_cost(l.id), 'po_return'$a$);

-- التقارير
select pg_temp.swap('public.plot_spending_report(date,date)',
  'select x.warehouse_id as wid, sum(l.quantity * l.unit_price) as v
      from purchase_returns x join purchase_return_lines l on l.return_id = x.id',
  'select x.warehouse_id as wid, sum((select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_return_lines l where l.return_id = x.id) - x.discount) as v
      from purchase_returns x');
select pg_temp.swap('public.report_direct_deliveries(date,date,bigint[])',
  'l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
',
  'l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
           * coalesce(1 - x.discount / nullif((select sum(y.quantity * y.unit_price) from purchase_return_lines y where y.return_id = x.id), 0), 1)
');
select pg_temp.swap('public.backup_sheets()',
  '(select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_return_lines l where l.return_id = x.id)',
  '(select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) - x.discount from purchase_return_lines l where l.return_id = x.id)');
do $$ begin
  if to_regprocedure('public.export_expenses_for_costing(text)') is not null then
    perform pg_temp.swap('public.export_expenses_for_costing(text)',
      'round(coalesce(ret.value, 0) + coalesce(o.discount, 0), 3)', 'round(po_returns_value(o.id) + coalesce(o.discount, 0), 3)');
  end if;
end $$;

-- ---------------------------------------------------------------------
--  مصروف القسيمة والميزانية بعد المرتجع
-- ---------------------------------------------------------------------
create or replace function public.building_spent(p_wh bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - o.discount - po_returns_value(o.id)), 0)
    from purchase_orders o
   where o.warehouse_id = p_wh and o.status not in ('draft', 'cancelled')
$$;
select pg_temp.swap('public.plot_spending()', '- coalesce(o.discount, 0))', '- coalesce(o.discount, 0) - po_returns_value(o.id))');

drop trigger if exists trg_budget_ret on public.purchase_returns;
create constraint trigger trg_budget_ret after insert or delete or update of discount on public.purchase_returns
  deferrable initially deferred for each row execute function public.budget_po_check();

-- ---------------------------------------------------------------------
--  المبلغ المدفوع فعلاً
--  فارغ: الأمر غير مدفوع، أو مدفوع من رصيد المورد (المبلغ في supplier_ledger)
-- ---------------------------------------------------------------------
alter table public.purchase_orders add column if not exists paid_amount numeric(14,3) check (paid_amount >= 0);

create or replace function public.po_paid_amount_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user = 'authenticated' then new.paid_amount := case when tg_op = 'UPDATE' then old.paid_amount end; end if;
  if not coalesce(new.paid, false) or new.payment_method = 'balance' then new.paid_amount := null; end if;
  return new;
end $$;
drop trigger if exists trg_zz_po_paid_amount on public.purchase_orders;
create trigger trg_zz_po_paid_amount before insert or update on public.purchase_orders
  for each row execute function public.po_paid_amount_guard();

-- عند الدفع يُحفظ المستحق كاملاً (بعد الخصم والمرتجع). مؤجّل لنهاية العملية حتى تكتمل البنود والخصم
create or replace function public.po_paid_amount_fill()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update purchase_orders o set paid_amount = greatest(0, round(g.v - o.discount - po_returns_value(o.id), 3))
    from (select sum(quantity * unit_price) as v from purchase_order_lines where order_id = new.id) g
   where o.id = new.id and o.paid and o.payment_method is distinct from 'balance' and o.paid_amount is null and g.v is not null;
  return null;
end $$;
revoke execute on function public.po_paid_amount_fill() from public, anon, authenticated;
drop trigger if exists trg_po_paid_fill on public.purchase_orders;
create constraint trigger trg_po_paid_fill after insert or update of paid, payment_method on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_paid_amount_fill();

-- تصحيح المبلغ المدفوع (دفعت الفرق بعد تعديل الأمر، أو أعاد المورد لك مبلغاً)
create or replace function public.set_paid_amount(p_id bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare po record; net numeric; a numeric := round(p_amount, 3);
begin
  if not doc_perm('po', p_id, 'pay') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found or not po.paid or po.payment_method is not distinct from 'balance' then raise exception 'NOT_ALLOWED'; end if;
  if a is not distinct from po.paid_amount then return; end if;
  select round(coalesce(sum(quantity * unit_price), 0) - po.discount, 3) into net from purchase_order_lines where order_id = p_id;
  if a is null or a < 0 or a > greatest(net, coalesce(po.paid_amount, 0)) then raise exception 'PAID_AMOUNT_INVALID'; end if;
  update purchase_orders set paid_amount = a where id = p_id;
end $$;
revoke execute on function public.set_paid_amount(bigint, numeric) from public, anon;
grant execute on function public.set_paid_amount(bigint, numeric) to authenticated;

-- الأوامر المدفوعة سابقاً: قيمتها الحالية، كما كان الموقع يحسبها
update public.purchase_orders o set paid_amount = greatest(0, round(g.v - o.discount - po_returns_value(o.id), 3))
  from (select order_id, sum(quantity * unit_price) as v from public.purchase_order_lines group by order_id) g
 where g.order_id = o.id and o.paid and o.payment_method is distinct from 'balance' and o.paid_amount is null;

-- ---------------------------------------------------------------------
--  متوسط تكلفة الصنف
-- ---------------------------------------------------------------------
drop trigger if exists trg_a_movement_cost_edit on public.stock_movements;
drop trigger if exists trg_movement_replay on public.stock_movements;
alter table public.item_cost_store alter column unit_cost type numeric(16,6);
alter table public.stock_movements alter column unit_cost type numeric(16,6);
alter table public.stock_movements add column if not exists cost_auto boolean not null default false;   -- التكلفة وضعها النظام من المتوسط
alter table public.stock_movements add column if not exists ref_line_id bigint;                          -- بند أمر الشراء المستلم

-- حركات قديمة بلا تكلفة: تُثبَّت على التكلفة الحالية
update public.stock_movements m set unit_cost = c.unit_cost, cost_auto = true
  from public.item_cost_store c where c.item_id = m.item_id and m.unit_cost is null and c.unit_cost > 0;

-- متوسط جديد بعد حركة: الوارد بتكلفته، ومرتجع المورد يخرج بتكلفة شرائه، وغيرهما لا يغيّر المتوسط
create or replace function public.next_avg_cost(p_avg numeric, p_stock numeric, p_type text, p_qty numeric, p_cost numeric)
returns numeric language sql immutable set search_path = public as $$
  select case
    when coalesce(p_cost, 0) <= 0 or not (p_qty > 0 or p_type = 'return_out') then p_avg
    when p_qty > 0 and (p_stock <= 0 or coalesce(p_avg, 0) = 0) then p_cost
    when p_stock + p_qty > 0 and p_stock * p_avg + p_qty * p_cost > 0 then round((p_stock * p_avg + p_qty * p_cost) / (p_stock + p_qty), 6)
    else p_avg end
$$;
revoke execute on function public.next_avg_cost(numeric, numeric, text, numeric, numeric) from public, anon, authenticated;

-- قبل تعديل الرصيد (الاسم trg_a_ يسبق trg_apply_stock_movement)
create or replace function public.movement_cost()
returns trigger language plpgsql security definer set search_path = public as $$
declare cur numeric; total numeric; q numeric; nxt numeric;
begin
  insert into item_cost_store (item_id, unit_cost) values (new.item_id, 0) on conflict (item_id) do nothing;
  select unit_cost into cur from item_cost_store where item_id = new.item_id for update;
  q := case when new.movement_type::text in ('issue', 'transfer_out', 'return_out') then -abs(new.quantity) else new.quantity end;
  new.cost_auto := coalesce(new.unit_cost, 0) = 0;
  if new.cost_auto then new.unit_cost := nullif(cur, 0); return new; end if;
  select coalesce(sum(quantity), 0) into total from stock where item_id = new.item_id;
  nxt := next_avg_cost(cur, total, new.movement_type::text, q, new.unit_cost);
  if nxt is distinct from cur then update item_cost_store set unit_cost = nxt where item_id = new.item_id; end if;
  return new;
end $$;
revoke execute on function public.movement_cost() from public, anon, authenticated;
drop trigger if exists trg_a_movement_cost on public.stock_movements;
create trigger trg_a_movement_cost before insert on public.stock_movements
  for each row execute function public.movement_cost();

-- تعديل تكلفة حركة من الشاشة (تعرض ٣ خانات): نفس الرقم لا يغيّر شيئاً
create or replace function public.movement_cost_edit()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_setting('app.cost_sync', true) = 'on' then return new; end if;
  if round(new.unit_cost, 3) is not distinct from round(old.unit_cost, 3) then new.unit_cost := old.unit_cost;
  else new.cost_auto := coalesce(new.unit_cost, 0) = 0; end if;
  return new;
end $$;
drop trigger if exists trg_a_movement_cost_edit on public.stock_movements;
create trigger trg_a_movement_cost_edit before update of unit_cost on public.stock_movements
  for each row execute function public.movement_cost_edit();

-- إعادة حساب متوسط الصنف من أول حركة، بعد تصحيح أو حذف حركة. تكلفة كتبها المدير بيده في صفحة الأصناف بعد أول حركة لا تدخل فيه
create or replace function public.item_cost_replay(p_item bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; cur numeric; total numeric := 0; n int := 0;
begin
  perform 1 from item_cost_store where item_id = p_item for update;
  if not found then return; end if;
  perform set_config('app.cost_sync', 'on', true);
  for m in select id, movement_type::text as k, quantity, unit_cost, cost_auto from stock_movements where item_id = p_item order by created_at, id loop
    n := n + 1;
    if n = 1 and m.cost_auto then cur := m.unit_cost; end if;
    if m.cost_auto or coalesce(m.unit_cost, 0) = 0 then
      if cur is not null and (cur is distinct from m.unit_cost or not m.cost_auto) then
        update stock_movements set unit_cost = cur, cost_auto = true where id = m.id;
      end if;
    else
      cur := next_avg_cost(cur, total, m.k, m.quantity, m.unit_cost);
    end if;
    total := total + m.quantity;
  end loop;
  perform set_config('app.cost_sync', 'off', true);
  if cur > 0 then update item_cost_store set unit_cost = cur where item_id = p_item and unit_cost is distinct from cur; end if;
end $$;
revoke execute on function public.item_cost_replay(bigint) from public, anon, authenticated;

create or replace function public.movement_cost_replay()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.quantity = old.quantity and new.created_at = old.created_at
     and (new.unit_cost is not distinct from old.unit_cost or new.cost_auto) then return null; end if;
  perform item_cost_replay(old.item_id);
  return null;
end $$;
revoke execute on function public.movement_cost_replay() from public, anon, authenticated;
drop trigger if exists trg_movement_replay on public.stock_movements;
create constraint trigger trg_movement_replay after delete or update of quantity, unit_cost, created_at on public.stock_movements
  deferrable initially deferred for each row execute function public.movement_cost_replay();

-- تصحيح سعر أو كمية أو خصم أمر مستلم: تتبعه تكلفة ما استُلم منه
create or replace function public.po_cost_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare oid_ bigint;
begin
  if tg_table_name = 'purchase_orders' then oid_ := new.id;
  else oid_ := case when tg_op = 'DELETE' then old.order_id else new.order_id end; end if;
  if not exists (select 1 from stock_movements where ref_type = 'po' and ref_id = oid_) then return null; end if;
  perform set_config('app.cost_sync', 'on', true);
  update stock_movements m set unit_cost = po_line_cost(l.id), cost_auto = false
    from purchase_order_lines l
   where m.ref_type = 'po' and m.ref_id = oid_ and m.movement_type::text = 'receipt' and l.order_id = oid_ and l.item_id = m.item_id
     and (l.id = m.ref_line_id or (m.ref_line_id is null and not exists (
           select 1 from purchase_order_lines x where x.order_id = oid_ and x.item_id = l.item_id and x.id <> l.id)))
     and po_line_cost(l.id) is not null and m.unit_cost is distinct from po_line_cost(l.id);
  perform set_config('app.cost_sync', 'off', true);
  return null;
end $$;
revoke execute on function public.po_cost_sync() from public, anon, authenticated;
drop trigger if exists trg_cost_pol on public.purchase_order_lines;
create constraint trigger trg_cost_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.po_cost_sync();
drop trigger if exists trg_cost_po on public.purchase_orders;
create constraint trigger trg_cost_po after update of discount on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_cost_sync();

-- الاستلام: التكلفة بعد الخصم، والمتوسط تحسبه الحركة. ما يُسلَّم مباشرة بلا تخزين لا يغيّر متوسط المخزون الموجود
select pg_temp.swap('public.receive_po_line(bigint,numeric,text)',
  $a$quantity, unit_cost, ref_type, ref_id, note)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));$a$,
  $a$quantity, unit_cost, ref_type, ref_id, note, ref_line_id)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, po_line_cost(l.id), 'po', po.id, coalesce(p_note, po.number), l.id);$a$);
select pg_temp.swap('public.receive_po_line(bigint,numeric,text)',
  'update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;',
  'update items set unit_cost = po_line_cost(l.id) where id = l.item_id and l.unit_price > 0 and po.direct_unit
     and not exists (select 1 from stock s where s.item_id = l.item_id and s.quantity > 0);');

-- نفس الرقم المعروض (٣ خانات) من صفحة الأصناف لا يغيّر المتوسط
create or replace function public.item_cost_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_cost is not null then
    insert into item_cost_store as s (item_id, unit_cost) values (new.id, new.unit_cost)
    on conflict (item_id) do update set unit_cost = excluded.unit_cost where round(s.unit_cost, 3) is distinct from round(excluded.unit_cost, 3);
    new.unit_cost := null;
  end if;
  return new;
end $$;

-- =====================================================================
--  إشعارات الصيانة لأصحابها، وإشعارات المقاولات لمدير النظام
--  • الصيانة: لا يصل مدير النظام إشعار بمرحلة يملكها موظف، حتى لو كان هذا الموظف هو من نفّذ المرحلة السابقة.
--    إذا لم يملك المرحلة أي موظف تصل مدير النظام كما كانت. والاستلام يصل صاحب الاعتماد النهائي للصيانة.
--  • المقاولات: يصل مدير النظام إشعار بموافقة المدير العام أيضاً (وكانت تصل المالية فقط)،
--    وإشعار الاستلام لا يصل إلا من يرى طلبات المقاولات.
--  الموافقات والمراحل والصلاحيات كما هي. لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- مرحلة صيانة يملكها موظف غير مدير النظام
create or replace function public.maint_step_held(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select p_key in ('mprice', 'mrfq', 'mprop', 'mgm', 'mfinance', 'mprice_final')
     and exists (select 1 from profiles where active and role::text <> 'admin' and user_perm(id, p_key))
$$;
revoke all on function public.maint_step_held(text) from public, anon, authenticated;

select pg_temp.swap('public.notify_perm(text,uuid,text,text,text,text,text)',
  'if targets is null then', 'if targets is null and not maint_step_held(p_key) then');
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  'if targets is null then', 'if targets is null and not (maint and maint_step_held(pkey)) then');

-- المقاولات: موافقة المدير العام تصل مدير النظام أيضاً
select pg_temp.swap('public.pr_event_notify()',
$a$  elsif new.action = 'gm_approve' then
    perform notify_perm('finance', who,$a$,
$a$  elsif new.action = 'gm_approve' then
    perform notify_users(array(select id from profiles where active and role::text = 'admin' and id is distinct from who
        and exists (select 1 from profiles f where f.active and f.role::text <> 'admin' and f.id is distinct from who and user_perm(f.id, 'finance'))),
      'pr_approved', 'وافق المدير العام على طلب مقاولات', 'GM approved a contracting request',
      pr.number || ' — ' || amount, link);
    perform notify_perm('finance', who,$a$);

-- أمر المقاولات الجديد: لمن يستلم ويرى طلبات المقاولات
select pg_temp.swap('public.pr_event_notify()',
$a$        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_perm('receive', who, 'po_issued',$a$,
$a$        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_users(array(select id from profiles where active and id is distinct from who
          and (role::text = 'admin' or (user_perm(id, 'receive') and user_perm(id, 'see_all_pr')))), 'po_issued',$a$);

-- أمر الصيانة الجديد: إذا كان من أصدره هو من يستلم، ولا مستلم غيره، فلا إشعار لمدير النظام
select pg_temp.swap('public.pr_event_notify()',
$a$ '#/orders/' || po.id);
      end if;
    end if;
    return new;$a$,
$a$ '#/orders/' || po.id)
          where not coalesce(user_perm(who, 'receive'), false)
             or exists (select 1 from profiles where active and role::text <> 'admin' and id is distinct from who and user_perm(id, 'receive'));
      end if;
    end if;
    return new;$a$);

-- الاستلام: أمر الصيانة لأصحاب الاعتماد النهائي للصيانة، وغيره لمدير النظام
create or replace function public.receipt_targets(p_type text)
returns uuid[] language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from profiles
   where active and case when p_type is not distinct from 'maintenance' and maint_step_held('mprice_final')
                         then role::text <> 'admin' and user_perm(id, 'mprice_final') else role::text = 'admin' end
$$;
revoke all on function public.receipt_targets(text) from public, anon, authenticated;

select pg_temp.swap('public.receive_po_batch(bigint,jsonb,text)',
  $a$perform notify_roles(array['admin'], null, 'po_shortage',$a$,
  $a$perform notify_users(receipt_targets(po.request_type), 'po_shortage',$a$);
select pg_temp.swap('public.receive_po_batch(bigint,jsonb,text)',
  $a$p.active and p.role::text = 'admin'
        and not exists$a$,
  $a$p.id = any (receipt_targets(po.request_type))
        and not exists$a$);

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

-- =====================================================================
--  تنبيه موعد السداد حسب نوع الأمر
--  فاتورة الصيانة: لمن يسجّل دفع الصيانة ويرى كل القسائم، ومعه المالية. وإذا لم يوجد موظف كذلك تصل مدير النظام.
--  بقية الفواتير كما كانت: مدير النظام والمالية والمشتريات.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

create or replace function public.invoice_due_targets(p_type text)
returns uuid[] language sql stable security definer set search_path = public as $$
  with payers as (
    select id from profiles
     where p_type is not distinct from 'maintenance' and active and role::text <> 'admin'
       and coalesce(cardinality(building_ids), 0) = 0 and user_perm(id, 'mpay') and user_perm(id, 'view_orders'))
  select coalesce(array_agg(id), '{}') from profiles
   where active and (role::text = 'finance' or id in (select id from payers)
     or (role::text in ('admin', 'purchasing') and not exists (select 1 from payers)))
$$;
revoke all on function public.invoice_due_targets(text) from public, anon, authenticated;

select pg_temp.swap('public.invoice_due_notify()', 'select p.id, p.number, p.invoice_no,', 'select p.id, p.number, p.request_type, p.invoice_no,');
select pg_temp.swap('public.invoice_due_notify()', $a$notify_roles(array['admin', 'finance', 'purchasing'], null, 'invoice_due'$a$,
  $a$notify_users(invoice_due_targets(o.request_type), 'invoice_due'$a$);

notify pgrst, 'reload schema';

-- =====================================================================
--  دور جديد: المدير المالي (finance_manager)
--  صلاحياته الافتراضية مثل دور «المالية»: موافقة المالية على طلبات المقاولات والصيانة،
--  وتنبيه موعد سداد الفواتير. ويضبطها مدير النظام لكل حساب من 🔐 الصلاحيات.
--  لا يغيّر دور أي مستخدم ولا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role add value if not exists 'finance_manager' before 'finance';

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- الصلاحيات الافتراضية (same rules as PERMS in js/app.js)
select pg_temp.swap('public.role_perm_default(text,text)', format('when p_key = %L then p_role in (''finance'')', k),
  format('when p_key = %L then p_role in (''finance_manager'', ''finance'')', k)) from unnest(array['finance', 'mfinance']) k;

-- تنبيه موعد سداد الفواتير
select pg_temp.swap('public.invoice_due_targets(text)', 'role::text = ''finance''', 'role::text in (''finance_manager'', ''finance'')');

-- اسم الدور بالعربي في النسخة الأسبوعية
select pg_temp.swap('public.bk_lbl(text,text)', 'when ''finance'' then ''المالية''',
  'when ''finance_manager'' then ''المدير المالي'' when ''finance'' then ''المالية''');

notify pgrst, 'reload schema';

-- =====================================================================
--  اسم دور المالية (finance) المعروض صار «محاسب» — في النسخة الأسبوعية (واسمه في الموقع من js/i18n.js)
--  الاسم فقط: لا تتغير الصلاحيات ولا أدوار المستخدمين، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
begin
  if position('when ''finance'' then ''محاسب''' in d) > 0 then return; end if;
  if position('when ''finance'' then ''المالية''' in d) = 0 then raise exception 'NOT_FOUND in bk_lbl'; end if;
  execute replace(d, 'when ''finance'' then ''المالية''', 'when ''finance'' then ''محاسب''');
end $$;

-- =====================================================================
--  دفعة واحدة لعدة أوامر شراء من مورد واحد
--  تُسجَّل كلها معاً أو لا يُسجَّل منها شيء، وكل أمر يأخذ مستحقه كاملاً (بعد الخصم والمرتجع) في paid_amount
--  كأنه دُفع وحده من نافذة الدفع. أوامر الدفعة الواحدة لها نفس paid_at بالضبط.
--  p_amounts: المستحق الذي ظهر على الشاشة لكل أمر بنفس الترتيب، وإذا تغيّر أي أمر بعدها تُرفض الدفعة.
--  p_proofs: [{order, path, name}]، وملف كل أمر في مجلده proof/po/<رقم الأمر>/ حتى تبقى صلاحية قراءته كما هي.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد accounting_fixes.sql و contracting_orders_guard.sql
-- =====================================================================
create or replace function public.pay_orders(p_ids bigint[], p_amounts numeric[], p_method text, p_cheque text, p_proofs jsonb default '[]'::jsonb)
returns numeric language plpgsql security definer set search_path = public as $$
declare po record; due numeric; total numeric := 0; sup bigint; n int := 0; f jsonb;
begin
  if coalesce(cardinality(p_ids), 0) = 0 or cardinality(p_ids) > 200 or cardinality(p_ids) is distinct from cardinality(p_amounts)
     or (select count(distinct x) from unnest(p_ids) x) <> cardinality(p_ids) then raise exception 'PAY_NONE'; end if;
  if p_method is null or p_method not in ('cash', 'knet', 'cheque', 'transfer', 'link', 'balance') then raise exception 'NEED_PAY_METHOD'; end if;

  for po in select o.*, a.amount as shown from purchase_orders o join unnest(p_ids, p_amounts) a(id, amount) on a.id = o.id order by o.id for update of o loop
    if not doc_perm('po', po.id, 'pay') then raise exception 'NOT_ALLOWED'; end if;
    if n > 0 and po.supplier_id is distinct from sup then raise exception 'PAY_ONE_SUPPLIER'; end if;
    if po.paid or po.status in ('draft', 'cancelled') then raise exception 'PAY_CHANGED'; end if;
    select round(coalesce(sum(quantity * unit_price), 0) - po.discount - po_returns_value(po.id), 3) into due from purchase_order_lines where order_id = po.id;
    if due <= 0 or abs(due - coalesce(po.shown, 0)) > 0.001 then raise exception 'PAY_CHANGED'; end if;
    sup := po.supplier_id; n := n + 1; total := total + due;
    perform set_payment('po', po.id, p_method, p_cheque, true);
  end loop;
  if n <> cardinality(p_ids) then raise exception 'NOT_ALLOWED'; end if;

  for f in select * from jsonb_array_elements(coalesce(p_proofs, '[]'::jsonb)) loop
    if not coalesce((f->>'order')::bigint = any (p_ids) and starts_with(f->>'path', 'proof/po/' || (f->>'order') || '/'), false) then raise exception 'NOT_ALLOWED'; end if;
    perform edit_payment_proof('po', (f->>'order')::bigint, f->>'path', f->>'name', null);
  end loop;
  return total;
end $$;
revoke execute on function public.pay_orders(bigint[], numeric[], text, text, jsonb) from public, anon;
grant execute on function public.pay_orders(bigint[], numeric[], text, text, jsonb) to authenticated;

notify pgrst, 'reload schema';

-- =====================================================================
--  نائب وقت الغياب
--  مدير النظام يختار من ينوب عن صاحب مرحلة موافقة، من تاريخ إلى تاريخ (بتوقيت الكويت).
--  • النائب يأخذ المراحل المختارة وحدها خلال المدة، ولا يُكتب شيء في صلاحياته: بعد آخر يوم ترجع وحدها.
--  • إشعارات المرحلة وتذكيراتها تصل النائب بدل الغائب. والغائب يبقى قادراً على الموافقة إذا دخل بنفسه.
--  • إذا أُوقف حساب الغائب أو سُحبت منه المرحلة تتوقف النيابة عنها.
--  • من لا يعمل على المقاولات (أو الصيانة) لا تنتقل إليه مراحلها إلا بتأكيد صريح من مدير النظام (p_cross).
--  • سجل الموافقات يحفظ «نيابة عن». لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

create table if not exists public.deputies (
  id bigint generated always as identity primary key,
  principal_id uuid not null references public.profiles(id) on delete cascade,
  deputy_id uuid not null references public.profiles(id) on delete cascade,
  keys text[] not null,
  from_date date not null,
  to_date date not null,
  created_by uuid,
  created_at timestamptz not null default now(),
  ended_at timestamptz,
  check (principal_id <> deputy_id),
  check (to_date >= from_date),
  check (cardinality(keys) > 0 and keys <@ array['price', 'gm', 'finance', 'price_final', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final'])
);
create index if not exists deputies_deputy_idx on public.deputies (deputy_id) where ended_at is null;
create index if not exists deputies_principal_idx on public.deputies (principal_id) where ended_at is null;
-- القراءة والكتابة من الدوال فقط
alter table public.deputies enable row level security;
revoke all on public.deputies from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'backup_reader') then grant select on public.deputies to backup_reader; end if;
end $$;

create or replace function public.kw_today() returns date language sql stable set search_path = public as $$
  select (now() at time zone 'Asia/Kuwait')::date
$$;

-- المراحل السارية اليوم: صف لكل مرحلة ما زال الغائب يملكها بنفسه، وحسابه وحساب النائب مفعّلان
create or replace function public.deputy_steps_now()
returns table (principal_id uuid, deputy_id uuid, step text) language sql stable security definer set search_path = public as $$
  select d.principal_id, d.deputy_id, k
    from deputies d
    join profiles p on p.id = d.principal_id and p.active
    join profiles s on s.id = d.deputy_id and s.active
    cross join lateral unnest(d.keys) k
   where d.ended_at is null and kw_today() between d.from_date and d.to_date
     and perm_eff(p.role::text, p.perms, k)
$$;
revoke all on function public.deputy_steps_now() from public, anon, authenticated;

-- عمّن ينوب هذا الحساب الآن في هذه المرحلة (ورؤية الطلبات تأتي مع مرحلتها)
create or replace function public.deputy_for(p_uid uuid, p_key text)
returns uuid language sql stable security definer set search_path = public as $$
  select principal_id from deputy_steps_now()
   where deputy_id = p_uid
     and (step = p_key or p_key = case when step like 'm%' then 'see_all_mpr' else 'see_all_pr' end)
   limit 1
$$;
revoke all on function public.deputy_for(uuid, text) from public, anon, authenticated;

-- صاحب المرحلة غائب الآن وله نائب فيها
create or replace function public.step_away(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from deputy_steps_now() where principal_id = p_uid and step = p_key)
$$;
revoke all on function public.step_away(uuid, text) from public, anon, authenticated;

-- كل الصلاحيات تمر من هاتين الدالتين: صلاحية الحساب نفسه، أو نيابته الآن
create or replace function public.user_perm(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select case when perm_eff(p.role::text, p.perms, p_key) then true else deputy_for(p.id, p_key) is not null end
                     from profiles p where p.id = p_uid and p.active), false)
$$;
create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select user_perm(auth.uid(), p_key)
$$;

-- الإشعارات والتذكيرات: للنائب بدل الغائب (ولو كان النائب مدير النظام)
select pg_temp.swap('public.notify_perm(text,uuid,text,text,text,text,text)',
  $a$where active and role::text <> 'admin' and public.user_perm(id, p_key) and id is distinct from p_exclude;$a$,
  $a$where active and (role::text <> 'admin' or deputy_for(id, p_key) is not null) and public.user_perm(id, p_key)
     and not step_away(id, p_key) and id is distinct from p_exclude;$a$);
select pg_temp.swap('public.pr_waiting(bigint,uuid)',
  $a$     and p.role::text <> 'admin' and public.user_perm(p.id, case when maint then pkey else prole end);$a$,
  $a$     and (p.role::text <> 'admin' or deputy_for(p.id, case when maint then pkey else prole end) is not null)
     and public.user_perm(p.id, case when maint then pkey else prole end) and not step_away(p.id, case when maint then pkey else prole end);$a$);

-- سجل الموافقات: من وافق نيابةً، وعن من (الاسم محفوظ كما كان وقتها)
alter table public.purchase_request_events add column if not exists on_behalf_of uuid;
alter table public.purchase_request_events add column if not exists on_behalf_name text;
create or replace function public.pr_event_deputy()
returns trigger language plpgsql security definer set search_path = public as $$
declare k text; me record; boss uuid;
begin
  new.on_behalf_of := null; new.on_behalf_name := null;
  k := case when new.action = 'price' then 'price' when new.action like 'prop\_%' then 'mprop' when new.action like 'gm\_%' then 'gm'
            when new.action like 'fin\_%' then 'finance' when new.action = 'final_approve' then 'price_final' end;
  if k is null then return new; end if;
  select pr_key(r.request_type, k) into k from purchase_requests r where r.id = new.request_id;
  select role::text as role, perms into me from profiles where id = new.user_id;
  if not found or (me.role <> 'admin' and perm_eff(me.role, me.perms, k)) then return new; end if;
  boss := deputy_for(new.user_id, k);
  if boss is not null then
    new.on_behalf_of := boss;
    select coalesce(nullif(full_name, ''), email) into new.on_behalf_name from profiles where id = boss;
  end if;
  return new;
end $$;
revoke all on function public.pr_event_deputy() from public, anon, authenticated;
drop trigger if exists trg_pr_event_deputy on public.purchase_request_events;
create trigger trg_pr_event_deputy before insert on public.purchase_request_events for each row execute function public.pr_event_deputy();

-- القائمة: مدير النظام يرى الكل، وغيره ما يخصه. steps = ما يعمل فعلاً الآن أو عند بدء المدة
create or replace function public.deputies_list()
returns table (id bigint, principal_id uuid, principal_name text, deputy_id uuid, deputy_name text, steps text[], from_date date, to_date date)
language sql stable security definer set search_path = public as $$
  select d.id, d.principal_id, coalesce(nullif(p.full_name, ''), p.email), d.deputy_id, coalesce(nullif(s.full_name, ''), s.email),
         array(select k from unnest(d.keys) k where p.active and s.active and perm_eff(p.role::text, p.perms, k)), d.from_date, d.to_date
    from deputies d join profiles p on p.id = d.principal_id join profiles s on s.id = d.deputy_id
   where d.ended_at is null and d.to_date >= kw_today()
     and my_role() is not null and (my_role() = 'admin' or auth.uid() in (d.principal_id, d.deputy_id))
   order by d.from_date, d.id
$$;
revoke all on function public.deputies_list() from public, anon;
grant execute on function public.deputies_list() to authenticated;

create or replace function public.deputy_note(p_id bigint, p_end boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d record; span text; uname text; info jsonb;
begin
  select x.*, coalesce(nullif(p.full_name, ''), p.email) pname, coalesce(nullif(s.full_name, ''), s.email) dname into d
    from deputies x join profiles p on p.id = x.principal_id join profiles s on s.id = x.deputy_id where x.id = p_id;
  span := 'من ' || to_char(d.from_date, 'YYYY/MM/DD') || ' إلى ' || to_char(d.to_date, 'YYYY/MM/DD');
  if d.deputy_id is distinct from auth.uid() then
    perform notify_users(array[d.deputy_id], 'deputy',
      case when p_end then 'انتهت نيابتك عن ' else 'أنت نائب عن ' end || d.pname,
      case when p_end then 'You no longer stand in for ' else 'You stand in for ' end || d.pname, span, '#/mytasks');
  end if;
  if d.principal_id is distinct from auth.uid() then
    perform notify_users(array[d.principal_id], 'deputy',
      case when p_end then 'رجعت إليك مراحلك من ' else 'ينوب عنك وقت غيابك ' end || d.dname,
      case when p_end then 'Your steps are back from ' else 'Standing in for you: ' end || d.dname, span, '#/mytasks');
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  info := jsonb_build_object('deputy', d.dname, 'principal', d.pname, 'from_date', d.from_date, 'to_date', d.to_date, 'keys', (select string_agg(case k
    when 'price' then 'تسعير المقاولات' when 'gm' then 'موافقة المدير العام للمقاولات' when 'finance' then 'موافقة المالية للمقاولات' when 'price_final' then 'الاعتماد النهائي للمقاولات'
    when 'mprice' then 'تسعير الصيانة' when 'mprop' then 'موافقة مسؤول قسم العقار' when 'mgm' then 'موافقة المدير العام للصيانة' when 'mfinance' then 'موافقة المالية للصيانة'
    when 'mprice_final' then 'الاعتماد النهائي للصيانة' end, '، ') from unnest(d.keys) k));
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, old_data, new_data)
  values (auth.uid(), uname, case when p_end then 'delete' else 'insert' end, 'deputies', p_id::text, left(d.dname || ' نيابة عن ' || d.pname, 200),
          case when p_end then info end, case when not p_end then info end);
end $$;
revoke all on function public.deputy_note(bigint, boolean) from public, anon, authenticated;

create or replace function public.set_deputy(p_principal uuid, p_deputy uuid, p_keys text[], p_from date, p_to date, p_cross boolean default false)
returns bigint language plpgsql security definer set search_path = public as $$
declare p record; s record; k text; new_id bigint;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  perform pg_advisory_xact_lock(hashtext('public.deputies'));   -- نيابتان في اللحظة نفسها لا تتداخلان
  if p_from is null or p_to is null or p_to < p_from or p_to < kw_today() then raise exception 'DEPUTY_DATES'; end if;
  if p_principal is not distinct from p_deputy then raise exception 'DEPUTY_SAME'; end if;
  select * into p from profiles where id = p_principal and active;
  if not found then raise exception 'DEPUTY_INACTIVE'; end if;
  select * into s from profiles where id = p_deputy and active;
  if not found then raise exception 'DEPUTY_INACTIVE'; end if;
  if coalesce(cardinality(p_keys), 0) = 0 then raise exception 'DEPUTY_KEYS'; end if;
  foreach k in array p_keys loop
    if k is null or k <> all (array['price', 'gm', 'finance', 'price_final', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final'])
       or not perm_eff(p.role::text, p.perms, k) then raise exception 'DEPUTY_KEYS'; end if;
  end loop;
  -- من يعمل على قسائم محددة لا يرى كل الطلبات، فتقف طلبات بقية القسائم
  if user_buildings(p_deputy) is not null or user_buildings(p_principal) is not null then raise exception 'DEPUTY_SCOPED'; end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.principal_id = p_principal and d.keys && p_keys
              and d.from_date <= p_to and d.to_date >= p_from) then raise exception 'DEPUTY_OVERLAP'; end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.principal_id = p_deputy and d.from_date <= p_to and d.to_date >= p_from) then
    raise exception 'DEPUTY_AWAY';
  end if;
  if exists (select 1 from deputies d where d.ended_at is null and d.deputy_id = p_principal and d.from_date <= p_to and d.to_date >= p_from) then
    raise exception 'DEPUTY_BUSY';
  end if;
  if not coalesce(p_cross, false) and (
       (p_keys && array['price', 'gm', 'finance', 'price_final']
        and not exists (select 1 from unnest(array['view_requests', 'see_all_pr', 'price', 'gm', 'finance', 'price_final']) x where perm_eff(s.role::text, s.perms, x)))
    or (p_keys && array['mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final']
        and not exists (select 1 from unnest(array['view_mrequests', 'see_all_mpr', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final']) x where perm_eff(s.role::text, s.perms, x)))) then
    raise exception 'DEPUTY_CROSS';
  end if;
  insert into deputies (principal_id, deputy_id, keys, from_date, to_date, created_by)
  values (p_principal, p_deputy, array(select distinct unnest(p_keys)), p_from, p_to, auth.uid()) returning id into new_id;
  perform deputy_note(new_id, false);
  return new_id;
end $$;
revoke all on function public.set_deputy(uuid, uuid, text[], date, date, boolean) from public, anon;
grant execute on function public.set_deputy(uuid, uuid, text[], date, date, boolean) to authenticated;

-- رجع قبل موعده: تنتهي النيابة الآن
create or replace function public.end_deputy(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  update deputies set ended_at = now() where id = p_id and ended_at is null and to_date >= kw_today();
  if found then perform deputy_note(p_id, true); end if;
end $$;
revoke all on function public.end_deputy(bigint) from public, anon;
grant execute on function public.end_deputy(bigint) to authenticated;

-- =====================================================================
--  «مسؤول قسم العقار» صار «مدير قسم العقار» في الإشعارات والتذكيرات وملاحظات النيابة والنسخة الأسبوعية
--  (واسمه في الموقع من js/i18n.js). الاسم فقط: لا تتغير الصلاحيات، ودور «مسؤول العقار» يبقى باسمه.
--  يمكن تشغيله أكثر من مرة.
-- =====================================================================
do $$
declare f regprocedure; d text;
begin
  foreach f in array array['public.bk_lbl(text,text)', 'public.deputy_note(bigint,boolean)',
                           'public.pr_event_notify()', 'public.pr_waiting(bigint,uuid)']::regprocedure[] loop
    d := pg_get_functiondef(f);
    if position('مسؤول قسم العقار' in d) > 0 then
      execute replace(d, 'مسؤول قسم العقار', 'مدير قسم العقار');
    elsif position('مدير قسم العقار' in d) = 0 then
      raise exception 'NOT_FOUND in %', f;
    end if;
  end loop;
end $$;

-- =====================================================================
--  تصحيح بند مستلم أُدخل بالخطأ في أمر الشراء — مدير النظام فقط
--  من نافذة «تعديل (مدير النظام)»: حذف بند مستلم، أو تقليل كميته تحت المستلم، أو تغيير صنفه.
--  - لا يتم إلا بتأكيد صريح من النافذة (fix_received)، وبدونه يبقى المنع كما كان.
--  - المخزن: تُعكس كمية الاستلام الزائدة من حركاتها، ولا يصبح الرصيد سالباً.
--    الأمر المصروف مباشرة للموقع ليس له حركات، فلا يتأثر المخزن.
--  - البند الذي له فاتورة مرتجع لا يُحذف ولا يتغير صنفه، ولا تقل كميته عن المرتجع.
--  - المدفوع لا يتغير: الفرق يظهر «لنا عند المورد». والمدفوع من رصيد المورد يعود فرقه إلى الرصيد (po_balance_sync).
--  - يُكتب التصحيح في سجل طلب الشراء المرتبط، وسجل النشاط يحفظ البند قبل التصحيح وبعده.
--  لا يغيّر أي بيانات عند تشغيله، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- إلغاء استلام كمية من بند: تُعكس من حركات الاستلام (الأحدث أولاً) ثم من البند
create or replace function public._po_unreceive(p_line bigint, p_qty numeric)
returns void language plpgsql security definer set search_path = public as $$
declare l record; m record; left_ numeric := p_qty; step numeric;
begin
  if coalesce(p_qty, 0) <= 0 then return; end if;
  select * into l from purchase_order_lines where id = p_line for update;
  for m in select * from stock_movements
            where ref_type = 'po' and ref_id = l.order_id and item_id = l.item_id and movement_type = 'receipt'
              and (ref_line_id = l.id or ref_line_id is null)
            order by (ref_line_id is null), created_at desc, id desc for update loop
    exit when left_ <= 0;
    step := least(left_, m.quantity);
    perform _mv_shift_stock(m.item_id, m.warehouse_id, -step);
    if step = m.quantity then delete from stock_movements where id = m.id;
    else update stock_movements set quantity = quantity - step where id = m.id; end if;
    left_ := left_ - step;
  end loop;
  update purchase_order_lines set received_qty = received_qty - p_qty where id = p_line;
end $$;
revoke execute on function public._po_unreceive(bigint, numeric) from anon, public, authenticated;

create or replace function public.admin_update_po(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare po record; l jsonb; old record; recv numeric; tot numeric; new_status po_status; keep bigint[] := '{}';
        fix boolean := coalesce((p_head->>'fix_received')::boolean, false);
        new_item bigint; new_qty numeric; ret numeric; back numeric; log_ text[] := '{}';
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;
  select coalesce(sum(received_qty), 0) into recv from purchase_order_lines where order_id = p_id;
  if recv > 0 and (p_head->>'warehouse_id')::bigint is distinct from po.warehouse_id then raise exception 'PO_RECEIVED_WH'; end if;

  update purchase_orders set
    supplier_id   = (p_head->>'supplier_id')::bigint,
    warehouse_id  = (p_head->>'warehouse_id')::bigint,
    unit_id       = nullif(p_head->>'unit_id', '')::bigint,
    order_date    = (p_head->>'order_date')::date,
    expected_date = nullif(p_head->>'expected_date', '')::date,
    notes         = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  -- existing line ids that are kept
  select coalesce(array_agg((x->>'id')::bigint), '{}') into keep
    from jsonb_array_elements(p_lines) x where nullif(x->>'id', '') is not null;
  for old in select pl.*, i.sku, i.name_ar from purchase_order_lines pl join items i on i.id = pl.item_id
              where pl.order_id = p_id and pl.received_qty > 0 and not (pl.id = any(keep)) order by pl.id loop
    if not fix then raise exception 'LINE_RECEIVED'; end if;
    if exists (select 1 from purchase_return_lines where po_line_id = old.id) then raise exception 'LINE_HAS_RETURN'; end if;
    perform _po_unreceive(old.id, old.received_qty);
    log_ := log_ || format('حذف البند %s — %s (المستلم %s)', old.sku, old.name_ar, trim_scale(old.received_qty));
  end loop;
  delete from purchase_order_lines where order_id = p_id and not (id = any(keep));

  for l in select * from jsonb_array_elements(p_lines) loop
    if nullif(l->>'id', '') is null then
      insert into purchase_order_lines (order_id, item_id, quantity, unit, unit_price)
      values (p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), coalesce(nullif(l->>'unit_price', '')::numeric, 0));
    else
      select pl.*, i.sku, i.name_ar into old from purchase_order_lines pl join items i on i.id = pl.item_id
       where pl.id = (l->>'id')::bigint and pl.order_id = p_id;
      if not found then raise exception 'PO line not found'; end if;
      new_item := (l->>'item_id')::bigint; new_qty := (l->>'quantity')::numeric; back := 0;
      if old.received_qty > 0 and (new_item <> old.item_id or new_qty < old.received_qty) then
        if not fix then
          if new_item <> old.item_id then raise exception 'LINE_RECEIVED'; end if;
          raise exception 'QTY_BELOW_RECEIVED';
        end if;
        if new_qty is null or new_qty <= 0 then raise exception 'Quantity must be positive'; end if;
        select coalesce(sum(quantity), 0) into ret from purchase_return_lines where po_line_id = old.id;
        if new_item <> old.item_id then
          if ret > 0 then raise exception 'LINE_HAS_RETURN'; end if;
          back := least(old.received_qty, new_qty);   -- يُعاد استلامها على الصنف الصحيح
          perform _po_unreceive(old.id, old.received_qty);
          log_ := log_ || format('تغيير صنف البند من %s — %s إلى %s', old.sku, old.name_ar,
                                 (select sku || ' — ' || name_ar from items where id = new_item));
        else
          if new_qty < ret then raise exception 'MV_BELOW_RETURNED'; end if;
          perform _po_unreceive(old.id, old.received_qty - new_qty);
        end if;
        if new_qty <> old.quantity then
          log_ := log_ || format('كمية البند %s: من %s إلى %s', (select sku from items where id = new_item), trim_scale(old.quantity), trim_scale(new_qty));
        end if;
      end if;
      update purchase_order_lines set item_id = new_item, quantity = new_qty,
        unit = nullif(l->>'unit', ''), unit_price = coalesce(nullif(l->>'unit_price', '')::numeric, 0),
        received_qty = case when back > 0 then back else received_qty end
       where id = old.id;
      if back > 0 and not po.direct_unit then
        insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, ref_line_id, note)
        values ('receipt', new_item, po.warehouse_id, back, coalesce(nullif(l->>'unit_price', '')::numeric, 0), 'po', p_id, old.id, po.number);
      end if;
      -- keep the received stock valued at the corrected price
      if back = 0 and old.received_qty > 0 and coalesce(nullif(l->>'unit_price', '')::numeric, 0) <> old.unit_price then
        update stock_movements set unit_cost = coalesce(nullif(l->>'unit_price', '')::numeric, 0)
         where ref_type = 'po' and ref_id = p_id and item_id = old.item_id and movement_type = 'receipt';
      end if;
    end if;
  end loop;

  -- receiving status follows the corrected quantities
  if po.status in ('sent', 'approved', 'partially_received', 'received') then
    select coalesce(sum(received_qty), 0), coalesce(sum(quantity), 0) into recv, tot from purchase_order_lines where order_id = p_id;
    new_status := case when recv = 0 then (case when po.status in ('partially_received', 'received') then 'sent' else po.status end)
                       when recv >= tot then 'received' else 'partially_received' end;
    if new_status <> po.status then update purchase_orders set status = new_status where id = p_id; end if;
  end if;

  if cardinality(log_) > 0 and po.request_id is not null then
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    select r.id, 'admin_edit', r.status, r.status, left(po.number || ': ' || array_to_string(log_, '، '), 2000)
      from purchase_requests r where r.id = po.request_id;
  end if;
end $$;
revoke execute on function public.admin_update_po(bigint, jsonb, jsonb) from anon, public;
grant execute on function public.admin_update_po(bigint, jsonb, jsonb) to authenticated;

-- =====================================================================
--  المرتجع بقيمة الصنف الفعلية (٣١ ديسمبر ٢٠٢٦)
--  قيمة فاتورة المرتجع = الكمية المرتجعة × سعر الصنف في أمر الشراء، ولا يُطرح منها خصم المورد.
--  الخصم يبقى على أمر الشراء وحده. وتتبع هذه القيمة: المستحق ورصيد المورد وكشف الحساب والمصروف والميزانية والتقارير.
--  العمود purchase_returns.discount يبقى لأن الموقع والنسخ الاحتياطي يقرآنه، وقيمته صفر دائماً.
--  يصحح المرتجعات السابقة غير المدفوعة من رصيد المورد، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد accounting_fixes.sql
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.create_purchase_return(bigint,date,text,jsonb)'::regprocedure);
        old_ text := $a$  update purchase_returns set discount = po_return_discount(r_id) where id = r_id;
$a$;
begin
  if position('po_return_discount' in d) > 0 then
    if position(old_ in d) = 0 then raise exception 'NOT_FOUND in create_purchase_return'; end if;
    execute replace(d, old_, '');
  end if;
end $$;
drop function if exists public.po_return_discount(bigint);

-- المدفوع من رصيد المورد: ما عاد إلى الرصيد سابقاً محفوظ في supplier_ledger، فلا يُصحَّح هنا
update public.purchase_returns r set discount = 0
  from public.purchase_orders o
 where o.id = r.order_id and r.discount <> 0 and not (o.paid and o.payment_method is not distinct from 'balance');

-- =====================================================================
--  تقرير الوحدات: مجموع أوامر الشراء بعد المرتجع (٣١ ديسمبر ٢٠٢٦)
--  للحسابات التي لا ترى تفاصيل الأوامر: المجموع نفسه الذي يراه غيرها. قراءة فقط، ولا يغيّر أي بيانات.
--  يمكن تشغيله أكثر من مرة. يُشغَّل بعد balance_pay_returns.sql و po_details_hide.sql
-- =====================================================================
do $$
declare d text := pg_get_functiondef('public.report_unit_orders(bigint,date,date)'::regprocedure);
begin
  if position('po_returns_value' in d) = 0 then
    if position('- coalesce(x.discount, 0) as v' in d) = 0 then raise exception 'NOT_FOUND in report_unit_orders'; end if;
    execute replace(d, '- coalesce(x.discount, 0) as v', '- coalesce(x.discount, 0) - po_returns_value(x.id) as v');
  end if;
end $$;
