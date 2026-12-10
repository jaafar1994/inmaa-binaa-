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
