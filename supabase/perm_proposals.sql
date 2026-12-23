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
