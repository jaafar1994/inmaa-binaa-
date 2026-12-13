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
