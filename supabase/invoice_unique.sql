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
