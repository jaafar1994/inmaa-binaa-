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
