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
