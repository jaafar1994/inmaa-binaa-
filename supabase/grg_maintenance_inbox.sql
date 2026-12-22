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
