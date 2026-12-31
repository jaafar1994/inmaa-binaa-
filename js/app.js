import { createClient } from './vendor/supabase.js';
import { SUPABASE_URL, SUPABASE_ANON_KEY, COMPANY_NAME, SYSTEM_NAME, LOGO, CURRENCY } from './config.js';
import { dict } from './i18n.js';
import { buildXlsx, reportRowLooks } from './xlsx.js';
import { itemArt } from './rfq-art.js';
import { PERM_SECTIONS, PERM_KEYS, permItem, permOpens, PO_REPORTS, makePerms } from './perms.js';
import { readSpreadsheet, mapColumns, normalizeHeader } from './import.js';

// =====================================================================
//  State & helpers
// =====================================================================
const configured = !SUPABASE_URL.includes('YOUR-PROJECT') && !SUPABASE_ANON_KEY.includes('YOUR-ANON');
const sb = configured ? createClient(SUPABASE_URL, SUPABASE_ANON_KEY) : null;

const state = {
  lang: localStorage.getItem('lang') || 'ar',
  session: null,
  profile: null,
  refs: { warehouses: [], categories: [], items: [], suppliers: [], buildings: [], priceStats: {}, bunits: [], warranties: [], unitItems: [], supplierItems: [], budgets: [], supRates: new Map() },
};

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
const t = (k) => dict[state.lang][k] ?? dict.ar[k] ?? k;
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const locale = () => (state.lang === 'ar' ? 'ar-KW-u-nu-latn' : 'en-US');
const num = (v, d = 3) => (v == null || v === '' ? '' : new Intl.NumberFormat(locale(), { maximumFractionDigits: d }).format(Number(v)));
const money = (v) => `${new Intl.NumberFormat(locale(), { minimumFractionDigits: 3, maximumFractionDigits: 3 }).format(Number(v || 0))} ${CURRENCY[state.lang]}`;
// dates and times always shown on Kuwait time, whatever the device's own time zone
const fils = (v) => new Intl.NumberFormat(locale(), { minimumFractionDigits: 3, maximumFractionDigits: 3 }).format(Number(v || 0)); // 3 خانات دائماً
const dt = (v, withTime = false) => (v ? new Date(v).toLocaleString(locale(), withTime
  ? { dateStyle: 'medium', timeStyle: 'short', timeZone: 'Asia/Kuwait' } : { dateStyle: 'medium', timeZone: 'Asia/Kuwait' }).replace(/ (?=[^ \d]+$)/, '\u00a0') : '');   // "4:57 م" never splits over two lines
// أمر الشراء: تاريخ الأمر مع وقت إنشائه (إذا كان الإنشاء في نفس اليوم)، وتاريخ الاستلام مع وقته إن وُجد
const kwDay = (v) => (v ? new Date(v).toLocaleDateString('en-CA', { timeZone: 'Asia/Kuwait' }) : '');
const poOrderDt = (o) => (o.created_at && kwDay(o.created_at) === o.order_date ? dt(o.created_at, true) : dt(o.order_date));
const poRecvDt = (o) => (o.received_at ? dt(o.received_at, true) : o.received_date ? dt(o.received_date) : '');
// a length of time in words, two units at most: "يومان و3 ساعات", "ساعتان و28 دقيقة"
// dayMin = Infinity: hours only. dayKey 'wday': working days of dayMin minutes; minutes over whole days are shown ("يوم عمل و5 دقائق")
function durText(minutes, daysOnly = false, dayMin = 1440, dayKey = 'day') {
  const m = Math.floor(minutes);
  const unit = (n, k) => {
    const [one, two, few, many] = t(`dur_${k}`).split('|');
    if (n === 1) return one;
    if (n === 2) return two;
    return `${n} ${n % 100 >= 3 && n % 100 <= 10 ? few : many}`;
  };
  const d = Math.floor(m / dayMin); const h = Math.floor((m % dayMin) / 60); const mi = m % 60;
  const over = m % dayMin;
  if (daysOnly && !d) return t('dur_same_day');
  if (m < 1) return t('dur_less');
  return (d ? [unit(d, dayKey), h ? unit(h, 'hour') : dayKey === 'wday' && over && unit(over, 'min')] : [h && unit(h, 'hour'), mi && unit(mi, 'min')]).filter(Boolean).join(t('dur_and'));
}
const nm = (row, base = 'name') => (row ? (state.lang === 'ar' ? row[`${base}_ar`] : row[`${base}_en`] || row[`${base}_ar`]) : '');
const today = () => kwDay(new Date());   // تاريخ اليوم بتوقيت الكويت
// item codes in number order (1, 2, … 10, 11) instead of text order (1, 10, 11, … 2)
const sortSku = (rows) => rows.sort((a, b) => String(a.sku ?? '').localeCompare(String(b.sku ?? ''), undefined, { numeric: true }));
// item names compared loosely: spaces, tatweel, diacritics, أ/إ/آ→ا, ة→ه, ى→ي, Arabic digits, × → *
const normName = (v) => String(v ?? '').toLowerCase()
  .replace(/[\u064B-\u0652\u0640]/g, '').replace(/[أإآٱ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي')
  .replace(/[٠-٩]/g, (d) => String(d.charCodeAt(0) - 0x660)).replace(/×/g, '*').replace(/(\d)\s*[xX]\s*(?=\d)/g, '$1*')
  .replace(/\s*\*\s*/g, '*').replace(/\s+/g, ' ').trim();
const dupNameItem = (name, exceptId = null) => { const k = normName(name); return k ? state.refs.items.find((i) => i.id !== exceptId && normName(i.name_ar) === k) : null; };
const dupNameIds = () => {
  const by = new Map();
  state.refs.items.forEach((i) => { const k = normName(i.name_ar); if (k) by.set(k, [...(by.get(k) ?? []), i.id]); });
  return new Set([...by.values()].filter((ids) => ids.length > 1).flat());
};
// stock quantity colour: green above 20, yellow at exactly 20, red below 20
const QTY_LIMIT = 20;
const qtyCls = (v, level) => { const n = Number(v); const lim = Number(level) > 0 ? Number(level) : QTY_LIMIT; return n > lim ? 'qty-hi' : n === lim ? 'qty-eq' : 'qty-lo'; };
const sortCode = (rows) => rows.sort((a, b) => String(a.code ?? '').localeCompare(String(b.code ?? ''), undefined, { numeric: true }));
// Plain sortable date-time for Excel: 2026-12-05 14:30
const xlDate = (v) => { if (!v) return ''; const d = new Date(v); const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`; };

const ROLES = ['admin', 'general_manager', 'finance_manager', 'finance', 'purchasing', 'maint_purchasing', 'storekeeper', 'guard', 'property_manager', 'property_officer', 'requester', 'viewer'];
const PERMS = {
  warehouses: ['admin', 'storekeeper'],
  buildings: ['admin', 'storekeeper', 'purchasing'],
  items: ['admin', 'storekeeper', 'purchasing'],
  categories: ['admin', 'storekeeper', 'purchasing'],
  suppliers: ['admin', 'purchasing'],
  move: ['admin', 'storekeeper'],
  pr: ['admin', 'purchasing', 'storekeeper', 'requester'],
  pr_store: ['admin', 'purchasing'],
  rfq: ['admin', 'purchasing'],
  price: ['admin', 'purchasing'],
  gm: ['admin', 'general_manager'],
  finance: ['admin', 'finance_manager', 'finance'],
  po: ['admin', 'purchasing'],
  approve: ['admin', 'general_manager'],
  receive: ['admin', 'storekeeper'],
  users: ['admin'],
  delete: ['admin'],
  // طلبات الصيانة (صلاحيات مستقلة)
  mpr: ['admin', 'maint_purchasing', 'requester'],
  mprice: ['admin', 'maint_purchasing'],
  mprop: ['admin', 'property_manager'],
  mgm: ['admin', 'general_manager'],
  mfinance: ['admin', 'finance_manager', 'finance'],
};
// Default permission of a role (same rules as public.role_perm_default in the database)
function permDefault(role, key) {
  if (role === 'admin') return true;
  if (key.startsWith('view_')) return true;
  if (key === 'see_all_pr' || key === 'see_all_mpr') return role !== 'requester';
  return (PERMS[key] ?? []).includes(role);
}
const perms = makePerms(permDefault);
// Effective permission: the admin's per-account setting, the permission it was split from, then the role default
const can = (p) => {
  const pr = state.profile;
  if (!pr || !pr.active) return false;
  return perms.eff(pr.role, pr.perms, p) || !!depFor(pr.id, p);
};
// ---- نائب وقت الغياب (supabase/deputies.sql): rows from deputies_list(), effective only between their dates (Kuwait time).
// A deputy gets the chosen approval steps only, and with a step the sight of its requests (same as public.deputy_for)
const DEP_STEPS = { contracting: ['price', 'gm', 'finance', 'price_final'], maintenance: ['mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final'] };
const depNow = (d) => { const x = today(); return d.steps.length > 0 && d.from_date <= x && d.to_date >= x; };
const depFor = (uid, k) => (state.deps ?? []).find((d) => d.deputy_id === uid && depNow(d)
  && (d.steps.includes(k) || (k === 'see_all_pr' && d.steps.some((x) => DEP_STEPS.contracting.includes(x))) || (k === 'see_all_mpr' && d.steps.some((x) => DEP_STEPS.maintenance.includes(x)))));
const depOf = (uid, k) => (state.deps ?? []).find((d) => d.principal_id === uid && depNow(d) && d.steps.includes(k));   // who stands in for this absent account
const behalfText = (name) => `${t('dep_behalf')} ${name}`;
// بيانات الشركة في الطباعة و PDF (الإعدادات ← مدير النظام). الخانة الفارغة تبقى على الشكل الأصلي
const CO_KEYS = ['name', 'phone', 'address', 'po_note'];
async function loadCompany() {
  const row = await q(sb.from('app_settings').select('value').eq('key', 'company_print').maybeSingle());
  state.company = row?.value ?? {};
  showPrintHead();
}
const ltrText = (s) => `\u2066${s}\u2069`;   // رقم الهاتف يبقى من اليسار لليمين داخل السطر العربي
const coLines = (c) => [c.phone ? `${t('phone')}: ${ltrText(c.phone)}` : '', c.address ?? ''].filter(Boolean);
function printHeadHtml(c = state.company ?? {}) {
  const lines = coLines(c);
  const logo = `<img src="${LOGO.dark}" alt="">`;
  if (!c.name && !lines.length) return `${logo}<span>${esc(SYSTEM_NAME[state.lang])}</span>`;
  return `<div class="co-id"><strong>${esc(c.name || COMPANY_NAME[state.lang])}</strong>${lines.map((x) => `<small>${esc(x)}</small>`).join('')}</div>${logo}`;
}
function showPrintHead() { const h = $('#print-head'); if (h) h.innerHTML = printHeadHtml(); }
const poNoteHtml = (c = state.company ?? {}) => (c.po_note ? `<div class="po-note">${esc(c.po_note)}</div>` : '');

async function loadDeps() { state.deps = await q(sb.rpc('deputies_list')); }
// Approval inbox only: the "purchase requests" page is hidden for the account, but it holds an approval
// step (finance / general manager / purchasing) → it still sees the requests waiting for its action.
const prInboxOnly = (kind = 'contracting') => !can(kind === 'maintenance' ? 'view_mrequests' : 'view_requests') && myInbox(kind).length > 0;
const canOpen = (page) => canView(page) || (page === 'requests' && prInboxOnly()) || (page === 'mrequests' && prInboxOnly('maintenance'));
// ---- نوع الطلب: المقاولات (الصلاحيات الحالية) والصيانة (صلاحيات ومراحل مستقلة) ----
const isMaint = (rt) => rt === 'maintenance';
const prKind = (rt) => (isMaint(rt) ? 'maintenance' : 'contracting');
const M_KEYS = { pr: 'mpr', see_all_pr: 'see_all_mpr', price: 'mprice', rfq: 'mrfq', gm: 'mgm', finance: 'mfinance',
  price_final: 'mprice_final', invoice: 'minvoice', pay: 'mpay', del_pr: 'del_mpr' };
const prKey = (rt, k) => (isMaint(rt) ? M_KEYS[k] ?? k : k);
const canT = (rt, k) => can(prKey(rt, k));
// الفاتورة والدفع: مستند الصيانة يقبل صلاحية الصيانة أو صلاحية أوامر الشراء (same as public.doc_perm)
const canDoc = (rt, k) => can(k) || canT(rt, k);
const canMoveAny = () => ['move_in', 'move_out', 'move_transfer', 'move_adjust'].some((k) => can(k));
// a viewer account the admin gave nothing extra
const viewOnly = () => state.profile.role === 'viewer' && !Object.values(state.profile.perms || {}).includes(true) && !(state.deps ?? []).some((d) => d.deputy_id === state.profile.id && depNow(d));
// «السعر والمورد في طلبات الصيانة» مخفيان عن الحساب (same rule as public.mprice_hidden in the database)
const mpriceHidden = () => !['view_mprices', 'mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'minvoice', 'mpay'].some((k) => can(k));
const prPage = (rt) => (isMaint(rt) ? 'mrequests' : 'requests');
const prPath = (rt, id) => `#/${prPage(rt)}${id ? `/${id}` : ''}`;
// مراحل الطلب: [العنوان، المسؤول] — المقاولات 5 مراحل، والصيانة 6 (مدير قسم العقار بعد التسعير)
const prSteps = (rt) => (isMaint(rt) ? [1, 2, 3, 4, 5, 6].map((n) => [t(`mstep${n}`), t(`mstep${n}_who`)])
  : [1, 2, 3, 4, 5].map((n) => [t(`step${n}`), t(`step${n}_who`)]));
// Each report tab has its own permission (view_rep_<tab>); the reports page shows only when one of them is allowed
const REPORT_TABS = ['valuation', 'low', 'item', 'consumption', 'units', 'movements', 'purchases', 'payments', 'returns', 'suppliers', 'transport', 'monthly', 'plots', 'speed'];
// supplier statement also needs the supplier-balance permission (it reads the prepayment ledger)
const canSupStatement = () => can('sup_balance');
// the receiving-speed report is for accounts that already read purchase orders; it does not open the orders by itself
// PO_REPORTS (perms.js) are made of purchase order rows; consumption and units can also run on totals (view_po_details off)
const reportTabs = () => REPORT_TABS.filter((k) => can(`view_rep_${k}`) && (k !== 'suppliers' || canSupStatement()) && (!PO_REPORTS.includes(k) || canReadPo()) && (!['plots', 'valuation'].includes(k) || !mpriceHidden()));
// Purchase orders data (same rule as public.can_read_po in the database): the orders page, or work / reports built on it
const canReadPo = () => ['view_orders', 'po', 'price', 'price_final', 'mprice', 'mprice_final', 'invoice', 'pay', 'minvoice', 'mpay', 'sup_balance'].some((k) => can(k))
  || (can('view_reports') && can('view_po_details') && ['item', 'consumption', 'units', 'purchases', 'payments', 'returns', 'transport', 'monthly'].some((k) => can(`view_rep_${k}`)));
const canView = (page) => page === 'settings' || (page === 'mytasks' ? hasTasks() : page === 'dashboard' ? can('view_dashboard') : (page === 'audit' ? state.profile?.role === 'admin' : page === 'users' ? can('users') : page === 'reports' ? can('view_reports') && reportTabs().length > 0 : page === 'rfq' ? can('view_requests') || can('view_mrequests') : can(`view_${page === 'returns' ? 'orders' : page}`)));

function toast(msg, isError = false) {
  const el = document.createElement('div');
  el.className = `toast${isError ? ' error' : ''}`;
  el.textContent = msg;
  $('#toast-root').appendChild(el);
  setTimeout(() => el.remove(), isError ? 6000 : 3000);
}

function errMsg(e) {
  const m = e?.message || String(e);
  for (const code of ['INSUFFICIENT_STOCK', 'NOT_ALLOWED', 'OVER_RECEIPT', 'SAME_WAREHOUSE', 'LAST_ADMIN', 'PERM_CHANGED', 'NEED_PLOTS',
    'PR_NOT_APPROVED', 'INVALID_STATUS', 'TYPE_LOCKED', 'PO_NOT_RECEIVABLE', 'NEED_SUPPLIER', 'NEED_PRICES', 'NEED_LINES', 'RFQ_EMPTY', 'RFQ_CLOSED', 'RFQ_LINK_EXPIRED', 'RFQ_CHANGED', 'RFQ_HAS_PR', 'NEED_COMMENT', 'NEED_CHEQUE', 'UNIT_MISMATCH', 'DIRECT_NEEDS_UNIT', 'PR_HAS_PO', 'LINE_HAS_RETURN', 'LINE_RECEIVED', 'QTY_BELOW_RECEIVED', 'PO_RECEIVED_WH', 'OVER_RETURN', 'NO_LINES', 'INSUFFICIENT_BALANCE', 'BALANCE_NEED_PO', 'DISCOUNT_OVER_TOTAL', 'DISCOUNT_PAID_BALANCE', 'DISCOUNT_INVALID', 'AMOUNT_POSITIVE', 'PAID_AMOUNT_INVALID', 'PAY_ONE_SUPPLIER', 'PAY_CHANGED', 'PAY_NONE', 'NEED_PAY_METHOD', 'MV_LINKED_RETURN', 'MV_BELOW_RETURNED', 'MV_NOT_FOUND', 'OLD_XLS', 'NOT_XLSX', 'NO_HEADER', 'EMAIL_DOMAIN_NOT_ALLOWED', 'REMIND_TOO_SOON', 'ARRIVED_LATE', 'DEPUTY_DATES', 'DEPUTY_SAME', 'DEPUTY_INACTIVE', 'DEPUTY_KEYS', 'DEPUTY_SCOPED', 'DEPUTY_OVERLAP', 'DEPUTY_AWAY', 'DEPUTY_BUSY', 'DEPUTY_CROSS']) {
    if (m.includes(code)) return t(`err_${code}`);
  }
  const dupInv = m.match(/DUP_INVOICE:(\S*)/);
  if (dupInv) return `${t('err_DUP_INVOICE')}${dupInv[1] ? ` (${dupInv[1]})` : ''}`;
  const dupName = m.match(/DUP_ITEM_NAME:(\S*)/);
  if (dupName) return `${t('dup_name_err')}: ${dupName[1]}`;
  if (m.includes('DUP_ITEM_SKU')) return t('err_DUP_ITEM_SKU');
  if (m.includes('DUP_UNIT_TYPE') || m.includes('unit_types_name_uq')) return t('err_DUP_UNIT_TYPE');
  if (m.includes('UNIT_TYPE_REQUIRED')) return t('err_required');
  if (m.includes('DUP_UNIT') || m.includes('measure_units_name_uq')) return t('err_DUP_UNIT');
  if (m.includes('UNIT_NAME_REQUIRED')) return t('err_required');
  if (m.includes('ITEM_NAME_REQUIRED')) return t('err_required');
  if (e?.code === 'PGRST116') return t('err_not_found');
  if (/failed to fetch|networkerror|load failed/i.test(m)) return t('err_network');
  if (e?.code === '23505') return t('err_duplicate');
  if (e?.code === '23503') return t('err_fk');
  if (e?.code === '42501' || m.includes('row-level security')) return t('err_NOT_ALLOWED');
  if (e?.code === '23514' && m.includes('sec_')) return t('err_field_limit');
  if (e?.__isAuthError) {
    const k = { invalid_credentials: 'bad_login', user_already_exists: 'user_exists', email_exists: 'user_exists', weak_password: 'weak_password',
      signup_disabled: 'signup_off', over_request_rate_limit: 'TOO_MANY', over_email_send_rate_limit: 'TOO_MANY' }[e.code];
    return t(`err_${k ?? 'server'}`);
  }
  // رسائل قواعد النظام (P0001) مكتوبة للموظف. أي خطأ تقني آخر: رسالة عامة، والتفاصيل في سجلات الخادم
  if ((e?.code && e.code !== 'P0001') || e?.statusCode || e instanceof TypeError || e instanceof ReferenceError || e instanceof RangeError || e instanceof SyntaxError) return t('err_server');
  return m;
}

// Run a supabase call; throws a readable error
async function q(promise) {
  const { data, error, count } = await promise;
  if (error) throw error;
  return count != null && data == null ? count : data;
}

function badge(status) {
  const cls = { approved: 'info', sent: 'info', submitted: 'warn', draft: '', partially_received: 'warn',
    received: 'ok', ordered: 'ok', rejected: 'danger', cancelled: 'danger' }[status] ?? '';
  return `<span class="badge ${cls}">${esc(t(`st_${status}`))}</span>`;
}

// Export a table to a real Excel (.xlsx) file: white and beige rows in turn; looks = [] leaves them plain (import templates)
function downloadExcel(filename, headers, rows, title = '', lists = {}, foot = [], looks = reportRowLooks(rows, t('total'))) {
  const clean = rows.map((r) => r.map((v) => (typeof v === 'boolean' ? (v ? t('yes') : t('no')) : v)));
  const fullTitle = `${COMPANY_NAME[state.lang]}${title ? ` — ${title}` : ''} — ${today()}`;
  const blob = buildXlsx(headers, clean, { rtl: state.lang === 'ar', sheetName: title || filename, title: fullTitle, lists, foot, looks });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = `${filename}_${today()}.xlsx`;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
}

const options = (list, { value = 'id', label, selected, empty } = {}) =>
  (empty !== undefined ? `<option value="">${esc(empty)}</option>` : '') +
  list.map((r) => `<option value="${esc(r[value])}" ${String(r[value]) === String(selected ?? '') ? 'selected' : ''}>${esc(label(r))}</option>`).join('');
const itemLabel = (i) => `${i.sku} — ${nm(i)}`;

// ---- Request type (نوع الطلب): صيانة / مقاولات ----
const REQ_TYPES = ['maintenance', 'contracting'];
const rtBadge = (v) => (v ? `<span class="badge rt-${v}">${esc(t(`rt_${v}`))}</span>` : '');
// accounts closed off from contracting requests work on maintenance orders only (same as public.contracting_ok in the database)
const canContracting = () => ['view_requests', 'see_all_pr', 'price', 'gm', 'finance', 'price_final'].some((k) => can(k));
const reqTypeField = (v, req = true) => `<label class="field ${req ? 'req' : ''}"><span>${esc(t('req_type'))}</span>
  <select name="request_type" ${req ? 'required' : ''}><option value="">—</option>${REQ_TYPES.filter((x) => x === v || x === 'maintenance' || canContracting()).map((x) => `<option value="${x}" ${x === v ? 'selected' : ''}>${esc(t(`rt_${x}`))}</option>`).join('')}</select></label>`;

// ---- Supplier invoice (فاتورة المورد): number + file in the private "invoices" bucket ----
const INV_MAX = 10 * 1024 * 1024;
function invoiceFieldsHtml(rec = {}) {
  return `<div class="form-grid inv-grid">
    <label class="field"><span>${esc(t('invoice_no'))}</span><input name="invoice_no" value="${esc(rec.invoice_no ?? '')}"></label>
    <div class="field"><span>${esc(t('supplier_invoice'))}</span>
      ${filesFieldHtml(invoiceFiles(rec), 'invoice_file', '📄', 'upload_invoice', 'add_proof', 'view_invoice')}
      <small class="muted">${esc(t('invoice_hint'))}</small>
    </div></div>`;
}
function bindInvoiceFields(root) {
  $$('.inv-file input[type=file]', root).forEach((f) => {
    if (f.multiple) { bindMultiPick(f); return; }
    f.onchange = () => {
      const files = [...f.files];
      if (files.some((x) => !/^(application\/pdf|image\/)/.test(x.type))) { toast(t('err_file_type'), true); f.value = ''; }
      else if (files.some((x) => x.size > INV_MAX)) { toast(t('err_file_big'), true); f.value = ''; }
      $('.inv-chosen', f.closest('.inv-file')).textContent = [...f.files].map((x) => `✓ ${x.name}`).join('  ');
    };
  });
  // ✕ next to a saved proof file: marks it for removal on save (click again to undo)
  $$('[data-proof-rm]', root).forEach((b) => {
    b.onclick = () => { const chip = b.closest('.proof-chip'); chip.classList.toggle('removed'); b.textContent = chip.classList.contains('removed') ? '↺' : '✕'; };
  });
  bindInvoiceLinks(root);
}
// a multi-file picker: each pick adds to the files already chosen; each chosen file has ✕
function bindMultiPick(f) {
  const box = f.closest('.inv-file');
  let picked = [];
  const render = () => {
    const dt = new DataTransfer();
    picked.forEach((x) => dt.items.add(x));
    f.files = dt.files;
    $('.inv-chosen', box).innerHTML = picked.map((x, i) => `<span class="proof-chip">✓ <span class="pick-name" data-pick-i="${i}">${esc(x.name)}</span> <button type="button" class="btn sm" data-pick-rm="${i}" title="${esc(t('remove_proof'))}">✕</button></span>`).join(' ');
    $$('[data-pick-rm]', box).forEach((b) => { b.onclick = () => { hideFilePreview(); picked.splice(Number(b.dataset.pickRm), 1); render(); }; });
    $$('[data-pick-i]', box).forEach((n) => {
      const file = picked[Number(n.dataset.pickI)];
      hoverPreview(n, () => localUrl(file), file.type === 'application/pdf');
    });
    const txt = $('.inv-pick-txt', box);
    if (txt) txt.textContent = picked.length || $('.proof-chip[data-proof-path]', box) ? txt.dataset.add : txt.dataset.up;
  };
  f.onchange = () => {
    const files = [...f.files].filter((x) => !picked.includes(x));
    if (files.some((x) => !/^(application\/pdf|image\/)/.test(x.type))) toast(t('err_file_type'), true);
    else if (files.some((x) => x.size > INV_MAX)) toast(t('err_file_big'), true);
    else picked = picked.concat(files.filter((x) => !picked.some((y) => y.name === x.name && y.size === x.size)));
    render();
  };
}
// upload every chosen file to the private bucket → [{ path, name }]
async function uploadDocs(input, prefix) {
  const out = [];
  for (const [i, file] of [...(input?.files ?? [])].entries()) {
    const ext = (file.name.split('.').pop() || 'pdf').toLowerCase().replace(/[^a-z0-9]/g, '') || 'pdf';
    const path = `${prefix}/${Date.now()}_${i}.${ext}`;
    const { error } = await sb.storage.from('invoices').upload(path, file, { contentType: file.type, upsert: false });
    if (error) throw error;
    out.push({ path, name: file.name });
  }
  return out;
}
// ---- Payment proof files (more than one): [{ path, name }] ----
const proofFiles = (rec = {}) => (Array.isArray(rec.proof_files) && rec.proof_files.length ? rec.proof_files
  : rec.proof_path ? [{ path: rec.proof_path, name: rec.proof_name }] : []);
// view buttons; opts.label replaces the text, opts.cls adds classes (e.g. no-print)
const proofButtons = (rec, opts = {}) => {
  const fs = proofFiles(rec);
  return fs.map((f, i) => `<button type="button" class="btn sm proof-file ${opts.cls ?? ''}" data-inv="${esc(f.path)}" title="${esc(f.name ?? '')}">🧾 ${esc(`${opts.label ?? t('view_proof')}${fs.length > 1 ? ` ${i + 1}` : ''}`)}</button>`).join(' ');
};
// an upload field: saved files (each with ✕ to remove) + pick one or more new files
const filesFieldHtml = (files, name, icon, up, add, view) => `<div class="inv-file" data-field="${name}">
    ${files.map((f) => `<span class="proof-chip" data-proof-path="${esc(f.path)}"><button type="button" class="btn sm proof-file" data-inv="${esc(f.path)}">${icon} ${esc(f.name || t(view))}</button><button type="button" class="btn sm" data-proof-rm title="${esc(t('remove_proof'))}">✕</button></span>`).join('')}
    <label class="btn sm inv-pick">⤒ <span class="inv-pick-txt" data-up="${esc(t(up))}" data-add="${esc(t(add))}">${esc(t(files.length ? add : up))}</span>
      <input type="file" name="${name}" accept=".pdf,image/*" multiple hidden></label>
    <span class="inv-chosen muted"></span>
  </div>`;
const proofFieldHtml = (rec = {}) => filesFieldHtml(proofFiles(rec), 'proof_file', '🧾', 'upload_proof', 'add_proof', 'view_proof');
const filesRemoved = (form, name) => $$(`.inv-file[data-field="${name}"] .proof-chip.removed`, form).map((c) => c.dataset.proofPath);
const proofRemoved = (form) => filesRemoved(form, 'proof_file');
// ---- Supplier invoice files (more than one) ----
const invoiceFiles = (rec = {}) => (Array.isArray(rec.invoice_files) && rec.invoice_files.length ? rec.invoice_files
  : rec.invoice_path ? [{ path: rec.invoice_path, name: rec.invoice_name }] : []);
// after the record is saved: removes the ✕ files and uploads + adds the new ones
async function saveInvoiceFiles(form, kind, id) {
  if (!form.invoice_file) return;
  const added = await uploadDocs(form.invoice_file, `${kind}/${id}`);
  for (const path of filesRemoved(form, 'invoice_file')) await q(sb.rpc('edit_invoice_files', { p_kind: kind, p_id: id, p_add: null, p_name: null, p_remove: path }));
  for (const f of added) await q(sb.rpc('edit_invoice_files', { p_kind: kind, p_id: id, p_add: f.path, p_name: f.name, p_remove: null }));
}
// upload one chosen file to the private bucket → { path, name } or null
async function uploadDoc(input, prefix) {
  const file = input?.files[0];
  if (!file) return null;
  const ext = (file.name.split('.').pop() || 'pdf').toLowerCase().replace(/[^a-z0-9]/g, '') || 'pdf';
  const path = `${prefix}/${Date.now()}.${ext}`;
  const { error } = await sb.storage.from('invoices').upload(path, file, { contentType: file.type, upsert: false });
  if (error) throw error;
  return { path, name: file.name };
}
function bindInvoiceLinks(root) {
  $$('[data-inv]', root).forEach((b) => { b.onclick = () => { hideFilePreview(); openInvoice(b.dataset.inv); }; });
  $$('.proof-file[data-inv]', root).forEach((b) => hoverPreview(b, () => signedUrl(b.dataset.inv), /\.pdf$/i.test(b.dataset.inv)));
}
// ---- hover preview of a file (image or PDF) in a small floating box ----
const signedCache = new Map();
async function signedUrl(path) {
  const c = signedCache.get(path);
  if (c && c.until > Date.now()) return c.url;
  const { data, error } = await sb.storage.from('invoices').createSignedUrl(path, 600);
  if (error || !data?.signedUrl) return null;
  signedCache.set(path, { url: data.signedUrl, until: Date.now() + 540000 });
  return data.signedUrl;
}
const localUrls = new WeakMap();
const localUrl = (file) => { if (!localUrls.has(file)) localUrls.set(file, URL.createObjectURL(file)); return localUrls.get(file); };
let previewTok = 0;
function hideFilePreview() { previewTok++; document.getElementById('file-preview')?.remove(); }
function hoverPreview(el, getUrl, isPdf) {
  if (!window.matchMedia('(hover: hover)').matches) return; // phones: tap opens the file as before
  el.addEventListener('mouseenter', async () => {
    const tok = ++previewTok;
    const url = await getUrl();
    if (!url || tok !== previewTok || !el.isConnected) return;
    document.getElementById('file-preview')?.remove();
    const box = document.createElement('div');
    box.id = 'file-preview';
    box.innerHTML = isPdf ? `<iframe src="${esc(url)}#toolbar=0&view=FitH"></iframe>` : `<img src="${esc(url)}" alt="">`;
    const r = el.getBoundingClientRect();
    const w = Math.min(360, window.innerWidth - 16), h = Math.min(isPdf ? 440 : 360, window.innerHeight - 16);
    box.style.width = `${w}px`; box.style.maxHeight = `${h}px`; if (isPdf) box.style.height = `${h}px`;
    box.style.left = `${Math.max(8, Math.min(r.left, window.innerWidth - w - 8))}px`;
    box.style.top = `${r.bottom + 6 + h <= window.innerHeight ? r.bottom + 6 : Math.max(8, r.top - h - 6)}px`;
    document.body.appendChild(box);
  });
  el.addEventListener('mouseleave', hideFilePreview);
}
async function openInvoice(path) {
  const w = window.open('', '_blank');
  const { data, error } = await sb.storage.from('invoices').createSignedUrl(path, 600);
  if (error || !data?.signedUrl) { w?.close(); toast(errMsg(error || new Error('NOT_FOUND')), true); return; }
  if (w) w.location = data.signedUrl; else location.href = data.signedUrl;
}
// Reads the invoice number from the form (files are saved by saveInvoiceFiles). Returns { invoice_no }
function readInvoice(form) {
  return form.invoice_no ? { invoice_no: form.invoice_no.value.trim() || null } : {};
}
// يمنع تكرار رقم فاتورة المورد قبل الحفظ (قاعدة البيانات تمنعه أيضاً)
async function checkInvoiceDup(form, supplierId, kind, id, requestId) {
  const no = form.invoice_no?.value.trim();
  if (!no || !supplierId) return true;
  const { data } = await sb.rpc('invoice_dup', { p_supplier: Number(supplierId), p_no: no, p_kind: kind, p_id: id ?? null, p_request: requestId ?? null });
  if (!data) return true;
  toast(`${t('err_DUP_INVOICE')} (${data})`, true);
  form.invoice_no.focus();
  return false;
}
const invoiceMeta = (rec) => {
  const fs = invoiceFiles(rec);
  return rec.invoice_no || fs.length ? `<div><small>${esc(t('supplier_invoice'))}</small>
  ${rec.invoice_no ? `${esc(t('invoice_no'))}: <strong>${esc(rec.invoice_no)}</strong>` : ''}
  ${fs.map((f, i) => `<button type="button" class="btn sm no-print proof-file" data-inv="${esc(f.path)}" title="${esc(f.name ?? '')}">📄 ${esc(`${t('view_invoice')}${fs.length > 1 ? ` ${i + 1}` : ''}`)}</button>`).join(' ')}</div>` : '';
};

// الفاتورة وحدها / الدفع وحده، لمن عنده هذه الصلاحية فقط (kind: pr | po)
const docInvoiceDialog = (kind, rec) => openModal({
  title: `📄 ${t('supplier_invoice')} — ${rec.number}`, body: invoiceFieldsHtml(rec),
  onOpen: (form) => bindInvoiceFields(form),
  onSubmit: async (form) => {
    if (!(await checkInvoiceDup(form, rec.supplier_id, kind, rec.id, rec.request_id))) return false;
    const no = form.invoice_no.value.trim();
    if (no !== (rec.invoice_no ?? '')) await q(sb.rpc('set_invoice_no', { p_kind: kind, p_id: rec.id, p_no: no }));
    await saveInvoiceFiles(form, kind, rec.id);
    toast(t('saved'));
    return true;
  },
});
const docPaymentDialog = (kind, rec) => openModal({
  title: `💳 ${t('payment')} — ${rec.number}`, body: paymentFieldsHtml(rec, { balance: kind === 'po' }),
  onOpen: (form) => bindPaymentFields(form),
  onSubmit: async (form) => {
    if (!checkPayment(form)) return false;
    await savePayment(form, kind, rec.id, rec);
    toast(t('saved'));
    return true;
  },
});

// ---- Payment (الدفع): method, cheque number, paid / not paid ----
const PAY_METHODS = ['cash', 'knet', 'cheque', 'transfer', 'link', 'balance'];
const payMethodsFor = () => PAY_METHODS;
const paidBadge = (rec) => `<span class="badge ${rec.paid ? 'ok' : 'danger'}">${esc(t(rec.paid ? 'paid_yes' : 'paid_no'))}</span>`;
// Due date (موعد السداد): unpaid invoices show how close it is
const dueDays = (rec) => (rec.due_date ? Math.round((new Date(rec.due_date) - new Date(kwDay(new Date()))) / 86400000) : null);
function dueBadge(rec) {
  const d = dueDays(rec);
  if (d == null || rec.paid || d > 3) return '';
  return ` <span class="badge ${d <= 0 ? 'danger' : 'warn'}">${esc(t(d < 0 ? 'due_late' : d === 0 ? 'due_today' : 'due_soon'))}</span>`;
}
function paymentFieldsHtml(rec = {}, opts = {}) {
  return `<div class="form-grid pay-grid">
    <label class="field"><span>${esc(t('pay_method'))}</span><select name="payment_method"><option value="">—</option>
      ${payMethodsFor(rec, opts).map((m) => `<option value="${m}" ${m === rec.payment_method ? 'selected' : ''}>${esc(t(`pm_${m}`))}</option>`).join('')}</select></label>
    <label class="field req" data-cheque ${rec.payment_method === 'cheque' ? '' : 'hidden'}><span>${esc(t('cheque_no'))}</span><input name="cheque_no" value="${esc(rec.cheque_no ?? '')}"></label>
    <label class="field"><span>${esc(t('pay_status'))}</span><select name="paid">
      <option value="0" ${rec.paid ? '' : 'selected'}>${esc(t('paid_no'))}</option>
      <option value="1" ${rec.paid ? 'selected' : ''}>${esc(t('paid_yes'))}</option></select></label>
    ${opts.amount ? `<label class="field" data-paid-amount><span>${esc(t('paid_amount'))} (${esc(CURRENCY[state.lang])})</span>
      <input type="number" name="paid_amount" step="0.001" min="0" value="${rec.paid && rec.paid_amount != null ? Number(rec.paid_amount) : ''}" placeholder="${esc(t('paid_amount_ph'))}">
      <small class="muted">${esc(t('paid_amount_hint'))}</small></label>` : ''}
    <label class="field"><span>${esc(t('due_date'))}</span><input type="date" name="due_date" value="${esc(rec.due_date ?? '')}">
      <small class="muted">${esc(t('due_hint'))}</small></label>
    <div class="field"><span>${esc(t('pay_proof'))}</span>
      ${proofFieldHtml(rec)}
      <small class="muted">${esc(t('invoice_hint'))}</small>
    </div>
  </div>`;
}
function bindPaymentFields(root) {
  const m = $('[name=payment_method]', root);
  if (!m) return;
  bindInvoiceFields($('.pay-grid', root) || root);
  const paid = $('[name=paid]', root); const amt = $('[data-paid-amount]', root);
  const sync = () => {
    $('[data-cheque]', root).hidden = m.value !== 'cheque';
    if (amt) amt.hidden = paid.value !== '1' || m.value === 'balance';
  };
  m.addEventListener('change', sync); paid.addEventListener('change', sync);
  sync();
}
// returns false (and warns) when a cheque has no number
function checkPayment(form) {
  if (form.payment_method?.value === 'cheque' && !form.cheque_no.value.trim()) {
    toast(t('err_NEED_CHEQUE'), true); form.cheque_no.focus(); return false;
  }
  return true;
}
async function savePayment(form, kind, id, rec = {}) {
  if (!form.payment_method) return;
  const added = await uploadDocs(form.proof_file, `proof/${kind}/${id}`);
  for (const path of proofRemoved(form)) await q(sb.rpc('edit_payment_proof', { p_kind: kind, p_id: id, p_add: null, p_name: null, p_remove: path }));
  for (const f of added) await q(sb.rpc('edit_payment_proof', { p_kind: kind, p_id: id, p_add: f.path, p_name: f.name, p_remove: null }));
  const due = form.due_date.value || null;
  if (due !== (rec.due_date ?? null)) await q(sb.rpc('set_due_date', { p_kind: kind, p_id: id, p_date: due }));
  const v = { m: form.payment_method.value, c: form.cheque_no.value.trim(), p: form.paid.value === '1' };
  if (!(v.m === (rec.payment_method ?? '') && (v.m !== 'cheque' || v.c === (rec.cheque_no ?? '')) && v.p === !!rec.paid)) {
    await q(sb.rpc('set_payment', { p_kind: kind, p_id: id, p_method: v.m, p_cheque: v.c, p_paid: v.p }));
  }
  // left empty = everything due, saved by the database with the payment
  const a = form.paid_amount;
  if (a && v.p && v.m !== 'balance' && a.value !== '' && a.value !== a.defaultValue) await q(sb.rpc('set_paid_amount', { p_id: id, p_amount: Number(a.value) }));
}
// paid order whose amount no longer matches what was paid: what is left, or what the supplier owes us
const payLeft = (o) => {
  if (!o.paid || !o.purchase_order_lines) return '';
  const v = poBal(o);
  return Math.abs(v) < 0.0005 ? '' : `<br><small class="${v > 0 ? 'neg' : 'pos'}">${esc(t(v > 0 ? 'pay_left' : 'pay_over'))}: ${esc(money(Math.abs(v)))}</small>`;
};
const paymentMeta = (rec) => `<div><small>${esc(t('payment'))}</small>
  ${rec.payment_method ? esc(t(`pm_${rec.payment_method}`)) : '—'}${rec.payment_method === 'cheque' && rec.cheque_no ? ` — ${esc(t('cheque_no'))}: <strong>${esc(rec.cheque_no)}</strong>` : ''}
  ${paidBadge(rec)}${rec.paid && rec.paid_at ? ` <small class="muted">${esc(dt(rec.paid_at))}</small>` : ''}
  ${rec.paid && rec.paid_amount != null ? `<br><small>${esc(t('paid_amount'))}: <strong style="display:inline">${esc(money(rec.paid_amount))}</strong></small>` : ''}${payLeft(rec)}
  ${proofButtons(rec, { cls: 'no-print' })}
  ${rec.paid && rec.pay_mates?.length ? `<br><small class="no-print">${esc(t('bp_with'))}: ${rec.pay_mates.map((o) => `<a class="bp-mate" href="#/orders/${o.id}"><bdi>${esc(o.number)}</bdi></a>`).join(state.lang === 'ar' ? '، ' : ', ')}</small>` : ''}</div>
  ${rec.due_date ? `<div class="no-print"><small>${esc(t('due_date'))}</small>${esc(dt(rec.due_date))}${dueBadge(rec)}</div>` : ''}`;

// ---- دفعة واحدة لعدة أوامر: one supplier, several unpaid orders, one method and one proof ----
// Saved by public.pay_orders: all of them or none, each order with its own full due. Orders paid together share the same paid_at.
async function unpaidOrders() {
  const holders = await stepHolders();
  // maintenance invoices are left to the employee who pays them, as in «المطلوب مني اليوم»
  const payers = holders('mpay', 'view_orders');
  const rows = (await qAll(() => sb.from('purchase_orders')
    .select('id, number, supplier_id, status, order_date, created_at, received_at, request_type, invoice_no, discount, paid, paid_amount, payment_method, due_date, suppliers(name), warehouses(code,name_ar,name_en,kind), purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
    .eq('paid', false).not('status', 'in', '(draft,cancelled)').order('id')))
    .filter((o) => canDoc(o.request_type, 'pay') && poBal(o) >= 0.0005);
  const theirs = payers.length ? rows.filter((o) => isMaint(o.request_type)) : [];
  // the nearest due date first, then the oldest
  const mine = rows.filter((o) => !theirs.includes(o)).sort((a, b) => (a.due_date ?? '9999').localeCompare(b.due_date ?? '9999') || a.id - b.id);
  return { rows: mine, left: theirs.length, payers };
}
// one upload; every order keeps its own copy in its own folder, so who may open it stays as it is for each order
async function uploadProofFor(input, ids) {
  const first = await uploadDocs(input, `proof/po/${ids[0]}`);
  const out = first.map((f) => ({ order: ids[0], ...f }));
  for (const id of ids.slice(1)) {
    for (const [i, f] of first.entries()) {
      const path = `proof/po/${id}/${f.path.split('/').pop()}`;
      const store = sb.storage.from('invoices');
      let { error } = await store.copy(f.path, path);
      if (error) ({ error } = await store.upload(path, input.files[i], { contentType: input.files[i].type, upsert: false }));
      if (error) throw error;
      out.push({ order: id, path, name: f.name });
    }
  }
  return out;
}
async function batchPayDialog() {
  let { rows, left, payers } = await unpaidOrders();
  const leftNote = () => (left ? `<p class="hint bp-left">${esc(srFill('bp_left', { n: countText('bp_orders', left), who: payers.join(t('tk_or')) }))}</p>` : '');
  if (!rows.length) return openModal({ title: `💳 ${t('bp_title')}`, body: `<p>${esc(t('bp_none'))}</p>${leftNote()}` });
  const bals = await supplierBalances();
  const picked = new Set();
  let sid = null;
  const sumOf = (list) => list.reduce((s, o) => s + poBal(o), 0);
  const ofSup = () => rows.filter((o) => o.supplier_id === sid);
  const chosen = () => ofSup().filter((o) => picked.has(o.id));
  const groups = () => [...rows.reduce((m, o) => m.set(o.supplier_id, [...(m.get(o.supplier_id) ?? []), o]), new Map())]
    .map(([id, list]) => ({ id, name: list[0].suppliers?.name ?? '', n: list.length, sum: sumOf(list) })).sort((a, b) => b.n - a.n || b.sum - a.sum);
  const supHtml = () => groups().map((g) => `<label class="bp-sup"><input type="radio" name="bp_sup" value="${g.id}" ${g.id === sid ? 'checked' : ''}>
    <b>${esc(g.name)}</b><span>${esc(countText('bp_orders', g.n))}</span><strong>${esc(money(g.sum))}</strong></label>`).join('');
  const orderHtml = (o) => `<label class="bp-order"><input type="checkbox" value="${o.id}" ${picked.has(o.id) ? 'checked' : ''}>
    <span class="bp-main"><span class="bp-top"><b><bdi>${esc(o.number)}</bdi></b>${rtBadge(o.request_type)}${badge(o.status)}</span>
      <small>${[o.warehouses ? esc(whLabel(o.warehouses)) : '', `${esc(t('order_date'))}: ${esc(dt(o.order_date))}`, o.invoice_no ? `${esc(t('invoice_no'))}: <bdi>${esc(o.invoice_no)}</bdi>` : '',
    o.due_date ? `${esc(t('due_date'))}: ${esc(dt(o.due_date))}${dueBadge(o)}` : ''].filter(Boolean).join(' · ')}</small></span>
    <strong>${esc(money(poBal(o)))}</strong></label>`;
  return openModal({
    title: `💳 ${t('bp_title')}`, wide: true, submitLabel: t('bp_save'),
    body: `<section class="bp"><h3>${esc(t('supplier'))}</h3><div class="bp-sups" role="radiogroup" aria-label="${esc(t('supplier'))}"></div>${leftNote()}
      <div data-bp-rest hidden>
        <div class="bp-head"><h3>${esc(t('bp_orders_h'))}</h3><label class="bp-all"><input type="checkbox" data-bp-all> ${esc(t('bp_all'))}</label></div>
        <div class="bp-orders"></div>
        <h3>${esc(t('payment'))}</h3>
        <div class="form-grid">
          <label class="field req"><span>${esc(t('pay_method'))}</span><select name="payment_method"><option value="">—</option>
            ${PAY_METHODS.filter((m) => m !== 'balance' || canBalance()).map((m) => `<option value="${m}">${esc(t(`pm_${m}`))}</option>`).join('')}</select>
            <small class="muted" data-bp-bal></small></label>
          <label class="field req" data-cheque hidden><span>${esc(t('cheque_no'))}</span><input name="cheque_no"></label>
          <div class="field"><span>${esc(t('pay_proof'))}</span>${proofFieldHtml()}<small class="muted">${esc(t('bp_proof_hint'))}</small></div>
        </div></div></section>`,
    onOpen: (form) => {
      const m = form.payment_method; const all = $('[data-bp-all]', form);
      $('.modal-foot', form).insertAdjacentHTML('afterbegin', '<div class="bp-sum" aria-live="polite"></div>');
      bindInvoiceFields(form);
      const upd = () => {
        const list = chosen(); const sum = sumOf(list); const bal = bals.get(sid) ?? 0;
        all.checked = list.length > 0 && list.length === ofSup().length;
        all.indeterminate = list.length > 0 && !all.checked;
        $('.bp-sum', form).innerHTML = list.length ? `<span>${esc(countText('bp_orders', list.length))}</span><strong>${esc(money(sum))}</strong>` : `<span>${esc(t(sid ? 'bp_pick' : 'bp_pick_sup'))}</span>`;
        $('button[type=submit]', form).disabled = !list.length;
        $('[data-cheque]', form).hidden = m.value !== 'cheque';
        const b = $('[data-bp-bal]', form);
        b.textContent = bal > 0 || m.value === 'balance' ? `${t('sb_available')}: ${money(bal)}` : '';
        b.classList.toggle('neg', m.value === 'balance' && bal + 1e-9 < sum);
      };
      form.bpDraw = () => {
        if (!groups().some((g) => g.id === sid)) sid = groups().length === 1 ? groups()[0].id : null;
        $('.bp-sups', form).innerHTML = supHtml();
        $('[data-bp-rest]', form).hidden = !sid;
        $('.bp-orders', form).innerHTML = ofSup().map(orderHtml).join('');
        upd();
      };
      form.addEventListener('change', (e) => {
        if (e.target.name === 'bp_sup') { sid = Number(e.target.value); picked.clear(); $('[data-bp-rest]', form).hidden = false; $('.bp-orders', form).innerHTML = ofSup().map(orderHtml).join(''); }
        else if (e.target === all) { ofSup().forEach((o) => (all.checked ? picked.add(o.id) : picked.delete(o.id))); $$('.bp-order input', form).forEach((x) => { x.checked = all.checked; }); }
        else if (e.target.closest('.bp-order')) { const id = Number(e.target.value); if (e.target.checked) picked.add(id); else picked.delete(id); }
        upd();
      });
      form.bpDraw();
    },
    onSubmit: async (form) => {
      const list = chosen(); const m = form.payment_method;
      if (!list.length) { toast(t('err_PAY_NONE'), true); return false; }
      if (!m.value) { toast(t('err_NEED_PAY_METHOD'), true); m.focus(); return false; }
      if (!checkPayment(form)) return false;
      if (m.value === 'balance' && (bals.get(sid) ?? 0) + 1e-9 < sumOf(list)) { toast(t('err_INSUFFICIENT_BALANCE'), true); m.focus(); return false; }
      const ids = list.map((o) => o.id);
      try {
        const proofs = await uploadProofFor(form.proof_file, ids);
        const total = await q(sb.rpc('pay_orders', { p_ids: ids, p_amounts: list.map(poBal), p_method: m.value, p_cheque: form.cheque_no.value.trim(), p_proofs: proofs }));
        toast(srFill('bp_done', { n: countText('bp_orders', ids.length), a: money(total) }));
        return true;
      } catch (e) {
        if (!String(e?.message).includes('PAY_CHANGED')) throw e;
        // an order was paid or edited meanwhile: show the orders as they are now
        ({ rows, left, payers } = await unpaidOrders());
        picked.clear();
        form.bpDraw();
        toast(t('err_PAY_CHANGED'), true);
        return false;
      } finally { setTimeout(() => { if (form.isConnected) $('button[type=submit]', form).disabled = !chosen().length; }); }
    },
  });
}

// ---- WhatsApp (روابط wa.me): opens WhatsApp with a ready message ----
const waNumber = (v) => {
  let d = String(v ?? '').replace(/[٠-٩]/g, (x) => '٠١٢٣٤٥٦٧٨٩'.indexOf(x)).replace(/\D/g, '');
  if (d.startsWith('00')) d = d.slice(2);
  if (d.length === 8) d = `965${d}`;          // Kuwaiti local number
  return d.length >= 10 ? d : '';
};
const waLink = (num, text) => `https://wa.me/${waNumber(num)}?text=${encodeURIComponent(text)}`;

// GRG employee directory (read-only), served by the edge function grg-directory (the directory token stays on the server).
// Admins get the whole list (cached 5 minutes); everyone else gets []. Returns [] if unreachable.
const GRG_REFRESH_MS = 10_000; // users page re-reads the GRG directory this often while it is open
async function grgDirectory(force = false) {
  const c = grgDirectory.cache;
  if (!force && c && Date.now() - c.at < GRG_REFRESH_MS) return c.list;
  try {
    const { data, error } = await sb.functions.invoke('grg-directory', { body: {} });
    if (error) return c?.list ?? [];
    const list = Array.isArray(data) ? data : [];
    grgDirectory.cache = { at: Date.now(), list };
    return list;
  } catch { return c?.list ?? []; }
}
// One employee's name by e-mail (used on the sign-up page, before there is a session).
async function grgLookup(email) {
  const m = String(email ?? '').trim();
  if (!m.includes('@')) return null;
  try {
    const { data, error } = await sb.functions.invoke('grg-directory', { body: { email: m } });
    return !error && Array.isArray(data) ? grgFind(data, m) : null;
  } catch { return null; }
}
// Phone-only accounts (GRG employees with no e-mail): the login id is a placeholder e-mail built from the number
const PHONE_DOMAIN = 'phone.grc2000.com';
const phoneEmail = (v) => (waNumber(v) ? `${waNumber(v)}@${PHONE_DOMAIN}` : '');
const isPhoneEmail = (v) => String(v ?? '').toLowerCase().endsWith(`@${PHONE_DOMAIN}`);
const loginId = (v) => { const x = String(v ?? '').trim(); return x.includes('@') ? x.toLowerCase() : phoneEmail(x); };
const showLogin = (v) => (isPhoneEmail(v) ? `📱 ${String(v).split('@')[0]}` : (v ?? ''));
// Same person? match by e-mail, else WhatsApp/mobile number, else exact name (spaces ignored)
const grgName = (v) => String(v ?? '').replace(/\s+/g, ' ').trim();
const grgKey = (e) => String(e.email ?? '').trim().toLowerCase() || waNumber(e.mobile) || grgName(e.name);
const grgUnique = (list) => { const seen = new Set(); return list.filter((e) => { const k = grgKey(e); if (!k || seen.has(k)) return false; seen.add(k); return true; }); };
function grgMatch(list, u) {
  return grgFind(list, u.email)
    || (waNumber(u.whatsapp) && list.find((e) => waNumber(e.mobile) === waNumber(u.whatsapp)))
    || (grgName(u.full_name) && list.find((e) => grgName(e.name) === grgName(u.full_name)))
    || null;
}
const grgFind = (list, email) => { const m = String(email ?? '').trim().toLowerCase(); return m ? list.find((e) => String(e.email ?? '').trim().toLowerCase() === m) : null; };
const appLink = (hash) => `${location.origin}${location.pathname}${hash}`;
// recipients: suggested roles / user ids first, everyone else with a number after; extra = [{ name, sub, phone }]
async function whatsappDialog({ title, message, roles = [], userIds = [], extra = [], others = true, note = '' }) {
  const people = await q(sb.from('profiles').select('id, full_name, role, whatsapp, active').order('full_name'));
  const act = people.filter((p) => p.active && p.id !== state.session.user.id);
  const isSug = (p) => roles.includes(p.role) || userIds.includes(p.id);
  const sug = act.filter(isSug);
  const rest = others ? act.filter((p) => !isSug(p) && waNumber(p.whatsapp)) : [];
  const row = (name, sub, phone) => `<div class="wa-row"><div><strong>${esc(name || '—')}</strong> <small class="muted">${esc(sub)}</small></div>
    ${waNumber(phone) ? `<button type="button" class="btn sm wa-btn" data-wa="${esc(waNumber(phone))}">📲 ${esc(phone)}</button>`
    : `<small class="muted">${esc(t('wa_no_number'))}</small>`}</div>`;
  return openModal({
    title: `📲 ${title}`,
    body: `${note ? `<div class="notice">${esc(note)}</div>` : ''}
      <label class="field"><span>${esc(t('wa_message'))}</span><textarea name="msg" rows="7">${esc(message)}</textarea></label>
      ${sug.length || extra.length ? `<h4 class="wa-h">${esc(t('wa_suggested'))}</h4>
        ${extra.map((x) => row(x.name, x.sub, x.phone)).join('')}${sug.map((p) => row(p.full_name, t(`role_${p.role}`), p.whatsapp)).join('')}` : ''}
      ${rest.length ? `<h4 class="wa-h">${esc(t('wa_others'))}</h4>${rest.map((p) => row(p.full_name, t(`role_${p.role}`), p.whatsapp)).join('')}` : ''}
      ${!sug.length && !rest.length && !extra.length ? `<div class="empty">${esc(t('wa_nobody'))}</div>` : ''}
      <h4 class="wa-h">${esc(t('wa_other_number'))}</h4>
      <div class="wa-row"><input name="wa_free" type="tel" dir="ltr" placeholder="9xxxxxxx"><button type="button" class="btn sm wa-btn" data-wa-free>📲 ${esc(t('send'))}</button></div>
      ${isAdmin() ? `<p class="hint">${esc(t('wa_hint_admin'))}</p>` : ''}`,
    onOpen: (form) => {
      $$('[data-wa]', form).forEach((b) => { b.onclick = () => window.open(waLink(b.dataset.wa, form.msg.value), '_blank'); });
      $('[data-wa-free]', form).onclick = () => {
        if (!waNumber(form.wa_free.value)) { toast(t('wa_bad_number'), true); form.wa_free.focus(); return; }
        window.open(waLink(form.wa_free.value, form.msg.value), '_blank');
      };
    },
  });
}

// ---- Searchable item list (بحث في الأصناف) ----
// Wraps a <select>: the select stays in the form (value, change events, validation); the user types to filter.
const normAr = (x) => String(x ?? '').toLowerCase().normalize('NFKD').replace(/[\u064B-\u065F\u0670\u0640]/g, '')
  .replace(/[أإآٱ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي').replace(/ؤ/g, 'و').replace(/ئ/g, 'ي')
  .replace(/[٠-٩]/g, (d) => '٠١٢٣٤٥٦٧٨٩'.indexOf(d)).replace(/\s+/g, ' ').trim();
function searchableSelect(sel) {
  if (!sel || sel.dataset.ss) return;
  sel.dataset.ss = '1';
  const wrap = document.createElement('div');
  wrap.className = 'ss';
  sel.before(wrap);
  wrap.appendChild(sel);
  sel.classList.add('ss-native');
  sel.tabIndex = -1;
  const inp = document.createElement('input');
  inp.className = 'ss-input';
  inp.autocomplete = 'off';
  const isItem = sel.name === 'litem' || sel.dataset.kind === 'item';
  const isSup = ['supplier_id', 'lsup'].includes(sel.name);
  const addSup = sel.querySelector(`option[value="${ADD_SUP}"]`) ? true : false;   // supplier list with "➕ add new supplier"
  inp.placeholder = `🔍 ${t(isItem ? 'search_item' : 'search_supplier')}`;
  inp.disabled = sel.disabled;
  wrap.appendChild(inp);
  const list = document.createElement('div');
  list.className = 'ss-list';
  list.hidden = true;
  document.body.appendChild(list);
  const label = () => (sel.value ? sel.selectedOptions[0]?.textContent ?? '' : '');
  const hay = (o) => {
    const it = isItem ? itemById(o.value) : null;
    return normAr(`${o.textContent} ${it ? `${it.sku} ${it.name_ar ?? ''} ${it.name_en ?? ''}` : ''}`);
  };
  let shown = [];
  let active = 0;
  let allItems = false;                 // false → only the chosen supplier's items (when it has some)
  const quickAdd = sel.name === 'litem' && canQuickAddItem();   // "➕ add new item" at the end of the list
  const supSel = sel.form?.elements?.supplier_id;
  const lineSupSel = sel.name === 'litem' ? sel.closest('tr')?.querySelector('[name=lsup]') : null;   // مورد البند (إن وُجد)
  const preferred = () => {
    const sid = lineSupSel?.value || supSel?.value;
    return sid && sid !== ADD_SUP && sel.name === 'litem' ? supplierItemIds(sid) : null;
  };
  const place = () => {
    const r = inp.getBoundingClientRect();
    const below = window.innerHeight - r.bottom;
    list.style.width = `${Math.max(r.width, 260)}px`;
    list.style.left = `${Math.min(r.left, window.innerWidth - Math.max(r.width, 260) - 6)}px`;
    if (below < 220 && r.top > below) { list.style.top = ''; list.style.bottom = `${window.innerHeight - r.top + 4}px`; list.style.maxHeight = `${Math.min(300, r.top - 10)}px`; }
    else { list.style.bottom = ''; list.style.top = `${r.bottom + 4}px`; list.style.maxHeight = `${Math.min(300, below - 10)}px`; }
  };
  const draw = () => {
    const words = normAr(inp.value === label() ? '' : inp.value).split(' ').filter(Boolean);
    const pref = preferred();
    const usePref = !!(pref && pref.size && !allItems);
    shown = [...sel.options].filter((o) => o.value && o.value !== ADD_SUP && words.every((w) => hay(o).includes(w)) && (!usePref || pref.has(Number(o.value))));
    active = Math.max(0, shown.findIndex((o) => o.value === sel.value));
    const toggle = pref && pref.size ? `<div class="ss-toggle" data-toggle="1">${usePref
      ? `📦 ${esc(t('sup_items_only').replace('{n}', pref.size))} — <u>${esc(t('show_all_items'))}</u>`
      : `${esc(t('all_items_shown'))} — <u>${esc(t('show_sup_items'))}</u>`}</div>` : '';
    list.innerHTML = toggle + (shown.length
      ? shown.slice(0, 80).map((o, i) => `<div class="ss-opt ${i === active ? 'on' : ''} ${o.value === sel.value ? 'sel' : ''}" data-v="${esc(o.value)}">${esc(o.textContent)}${isSup ? srSmall(o.value) : ''}</div>`).join('')
        + (shown.length > 80 ? `<div class="ss-more">+${shown.length - 80}</div>` : '')
      : `<div class="ss-empty">${esc(t('no_results'))}${usePref ? ` — <u data-toggle="1">${esc(t('show_all_items'))}</u>` : ''}</div>`)
      + (quickAdd || addSup ? `<div class="ss-add" data-add="1">➕ ${esc(t(quickAdd ? 'qa_add_item' : 'qa_add_supplier'))}${words.length ? `: <b>${esc(inp.value.trim())}</b>` : ''}</div>` : '');
    place();
    list.hidden = false;
    list.querySelector('.on')?.scrollIntoView({ block: 'nearest' });
  };
  const close = () => { list.hidden = true; inp.value = label(); };
  const choose = (v) => {
    if (sel.value !== v) { sel.value = v; sel.dispatchEvent(new Event('change', { bubbles: true })); }
    close();
  };
  const move = (d) => {
    if (!shown.length) return;
    active = (active + d + Math.min(shown.length, 80)) % Math.min(shown.length, 80);
    $$('.ss-opt', list).forEach((x, i) => x.classList.toggle('on', i === active));
    list.querySelector('.on')?.scrollIntoView({ block: 'nearest' });
  };
  inp.value = label();
  inp.addEventListener('focus', () => { inp.select(); draw(); });
  inp.addEventListener('click', () => { if (list.hidden) draw(); });   // reopen after Escape / a pick while still focused
  inp.addEventListener('input', draw);
  inp.addEventListener('blur', () => setTimeout(close, 120));
  inp.addEventListener('keydown', (e) => {
    if (e.key === 'ArrowDown') { e.preventDefault(); if (list.hidden) draw(); else move(1); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); move(-1); }
    else if (e.key === 'Enter') { e.preventDefault(); if (!list.hidden && shown[active]) choose(shown[active].value); }
    else if (e.key === 'Escape') { if (!list.hidden) { e.stopPropagation(); close(); } }
  });
  list.addEventListener('mousedown', (e) => {
    e.preventDefault();
    if (e.target.closest('[data-toggle]')) { allItems = !allItems; draw(); return; }
    if (e.target.closest('[data-add]')) {
      const typed = inp.value === label() ? '' : inp.value.trim();
      list.hidden = true;
      if (addSup) {
        quickAddSupplier(typed).then((sup) => {
          if (!sup) { inp.value = label(); return; }
          sel.insertBefore(new Option(sup.name, sup.id), sel.querySelector(`option[value="${ADD_SUP}"]`));
          choose(String(sup.id));
        });
        return;
      }
      quickAddItem(typed).then((it) => {
        if (!it) { inp.value = label(); return; }
        // the new item becomes available in every item list on the screen, and is picked here
        $$('select[name=litem]').forEach((s2) => { if (!s2.querySelector(`option[value="${it.id}"]`)) s2.add(new Option(itemLabel(it), it.id)); });
        choose(String(it.id));
      });
      return;
    }
    const o = e.target.closest('.ss-opt');
    if (o) choose(o.dataset.v);
  });
  sel.addEventListener('change', () => { if (list.hidden) inp.value = label(); });
  window.addEventListener('scroll', () => { if (!list.hidden) place(); }, true);
  // remove the floating list when the dialog/page holding the field goes away
  const gone = new MutationObserver(() => { if (!document.body.contains(wrap)) { list.remove(); gone.disconnect(); } });
  gone.observe(document.body, { childList: true, subtree: true });
}
// ---- Add a new item from inside the lines (إضافة صنف جديد) ----
const canQuickAddItem = () => can('items');   // إضافة صنف جديد لمن عنده «إدخال» في قسم الأصناف فقط
const canQuickAddUnit = () => ['pr', 'items', 'rfq', 'price', 'po'].some((k) => can(k));   // إضافة وحدة قياس (كما كانت)
// أول رقم فارغ في التسلسل (إذا حُذف صنف يُعاد استخدام رقمه)، وإلا الرقم التالي بعد آخر رقم
const nextSku = () => { const used = new Set(state.refs.items.filter((i) => /^\d+$/.test(i.sku)).map((i) => Number(i.sku))); let n = 1; while (used.has(n)) n += 1; return String(n); };
async function quickAddItem(name = '') {
  return openModal({
    title: t('qa_add_item'), stack: true, submitLabel: t('save'),
    body: `<div class="form-grid">
      <label class="field req full"><span>${esc(t('name_ar'))}</span><input name="qa_name" required value="${esc(name)}"></label>
      <label class="field req"><span>${esc(t('unit'))}</span><select name="qa_unit">${pickUnitOptions('حبة')}</select></label>
      <label class="field"><span>${esc(t('sku'))}</span><input name="qa_sku" value="${esc(nextSku())}" placeholder="${esc(nextSku())}" dir="ltr"></label>
      <div class="hint full">${esc(t('qa_sku_hint'))}</div>
      <div class="qa-warn full" hidden></div></div>`,
    onOpen: (form) => {
      const warn = $('.qa-warn', form);
      const check = () => {
        const d = dupNameItem(form.elements.qa_name.value);
        const sku = form.elements.qa_sku.value.trim().toLowerCase();
        const ds = sku && state.refs.items.find((i) => String(i.sku).toLowerCase() === sku);
        const msg = d ? `⚠ ${t('dup_name_err')}: ${d.sku} — ${d.name_ar}` : ds ? `⚠ ${t('err_DUP_ITEM_SKU')}: ${ds.sku} — ${ds.name_ar}` : '';
        warn.textContent = msg; warn.hidden = !msg;
        return !msg;
      };
      bindUnitSelect(form.elements.qa_unit);
      form.elements.qa_name.oninput = check; form.elements.qa_sku.oninput = check;
      form.qa_check = check;
      check();
    },
    onSubmit: async (form) => {
      if (!form.qa_check()) { toast($('.qa-warn', form).textContent, true); return false; }
      const it = await q(sb.rpc('quick_add_item', { p_name: form.elements.qa_name.value.trim(), p_unit: form.elements.qa_unit.value, p_sku: form.elements.qa_sku.value.trim() || null }));
      if (!state.refs.items.some((i) => i.id === it.id)) { state.refs.items.push(it); sortSku(state.refs.items); }
      toast(`${t('qa_added')}: ${it.sku} — ${it.name_ar}`);
      return it;
    },
  });
}
// Units of measure (الوحدات) — stored in Arabic
const UNITS = [['حبة', 'Piece'], ['كيس', 'Bag'], ['متر', 'Meter'], ['كرتون', 'Carton'], ['علبة', 'Box'],
  ['ربطة', 'Bundle'], ['لفة', 'Roll'], ['برميل', 'Barrel'], ['درام', 'Drum'], ['طبلية', 'Pallet'], ['درب', 'Darb'], ['طن', 'Ton'], ['كيلو', 'Kilo'], ['نساف', 'Truckload']];
// fixed units + units added by users (measure_units)
const allUnits = () => [...UNITS, ...(state.refs.munits ?? []).map((u) => [u.name_ar, u.name_ar])];
function unitOptions(current) {
  const v = current || 'حبة';
  const all = allUnits();
  const list = all.some(([ar]) => ar === v) ? all : [...all, [v, v]]; // keep an older unit when editing
  return list.map(([ar, en]) => `<option value="${esc(ar)}" ${ar === v ? 'selected' : ''}>${esc(state.lang === 'ar' || ar === en ? ar : `${ar} (${en})`)}</option>`).join('');
}
// unit list in the lines and the item forms, with "➕ add new unit" at the end
const ADD_UNIT = '__add_unit__';
const pickUnitOptions = (current) => unitOptions(current) + (canQuickAddUnit() ? `<option value="${ADD_UNIT}">➕ ${esc(t('qa_add_unit'))}</option>` : '');
async function quickAddUnit() {
  return openModal({
    title: t('qa_add_unit'), stack: true,
    body: `<label class="field req"><span>${esc(t('unit'))}</span><input name="qu_name" required maxlength="30" autocomplete="off" placeholder="${esc(t('qa_unit_ph'))}"></label>
      <div class="qa-warn" hidden></div>
      <div class="qu-have"><small>${esc(t('qa_unit_have'))}</small><div class="qu-chips"></div></div>`,
    onOpen: (form, close) => {
      const warn = $('.qa-warn', form);
      const have = $('.qu-have', form);
      form.qu_check = () => {
        const k = normName(form.elements.qu_name.value);
        const d = k && allUnits().find(([ar, en]) => normName(ar) === k || normName(en) === k);
        warn.textContent = d ? `⚠ ${t('err_DUP_UNIT')}: ${d[0]}` : ''; warn.hidden = !d;
        // the units that already exist and look like what is typed: one tap picks it instead of adding it again
        const like = allUnits().filter(([ar, en]) => !k || normName(ar).includes(k) || normName(en).includes(k));
        $('.qu-chips', form).innerHTML = like.map(([ar, en]) => `<button type="button" class="qu-chip ${d?.[0] === ar ? 'on' : ''}" data-u="${esc(ar)}">${esc(state.lang === 'ar' ? ar : en)}</button>`).join('');
        have.hidden = !like.length;
        return !d;
      };
      form.elements.qu_name.oninput = form.qu_check;
      have.onclick = (e) => { const b = e.target.closest('[data-u]'); if (b) close({ name_ar: b.dataset.u }); };
      form.qu_check();
    },
    onSubmit: async (form) => {
      if (!form.qu_check()) { toast($('.qa-warn', form).textContent, true); return false; }
      const u = await q(sb.rpc('add_measure_unit', { p_name: form.elements.qu_name.value }));
      state.refs.munits = [...(state.refs.munits ?? []).filter((x) => x.id !== u.id), u];
      toast(`${t('qa_unit_added')}: ${u.name_ar}`);
      return u;
    },
  });
}
// Supplier <select> with "➕ add new supplier" at the end (needs the "suppliers" permission)
const ADD_SUP = '__add_sup__';
const supOptions = (list, selected) => options(list, { label: (x) => x.name, selected, empty: '—' })
  + (can('suppliers') ? `<option value="${ADD_SUP}">➕ ${esc(t('qa_add_supplier'))}</option>` : '');
async function quickAddSupplier(name = '') {
  return openModal({
    title: t('qa_add_supplier'), stack: true,
    body: `<div class="form-grid">
      <label class="field req full"><span>${esc(t('name'))}</span><input name="qs_name" required value="${esc(name)}"></label>
      <label class="field"><span>${esc(t('contact_person'))}</span><input name="qs_contact"></label>
      <label class="field"><span>${esc(t('phone'))}</span><input name="qs_phone" dir="ltr"></label>
      <div class="qa-warn full" hidden></div></div>`,
    onOpen: (form) => {
      const warn = $('.qa-warn', form);
      form.qs_check = () => {
        const k = normName(form.elements.qs_name.value);
        const d = k && state.refs.suppliers.find((x) => normName(x.name) === k);
        warn.textContent = d ? `⚠ ${t('err_DUP_SUPPLIER')}: ${d.name}` : ''; warn.hidden = !d;
        return !d;
      };
      form.elements.qs_name.oninput = form.qs_check;
      form.qs_check();
    },
    onSubmit: async (form) => {
      const name = form.elements.qs_name.value.trim();
      if (!name) { toast(t('qa_sup_name_req'), true); return false; }
      if (!form.qs_check()) { toast($('.qa-warn', form).textContent, true); return false; }
      const sup = await q(sb.from('suppliers').insert({ name, contact_person: form.elements.qs_contact.value.trim() || null,
        phone: form.elements.qs_phone.value.trim() || null, active: true }).select().single());
      state.refs.suppliers = [...state.refs.suppliers.filter((x) => x.id !== sup.id), sup].sort((a, b) => String(a.name).localeCompare(String(b.name), 'ar'));
      toast(`${t('qa_sup_added')}: ${sup.name}`);
      return sup;
    },
  });
}
// supplier <select>: searchable by name, with "➕ add new supplier" at the end of the list
function bindSupplierAdd(sel) {
  if (!sel) return;
  searchableSelect(sel);
  bindSupplierRating(sel);
}
// wire a unit <select>: picking "add new unit" opens the dialog, then the new unit is chosen
function bindUnitSelect(sel) {
  sel.dataset.munit = '1';
  sel.dataset.prev = sel.value;
  sel.addEventListener('change', async () => {
    if (sel.value !== ADD_UNIT) { sel.dataset.prev = sel.value; return; }
    sel.value = sel.dataset.prev;
    const u = await quickAddUnit();
    if (!u) return;
    // refresh every unit list on the screen, keeping what each one had
    $$('select[data-munit]').forEach((s2) => { const v = s2 === sel ? u.name_ar : s2.value; s2.innerHTML = pickUnitOptions(v); s2.value = v; s2.dataset.prev = v; });
    sel.focus();
  });
}
// Purchase price history per item: last / min / max / average
const pstat = (itemId) => state.refs.priceStats[itemId];
function priceHistoryHtml(itemId, price = null, rise = null) {
  const p = pstat(itemId);
  if (!p) return mpriceHidden() ? '' : `<span class="ph-none">${esc(t('no_price_history'))}</span>`;
  const flag = rise ? '' : price > 0 && Number(price) > Number(p.avg_price) ? `<span class="ph-flag up" title="${esc(t('above_avg'))}">▲ ${num(((price - p.avg_price) / p.avg_price) * 100, 1)}%</span>`
    : price > 0 && Number(price) < Number(p.avg_price) ? `<span class="ph-flag down" title="${esc(t('below_avg'))}">▼ ${num(((p.avg_price - price) / p.avg_price) * 100, 1)}%</span>` : '';
  return `<div class="ph" title="${esc(`${t('last_price')}: ${p.last_supplier ?? ''} — ${p.last_po ?? ''} (${dt(p.last_date)})`)}">
    <span><small>${esc(t('ph_last'))}</small>${num(p.last_price)}</span><span><small>${esc(t('ph_min'))}</small>${num(p.min_price)}</span>
    <span><small>${esc(t('ph_max'))}</small>${num(p.max_price)}</span><span><small>${esc(t('ph_avg'))}</small>${num(p.avg_price)}</span>${flag}</div>`;
}
// ---- Price rise (ارتفاع السعر عن آخر شراء) ----
// The stats come from the database, which sends nothing to accounts that prices are hidden from, so they get no alert.
// They are re-read when a pricing screen opens: an order issued today counts even if the site was opened yesterday.
const priceStatsQ = () => qAll(() => sb.from('v_item_price_stats').select('*').order('item_id')).then((rows) => Object.fromEntries(rows.map((r) => [r.item_id, r])));
const refreshPriceStats = () => priceStatsQ().then((x) => { state.refs.priceStats = x; }).catch(() => {});
// l: { item_id, unit, quantity, unit_price }; skipPo: number of the order being edited (its own price is not a previous purchase)
function priceRise(l, skipPo = null) {
  const p = pstat(l.item_id);
  const price = Number(l.unit_price || 0);
  if (!p || !(price > Number(p.last_price)) || (skipPo && p.last_po === skipPo)) return null;
  const last = Number(p.last_price);
  const base = itemById(l.item_id)?.unit;
  return { p, price, last, pct: ((price - last) / last) * 100, extra: (price - last) * Number(l.quantity || 0), otherUnit: !!(l.unit && base && l.unit !== base) };
}
const riseText = (x) => t('rise_line').replace('{a}', num(x.last)).replace('{b}', num(x.price)) + (x.pct >= 0.05 ? ` (+${num(x.pct, 1)}%)` : '');
const riseFrom = (x) => [x.p.last_supplier, dt(x.p.last_date)].filter(Boolean).join(' · ');
const riseHtml = (x) => (x ? `<div class="rise"><strong>▲ ${esc(riseText(x))}</strong><small>${esc(riseFrom(x))}</small>${x.otherUnit ? `<small>⚠ ${esc(t('rise_unit'))}</small>` : ''}</div>` : '');
// the whole document: how many items went up and what that adds to it; list = name them (where the lines table does not show it)
function riseNoticeHtml(lines, { skipPo = null, tip = 'rise_tip', list = false } = {}) {
  const hits = lines.map((l) => ({ l, x: priceRise(l, skipPo) })).filter((h) => h.x);
  if (!hits.length) return '';
  const n = new Set(hits.map((h) => Number(h.l.item_id))).size;
  const extra = hits.reduce((s, h) => s + h.x.extra, 0);
  return `<div class="notice danger rise-sum no-print"><strong>▲ ${esc(t(n === 1 ? 'rise_n1' : n === 2 ? 'rise_n2' : n <= 10 ? 'rise_n' : 'rise_n11').replace('{n}', n))}</strong>
    ${list ? `<ul>${hits.map(({ l, x }) => `<li><b>${esc(nm(itemById(l.item_id) ?? l.items))}</b> — ${esc(riseText(x))} <small>${esc(riseFrom(x))}</small>${x.otherUnit ? ` <small>⚠ ${esc(t('rise_unit'))}</small>` : ''}</li>`).join('')}</ul>` : ''}
    <div>${extra >= 0.0005 ? `${esc(t('rise_extra'))}: <b>${esc(money(extra))}</b>. ` : ''}${esc(t(tip))}</div></div>`;
}
// the account is tied to certain plots: its requests go to those plots only, not to the main warehouses
const plotScoped = () => state.profile?.role !== 'admin' && (state.profile?.building_ids ?? []).length > 0;
const whLabel = (w) => (w.kind === 'site' ? `${nm(w)} (${w.code.replace(/^SITE-/, '')})` : `${w.code} — ${nm(w)}`);
// Warehouse <select> options grouped: main warehouses / building (plot) warehouses
function whOptions({ selected, empty, all = false, only } = {}) {
  let list = all ? state.refs.warehouses : state.refs.warehouses.filter((w) => w.active);
  if (only) list = list.filter((w) => w.kind === only);
  const groups = [[t('wh_main'), list.filter((w) => w.kind !== 'site')], [t('wh_sites'), list.filter((w) => w.kind === 'site')]];
  return (empty !== undefined ? `<option value="">${esc(empty)}</option>` : '') + groups.filter(([, l]) => l.length)
    .map(([g, l]) => `<optgroup label="${esc(g)}">${options(l, { label: whLabel, selected })}</optgroup>`).join('');
}

// Kuwait Towers silhouette (simplified, original drawing)
const TOWERS_SVG = `<svg class="towers" viewBox="0 0 120 160" aria-hidden="true">
  <defs><pattern id="disc" width="5" height="5" patternUnits="userSpaceOnUse"><circle cx="2.5" cy="2.5" r="1.1" fill="currentColor" opacity=".45"/></pattern></defs>
  <polygon points="58.6,4 61.4,4 64,160 56,160" fill="currentColor"/>
  <circle cx="60" cy="96" r="19" fill="currentColor"/><circle cx="60" cy="96" r="19" fill="url(#disc)" style="color:#000"/>
  <rect x="40" y="94" width="40" height="4" rx="2" fill="var(--sand, #e9dcc0)" opacity=".55"/>
  <circle cx="60" cy="56" r="10" fill="currentColor"/><circle cx="60" cy="56" r="10" fill="url(#disc)" style="color:#000"/>
  <polygon points="87.2,48 88.8,48 91.5,160 84.5,160" fill="currentColor"/>
  <circle cx="88" cy="112" r="13" fill="currentColor"/><circle cx="88" cy="112" r="13" fill="url(#disc)" style="color:#000"/>
  <polygon points="31.4,66 32.6,66 34.5,160 29.5,160" fill="currentColor"/>
  <rect x="10" y="156" width="100" height="4" rx="2" fill="currentColor"/>
</svg>`;
const SADU = '<div class="sadu" aria-hidden="true"></div>';
const FLAG = '<div class="flag-stripe" aria-hidden="true"><i></i></div>';

// =====================================================================
//  Modal
// =====================================================================
function openModal({ title, body, wide = false, submitLabel = t('save'), onSubmit, onOpen, footer = true, stack = false, onDismiss }) {
  return new Promise((resolve) => {
    // stack: opens above a dialog that is already open, without closing it
    const root = stack ? document.body.appendChild(document.createElement('div')) : $('#modal-root');
    root.innerHTML = `
      <div class="modal-back${stack ? ' stack' : ''}">
        <form class="modal ${wide ? 'wide' : ''}" novalidate>
          <div class="modal-head">${esc(title)}</div>
          <div class="modal-body">${body}</div>
          ${footer ? `<div class="modal-foot">
            <button type="button" class="btn" data-close>${esc(onSubmit ? t('cancel') : t('close'))}</button>
            ${onSubmit ? `<button type="submit" class="btn primary">${esc(submitLabel)}</button>` : ''}
          </div>` : ''}
        </form>
      </div>`;
    const form = $('form', root);
    // onDismiss: Esc or a click outside asks it first; false keeps the dialog open
    const dismiss = () => { if (onDismiss?.() !== false) close(null); };
    const onKey = (e) => { if (e.key === 'Escape') { if (stack) e.stopPropagation(); dismiss(); } };
    const close = (val) => {
      if (stack) { window.removeEventListener('keydown', onKey, true); root.remove(); } else { document.removeEventListener('keydown', onKey); root.innerHTML = ''; }
      resolve(val);
    };
    if (stack) window.addEventListener('keydown', onKey, true); else document.addEventListener('keydown', onKey);
    $$('[data-close]', root).forEach((b) => b.addEventListener('click', () => close(null)));
    $('.modal-back', root).addEventListener('mousedown', (e) => { if (e.target.classList.contains('modal-back')) dismiss(); });
    form.addEventListener('submit', async (e) => {
      e.preventDefault();
      if (!onSubmit) return close(null);
      for (const el of $$('[required]', form)) {
        if (!String(el.value).trim()) { toast(t('err_required'), true); el.focus(); return; }
      }
      const btn = $('button[type=submit]', form);
      btn.disabled = true;
      try {
        const res = await onSubmit(form);
        if (res !== false) close(res ?? true);
      } catch (err) {
        toast(errMsg(err), true);
      } finally { btn.disabled = false; }
    });
    onOpen?.(form, close);
    $('input:not([type=hidden]), select, textarea', form)?.focus();
  });
}

const confirmBox = (msg) => openModal({ title: msg, body: '', submitLabel: t('yes'), onSubmit: async () => true });

function fieldHtml(f, val) {
  const cls = `field ${f.req ? 'req' : ''} ${f.full ? 'full' : ''}`;
  const v = val ?? (typeof f.default === 'function' ? f.default() : f.default) ?? '';
  const req = f.req ? 'required' : '';
  if (f.type === 'checkbox') {
    return `<label class="check ${f.full ? 'full' : ''}"><input type="checkbox" name="${f.k}" ${val ?? f.default ?? true ? 'checked' : ''}> ${esc(t(f.label || f.k))}</label>`;
  }
  let input;
  if (f.type === 'select') input = `<select name="${f.k}" ${req}>${f.options(v)}</select>`;
  else if (f.type === 'textarea') input = `<textarea name="${f.k}" rows="3" ${req}>${esc(v)}</textarea>`;
  else input = `<input name="${f.k}" type="${f.type || 'text'}" value="${esc(v)}" ${f.step ? `step="${f.step}"` : ''} ${req}>`;
  return `<label class="${cls}"><span>${esc(t(f.label || f.k))}</span>${input}</label>${f.hint ? `<div class="hint">${esc(t(f.hint))}</div>` : ''}`;
}

function readFields(form, fields) {
  const out = {};
  for (const f of fields) {
    const el = form.elements[f.k];
    if (!el) continue;
    if (f.type === 'checkbox') out[f.k] = el.checked;
    else if (f.type === 'number') out[f.k] = el.value === '' ? null : Number(el.value);
    else if (f.type === 'select') out[f.k] = el.value === '' ? null : (f.numeric === false ? el.value : Number(el.value));
    else out[f.k] = el.value.trim() === '' ? null : el.value.trim();
  }
  return out;
}

// =====================================================================
//  Reference data (cached lookups)
// =====================================================================
// الخادم يعيد 1000 سطر كحد أقصى في الطلب الواحد، فتُقرأ الجداول الكبيرة على دفعات (الترتيب يجب أن يكون ثابتاً)
async function qAll(make, size = 1000) {
  const out = [];
  for (;;) {
    const part = await q(make().range(out.length, out.length + size - 1));
    out.push(...part);
    if (part.length < size) return out;
  }
}
// تكلفة الصنف لا تُقرأ من جدول الأصناف مباشرة، بل من item_costs() التي لا تعطيها لمن أُخفي عنه السعر
const ITEM_COLS = 'id, sku, name_ar, name_en, category_id, unit, reorder_level, active, created_at';
async function withCosts(rows) {
  if (mpriceHidden()) return rows;
  const costs = new Map((await qAll(() => sb.rpc('item_costs').order('item_id'))).map((c) => [c.item_id, Number(Number(c.unit_cost).toFixed(3))]));   // the average is kept with more digits
  return rows.map((r) => ({ ...r, unit_cost: costs.get(r.id) }));
}
// ---- Supplier rating (تقييم الموردين): calculated in the database by supplier_ratings() ----
async function loadSupRates() {
  const rows = await q(sb.rpc('supplier_ratings')).catch(() => []);
  state.refs.supRates = new Map(rows.map((x) => [x.supplier_id, x]));
}
const supRate = (sid) => state.refs.supRates.get(Number(sid));
const srFill = (k, v) => Object.entries(v).reduce((x, [a, b]) => x.replace(`{${a}}`, () => b), t(k));
const srPct = (r) => srFill('sr_advise', { p: num(r.score, 0) });
const srCls = (r) => (r.score >= 80 ? 'our' : r.score >= 50 ? 'mid' : 'due');
// usual delivery time in working days, to the nearest hour: "سريع، يوصّل خلال 7 ساعات عادةً"
function srSpeed(r) {
  if (!r.rate) return '';
  const min = r.avg_days == null ? null : r.avg_days * r.day_minutes;
  const d = min == null ? t('dur_same_day') : durText(min < 60 ? min : Math.round(min / 60) * 60, false, r.day_minutes, 'wday');
  return `${t(`rs_r_${r.rate}`)}${t('sr_sep')}${srFill(min == null ? 'sr_same_day' : 'sr_within', { d: d.replace(/تان/g, 'تين') })}`;   // «خلال ساعتين»
}
const srCount = (n) => { const [one, two, few, many] = t('sr_orders_n').split('|'); return n === 1 ? one : n === 2 ? two : `${num(n, 0)} ${n % 100 >= 3 && n % 100 <= 10 ? few : many}`; };
const srPre = (r) => (r.preliminary ? `${t('sr_pre')} (${r.orders ? srCount(r.orders) : t('sr_price_only')})` : '');
// one line: "ننصح به 83% · سريع، يوصّل خلال 7 ساعات عادةً · تقييم مبدئي (طلبان)"
const srLine = (sid) => { const r = supRate(sid); return r?.score == null ? '' : [srPct(r), srSpeed(r), srPre(r)].filter(Boolean).join(' · '); };
const srSmall = (sid) => { const r = supRate(sid); return r?.score == null ? '' : `<small class="sr-opt ${srCls(r)}">${esc(srLine(sid))}</small>`; };
function supplierRatingDialog(sup) {
  const r = supRate(sup.id);
  const vs = r?.offer_pct == null ? '' : r.offer_pct > 0 ? srFill('sr_cheaper', { p: num(r.offer_pct, 1) }) : r.offer_pct < 0 ? srFill('sr_dearer', { p: num(-r.offer_pct, 1) }) : t('sr_same_price');
  const row = (k, v, score) => `<div><dt>${esc(t(k))}</dt><dd>${esc(v)}</dd><b>${score == null ? '—' : `${num(score, 0)}%`}</b></div>`;
  return openModal({
    title: `${t('sr_title')} — ${sup.name}`,
    body: `${r?.score == null ? `<div class="notice">${esc(t('sr_none_long'))}</div>` : `<p class="sr-head"><span class="sr-pill ${srCls(r)}">${esc(srPct(r))}</span>${r.preliminary ? `<small>${esc(srPre(r))}</small>` : ''}</p>`}
      <dl class="sr-dl">
        ${row('sr_speed', r?.rate ? `${srSpeed(r)} (${srCount(r.orders)})` : t('sr_no_speed'), r?.speed_score)}
        ${mpriceHidden() ? '' : row('sr_price', r?.offers ? vs : t('sr_no_offers'), r?.price_score)}
        ${mpriceHidden() ? '' : row('sr_discount', r?.discount_pct > 0 ? `${num(r.discount_pct, 1)}%` : t('sr_no_discount'), null).replace(/<b>.*<\/b>/, '')}
      </dl>
      ${r?.score != null && r.price_score == null ? `<p class="hint">${esc(t('sr_speed_only'))}</p>` : ''}
      ${r?.unmeasured ? `<p class="hint">${esc(srFill('sr_unmeasured', { n: srCount(r.unmeasured) }))}</p>` : ''}
      <p class="hint">${esc(t('sr_how'))}</p>`,
  });
}
// under a supplier list: the rating of the chosen supplier
function bindSupplierRating(sel) {
  const box = document.createElement('small');
  const draw = () => {
    const r = sel.value && sel.value !== ADD_SUP ? supRate(sel.value) : null;
    box.className = `sr-hint ${r?.score == null ? '' : srCls(r)}`;
    box.textContent = !sel.value || sel.value === ADD_SUP ? '' : r?.score == null ? t('sr_none') : srLine(sel.value);
    box.hidden = !box.textContent;
  };
  (sel.closest('.ss') ?? sel).insertAdjacentElement('afterend', box);
  sel.addEventListener('change', draw);
  draw();
}

// ---- When the goods actually arrived (متى وصلت المواد فعلاً): optional, on Kuwait time ----
const kwLocal = (v) => (v ? new Date(v).toLocaleString('sv-SE', { timeZone: 'Asia/Kuwait' }).slice(0, 16).replace(' ', 'T') : '');
const arrivedField = (v = null) => `<label class="field arrived-f"><span>${esc(t('arrived_q'))}</span><input name="arrived" type="datetime-local" max="${kwLocal(new Date())}" value="${kwLocal(v)}"></label>
  <p class="hint">${esc(t('arrived_hint'))}</p>`;
// ISO time, null when empty; false when it is in the future
function readArrived(f) {
  if (f.arrived.validity.badInput) { toast(t('arrived_bad'), true); f.arrived.focus(); return false; }
  if (!f.arrived.value) return null;
  const d = new Date(`${f.arrived.value.slice(0, 16)}:00+03:00`);
  if (d > new Date()) { toast(t('err_ARRIVED_LATE'), true); f.arrived.focus(); return false; }
  return d.toISOString();
}

async function loadRefs() {
  const [warehouses, categories, items, suppliers, buildings, priceStats, bunits, warranties, supplierItems, munits, unitItems, utypes, budgets, supLater] = await Promise.all([
    q(sb.from('warehouses').select('*').order('code')),
    q(sb.from('categories').select('*').order('name_ar')),
    qAll(() => sb.from('items').select(ITEM_COLS).order('id')).then(withCosts).then(sortSku),
    qAll(() => sb.from('suppliers').select('*').order('name').order('id')),
    q(sb.from('buildings').select('*').order('code')).then(sortCode),
    priceStatsQ(),
    qAll(() => sb.from('building_units').select('*').order('id')),
    qAll(() => sb.from('unit_warranties').select('*').order('end_date').order('id')),
    qAll(() => sb.from('supplier_items').select('supplier_id, item_id, last_price, last_date').order('supplier_id').order('item_id')),
    q(sb.from('measure_units').select('id, name_ar').order('id')).catch(() => []),
    qAll(() => sb.from('unit_items').select('*').order('id')).catch(() => []),
    q(sb.from('unit_types').select('id, name_ar').order('id')).catch(() => []),
    q(sb.from('building_budgets').select('building_id, amount')).catch(() => []),
    // «يُحدد عند الشراء»: stands in for the supplier of a maintenance order until the real one is entered with the actual price
    q(sb.from('app_settings').select('value').eq('key', 'supplier_later').maybeSingle()).then((x) => Number(x?.value?.id) || null).catch(() => null),
  ]);
  await loadSupRates();
  Object.assign(state.refs, { warehouses, categories, items, suppliers, buildings, priceStats, bunits, warranties, supplierItems, munits, unitItems, utypes, budgets, supLater });
}
// items a supplier is known to sell
const supplierItemIds = (sid) => new Set(state.refs.supplierItems.filter((x) => x.supplier_id === Number(sid)).map((x) => x.item_id));

// ---- Warranties (الكفالات) ----
const wState = (w, d = today()) => (d < w.start_date ? 'upcoming' : d > w.end_date ? 'expired' : 'active');
const wBadge = (w) => `<span class="badge ${{ active: 'ok', upcoming: 'info', expired: 'danger' }[wState(w)]}">${esc(t(`w_${wState(w)}`))}</span>`;
const unitWarranties = (unitId) => state.refs.warranties.filter((w) => w.unit_id === Number(unitId));
const unitBasicItems = (unitId) => state.refs.unitItems.filter((x) => x.unit_id === Number(unitId));
const activeWarranty = (unitId, itemId) => (unitId && itemId
  ? state.refs.warranties.find((w) => w.unit_id === Number(unitId) && w.item_id === Number(itemId) && wState(w) === 'active') : null);
const itemById = (id) => state.refs.items.find((i) => i.id === Number(id));
function warrantyHits(unitId, itemIds) {
  return [...new Set(itemIds.map(Number))].map((id) => activeWarranty(unitId, id)).filter(Boolean);
}
function warrantyNoticeHtml(hits, unitId, withAck = false) {
  if (!hits.length) return '';
  const u = unitById(unitId);
  return `<div class="notice danger warranty-warn"><strong>⚠ ${esc(t('w_warn_title'))}</strong>
    <ul>${hits.map((w) => `<li><b>${esc(nm(itemById(w.item_id)))}</b> — ${esc(t('bunit'))} ${esc(u?.unit_no ?? '')}:
      ${esc(t('w_until'))} ${esc(dt(w.end_date))}${w.supplier_id ? ` (${esc(state.refs.suppliers.find((x) => x.id === w.supplier_id)?.name ?? '')})` : ''}</li>`).join('')}</ul>
    <div>${esc(t('w_warn_text'))}</div>
    ${withAck ? `<label class="check w-ack"><input type="checkbox" name="w_ack"> ${esc(t('w_ack'))}</label>` : ''}</div>`;
}
// ---- Repeat request (تكرار طلب الصنف لنفس الوحدة خلال آخر REPEAT_DAYS يوماً) ----
const REPEAT_DAYS = 90;
async function repeatHits(unitId, itemIds, skip = {}) {
  const ids = [...new Set(itemIds.map(Number).filter(Boolean))];
  if (!unitId || !ids.length) return [];
  return q(sb.rpc('unit_item_history', { p_unit: Number(unitId), p_items: ids, p_days: REPEAT_DAYS,
    p_skip_pr: skip.pr ?? null, p_skip_po: skip.po ?? null })).catch(() => []);
}
function repeatNoticeHtml(hits, unitId) {
  if (!hits.length) return '';
  const u = unitById(unitId);
  return `<div class="notice repeat-warn"><strong>⚠ ${esc(t('rp_warn_title'))}</strong>
    <ul>${hits.map((h) => `<li><b>${esc(nm(itemById(h.item_id)))}</b> — ${esc(t('bunit'))} ${esc(u?.unit_no ?? '')}:
      ${esc(t(h.kind === 'po' ? 'rp_in_po' : 'rp_in_pr'))}
      <a href="#/${h.kind === 'po' ? 'orders' : 'requests'}/${h.doc_id}" target="_blank">${esc(h.number ?? '')}</a>
      ${esc(t('rp_on'))} ${esc(dt(h.doc_date))} · ${esc(t('quantity'))} ${esc(num(h.quantity))}</li>`).join('')}</ul>
    <div>${esc(t('rp_warn_text').replace('{n}', REPEAT_DAYS))}</div></div>`;
}
// Live warnings inside a form (warranty + repeat request);
// returns check() → false when a warranty item was not acknowledged
function bindWarrantyWarn(form, getUnit, _getLines, skip = {}) {
  const box = document.createElement('div');
  box.className = 'w-box';
  const rbox = document.createElement('div');
  rbox.className = 'w-box';
  ($('.lines-table', form)?.closest('.table-wrap') || form).before(box, rbox);
  let key = '';
  let rkey = '';
  const draw = () => {
    const unitId = getUnit();
    // every chosen item counts, even before a quantity is typed
    const itemIds = $$('[name=litem]', form).map((x) => x.value).filter(Boolean);
    const rk = `${unitId}|${[...new Set(itemIds)].sort().join(',')}`;
    if (rk !== rkey) {
      rkey = rk;
      repeatHits(unitId, itemIds, skip).then((hits) => { if (rkey === rk) rbox.innerHTML = repeatNoticeHtml(hits, unitId); });
    }
    const hits = warrantyHits(unitId, itemIds);
    const k = `${unitId}|${hits.map((w) => w.id).join(',')}`;
    if (k === key) return;
    key = k;
    box.innerHTML = warrantyNoticeHtml(hits, unitId, true);
  };
  ['change', 'input'].forEach((ev) => form.addEventListener(ev, (e) => { if (e.target.name !== 'w_ack') draw(); }));
  form.addEventListener('click', () => setTimeout(draw, 0));
  draw();
  return () => {
    if (!$('.warranty-warn', box)) return true;
    if ($('[name=w_ack]', box)?.checked) return true;
    toast(t('w_need_ack'), true);
    box.scrollIntoView({ block: 'center' });
    return false;
  };
}
// Units (وحدات) of the plot that owns a warehouse
const unitsOfWh = (whId) => {
  const b = state.refs.buildings.find((x) => String(x.warehouse_id) === String(whId));
  return b ? state.refs.bunits.filter((u) => u.building_id === b.id) : [];
};
const unitLabel = (u) => (u ? `${u.unit_no} — ${utLabel(u.unit_type)}${u.floor ? ` · ${u.floor}` : ''}` : '');
const unitById = (id) => state.refs.bunits?.find((u) => u.id === Number(id));
// A <select name="unit_id"> that follows the chosen warehouse; hidden when the warehouse is not a plot with units
function unitFieldHtml() {
  return `<label class="field" data-unit-field hidden><span>${esc(t('bunit'))}</span><select name="unit_id"></select></label>`;
}
function bindUnitField(form, whName, selected = null) {
  const box = $('[data-unit-field]', form);
  const sel = $('select[name=unit_id]', box);
  const draw = () => {
    const us = unitsOfWh(form.elements[whName].value);
    const keep = sel.value || (selected != null ? String(selected) : '');
    sel.innerHTML = `<option value="">— ${esc(t('no_bunit'))} —</option>${us.map((u) => `<option value="${u.id}" ${String(u.id) === keep ? 'selected' : ''}>${esc(unitLabel(u))}</option>`).join('')}`;
    box.hidden = !us.length;
    selected = null;
  };
  form.elements[whName].addEventListener('change', () => { sel.value = ''; draw(); });
  draw();
  return () => (sel.value ? Number(sel.value) : null);
}
const activeW = () => state.refs.warehouses.filter((w) => w.active);
// وجهة طلب/أمر شراء على قسيمة: القسيمة نفسها أو وحدة (بدون تخزين)، أو مخزن القسيمة (تخزين)
const destText = (rec) => (rec.direct_unit
  ? `${rec.unit_id ? `${t('dest_unit')}: ${unitById(rec.unit_id)?.unit_no ?? ''}` : t('dest_plot')} — ${t('no_storage')}`
  : t('dest_store'));
const poCounts = (o) => !['draft', 'cancelled'].includes(o.status);
const activeI = () => state.refs.items.filter((i) => i.active);
const activeS = () => state.refs.suppliers.filter((s) => s.active);
const supNameOf = (id) => (id ? state.refs.suppliers.find((x) => String(x.id) === String(id))?.name ?? '' : '');

// =====================================================================
//  Layout & router
// =====================================================================
const NAV = [
  { k: 'mytasks', ico: '✓' },
  { k: 'dashboard', ico: '◧' },
  { sec: 'sec_inventory' },
  { k: 'stock', ico: '▦' },
  { k: 'movements', ico: '⇄' },
  { k: 'buildings', ico: '▙' },
  { k: 'items', ico: '◫' },
  { k: 'categories', ico: '≡' },
  { k: 'warehouses', ico: '⌂' },
  { sec: 'sec_purchasing' },
  { k: 'requests', ico: '✎' },
  { k: 'mrequests', ico: '⚒' },
  { k: 'orders', ico: '▤' },
  { k: 'suppliers', ico: '☖' },
  { sec: 'sec_admin' },
  { k: 'reports', ico: '▥' },
  { k: 'users', ico: '☺', perm: 'users' },
  { k: 'audit', ico: '☷' },
  { k: 'settings', ico: '⚙' },
];

// Line icons for the side menu (24x24, stroke = currentColor)
const NAV_ICO = {
  mytasks: '<rect x="4" y="4" width="16" height="17" rx="2.5"/><path d="M9 3v3h6V3M8.5 13l2.5 2.5 4.5-5"/>',
  dashboard: '<rect x="3" y="3" width="7" height="9" rx="1.5"/><rect x="14" y="3" width="7" height="5" rx="1.5"/><rect x="14" y="12" width="7" height="9" rx="1.5"/><rect x="3" y="16" width="7" height="5" rx="1.5"/>',
  stock: '<path d="M21 8 12 3 3 8v8l9 5 9-5V8Z"/><path d="m3 8 9 5 9-5"/><path d="M12 13v8"/>',
  movements: '<path d="M7 4 3 8l4 4"/><path d="M3 8h14"/><path d="m17 12 4 4-4 4"/><path d="M21 16H7"/>',
  buildings: '<path d="M4 21V5a1 1 0 0 1 1-1h8a1 1 0 0 1 1 1v16"/><path d="M14 10h5a1 1 0 0 1 1 1v10"/><path d="M2 21h20"/><path d="M8 8h2M8 12h2M8 16h2M17 14h0M17 17h0"/>',
  items: '<path d="M20.6 13.4 13.4 20.6a2 2 0 0 1-2.8 0L3 13V3h10l7.6 7.6a2 2 0 0 1 0 2.8Z"/><circle cx="7.5" cy="7.5" r="1.3"/>',
  categories: '<path d="M8 6h13M8 12h13M8 18h13"/><circle cx="4" cy="6" r="1"/><circle cx="4" cy="12" r="1"/><circle cx="4" cy="18" r="1"/>',
  warehouses: '<path d="M3 21V9l9-5 9 5v12"/><path d="M7 21v-8h10v8"/><path d="M7 17h10"/>',
  requests: '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z"/><path d="M14 3v5h5"/><path d="M9 13h6M9 17h4"/>',
  mrequests: '<path d="M14.7 6.3a4 4 0 0 0-5.4 5.4L3 18l3 3 6.3-6.3a4 4 0 0 0 5.4-5.4l-2.5 2.5-2.4-.6-.6-2.4Z"/>',
  orders: '<path d="M3 4h2l2.4 11.2a1.5 1.5 0 0 0 1.5 1.3h8.7a1.5 1.5 0 0 0 1.5-1.2L21 8H6"/><circle cx="9.5" cy="20" r="1.3"/><circle cx="17.5" cy="20" r="1.3"/>',
  suppliers: '<path d="M1 6h13v10H1z"/><path d="M14 10h4l3 3v3h-7"/><circle cx="5.5" cy="18" r="2"/><circle cx="17.5" cy="18" r="2"/>',
  reports: '<path d="M3 3v18h18"/><path d="M7 16v-4M12 16V8M17 16v-7"/>',
  users: '<circle cx="9" cy="8" r="3.5"/><path d="M2.5 20a6.5 6.5 0 0 1 13 0"/><path d="M16 4.5a3.5 3.5 0 0 1 0 7M18.5 20a6.5 6.5 0 0 0-3-5.5"/>',
  audit: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
  settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.7 1.7 0 0 0 .3 1.8l.1.1a2 2 0 1 1-2.8 2.8l-.1-.1a1.7 1.7 0 0 0-1.8-.3 1.7 1.7 0 0 0-1 1.5V21a2 2 0 1 1-4 0v-.1a1.7 1.7 0 0 0-1.1-1.5 1.7 1.7 0 0 0-1.8.3l-.1.1a2 2 0 1 1-2.8-2.8l.1-.1a1.7 1.7 0 0 0 .3-1.8 1.7 1.7 0 0 0-1.5-1H3a2 2 0 1 1 0-4h.1a1.7 1.7 0 0 0 1.5-1.1 1.7 1.7 0 0 0-.3-1.8l-.1-.1a2 2 0 1 1 2.8-2.8l.1.1a1.7 1.7 0 0 0 1.8.3H9a1.7 1.7 0 0 0 1-1.5V3a2 2 0 1 1 4 0v.1a1.7 1.7 0 0 0 1 1.5 1.7 1.7 0 0 0 1.8-.3l.1-.1a2 2 0 1 1 2.8 2.8l-.1.1a1.7 1.7 0 0 0-.3 1.8V9a1.7 1.7 0 0 0 1.5 1H21a2 2 0 1 1 0 4h-.1a1.7 1.7 0 0 0-1.5 1Z"/>',
};
const navIco = (k, fallback) => NAV_ICO[k]
  ? `<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${NAV_ICO[k]}</svg>`
  : fallback;

// First page in the menu that the account can open (settings is always allowed)
const homePage = () => NAV.find((n) => n.k && ROUTES[n.k] && canOpen(n.k))?.k || 'settings';

function applyLang() {
  document.documentElement.lang = state.lang;
  document.documentElement.dir = state.lang === 'ar' ? 'rtl' : 'ltr';
  document.title = `${SYSTEM_NAME[state.lang]} | ${COMPANY_NAME[state.lang]}`;
}
function toggleLang() {
  state.lang = state.lang === 'ar' ? 'en' : 'ar';
  localStorage.setItem('lang', state.lang);
  applyLang();
  render();
}

// =====================================================================
//  الإعدادات: الوضع، اللون، حجم الخط (تُحفظ على هذا الجهاز)
// =====================================================================
const THEMES = [
  { k: 'default', sw: ['#04284f', '#f4eee2', '#0b3a75'] },
  { k: 'light', sw: ['#04284f', '#f2f4f7', '#0b3a75'] },
  { k: 'dark', sw: ['#0b1320', '#0f1621', '#3b82d6'] },
];
const DEFAULT_ACCENT = '#0b3a75';
const FS_MIN = 0.85, FS_MAX = 1.4, FS_STEP = 0.05;
const isHex = (v) => /^#[0-9a-f]{6}$/i.test(v || '');
const prefs = {
  get theme() { const v = localStorage.getItem('theme'); return THEMES.some((x) => x.k === v) ? v : 'default'; },
  get accent() { const v = localStorage.getItem('accent'); return isHex(v) ? v.toLowerCase() : DEFAULT_ACCENT; },
  get fs() { const v = parseFloat(localStorage.getItem('fontScale')); return v >= FS_MIN && v <= FS_MAX ? v : 1; },
};
// الثيم الأخضر القديم صار لوناً
if (localStorage.getItem('theme') === 'green') { localStorage.setItem('theme', 'default'); if (!localStorage.getItem('accent')) localStorage.setItem('accent', '#00703a'); }

const hexRgb = (h) => [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16));
const rgbHex = (c) => `#${c.map((v) => Math.round(Math.max(0, Math.min(255, v))).toString(16).padStart(2, '0')).join('')}`;
const mix = (a, b, w) => { const x = hexRgb(a), y = hexRgb(b); return rgbHex(x.map((v, i) => v * w + y[i] * (1 - w))); };
const lum = (h) => { const [r, g, b] = hexRgb(h).map((v) => { v /= 255; return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; }); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
// يحسب متغيّرات الألوان من اللون المختار حسب الوضع (فاتح/داكن)
function accentVars(c, dark) {
  if (dark) {
    let p = c; for (let w = 0.95; lum(p) < 0.2 && w > 0.2; w -= 0.05) p = mix(c, '#ffffff', w);
    return { '--primary': p, '--primary-dark': mix(p, '#000000', 0.8), '--primary-rgb': hexRgb(p).join(', '),
      '--sidebar': mix(c, '#05080d', 0.22), '--sidebar-2': mix(c, '#03050a', 0.1), '--brand-navy': mix(c, '#05080d', 0.22),
      '--tint': mix(p, '#111a26', 0.22), '--tint-border': mix(p, '#111a26', 0.4), '--tint-text': mix(p, '#ffffff', 0.55) };
  }
  const pd = mix(c, '#000000', 0.72);
  return { '--primary': c, '--primary-dark': pd, '--primary-rgb': hexRgb(c).join(', '),
    '--sidebar': mix(c, '#000000', 0.62), '--sidebar-2': mix(c, '#000000', 0.36), '--brand-navy': mix(c, '#000000', 0.62),
    '--tint': mix(c, '#ffffff', 0.1), '--tint-border': mix(c, '#ffffff', 0.25), '--tint-text': pd };
}
function applyPrefs() {
  const root = document.documentElement, th = prefs.theme, ac = prefs.accent;
  if (th === 'default') root.removeAttribute('data-theme'); else root.setAttribute('data-theme', th);
  const old = JSON.parse(localStorage.getItem('themeVars') || '{}');
  Object.keys(old).forEach((k) => root.style.removeProperty(k));
  let vars = {};
  if (ac !== DEFAULT_ACCENT) { vars = accentVars(ac, th === 'dark'); root.setAttribute('data-accent', ''); } else root.removeAttribute('data-accent');
  Object.entries(vars).forEach(([k, v]) => root.style.setProperty(k, v));
  if (Object.keys(vars).length) localStorage.setItem('themeVars', JSON.stringify(vars)); else localStorage.removeItem('themeVars');
  root.style.setProperty('--fs', String(prefs.fs));
  document.querySelector('meta[name="theme-color"]')?.setAttribute('content', vars['--sidebar'] || (th === 'dark' ? '#0b1320' : '#03234a'));
}
function setTheme(k) { localStorage.setItem('theme', k); applyPrefs(); }
function setAccent(c) { if (c === DEFAULT_ACCENT) localStorage.removeItem('accent'); else localStorage.setItem('accent', c); applyPrefs(); }
function setFontScale(v) {
  v = Math.round(Math.min(FS_MAX, Math.max(FS_MIN, v)) * 100) / 100;
  if (v === 1) localStorage.removeItem('fontScale'); else localStorage.setItem('fontScale', String(v));
  applyPrefs();
}
applyPrefs();

// الربط مع نظام التكاليف: قائمة المسموح لهم (اختيارية) — للمدير فقط (supabase/costing_link.sql)
async function costingLinkSettings(el) {
  const on = $('#cl-on', el), box = $('#cl-items', el), st = $('#cl-state', el);
  const load = async () => {
    const [{ data: setting }, { data: list, error }] = await Promise.all([
      sb.from('app_settings').select('value').eq('key', 'costing_allowlist').maybeSingle(),
      sb.from('costing_allowed_emails').select('email, added_at').order('added_at'),
    ]);
    if (error) { st.textContent = errMsg(error); return; }
    on.checked = !!setting?.value?.on;
    st.textContent = on.checked ? t('cl_state_on') : t('cl_state_off');
    $('#cl-list-row', el).style.opacity = on.checked ? '' : '.6';
    box.innerHTML = (list || []).length
      ? list.map((r) => `<span class="badge info" style="display:inline-flex;align-items:center;gap:6px;padding:4px 10px" dir="ltr">${esc(r.email)}
          <button type="button" class="icon-btn" data-cl-del="${esc(r.email)}" title="${esc(t('cl_remove'))}" style="padding:0 4px">✕</button></span>`).join('')
      : `<small class="hint">${esc(t('cl_empty'))}</small>`;
    $$('[data-cl-del]', box).forEach((b) => { b.onclick = async () => {
      const { error: e } = await sb.from('costing_allowed_emails').delete().eq('email', b.dataset.clDel);
      if (e) toast(errMsg(e), true); else load();
    }; });
  };
  on.onchange = async () => {
    const { error } = await sb.from('app_settings').upsert({ key: 'costing_allowlist', value: { on: on.checked }, updated_at: new Date().toISOString() });
    if (error) { toast(errMsg(error), true); on.checked = !on.checked; return; }
    toast(t('saved'));
    load();
  };
  $('#cl-add', el).onsubmit = async (e) => {
    e.preventDefault();
    const inp = $('#cl-new', el);
    const v = inp.value.trim().toLowerCase();
    if (!v) return;
    const { error } = await sb.from('costing_allowed_emails').insert({ email: v });
    if (error && error.code !== '23505') { toast(errMsg(error), true); return; }
    inp.value = '';
    load();
  };
  load();
}

// بيانات الشركة في الطباعة: للمدير فقط، مع معاينة تتغير أثناء الكتابة
async function companySettings(el) {
  const form = $('#co-form', el), btn = $('#co-save', el);
  const read = () => Object.fromEntries(CO_KEYS.map((k) => [k, form.elements[k].value.trim()]));
  const show = () => {
    const c = read();
    $('#co-paper', el).innerHTML = `<div class="co-head">${printHeadHtml(c)}</div>
      <div class="co-body" aria-hidden="true"><b>${esc(t('po_doc'))}</b><i></i><i></i><i></i></div>${poNoteHtml(c)}`;
  };
  form.oninput = show;
  form.onsubmit = async (e) => {
    e.preventDefault();
    const value = read();
    btn.disabled = true;
    const { error } = await sb.from('app_settings').upsert({ key: 'company_print', value, updated_at: new Date().toISOString() });
    btn.disabled = false;
    if (error) { toast(errMsg(error), true); return; }
    state.company = value;
    showPrintHead();
    toast(t('saved'));
  };
  show();
  // لا حفظ قبل قراءة المحفوظ، حتى لا تُمسح البيانات بخانات فارغة
  try { await loadCompany(); } catch (e) { toast(errMsg(e), true); return; }
  CO_KEYS.forEach((k) => { form.elements[k].value = state.company[k] ?? ''; });
  $('#co-fields', el).disabled = false;
  show();
}

async function pageSettings(el) {
  const DOTS = { default: '#e9dcc0', light: '#ffffff', dark: '#0f1621' };
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('settings'))}</h1></div>
    <div class="set-panel">
      <div class="set-row">
        <div class="set-label"><b>${esc(t('set_theme'))}</b></div>
        <div class="seg" role="radiogroup">
          ${THEMES.map((x) => `<button type="button" role="radio" data-theme-k="${x.k}"><i class="seg-dot" style="background:${DOTS[x.k]}"></i>${esc(t(`theme_${x.k}`))}</button>`).join('')}
        </div>
      </div>
      <div class="set-row">
        <div class="set-label"><b>${esc(t('set_color'))}</b><small id="acc-name"></small></div>
        <div class="sw-row">
          <label class="sw sw-custom" title="${esc(t('color_custom'))}"><input type="color" id="acc-pick"></label>
          <button type="button" class="icon-btn" id="acc-reset" title="${esc(t('color_reset'))}">↺</button>
        </div>
      </div>
      <div class="set-row">
        <div class="set-label"><b>${esc(t('set_font'))}</b></div>
        <div class="fs-ctrl">
          <div class="stepper-pill">
            <button type="button" id="fs-down" title="${esc(t('font_smaller'))}">A−</button>
            <span class="fs-val" id="fs-val"></span>
            <button type="button" id="fs-up" title="${esc(t('font_bigger'))}">A+</button>
          </div>
          <button type="button" class="icon-btn" id="fs-reset" title="${esc(t('font_reset'))}">↺</button>
        </div>
      </div>
      <div class="set-foot">${esc(t('set_hint'))}</div>
    </div>
    ${state.profile?.role === 'admin' ? `
    <form class="set-panel co-panel" id="co-form">
      <div class="set-row"><div class="set-label"><b>${esc(t('co_title'))}</b><small>${esc(t('co_hint'))}</small></div></div>
      <fieldset class="co-fields" id="co-fields" disabled>
        <div class="form-grid">
          <label class="field"><span>${esc(t('co_name'))}</span><input name="name" maxlength="60" placeholder="${esc(COMPANY_NAME[state.lang])}"></label>
          <label class="field"><span>${esc(t('phone'))}</span><input name="phone" dir="ltr" maxlength="50" inputmode="tel" placeholder="+965"></label>
          <label class="field full"><span>${esc(t('address'))}</span><input name="address" maxlength="90"></label>
          <label class="field full"><span>${esc(t('co_note'))}</span><textarea name="po_note" rows="3" maxlength="500" placeholder="${esc(t('co_note_ph'))}"></textarea></label>
        </div>
        <div class="co-prev"><small>${esc(t('co_preview'))}</small><div class="co-paper" id="co-paper"></div></div>
        <button class="btn primary" type="submit" id="co-save">${esc(t('save'))}</button>
      </fieldset>
    </form>
    <div class="set-panel" style="margin-top:14px">
      <div class="set-row">
        <div class="set-label"><b>${esc(t('bk_title'))}</b><small>${esc(t('bk_hint'))}</small><small id="bk-last"></small></div>
        <button type="button" class="btn primary" id="bk-send">${esc(t('bk_send'))}</button>
      </div>
    </div>
    <div class="set-panel" style="margin-top:14px" id="cl-panel">
      <div class="set-row">
        <div class="set-label"><b>${esc(t('cl_title'))}</b><small>${esc(t('cl_hint'))}</small></div>
        <label style="display:flex;align-items:center;gap:8px;cursor:pointer"><input type="checkbox" id="cl-on" style="width:auto">${esc(t('cl_on'))}</label>
      </div>
      <div class="set-row" id="cl-list-row">
        <div class="set-label"><b>${esc(t('cl_list'))}</b><small id="cl-state"></small></div>
        <form id="cl-add" style="display:flex;gap:8px;flex-wrap:wrap">
          <input id="cl-new" dir="ltr" placeholder="${esc(t('cl_placeholder'))}" style="min-width:220px" required>
          <button class="btn primary" type="submit">${esc(t('cl_add'))}</button>
        </form>
        <div id="cl-items" style="flex-basis:100%;display:flex;flex-wrap:wrap;gap:8px"></div>
      </div>
    </div>` : ''}`;
  if (state.profile?.role === 'admin') {
    const showLast = async () => {
      const { data } = await sb.from('app_settings').select('value').eq('key', 'weekly_backup').maybeSingle();
      const v = data?.value;
      const box = $('#bk-last', el);
      if (!box || !v?.at) return;
      const when = new Date(v.at).toLocaleString(state.lang === 'en' ? 'en-GB' : 'ar-KW-u-nu-latn', { dateStyle: 'medium', timeStyle: 'short', timeZone: 'Asia/Kuwait' });
      box.textContent = `${t('bk_last')}: ${when} — ${v.ok ? t('bk_ok') : `${t('bk_fail')} (${v.error || ''})`}`;
      box.style.color = v.ok ? '' : 'var(--danger, #c0392b)';
    };
    showLast();
    costingLinkSettings(el);
    companySettings(el);
    $('#bk-send', el).onclick = async (e) => {
      const b = e.currentTarget;
      b.disabled = true;
      const old = b.textContent;
      b.textContent = t('bk_sending');
      const { data, error } = await sb.functions.invoke('weekly-backup', { body: {} });
      let res = data;
      if (error && error.context?.json) { try { res = await error.context.json(); } catch { /* ignore */ } }
      if (res?.ok) toast(`${t('bk_done')} ${(res.to || []).join('، ')}`);
      else toast(`${t('bk_fail')}: ${res?.error || error?.message || ''}`, true);
      b.disabled = false;
      b.textContent = old;
      showLast();
    };
  }
  const pick = $('#acc-pick', el);
  // تحديث الحالة بدون إعادة رسم الصفحة (حركة أنعم)
  const sync = () => {
    const th = prefs.theme, ac = prefs.accent, fs = prefs.fs;
    $$('[data-theme-k]', el).forEach((b) => { const on = b.dataset.themeK === th; b.classList.toggle('on', on); b.setAttribute('aria-checked', on); });
    const isDef = ac === DEFAULT_ACCENT;
    const cu = $('.sw-custom', el);
    cu.classList.toggle('on', !isDef);
    cu.style.setProperty('--c', isDef ? 'transparent' : ac);
    pick.value = ac;
    $('#acc-name', el).textContent = isDef ? t('color_default') : ac.toUpperCase();
    $('#acc-reset', el).disabled = isDef;
    $('#fs-val', el).textContent = `${Math.round(fs * 100)}%`;
    $('#fs-down', el).disabled = fs <= FS_MIN;
    $('#fs-up', el).disabled = fs >= FS_MAX;
    $('#fs-reset', el).disabled = fs === 1;
  };
  const smooth = (fn) => {
    const root = document.documentElement;
    root.classList.add('theming');
    fn(); sync();
    clearTimeout(smooth.t); smooth.t = setTimeout(() => root.classList.remove('theming'), 400);
  };
  $$('[data-theme-k]', el).forEach((b) => { b.onclick = () => smooth(() => setTheme(b.dataset.themeK)); });
  $('#acc-reset', el).onclick = () => smooth(() => setAccent(DEFAULT_ACCENT));
  pick.oninput = () => smooth(() => setAccent(pick.value.toLowerCase()));
  $('#fs-down', el).onclick = () => { setFontScale(prefs.fs - FS_STEP); sync(); };
  $('#fs-up', el).onclick = () => { setFontScale(prefs.fs + FS_STEP); sync(); };
  $('#fs-reset', el).onclick = () => { setFontScale(1); sync(); };
  sync();
}

function renderLayout() {
  const p = state.profile;
  $('#app').innerHTML = `
    <div class="layout">
      <aside class="sidebar"><i class="sb-edge" aria-hidden="true"></i>
        <div class="brand"><img class="brand-logo" src="${LOGO.light}" alt="${esc(COMPANY_NAME[state.lang])}">
          <div class="brand-sub">${esc(SYSTEM_NAME[state.lang])}</div>
          <div class="side-clock" id="side-clock" hidden><strong id="side-time">${esc(heroTime())}</strong><span id="side-day">${esc(heroDay())}</span></div></div>
        ${SADU}
        <nav class="nav">
          ${NAV.filter((n) => n.sec || canOpen(n.k)).filter((n, i, a) => !n.sec || (a[i + 1] && !a[i + 1].sec)).map((n) => n.sec
            ? `<div class="nav-section">${esc(t(n.sec))}</div>`
            : `<a href="#/${n.k}" data-nav="${n.k}"><span class="ico">${navIco(n.k, n.ico)}</span><span class="lbl">${esc(t(n.k))}</span>${n.k === 'mytasks' ? '<b class="nav-count" id="tk-count" hidden></b>' : ''}</a>`).join('')}
        </nav>
        <div class="side-foot"><div class="side-avatar">${esc([...(p.full_name || p.email || '?').trim()][0] || '?')}</div><div class="side-user"><strong>${esc(p.full_name || p.email)}</strong><small>${esc(t(`role_${p.role}`))}</small></div><div class="side-towers" title="${esc(t('tagline'))}">${TOWERS_SVG}</div></div>
      </aside>
      <div class="main">
        ${FLAG}
        <div class="print-head" id="print-head">${printHeadHtml()}</div>
        <div class="bg-mark" aria-hidden="true"></div>
        <header class="topbar">
          <button class="btn menu-btn" id="menu-btn">☰</button>
          <div class="spacer"></div>
          <div class="notif-wrap">
            <button class="btn sm notif-btn" id="notif-btn" aria-label="${esc(t('notifications'))}" title="${esc(t('notifications'))}">
              <svg viewBox="0 0 24 24" width="20" height="20" aria-hidden="true"><path fill="currentColor" d="M12 22a2.5 2.5 0 0 0 2.45-2h-4.9A2.5 2.5 0 0 0 12 22Zm7-6V11a7 7 0 0 0-5.5-6.84V3.5a1.5 1.5 0 0 0-3 0v.66A7 7 0 0 0 5 11v5l-2 2v1h18v-1l-2-2Z"/></svg>
              <span class="notif-count" id="notif-count" hidden></span>
            </button>
            <div class="notif-panel" id="notif-panel" hidden></div>
          </div>
          <button class="btn sm install-btn" id="install-btn" hidden>⤓ ${esc(t('install_app'))}</button>
          <button class="btn sm" id="lang-btn">${esc(t('lang_switch'))}</button>
          <button class="btn sm sig-btn" id="my-sig-btn" title="${esc(t('my_signature'))}">✍️<span>${esc(t('my_signature'))}</span></button>
          <div class="user-chip"><strong>${esc(p.full_name || p.email)}</strong><small>${esc(t(`role_${p.role}`))}</small></div>
          <button class="btn sm" id="logout-btn">${esc(t('logout'))}</button>
        </header>
        <main class="content" id="content"></main>
      </div>
      <div class="nav-backdrop" id="nav-backdrop"></div>
    </div>`;
  $('#lang-btn').onclick = toggleLang;
  $('#logout-btn').onclick = () => sb.auth.signOut();
  $('#my-sig-btn').onclick = () => signatureDialog(state.profile);
  $('#menu-btn').onclick = () => document.body.classList.toggle('nav-open');
  $('#nav-backdrop').onclick = () => document.body.classList.remove('nav-open');
  setupInstallButton();
  setupNotifications();
  startSideClock();
}

const ROUTES = {
  mytasks: pageMyTasks,
  dashboard: pageDashboard, buildings: pageBuildings, stock: pageStock, movements: pageMovements, items: pageItems,
  categories: pageCategories, warehouses: pageWarehouses, suppliers: pageSuppliers,
  requests: pageRequests, mrequests: (el, id) => pageRequests(el, id, 'maintenance'), orders: pageOrders, returns: pageReturnDetail, reports: pageReports, users: pageUsers, rfq: pageRfq, audit: pageAudit,
  settings: pageSettings,
};

async function route() {
  if (!state.session && $('#auth-form')) return render();   // صفحة الدخول: #signup يفتح التسجيل، وحذفه يعيد الدخول
  if (!state.profile) return;
  document.body.classList.remove('nav-open');
  closeNotifPanel();
  $('#modal-root [data-close]')?.click(); // close any open dialog when the page changes (phone back button)
  const [name, id] = location.hash.replace(/^#\/?/, '').split('/');
  // a page the account can't open → its first allowed page (the dashboard, unless hidden by permissions)
  // صفحة طلب واحد: تُفتح من أي رابط (طلبات المقاولات أو الصيانة) إذا كان للحساب أحد القسمين — الصفحة تعرض نوع الطلب نفسه
  const prDoc = id && ['requests', 'mrequests'].includes(name) && (canOpen('requests') || canOpen('mrequests'));
  const page = ROUTES[name] && (canOpen(name) || prDoc) ? name : homePage();
  state.page = page;
  $$('[data-nav]').forEach((a) => a.classList.toggle('active', a.dataset.nav === page));
  if (page !== 'mytasks') refreshTaskCount();
  // الساعة في القائمة تظهر في كل الصفحات ما عدا لوحة المؤشرات (فيها ساعتها الخاصة)
  const sc = $('#side-clock');
  if (sc) sc.hidden = page === 'dashboard';
  const el = $('#content');
  if (!el) return;
  el.innerHTML = `<div class="page-loader"><div class="logo-loader" role="status" aria-label="${esc(t('loading'))}"><span class="ll-ring"></span><span class="ll-glow"></span><img src="assets/logo-mark.svg" alt=""><span class="ll-shine"></span></div><span class="ll-bar"></span></div>`;
  try {
    await ROUTES[page](el, id);
  } catch (e) {
    console.error('page', page, e?.code ?? e?.name ?? '');
    el.innerHTML = `<div class="notice">${esc(errMsg(e))}</div>`;
  }
}

function render() {
  applyLang();
  if (!configured) {
    $('#app').innerHTML = `<div class="auth"><div class="card"><h2>⚙️</h2><p>${esc(t('err_config'))}</p></div></div>`;
    return;
  }
  // لا زر لإنشاء حساب: الموظف يُعتمد من دليل GRG. نموذج التسجيل يُفتح بالرابط #signup فقط (موظف برقم هاتف، والتسجيل مفتوح مؤقتاً)
  if (!state.session) return renderAuth(location.hash === '#signup' ? 'signup' : 'login');
  if (!state.profile) {
    $('#app').innerHTML = `<div class="auth"><div class="card"><p>${esc(t('acc_inactive'))}</p>
      <button class="btn" id="logout-btn">${esc(t('logout'))}</button></div></div>`;
    $('#logout-btn').onclick = () => sb.auth.signOut();
    return;
  }
  renderLayout();
  route();
}

window.addEventListener('hashchange', route);
// أزرار الطباعة والصفوف التي تفتح صفحة: مستمع واحد بدل كود داخل الصفحة (تمنعه سياسة الحماية)
document.addEventListener('click', (e) => {
  if (!(e.target instanceof Element)) return;
  if (e.target.closest('[data-print]')) return window.print();
  if (e.target.closest('[data-rfq-back]')) { window.__rfqBack = 1; return; }
  const go = e.target.closest('[data-go]');
  if (go) location.hash = go.dataset.go;
});
document.addEventListener('click', (e) => { if (e.target instanceof Element && e.target.closest('a.bld-tel')) e.stopPropagation(); }, true);   // الاتصال بالحارس لا يفتح القسيمة

// =====================================================================
//  Auth
// =====================================================================
function renderAuth(mode = 'login') {
  const isLogin = mode === 'login';
  $('#app').innerHTML = `
    <div class="auth">
      ${FLAG}
      <button class="btn sm lang" id="lang-btn">${esc(t('lang_switch'))}</button>
      <div class="auth-hero">${TOWERS_SVG}<div class="auth-hero-text">${esc(greeting())}</div></div>
      <form class="card" id="auth-form">
        ${SADU}
        <img class="auth-logo" src="${LOGO.dark}" alt="${esc(COMPANY_NAME[state.lang])}">
        <h2>${esc(SYSTEM_NAME[state.lang])}</h2>
        <p class="sub">${esc(isLogin ? t('login') : t('signup'))}</p>
        ${isLogin ? '' : `<label class="field"><span>${esc(t('full_name'))}</span><input name="full_name" required></label>`}
        <label class="field"><span>${esc(t('email_or_phone'))}</span><input name="email" type="text" dir="ltr" required autocomplete="username" placeholder="name@company.com / 9xxxxxxx"></label>
        <label class="field"><span>${esc(t('password'))}</span><input name="password" type="password" required ${isLogin ? '' : 'minlength="10"'} maxlength="72" autocomplete="${isLogin ? 'current-password' : 'new-password'}"></label>
        <button class="btn primary" style="width:100%;justify-content:center" type="submit">${esc(isLogin ? t('login') : t('signup'))}</button>
        ${isLogin ? '' : `<div class="switch">${esc(t('have_account'))} <a href="#">${esc(t('login'))}</a></div>`}
      </form>
    </div>`;
  $('#lang-btn').onclick = toggleLang;
  if (!isLogin) {
    // fill the name automatically from the GRG employee directory when the e-mail matches
    $('#auth-form [name=email]').addEventListener('change', async (e) => {
      const emp = await grgLookup(e.target.value);
      const nameIn = $('#auth-form [name=full_name]');
      if (emp?.name && nameIn && !nameIn.value.trim()) nameIn.value = emp.name;
    });
  }
  $('#auth-form').onsubmit = async (e) => {
    e.preventDefault();
    const f = e.target;
    const btn = $('button[type=submit]', f);
    btn.disabled = true;
    try {
      if (isLogin) {
        const id = loginId(f.email.value);
        if (!id) throw new Error(t('bad_login_id'));
        const { error } = await sb.auth.signInWithPassword({ email: id, password: f.password.value });
        if (error) {
          // not an account here (or another password): try the same e-mail and password of the GRG system
          if (isPhoneEmail(id)) throw error;
          const { data: g, error: gErr } = await sb.functions.invoke('grg-login', { body: { email: id, password: f.password.value } });
          let code = g?.error;
          if (gErr) { try { code = (await gErr.context?.json())?.error; } catch { /* ignore */ } }
          if (!g?.ok) throw (code === 'NOT_APPROVED' || code === 'INACTIVE' ? new Error(t(`grg_login_${code}`)) : code === 'TOO_MANY' ? new Error(t('err_TOO_MANY')) : error);
          const { error: vErr } = await sb.auth.verifyOtp({ token_hash: g.token_hash, type: 'magiclink' });
          if (vErr) throw vErr;
        }
      } else {
        const id = loginId(f.email.value);
        if (!id) throw new Error(t('bad_login_id'));
        const { data: okDomain, error: dErr } = await sb.rpc('email_domain_allowed', { p_email: id });
        if (!dErr && okDomain === false) throw new Error('EMAIL_DOMAIN_NOT_ALLOWED');
        const { data, error } = await sb.auth.signUp({
          email: id, password: f.password.value,
          options: { data: { full_name: f.full_name.value.trim() } },
        });
        if (error) throw (/database error saving new user/i.test(error.message) ? new Error('EMAIL_DOMAIN_NOT_ALLOWED') : error);
        if (!data.session) { toast(t('check_email')); renderAuth('login'); }
      }
    } catch (err) { toast(errMsg(err), true); } finally { btn.disabled = false; }
  };
}

async function onSession(session) {
  stopNotifications();
  state.session = session;
  state.profile = null;
  state.deps = [];
  state.company = {};
  if (session) {
    try {
      const [me, sig] = await Promise.all([
        q(sb.rpc('profiles_full').eq('id', session.user.id).maybeSingle()),
        q(sb.from('profile_signatures').select('signature').eq('user_id', session.user.id).maybeSingle()),
      ]);
      if (!me) { render(); return; }   // the account isn't active yet: render() says so
      state.profile = { ...me, signature: sig?.signature ?? null };
      await Promise.all([loadRefs(), loadDeps().catch(() => { state.deps = []; }), loadCompany().catch(() => {})]);
      startNotifications();
      startPresence();
      if (navigator.serviceWorker) navigator.serviceWorker.ready.then(() => syncPush());
    } catch (e) { toast(errMsg(e), true); }
  } else stopPush();
  render();
}

// ---- Presence (آخر ظهور): ping every minute while the site is open and visible ----
let presenceTimer = null;
function startPresence() {
  const ping = () => { if (document.visibilityState === 'visible' && state.session) sb.rpc('touch_presence').then(() => {}, () => {}); };
  clearInterval(presenceTimer);
  ping();
  presenceTimer = setInterval(ping, 60_000);
  if (!startPresence.bound) { document.addEventListener('visibilitychange', ping); startPresence.bound = true; }
}
const ONLINE_MS = 3 * 60_000;
function lastSeenHtml(ts) {
  if (!ts) return `<span class="presence never">${esc(t('seen_never'))}</span>`;
  const diff = Date.now() - new Date(ts).getTime();
  if (diff < ONLINE_MS) return `<span class="presence on"><i></i>${esc(t('online_now'))}</span>`;
  const rtf = new Intl.RelativeTimeFormat(state.lang === 'ar' ? 'ar' : 'en', { numeric: 'auto' });
  const m = Math.round(diff / 60_000); const h = Math.round(diff / 3_600_000); const d = Math.round(diff / 86_400_000);
  const rel = m < 60 ? rtf.format(-m, 'minute') : h < 24 ? rtf.format(-h, 'hour') : d < 30 ? rtf.format(-d, 'day') : dt(ts);
  return `<span class="presence off" title="${esc(dt(ts, true))}"><i></i>${esc(t('last_seen'))}: ${esc(rel)}</span><br><small class="muted">${esc(dt(ts, true))}</small>`;
}

// =====================================================================
//  Generic CRUD page
// =====================================================================
// long text columns wrap; numbers stay on one line
const WRAP_COLS = ['name_ar', 'name_en', 'name', 'notes', 'address', 'location', 'email', 'contact'];
const colCls = (c) => [c.num ? 'num' : '', c.wrap || WRAP_COLS.includes(c.k) ? 'wrap' : ''].filter(Boolean).join(' ');
async function crudPage(el, cfg) {
  const canWrite = can(cfg.perm);
  const canEdit = can(`${cfg.perm}_edit`);
  const canDel = can(`del_${cfg.perm}`);
  const fetchRows = () => { const qb = sb.from(cfg.table).select(cfg.select || '*').order(cfg.order || 'id'); return q(cfg.filter ? cfg.filter(qb) : qb).then(cfg.load ?? ((r) => r)).then((r) => (cfg.order === 'sku' ? sortSku(r) : r)); };
  let rows = await fetchRows();
  let term = '';

  el.innerHTML = `
    <div class="page-head"><h1>${esc(t(cfg.title))}</h1>
      <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button>
      ${canWrite ? `<button class="btn primary" id="add">+ ${esc(t('add'))}</button>` : ''}
    </div>
    ${viewOnly() ? `<div class="notice">${esc(t('viewer_notice'))}</div>` : ''}
    <div class="card">
      <div class="toolbar"><input id="search" placeholder="${esc(t('search'))}"></div>
      <div class="table-wrap"><table class="crud-table">
        <thead><tr>${cfg.columns.map((c) => `<th class="${colCls(c)}">${esc(t(c.label || c.k))}</th>`).join('')}
          ${canEdit || canDel || cfg.extra ? `<th class="act">${esc(t('actions'))}</th>` : ''}</tr></thead>
        <tbody id="tbody"></tbody>
      </table></div>
    </div>`;

  const cell = (c, r) => (c.render ? c.render(r) : esc(r[c.k]));
  const extras = cfg.extra ? [].concat(cfg.extra) : [];
  const draw = () => {
    const list = rows.filter((r) => (!cfg.rowFilter || cfg.rowFilter(r)) && (!term || cfg.columns.some((c) => String(c.text ? c.text(r) : r[c.k] ?? '').toLowerCase().includes(term))));
    $('#tbody', el).innerHTML = list.length ? list.map((r) => `
      <tr>${cfg.columns.map((c) => `<td class="${colCls(c)}">${cell(c, r)}</td>`).join('')}
        ${canEdit || canDel || cfg.extra ? `<td class="act"><div class="act-btns">
          ${extras.map((x, i) => (x.show && !x.show(r) ? '' : `<button class="btn sm" data-extra="${i}:${r.id}">${x.label(r)}</button>`)).join('')}
          ${canEdit ? `<button class="btn sm" data-edit="${r.id}" title="${esc(t('edit'))}">✎ <span>${esc(t('edit'))}</span></button>` : ''}
          ${canDel ? `<button class="btn sm danger" data-del="${r.id}" title="${esc(t('delete'))}">✕ <span>${esc(t('delete'))}</span></button>` : ''}
        </div></td>` : ''}
      </tr>`).join('') : `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`;
  };
  const reload = async () => {
    rows = await fetchRows();
    await loadRefs();
    draw();
    cfg.onReload?.();
  };
  const edit = async (row) => {
    const done = await openModal({
      title: `${t(row ? 'edit' : 'add')} — ${t(cfg.title)}`,
      body: `<div class="form-grid">${cfg.fields.map((f) => fieldHtml(f, row?.[f.k])).join('')}</div>`,
      onOpen: (form) => cfg.fields.forEach((f) => f.bind?.(form.elements[f.k])),
      onSubmit: async (form) => {
        const data = readFields(form, cfg.fields);
        const bad = cfg.validate?.(data, row);
        if (bad) { toast(bad, true); return false; }
        if (row) await q(sb.from(cfg.table).update(data).eq('id', row.id));
        else await q(sb.from(cfg.table).insert(data));
        return true;
      },
    });
    if (done) { toast(t('saved')); await reload(); }
  };

  draw();
  $('#search', el).oninput = (e) => { term = e.target.value.trim().toLowerCase(); draw(); };
  $('#csv', el).onclick = () => downloadExcel(cfg.table, cfg.columns.map((c) => t(c.label || c.k)),
    rows.map((r) => cfg.columns.map((c) => (c.text ? c.text(r) : r[c.k]))), t(cfg.title));
  if (cfg.extra) {
    $('#tbody', el).addEventListener('click', async (e) => {
      const b = e.target.closest('[data-extra]');
      if (!b) return;
      const [i, rid] = b.dataset.extra.split(':');
      const row = rows.find((r) => String(r.id) === rid);
      if (await extras[Number(i)].onClick(row)) await reload();
    });
  }
  if (canWrite) $('#add', el).onclick = () => edit(null);
  if (canEdit || canDel) {
    $('#tbody', el).onclick = async (e) => {
      const b = e.target.closest('[data-edit],[data-del]');
      if (!b) return;
      const id = b.dataset.edit || b.dataset.del;
      const row = rows.find((r) => String(r.id) === id);
      if (b.dataset.edit) return edit(row);
      if (await confirmBox(t('confirm_delete'))) {
        try { await q(sb.from(cfg.table).delete().eq('id', row.id)); toast(t('deleted')); await reload(); }
        catch (err) { toast(errMsg(err), true); }
      }
    };
  }
  return { draw };
}

const yesNo = (v) => (v ? `<span class="badge ok">${esc(t('yes'))}</span>` : `<span class="badge">${esc(t('no'))}</span>`);

async function pageWarehouses(el) {
  await crudPage(el, {
    table: 'warehouses', title: 'warehouses', perm: 'warehouses', order: 'code', filter: (qb) => qb.eq('kind', 'main'),
    columns: [{ k: 'code' }, { k: 'name_ar' }, { k: 'name_en' }, { k: 'location' }, { k: 'active', render: (r) => yesNo(r.active), text: (r) => (r.active ? t('yes') : t('no')) }],
    fields: [{ k: 'code', req: true }, { k: 'location' }, { k: 'name_ar', req: true }, { k: 'name_en' }, { k: 'active', type: 'checkbox' }],
  });
  if (can('warehouses')) {
    $('.page-head h1', el).insertAdjacentHTML('afterend', `<button class="btn" id="xl-import">⤒ ${esc(t('upload_excel'))}</button>`);
    $('#xl-import', el).onclick = async () => { if (await importWarehouses()) route(); };
  }
}

function pageCategories(el) {
  return crudPage(el, {
    table: 'categories', title: 'categories', perm: 'categories', order: 'name_ar',
    columns: [{ k: 'name_ar' }, { k: 'name_en' }],
    fields: [{ k: 'name_ar', req: true }, { k: 'name_en' }],
  });
}

async function supplierItemsDialog(sup) {
  const canW = can('suppliers') || can('po') || can('price');
  const canD = can('suppliers_edit') || can('po') || can('price');
  for (;;) {
    const rows = await q(sb.from('supplier_items').select('id, item_id, last_price, last_date, items(sku,name_ar,name_en,unit)').eq('supplier_id', sup.id));
    rows.sort((a, b) => String(a.items?.sku ?? '').localeCompare(String(b.items?.sku ?? ''), undefined, { numeric: true }));
    let again = false;
    await openModal({
      title: `📦 ${t('sup_items')} — ${sup.name}`, wide: true, footer: true,
      body: `<p class="hint">${esc(t('sup_items_hint'))}</p>
        ${canW ? `<div class="sup-add-row"><select id="si-item"><option value="">—</option>${state.refs.items.filter((i) => !rows.some((r) => r.item_id === i.id)).map((i) => `<option value="${i.id}">${esc(itemLabel(i))}</option>`).join('')}</select>
          <button type="button" class="btn primary sm" id="si-add">+ ${esc(t('add'))}</button></div>` : ''}
        <div class="table-wrap"><table><thead><tr><th class="ln">#</th><th>${esc(t('item'))}</th><th>${esc(t('unit'))}</th><th class="num">${esc(t('last_price'))}</th><th>${esc(t('date'))}</th><th></th></tr></thead><tbody>
        ${rows.map((r, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(`${r.items?.sku ?? ''} — ${nm(r.items)}`)}</td><td>${esc(r.items?.unit ?? '')}</td>
          <td class="num">${r.last_price != null ? num(r.last_price) : '—'}</td><td>${esc(r.last_date ? dt(r.last_date) : '—')}</td>
          <td class="actions">${canD ? `<button type="button" class="btn sm danger" data-si-del="${r.id}">✕</button>` : ''}</td></tr>`).join('')
          || `<tr><td colspan="99" class="empty">${esc(t('sup_items_empty'))}</td></tr>`}
        </tbody></table></div>`,
      onOpen: (form, close) => {
        const sel = $('#si-item', form);
        if (sel) searchableSelect(sel);
        $('#si-add', form)?.addEventListener('click', async () => {
          if (!sel.value) { toast(t('err_required'), true); return; }
          try { await q(sb.from('supplier_items').insert({ supplier_id: sup.id, item_id: Number(sel.value) })); again = true; close(null); }
          catch (e) { toast(errMsg(e), true); }
        });
        $$('[data-si-del]', form).forEach((b) => { b.onclick = async () => {
          try { await q(sb.from('supplier_items').delete().eq('id', Number(b.dataset.siDel))); again = true; close(null); }
          catch (e) { toast(errMsg(e), true); }
        }; });
      },
    });
    if (!again) break;
  }
  await loadRefs();
  return true;
}

// ---- رصيدنا لدى المورد: deposits (prepayments) and withdrawals; never below zero ----
const canBalance = () => can('sup_balance');
async function supplierBalances() {
  if (!canBalance()) return new Map();
  return new Map((await q(sb.from('v_supplier_balance').select('supplier_id, balance'))).map((x) => [x.supplier_id, Number(x.balance || 0)]));
}
async function supplierBalance(sid) {
  const r = await q(sb.from('v_supplier_balance').select('balance').eq('supplier_id', sid).maybeSingle());
  return Number(r?.balance || 0);
}
const DEP_METHODS = ['cash', 'knet', 'cheque', 'transfer', 'link'];
// When a PO's supplier holds a balance: ask to pay it from the balance or by the other methods.
// Returns 'balance' (paid from the balance), 'other', or null when there is nothing to ask.
async function offerBalancePay(poId) {
  if (!(can('pay') || can('mpay')) || !canBalance()) return null;
  try {
    const po = await q(sb.from('purchase_orders').select('id, number, supplier_id, paid, suppliers(name), discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))').eq('id', poId).single());
    if (po.paid) return null;
    const bal = await supplierBalance(po.supplier_id);
    if (!(bal > 0)) return null;
    const ret = returnsValue(po.purchase_returns);
    const total = poDue(po);
    if (!(total > 0.0005)) return null;
    const enough = bal + 1e-9 >= total;
    const ok = await openModal({
      title: `💰 ${t('sb_ask_title')} — ${po.number}`,
      body: `<p>${esc(t('sb_ask').replace('{s}', po.suppliers?.name ?? '').replace('{b}', money(bal)))}</p>
        <p>${esc(t('total'))}: <strong>${esc(money(total))}</strong>${ret > 0 ? ` <small class="muted">(${esc(t('sb_after_ret').replace('{r}', money(ret)))})</small>` : ''}</p>
        ${enough ? `<p>${esc(t('sb_ask_q'))}</p>` : `<div class="notice">${esc(t('sb_ask_short'))}</div>`}`,
      submitLabel: `💰 ${t('pm_balance')}`,
      onOpen: (form) => {
        $('[data-close]', form).textContent = t('sb_other_methods');
        if (!enough) $('button[type=submit]', form).disabled = true;
      },
      onSubmit: async () => { await q(sb.rpc('set_payment', { p_kind: 'po', p_id: po.id, p_method: 'balance', p_cheque: null, p_paid: true })); return true; },
    });
    if (ok) { toast(t('sb_paid_from')); return 'balance'; }
    return 'other';
  } catch (e) { toast(errMsg(e), true); return null; }
}
async function supplierLedgerForm(sup, kind, bal, row = null) {
  const v = (k) => esc(row?.[k] ?? '');
  // when editing, the old amount of this entry is still part of the balance
  const room = row?.kind === 'withdraw' ? bal + Number(row.amount) : bal;
  return openModal({
    title: `${row ? `✎ ${t('edit')}` : t(kind === 'deposit' ? 'sb_deposit' : 'sb_withdraw')} — ${sup.name}`,
    body: `<div class="hint">💰 ${esc(t('sb_balance'))}: <strong>${esc(money(bal))}</strong></div>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('sb_amount'))} (${esc(CURRENCY[state.lang])})</span><input name="amount" type="number" step="0.001" min="0.001" ${kind === 'withdraw' ? `max="${room}"` : ''} value="${v('amount')}" required></label>
        <label class="field req"><span>${esc(t('date'))}</span><input name="entry_date" type="date" value="${row?.entry_date ?? today()}" required></label>
        ${kind === 'deposit' ? `<label class="field"><span>${esc(t('pay_method'))}</span><select name="payment_method"><option value="">—</option>
          ${DEP_METHODS.map((m) => `<option value="${m}" ${row?.payment_method === m ? 'selected' : ''}>${esc(t(`pm_${m}`))}</option>`).join('')}</select></label>
          <label class="field req" data-cheque ${row?.payment_method === 'cheque' ? '' : 'hidden'}><span>${esc(t('cheque_no'))}</span><input name="cheque_no" value="${v('cheque_no')}"></label>` : ''}
        <div class="field full"><span>${esc(t('pay_proof'))}</span>
          ${proofFieldHtml(row ?? {})}
          <small class="muted">${esc(t('invoice_hint'))}</small>
        </div>
        <label class="field full"><span>${esc(t('notes'))}</span><textarea name="notes" rows="2">${v('notes')}</textarea></label>
      </div>`,
    onOpen: (form) => {
      bindInvoiceFields(form);
      const m = form.payment_method;
      if (m) m.onchange = () => { $('[data-cheque]', form).hidden = m.value !== 'cheque'; };
    },
    onSubmit: async (form) => {
      const amount = Number(form.amount.value);
      if (!(amount > 0)) { toast(t('err_AMOUNT_POSITIVE'), true); return false; }
      if (kind === 'withdraw' && amount > room + 1e-9) { toast(t('err_INSUFFICIENT_BALANCE'), true); return false; }
      if (form.payment_method?.value === 'cheque' && !form.cheque_no.value.trim()) { toast(t('err_NEED_CHEQUE'), true); return false; }
      const args = { p_amount: amount, p_date: form.entry_date.value || null,
        p_method: form.payment_method?.value || null, p_cheque: form.cheque_no?.value.trim() || null, p_notes: form.notes.value.trim() || null };
      const added = await uploadDocs(form.proof_file, `proof/sup/${sup.id}`); // first, so a failed upload saves nothing
      let eid = row?.id;
      if (row) await q(sb.rpc('supplier_ledger_update', { p_id: row.id, ...args }));
      else eid = await q(sb.rpc('supplier_ledger_add', { p_supplier: sup.id, p_kind: kind, ...args }));
      if (row) for (const path of proofRemoved(form)) await q(sb.rpc('supplier_ledger_edit_proof', { p_id: eid, p_add: null, p_name: null, p_remove: path }));
      for (const f of added) await q(sb.rpc('supplier_ledger_edit_proof', { p_id: eid, p_add: f.path, p_name: f.name, p_remove: null }));
      return true;
    },
  });
}

// كشف حساب رصيد المورد: #/suppliers/<id>
async function pageSupplierBalance(el, id) {
  const sup = await q(sb.from('suppliers').select('*').eq('id', id).single());
  const rows = await q(sb.from('supplier_ledger').select('*, purchase_orders(number), creator:profiles!supplier_ledger_created_by_fkey(full_name)')
    .eq('supplier_id', sup.id).order('entry_date').order('id'));
  let run = 0;
  rows.forEach((r) => { run += (r.kind === 'deposit' ? 1 : -1) * Number(r.amount); r.run = run; });
  const dep = rows.filter((r) => r.kind === 'deposit').reduce((a, r) => a + Number(r.amount), 0);
  const wd = rows.filter((r) => r.kind === 'withdraw').reduce((a, r) => a + Number(r.amount), 0);
  const bal = dep - wd;
  const write = can('sup_pay');
  const method = (r) => (r.payment_method ? `${t(`pm_${r.payment_method}`)}${r.cheque_no ? ` — ${r.cheque_no}` : ''}` : '');
  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="#/suppliers">${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>💰 ${esc(t('sb_statement'))} — ${esc(sup.name)}</h1>
      <div class="btn-row no-print">
        ${write ? `<button class="btn primary" data-sb="deposit">+ ${esc(t('sb_deposit'))}</button>
          <button class="btn" data-sb="withdraw" ${bal > 0 ? '' : 'disabled'}>− ${esc(t('sb_withdraw'))}</button>` : ''}
        <button class="btn" id="sb-xl">⤓ ${esc(t('export_excel'))}</button>
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    <div class="card card-pad" style="margin-bottom:16px"><div class="meta">
      <div><small>${esc(t('supplier'))}</small><strong>${esc(sup.name)}</strong><br>${esc(sup.phone ?? '')}</div>
      <div><small>${esc(t('sb_total_dep'))}</small><strong>${esc(money(dep))}</strong></div>
      <div><small>${esc(t('sb_total_wd'))}</small><strong>${esc(money(wd))}</strong></div>
      <div><small>${esc(t('sb_balance'))}</small><strong class="${bal > 0 ? 'pos' : ''}">${esc(money(bal))}</strong></div>
    </div></div>
    <div class="card"><div class="table-wrap"><table><thead><tr>
      <th class="ln-col">${esc(t('line_no'))}</th><th>${esc(t('date'))}</th><th>${esc(t('sb_kind'))}</th>
      <th class="num">${esc(t('sb_dep_col'))}</th><th class="num">${esc(t('sb_wd_col'))}</th><th class="num">${esc(t('sb_run'))}</th>
      <th>${esc(t('po_doc'))}</th><th>${esc(t('pay_method'))}</th><th class="wrap">${esc(t('notes'))}</th><th class="no-print">${esc(t('pay_proof'))}</th><th>${esc(t('user'))}</th>
      ${write || isAdmin() ? '<th class="no-print"></th>' : ''}</tr></thead><tbody>
      ${rows.map((r, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(dt(r.entry_date))}</td>
        <td><span class="badge ${r.kind === 'deposit' ? 'ok' : 'warn'}">${esc(t(r.kind === 'deposit' ? 'sb_dep_col' : 'sb_wd_col'))}</span></td>
        <td class="num">${r.kind === 'deposit' ? num(r.amount) : ''}</td><td class="num">${r.kind === 'withdraw' ? num(r.amount) : ''}</td>
        <td class="num"><strong>${num(r.run)}</strong></td>
        <td>${r.order_id ? `<a href="#/orders/${r.order_id}">${esc(r.purchase_orders?.number ?? '')}</a>` : '—'}</td>
        <td>${esc(method(r) || '—')}</td><td class="wrap">${esc(r.notes ?? '')}</td>
        <td class="no-print">${proofButtons(r, { label: t('view') }) || '—'}</td>
        <td>${esc(r.creator?.full_name ?? '')}</td>
        ${write || isAdmin() ? `<td class="no-print"><div class="act-btns">${write && !r.order_id ? `<button class="btn sm" data-sb-edit="${r.id}" title="${esc(t('edit'))}">✎ <span>${esc(t('edit'))}</span></button>` : ''}
          ${isAdmin() ? `<button class="btn sm danger" data-sb-del="${r.id}" title="${esc(t('delete'))}">✕</button>` : ''}</div></td>` : ''}</tr>`).join('')
        || `<tr><td colspan="99" class="empty">${esc(t('sb_empty'))}</td></tr>`}
    </tbody>${rows.length ? `<tfoot><tr><td colspan="3">${esc(t('total'))}</td><td class="num">${num(dep)}</td><td class="num">${num(wd)}</td>
      <td class="num">${esc(money(bal))}</td><td colspan="99"></td></tr></tfoot>` : ''}</table></div></div>
    <p class="hint no-print">${esc(t('sb_hint'))}</p>`;
  const refresh = () => pageSupplierBalance(el, id);
  bindInvoiceLinks(el);
  $$('[data-sb]', el).forEach((b) => { b.onclick = async () => {
    if (await supplierLedgerForm(sup, b.dataset.sb, bal)) { toast(t('saved')); refresh(); }
  }; });
  $$('[data-sb-edit]', el).forEach((b) => { b.onclick = async () => {
    const row = rows.find((r) => r.id === Number(b.dataset.sbEdit));
    if (await supplierLedgerForm(sup, row.kind, bal, row)) { toast(t('saved')); refresh(); }
  }; });
  $$('[data-sb-del]', el).forEach((b) => { b.onclick = async () => {
    if (!await confirmBox(t('confirm_delete'))) return;
    try { await q(sb.rpc('supplier_ledger_delete', { p_id: Number(b.dataset.sbDel) })); toast(t('deleted')); refresh(); }
    catch (e) { toast(errMsg(e), true); }
  }; });
  $('#sb-xl', el).onclick = () => downloadExcel(`supplier_balance_${sup.id}`,
    [t('line_no'), t('date'), t('sb_kind'), t('sb_dep_col'), t('sb_wd_col'), t('sb_run'), t('po_doc'), t('pay_method'), t('notes'), t('user')],
    rows.map((r, i) => [i + 1, r.entry_date, t(r.kind === 'deposit' ? 'sb_dep_col' : 'sb_wd_col'), r.kind === 'deposit' ? Number(r.amount) : '',
      r.kind === 'withdraw' ? Number(r.amount) : '', Number(r.run.toFixed(3)), r.purchase_orders?.number ?? '', method(r), r.notes ?? '', r.creator?.full_name ?? '']),
    `${t('sb_statement')} — ${sup.name}`);
}

async function pageSuppliers(el, id) {
  if (id && canBalance()) return pageSupplierBalance(el, id);
  await loadSupRates();
  let bal = await supplierBalances();
  const showBal = canBalance();
  await crudPage(el, {
    table: 'suppliers', title: 'suppliers', perm: 'suppliers', order: 'name',
    extra: [{
      label: (r) => `📦 <span>${esc(t('sup_items'))}</span> <b class="si-count">${state.refs.supplierItems.filter((x) => x.supplier_id === r.id).length}</b>`,
      onClick: (r) => supplierItemsDialog(r),
    }, ...(showBal ? [{
      label: () => `💰 <span>${esc(t('sb_btn'))}</span>`,
      onClick: (r) => { location.hash = `#/suppliers/${r.id}`; return false; },
    }] : [])],
    columns: [{ k: 'name' }, { k: 'sr_title', render: (r) => { const x = supRate(r.id); return `<button type="button" class="sr-btn" data-rate="${r.id}">${x?.score == null ? `<span class="muted">${esc(t('sr_none'))}</span>` : `<span class="sr-pill ${srCls(x)}">${esc(srPct(x))}</span><small>${esc([x.rate && t(`rs_r_${x.rate}`), x.preliminary && t('sr_pre')].filter(Boolean).join(' · '))}</small>`}</button>`; },
      text: (r) => srLine(r.id) }, { k: 'contact_person' }, { k: 'phone' }, { k: 'email' }, { k: 'address' },
      ...(showBal ? [{ k: 'sup_balance', num: true, render: (r) => { const v = bal.get(r.id) ?? 0; return v ? `<strong class="pos">${esc(money(v))}</strong>` : `<span class="muted">${esc(money(0))}</span>`; },
        text: (r) => bal.get(r.id) ?? 0 }] : []),
      { k: 'active', render: (r) => yesNo(r.active), text: (r) => (r.active ? t('yes') : t('no')) }],
    fields: [{ k: 'name', req: true, full: true }, { k: 'contact_person' }, { k: 'phone' }, { k: 'email', type: 'email' },
      { k: 'address', type: 'textarea', full: true }, { k: 'active', type: 'checkbox' }],
  });
  $('#tbody', el).addEventListener('click', (e) => {
    const b = e.target.closest('[data-rate]');
    if (b) supplierRatingDialog(state.refs.suppliers.find((x) => x.id === Number(b.dataset.rate)));
  });
  if (can('suppliers')) {
    $('.page-head h1', el).insertAdjacentHTML('afterend', `<button class="btn" id="xl-import">⤒ ${esc(t('upload_excel'))}</button>`);
    $('#xl-import', el).onclick = async () => { if (await importSuppliers()) route(); };
  }
}

async function pageItems(el) {
  const catName = (r) => nm(state.refs.categories.find((c) => c.id === r.category_id));
  let dups = dupNameIds(); let onlyDups = false;
  // current stock across all warehouses, coloured like the stock page
  const loadQty = async () => new Map((await q(sb.from('v_item_totals').select('item_id, total_qty'))).map((x) => [x.item_id, Number(x.total_qty || 0)]));
  let qty = await loadQty();
  const qtyOf = (r) => qty.get(r.id) ?? 0;
  const dupBtn = () => {
    const b = $('#dups', el); if (!b) return;
    b.hidden = !dups.size && !onlyDups;
    b.classList.toggle('primary', onlyDups);
    b.textContent = onlyDups ? `✕ ${t('dup_show_all')}` : `⚠ ${t('dup_items')} (${dups.size})`;
  };
  const api = await crudPage(el, {
    table: 'items', title: 'items', perm: 'items', order: 'sku', select: ITEM_COLS, load: withCosts,
    rowFilter: (r) => !onlyDups || dups.has(r.id),
    validate: (data, row) => { if (row && normName(row.name_ar) === normName(data.name_ar)) return null; const d = dupNameItem(data.name_ar, row?.id); return d ? `${t('dup_name_err')}: ${d.sku} — ${d.name_ar}` : null; },
    onReload: async () => { dups = dupNameIds(); dupBtn(); qty = await loadQty(); api.draw(); },
    columns: [{ k: 'sku' }, { k: 'name_ar', render: (r) => `${esc(r.name_ar)}${dups.has(r.id) ? ` <span class="badge danger" title="${esc(t('dup_name_err'))}">${esc(t('dup_badge'))}</span>` : ''}`, text: (r) => r.name_ar }, { k: 'name_en' }, { k: 'category', render: (r) => esc(catName(r)), text: catName },
      { k: 'unit' }, { k: 'quantity', num: true, render: (r) => `<span class="qty ${qtyCls(qtyOf(r), r.reorder_level)}">${num(qtyOf(r), 3)}</span>`, text: qtyOf },
      { k: 'reorder_level', num: true, render: (r) => num(r.reorder_level, 3) },
      ...(mpriceHidden() ? [] : [{ k: 'unit_cost', num: true, render: (r) => num(r.unit_cost) },
      { k: 'last_price', num: true, render: (r) => (pstat(r.id) ? `<span title="${esc(`${pstat(r.id).last_supplier ?? ''} — ${dt(pstat(r.id).last_date)}`)}">${num(pstat(r.id).last_price)}</span>` : '—'), text: (r) => pstat(r.id)?.last_price ?? '' },
      { k: 'max_price', num: true, render: (r) => (pstat(r.id) ? num(pstat(r.id).max_price) : '—'), text: (r) => pstat(r.id)?.max_price ?? '' },
      { k: 'min_price', num: true, render: (r) => (pstat(r.id) ? num(pstat(r.id).min_price) : '—'), text: (r) => pstat(r.id)?.min_price ?? '' },
      { k: 'avg_price', num: true, render: (r) => (pstat(r.id) ? num(pstat(r.id).avg_price) : '—'), text: (r) => pstat(r.id)?.avg_price ?? '' }]),
      { k: 'active', render: (r) => yesNo(r.active), text: (r) => (r.active ? t('yes') : t('no')) }],
    fields: [{ k: 'sku', req: true, default: nextSku }, { k: 'unit', req: true, type: 'select', numeric: false, options: pickUnitOptions, bind: bindUnitSelect },
      { k: 'name_ar', req: true }, { k: 'name_en' },
      { k: 'category_id', label: 'category', type: 'select', options: (v) => options(state.refs.categories, { label: nm, selected: v, empty: '—' }) },
      { k: 'reorder_level', type: 'number', step: 'any', default: QTY_LIMIT },
      ...(mpriceHidden() ? [] : [{ k: 'unit_cost', type: 'number', step: '0.001', default: 0 }]), { k: 'active', type: 'checkbox' }],
  });
  $('.page-head h1', el).insertAdjacentHTML('afterend', '<button class="btn" id="dups" hidden></button>');
  $('#dups', el).onclick = () => { onlyDups = !onlyDups; dupBtn(); api.draw(); };
  dupBtn();
  if (can('items')) {
    $('.page-head h1', el).insertAdjacentHTML('afterend', `<button class="btn" id="xl-import">⤒ ${esc(t('upload_excel'))}</button>`);
    $('#xl-import', el).onclick = async () => { if (await importItems()) route(); };
  }
}

// =====================================================================
//  Buildings / plots (القسائم) — each has its own site warehouse
// =====================================================================
const B_STATUSES = ['planned', 'active', 'on_hold', 'completed'];
const bBadge = (s) => `<span class="badge ${{ active: 'ok', planned: 'info', on_hold: 'warn', completed: '' }[s]}">${esc(t(`bst_${s}`))}</span>`;
const bAddress = (b) => [b.area, b.block && `${t('block')} ${b.block}`, b.plot_no && `${t('plot_no')} ${b.plot_no}`].filter(Boolean).join(' · ');
const BUILDING_FIELDS = [
  { k: 'code', label: 'plot_code', req: true, hint: 'plot_code_hint' },
  { k: 'status', type: 'select', numeric: false, options: (v) => B_STATUSES.map((s) => `<option value="${s}" ${s === (v || 'active') ? 'selected' : ''}>${esc(t(`bst_${s}`))}</option>`).join('') },
  { k: 'name_ar', req: true }, { k: 'name_en' },
  { k: 'area' }, { k: 'block' }, { k: 'plot_no' }, { k: 'client_name' },
  { k: 'engineer' }, { k: 'guard_phone', type: 'tel' }, { k: 'active', type: 'checkbox' },
  { k: 'location_url', label: 'plot_location', full: true, hint: 'plot_location_hint' },
  { k: 'notes', type: 'textarea', full: true },
];
// لوكيشن القسيمة: رابط خرائط، أو إحداثيات/عنوان يتحوّل إلى رابط خرائط جوجل
const plotMapUrl = (b) => {
  const v = String(b?.location_url ?? '').trim();
  if (!v) return '';
  return /^https?:\/\//i.test(v) ? v : `https://www.google.com/maps/search/?api=1&query=${encodeURIComponent(v)}`;
};
const plotLocButtons = (b, sm = true) => plotMapUrl(b)
  ? `<a class="btn ${sm ? 'sm' : ''} no-print" href="${esc(plotMapUrl(b))}" target="_blank" rel="noopener" data-noopen>📍 ${esc(t('open_map'))}</a>
     <button type="button" class="btn ${sm ? 'sm' : ''} no-print" data-loc-wa="${b.id}" data-noopen>📲 ${esc(t('send_location'))}</button>` : '';
function sendPlotLocation(b) {
  const msg = [`📍 ${t('plot_location')}: ${nm(b)} (${b.code})`, bAddress(b),
    (b.engineer || b.guard_phone) ? `👤 ${t('engineer')}: ${[b.engineer, b.guard_phone && `📞 ${b.guard_phone}`].filter(Boolean).join(' — ')}` : '',
    plotMapUrl(b)].filter(Boolean).join('\n');
  return whatsappDialog({
    title: `${t('send_location')} — ${nm(b)}`, message: msg,
    extra: b.guard_phone ? [{ name: b.engineer || t('engineer'), sub: t('engineer'), phone: b.guard_phone }] : [],
  });
}

const UNIT_TYPES = ['apartment', 'floor', 'shop', 'office', 'basement', 'annex', 'roof', 'other'];
// fixed types (stored as a key) + types added by users (unit_types, stored by their name)
const allUnitTypes = () => [...UNIT_TYPES, ...(state.refs.utypes ?? []).map((x) => x.name_ar)];
const utLabel = (v) => (UNIT_TYPES.includes(v) ? t(`ut_${v}`) : (v ?? ''));
const ADD_UTYPE = '__add_utype__';
function unitTypeOptions(current) {
  const v = current || 'apartment';
  const all = allUnitTypes();
  const list = all.includes(v) ? all : [...all, v]; // keep an older type when editing
  return list.map((x) => `<option value="${esc(x)}" ${x === v ? 'selected' : ''}>${esc(utLabel(x))}</option>`).join('')
    + (can('units_add') || can('units_edit') ? `<option value="${ADD_UTYPE}">➕ ${esc(t('qa_add_utype'))}</option>` : '');
}
async function quickAddUnitType() {
  return openModal({
    title: t('qa_add_utype'), stack: true,
    body: `<label class="field req"><span>${esc(t('unit_type'))}</span><input name="qt_name" required></label><div class="qa-warn" hidden></div>`,
    onOpen: (form) => {
      const warn = $('.qa-warn', form);
      form.qt_check = () => {
        const k = normName(form.elements.qt_name.value);
        const d = k && allUnitTypes().find((x) => [x, utLabel(x), dict.ar[`ut_${x}`], dict.en[`ut_${x}`]].some((l) => l && normName(l) === k));
        warn.textContent = d ? `⚠ ${t('err_DUP_UNIT_TYPE')}: ${utLabel(d)}` : ''; warn.hidden = !d;
        return !d;
      };
      form.elements.qt_name.oninput = form.qt_check;
    },
    onSubmit: async (form) => {
      if (!form.qt_check()) { toast($('.qa-warn', form).textContent, true); return false; }
      const u = await q(sb.rpc('add_unit_type', { p_name: form.elements.qt_name.value }));
      state.refs.utypes = [...(state.refs.utypes ?? []).filter((x) => x.id !== u.id), u];
      toast(`${t('qa_utype_added')}: ${u.name_ar}`);
      return u;
    },
  });
}
// picking "add new type" opens the dialog, then the new type is chosen
function bindUnitType(sel) {
  if (!sel) return;
  sel.dataset.prev = sel.value;
  sel.addEventListener('change', async () => {
    if (sel.value !== ADD_UTYPE) { sel.dataset.prev = sel.value; return; }
    sel.value = sel.dataset.prev;
    const u = await quickAddUnitType();
    if (!u) return;
    sel.innerHTML = unitTypeOptions(u.name_ar); sel.value = u.name_ar; sel.dataset.prev = u.name_ar;
  });
}
const UNIT_FIELDS = [
  { k: 'unit_no', req: true },
  { k: 'unit_type', type: 'select', numeric: false, options: unitTypeOptions },
  { k: 'floor' },
  { k: 'notes', type: 'textarea', full: true },
];
async function unitForm(b, u = null) {
  const done = await openModal({
    title: `${t(u ? 'edit' : 'add_bunit')} — ${nm(b)}`,
    body: `<div class="form-grid">${UNIT_FIELDS.map((f) => fieldHtml(f, u?.[f.k])).join('')}</div>`,
    onOpen: (form) => bindUnitType(form.elements.unit_type),
    onSubmit: async (form) => {
      const data = readFields(form, UNIT_FIELDS);
      if (data.unit_type === ADD_UTYPE) data.unit_type = form.elements.unit_type.dataset.prev || 'apartment';
      try {
        if (u) await q(sb.from('building_units').update(data).eq('id', u.id));
        else await q(sb.from('building_units').insert({ ...data, building_id: b.id }));
      } catch (e) { if (e?.code === '23505') throw new Error(t('err_dup_unit')); throw e; }
      return true;
    },
  });
  if (done) { await loadRefs(); toast(t('saved')); }
  return done;
}

// List of a unit's warranties (one dialog at a time: the add/edit form replaces it, then it reopens)
async function warrantyList(b, u) {
  for (;;) {
    const ws = unitWarranties(u.id);
    const canW = can('warranty_add');
    const canE = can('warranty_edit');
    let pick = null;
    await openModal({
      title: `${t('warranties')} — ${nm(b)} · ${t('bunit')} ${unitLabel(u)}`, wide: true, footer: true,
      body: `${canW ? `<button type="button" class="btn primary sm" id="w-add">+ ${esc(t('add_warranty'))}</button>` : ''}
        <div class="table-wrap" style="margin-top:10px"><table><thead><tr>
          <th>${esc(t('item'))}</th><th>${esc(t('supplier'))}</th><th>${esc(t('start_date'))}</th><th>${esc(t('end_date'))}</th><th>${esc(t('status'))}</th><th>${esc(t('notes'))}</th><th></th></tr></thead><tbody>
          ${ws.map((w) => `<tr><td>${esc(itemById(w.item_id) ? `${itemById(w.item_id).sku} — ${nm(itemById(w.item_id))}` : '')}</td>
            <td>${esc(state.refs.suppliers.find((x) => x.id === w.supplier_id)?.name ?? '—')}</td>
            <td>${esc(dt(w.start_date))}</td><td>${esc(dt(w.end_date))}</td><td>${wBadge(w)}</td><td>${esc(w.notes ?? '')}</td>
            <td class="actions"><div class="w-acts">${w.doc_path ? `<button type="button" class="btn sm" data-inv="${esc(w.doc_path)}">🖼 ${esc(t('view_wdoc'))}</button>` : ''}
              ${canE || (canW && !w.doc_path) ? `<label class="btn sm inv-pick">📷 ${esc(t(w.doc_path ? 'replace_wdoc' : 'upload_wdoc'))}<input type="file" data-wdoc="${w.id}" accept=".pdf,image/*" hidden></label>` : ''}
              ${canE ? `<button type="button" class="btn sm" data-wedit="${w.id}">${esc(t('edit'))}</button>
              <button type="button" class="btn sm danger" data-wdel="${w.id}">${esc(t('delete'))}</button>` : ''}</div></td></tr>`).join('')
            || `<tr><td colspan="99" class="empty">${esc(t('w_empty'))}</td></tr>`}
        </tbody></table></div>`,
      onOpen: (form, close) => {
        $('#w-add', form)?.addEventListener('click', () => { pick = { act: 'add' }; close(null); });
        $$('[data-wedit]', form).forEach((x) => { x.onclick = () => { pick = { act: 'edit', w: ws.find((w) => w.id === Number(x.dataset.wedit)) }; close(null); }; });
        $$('[data-wdel]', form).forEach((x) => { x.onclick = () => { pick = { act: 'del', id: Number(x.dataset.wdel) }; close(null); }; });
        bindInvoiceLinks(form);
        // warranty picture / file: upload right away, then reopen the list
        $$('[data-wdoc]', form).forEach((inp) => { inp.onchange = async () => {
          const file = inp.files[0];
          if (!file) return;
          if (!/^(application\/pdf|image\/)/.test(file.type)) { toast(t('err_file_type'), true); inp.value = ''; return; }
          if (file.size > INV_MAX) { toast(t('err_file_big'), true); inp.value = ''; return; }
          inp.closest('label').classList.add('busy');
          try {
            const id = Number(inp.dataset.wdoc);
            const doc = await uploadDoc(inp, `warranty/${id}`);
            await q(sb.from('unit_warranties').update({ doc_path: doc.path, doc_name: doc.name }).eq('id', id));
            await loadRefs(); toast(t('saved'));
            pick = { act: 'reload' }; close(null);
          } catch (e) { toast(errMsg(e), true); inp.closest('label').classList.remove('busy'); }
        }; });
      },
    });
    if (!pick) return;
    try {
      if (pick.act === 'reload') continue;
      if (pick.act === 'del') {
        if (await confirmBox(t('confirm_delete'))) { await q(sb.from('unit_warranties').delete().eq('id', pick.id)); await loadRefs(); toast(t('deleted')); }
      } else await warrantyForm(u, pick.w);
    } catch (e) { toast(errMsg(e), true); }
  }
}
function warrantyForm(u, w = null) {
  return openModal({
    title: `${t(w ? 'edit' : 'add_warranty')} — ${t('bunit')} ${unitLabel(u)}`,
    body: `<label class="field req"><span>${esc(t('item'))}</span><select name="item_id" required>${options(state.refs.items, { label: itemLabel, selected: w?.item_id, empty: '—' })}</select></label>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('start_date'))}</span><input type="date" name="start_date" value="${esc(w?.start_date ?? today())}" required></label>
        <label class="field req"><span>${esc(t('end_date'))}</span><input type="date" name="end_date" value="${esc(w?.end_date ?? '')}" required></label>
        <label class="field"><span>${esc(t('supplier'))}</span><select name="supplier_id">${options(state.refs.suppliers, { label: (x) => x.name, selected: w?.supplier_id, empty: '—' })}</select></label>
        <label class="field"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(w?.notes ?? '')}"></label>
      </div>`,
    onOpen: (form) => searchableSelect(form.item_id),
    onSubmit: async (form) => {
      if (form.end_date.value < form.start_date.value) { toast(t('w_bad_dates'), true); return false; }
      const data = {
        item_id: Number(form.item_id.value), start_date: form.start_date.value, end_date: form.end_date.value,
        supplier_id: form.supplier_id.value ? Number(form.supplier_id.value) : null, notes: form.notes.value.trim() || null,
      };
      if (w) await q(sb.from('unit_warranties').update(data).eq('id', w.id));
      else await q(sb.from('unit_warranties').insert({ ...data, unit_id: u.id }));
      await loadRefs(); toast(t('saved'));
      return true;
    },
  });
}

// List of a unit's basic items (سخان، كمبرسر...) — same flow as the warranties list
async function unitItemsList(b, u) {
  for (;;) {
    const rows = unitBasicItems(u.id);
    const canW = can('units_add');
    const canE = can('units_edit');
    let pick = null;
    await openModal({
      title: `${t('unit_items')} — ${nm(b)} · ${t('bunit')} ${unitLabel(u)}`, wide: true, footer: true,
      body: `${canW ? `<button type="button" class="btn primary sm" id="ui-add">+ ${esc(t('add_unit_item'))}</button>` : ''}
        <div class="table-wrap" style="margin-top:10px"><table><thead><tr>
          <th class="ln">#</th><th>${esc(t('item'))}</th><th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th><th>${esc(t('warranties'))}</th><th>${esc(t('notes'))}</th><th></th></tr></thead><tbody>
          ${rows.map((x, i) => { const it = itemById(x.item_id); return `<tr><td class="ln">${i + 1}</td><td>${esc(it ? itemLabel(it) : '')}</td>
            <td class="num">${num(x.quantity, 3)}</td><td>${esc(it?.unit ?? '')}</td>
            <td>${activeWarranty(u.id, x.item_id) ? `<span class="badge ok">${esc(t('w_active'))}</span>` : '<span class="muted">—</span>'}</td>
            <td>${esc(x.notes ?? '')}</td>
            <td class="actions">${canE ? `<button type="button" class="btn sm" data-uiedit="${x.id}">${esc(t('edit'))}</button>
              <button type="button" class="btn sm danger" data-uidel="${x.id}">${esc(t('delete'))}</button>` : ''}</td></tr>`; }).join('')
            || `<tr><td colspan="99" class="empty">${esc(t('ui_empty'))}</td></tr>`}
        </tbody></table></div>`,
      onOpen: (form, close) => {
        $('#ui-add', form)?.addEventListener('click', () => { pick = { act: 'add' }; close(null); });
        $$('[data-uiedit]', form).forEach((x) => { x.onclick = () => { pick = { act: 'edit', r: rows.find((r) => r.id === Number(x.dataset.uiedit)) }; close(null); }; });
        $$('[data-uidel]', form).forEach((x) => { x.onclick = () => { pick = { act: 'del', id: Number(x.dataset.uidel) }; close(null); }; });
      },
    });
    if (!pick) return;
    try {
      if (pick.act === 'del') {
        if (await confirmBox(t('confirm_delete'))) { await q(sb.from('unit_items').delete().eq('id', pick.id)); await loadRefs(); toast(t('deleted')); }
      } else await unitItemForm(u, pick.r);
    } catch (e) { toast(errMsg(e), true); }
  }
}
function unitItemForm(u, r = null) {
  return openModal({
    title: `${t(r ? 'edit' : 'add_unit_item')} — ${t('bunit')} ${unitLabel(u)}`,
    body: `<label class="field req"><span>${esc(t('item'))}</span><select name="item_id" required>${options(state.refs.items, { label: itemLabel, selected: r?.item_id, empty: '—' })}</select></label>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('quantity'))}</span><input type="number" name="quantity" min="0.001" step="any" value="${esc(r?.quantity ?? 1)}" required></label>
        <label class="field"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(r?.notes ?? '')}"></label>
      </div>`,
    onOpen: (form) => searchableSelect(form.item_id),
    onSubmit: async (form) => {
      const data = { item_id: Number(form.item_id.value), quantity: Number(form.quantity.value), notes: form.notes.value.trim() || null };
      if (!data.item_id) { toast(t('ui_need_item'), true); return false; }
      if (!(data.quantity > 0)) { toast(t('ui_need_qty'), true); return false; }
      try {
        if (r) await q(sb.from('unit_items').update(data).eq('id', r.id));
        else await q(sb.from('unit_items').insert({ ...data, unit_id: u.id }));
      } catch (e) { if (e?.code === '23505') throw new Error(t('ui_dup')); throw e; }
      await loadRefs(); toast(t('saved'));
      return true;
    },
  });
}

// ---- ميزانية القسيمة (اختيارية، يحددها مدير النظام) ----
const budgetOf = (bid) => Number(state.refs.budgets.find((x) => x.building_id === bid)?.amount) || 0;
// المصروف مقابل الميزانية: near من 80٪، وover عند التجاوز (نفس الحدود في supabase/building_budget.sql)
function budgetState(b, spent) {
  const amount = budgetOf(b.id);
  if (!amount) return null;
  const lvl = spent - amount > 0.0005 ? 'over' : spent >= amount * 0.8 ? 'near' : 'ok';
  return { amount, left: amount - spent, pct: Math.floor((spent / amount) * 100 + 1e-9), lvl };
}
const budgetBadge = (s) => `<span class="badge ${{ over: 'danger', near: 'warn', ok: 'ok' }[s.lvl]}">${num(s.pct, 0)}%</span>`;
const budgetLeftText = (s) => `${t(s.left < 0 ? 'budget_over_by' : 'budget_left')}: ${money(Math.abs(s.left))}`;
// تنبيه قبل الشراء: هل سيتجاوز هذا المبلغ ميزانية القسيمة؟ (تنبيه فقط، لا يمنع)
async function budgetNoticeHtml(whId, value) {
  const b = state.refs.buildings.find((x) => x.warehouse_id === whId);
  if (!b || !budgetOf(b.id) || !(value > 0)) return '';
  const pos = await q(sb.from('purchase_orders').select('discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))').eq('warehouse_id', whId).not('status', 'in', '(draft,cancelled)'));
  const spent = pos.reduce((s2, o) => s2 + poDue(o), 0);
  const after = budgetState(b, spent + value);
  if (after.lvl === 'ok') return '';
  return `<div class="notice ${after.lvl === 'over' ? 'danger' : ''}"><strong>${after.lvl === 'over' ? '⚠️' : '💰'} ${esc(t(after.lvl === 'over' ? 'budget_will_over' : 'budget_will_near'))}</strong><br>
    ${esc(`${t('budget')}: ${money(after.amount)} — ${t('plot_spent')}: ${money(spent)} — ${t('budget_after')}: ${money(spent + value)} (${num(after.pct, 0)}%) — ${budgetLeftText(after)}`)}</div>`;
}
async function budgetForm(b) {
  const cur = budgetOf(b.id);
  const done = await openModal({
    title: `${t('budget')} — ${nm(b)}`,
    body: `<label class="field"><span>${esc(t('budget_amount'))} (${esc(CURRENCY[state.lang])})</span>
        <input name="amount" type="number" step="0.001" min="0.001" value="${cur || ''}"></label>
      <div class="hint">${esc(t('budget_hint'))}</div>`,
    onSubmit: async (form) => {
      await q(sb.rpc('set_building_budget', { p_building: b.id, p_amount: form.amount.value === '' ? null : Number(form.amount.value) }));
      return true;
    },
  });
  if (done) toast(t('saved'));
  return done;
}

async function buildingForm(b = null) {
  const done = await openModal({
    title: `${t(b ? 'edit' : 'add')} — ${t('building')}`, wide: true,
    body: `<div class="form-grid">${BUILDING_FIELDS.map((f) => fieldHtml(f, b?.[f.k])).join('')}</div>`,
    onSubmit: async (form) => {
      const data = readFields(form, BUILDING_FIELDS);
      if (b) await q(sb.from('buildings').update(data).eq('id', b.id));
      else return (await q(sb.from('buildings').insert(data).select().single())).id;
      return b.id;
    },
  });
  if (done) { await loadRefs(); toast(t('saved')); }
  return done;
}

async function pageBuildings(el, id) {
  if (id) return pageBuildingDetail(el, Number(id));
  const canWrite = can('buildings');
  const noMoney = mpriceHidden();
  const spend = await q(sb.rpc('plot_spending'));   // totals per plot / unit (net, without drafts and cancelled orders)
  const hasBudgets = state.refs.budgets.length > 0; // عمودا الميزانية في ملف Excel بعد تحديد أول ميزانية
  const budgetCell = (b) => {
    const s = budgetState(b, sumOf(b).spent);
    return s ? `<div class="bld-budget" title="${esc(`${money(s.amount)} — ${budgetLeftText(s)}`)}"><small class="muted">${esc(t('budget'))}</small> ${budgetBadge(s)}</div>` : '';
  };
  const sumOf = (b) => {
    const mine = spend.filter((x) => x.warehouse_id === b.warehouse_id);
    return { spent: mine.reduce((s2, x) => s2 + Number(x.spent), 0), units: state.refs.bunits.filter((u) => u.building_id === b.id).length };
  };
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('buildings'))}</h1>
      ${canWrite ? `<button class="btn" id="xl-import">⤒ ${esc(t('upload_excel'))}</button>` : ''}
      <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button>
      ${canWrite ? `<button class="btn primary" id="add">+ ${esc(t('add_building'))}</button>` : ''}</div>
    <div class="grid kpis bld-kpis" id="bld-kpis"></div>
    <div class="card">
      <div class="toolbar"><input id="search" placeholder="${esc(t('search'))}">
        <select id="f-st"><option value="">${esc(t('status'))}: ${esc(t('all'))}</option>${B_STATUSES.map((s) => `<option value="${s}">${esc(t(`bst_${s}`))}</option>`).join('')}</select></div>
      <div class="table-wrap"><table class="rep-modern bld-table"><thead><tr>
        <th>${esc(t('plot_code'))}</th><th>${esc(t('building'))}</th><th>${esc(t('address'))}</th><th>${esc(t('client_name'))}</th>
        <th>${esc(t('engineer'))}</th><th>${esc(t('guard_phone'))}</th><th>${esc(t('plot_location'))}</th><th>${esc(t('status'))}</th><th class="num">${esc(t('bunits'))}</th><th></th>
      </tr></thead><tbody id="tbody"></tbody></table></div>
    </div>`;
  let list = [];
  const draw = () => {
    const term = $('#search', el).value.trim().toLowerCase();
    const st = $('#f-st', el).value;
    list = state.refs.buildings.filter((b) => (!st || b.status === st)
      && (!term || `${b.code} ${b.name_ar} ${b.name_en ?? ''} ${b.area ?? ''} ${b.client_name ?? ''} ${b.engineer ?? ''} ${b.guard_phone ?? ''} ${b.location_url ?? ''}`.toLowerCase().includes(term)));
    const dash = '<span class="rm-zero">—</span>';
    const nz = (v, d) => (Number(v) ? `<span class="rm-num">${esc(num(v, d))}</span>` : `<span class="rm-zero">${esc(num(0, d))}</span>`);
    $('#tbody', el).innerHTML = list.length ? list.map((b) => `<tr style="cursor:pointer" data-id="${b.id}">
      <td><span class="bld-code">${esc(b.code)}</span></td>
      <td><strong class="bld-name">${esc(nm(b))}</strong>${budgetCell(b)}</td>
      <td>${bAddress(b) ? `<span class="rm-place">${esc(bAddress(b))}</span>` : dash}</td>
      <td>${b.client_name ? esc(b.client_name) : dash}</td>
      <td>${b.engineer ? `<span class="bld-guard">${esc(b.engineer)}</span>` : dash}</td>
      <td>${b.guard_phone ? `<a href="tel:${esc(b.guard_phone)}" class="bld-tel" dir="ltr">${esc(b.guard_phone)}</a>` : dash}</td>
      <td>${plotMapUrl(b) ? `<span class="bld-loc">${plotLocButtons(b)}</span>` : dash}</td>
      <td>${bBadge(b.status)}</td>
      <td class="num">${nz(sumOf(b).units, 0)}</td>
      <td><button class="btn sm bld-open" data-open="${b.id}">${esc(t('open_site'))} ${state.lang === 'ar' ? '←' : '→'}</button></td></tr>`).join('')
      : `<tr><td colspan="99" class="empty">${esc(t('no_buildings'))}</td></tr>`;
    const cnt = (st) => list.filter((b) => b.status === st).length;
    $('#bld-kpis', el).innerHTML = `
      <div class="card kpi"><div class="label">${esc(t('bld_count'))}</div><div class="value">${num(list.length, 0)}</div></div>
      <div class="card kpi"><div class="label">${esc(t('bst_active'))}</div><div class="value">${num(cnt('active'), 0)}</div></div>
      <div class="card kpi"><div class="label">${esc(t('bst_completed'))}</div><div class="value">${num(cnt('completed'), 0)}</div></div>
      ${noMoney ? '' : `<div class="card kpi"><div class="label">${esc(t('plot_spent'))}</div><div class="value">${esc(money(list.reduce((s2, b) => s2 + sumOf(b).spent, 0)))}</div></div>`}`;
  };
  draw();
  $('#search', el).oninput = draw; $('#f-st', el).onchange = draw;
  $('#tbody', el).onclick = (e) => {
    const wa = e.target.closest('[data-loc-wa]');
    if (wa) { sendPlotLocation(state.refs.buildings.find((x) => x.id === Number(wa.dataset.locWa))); return; }
    if (e.target.closest('[data-noopen]')) return;
    const tr = e.target.closest('tr[data-id]'); if (tr) location.hash = `#/buildings/${tr.dataset.id}`;
  };
  if ($('#csv', el)) $('#csv', el).onclick = () => downloadExcel('buildings',
    [t('plot_code'), t('building'), t('area'), t('block'), t('plot_no'), t('client_name'), t('engineer'), t('guard_phone'), t('status'), t('plot_spent'), ...(hasBudgets ? [t('budget'), t('budget_left')] : []), t('plot_location')],
    list.map((b) => [b.code, nm(b), b.area, b.block, b.plot_no, b.client_name, b.engineer, b.guard_phone, t(`bst_${b.status}`), noMoney ? '' : sumOf(b).spent, ...(hasBudgets ? [budgetOf(b.id) || '', budgetOf(b.id) ? budgetOf(b.id) - sumOf(b).spent : ''] : []), plotMapUrl(b)]), t('buildings'));
  $('#add', el)?.addEventListener('click', async () => { const nid = await buildingForm(); if (nid) location.hash = `#/buildings/${nid}`; });
  $('#xl-import', el)?.addEventListener('click', async () => { if (await importBuildings()) route(); });
}

async function pageBuildingDetail(el, id) {
  await loadRefs();
  const b = state.refs.buildings.find((x) => x.id === id);
  if (!b) { location.hash = '#/buildings'; return; }
  const wh = b.warehouse_id;
  const seeOrders = canReadPo();
  const noMoney = mpriceHidden();
  const [orders, units, spend0] = await Promise.all([
    !seeOrders ? [] : q(sb.from('purchase_orders').select('id, number, status, order_date, unit_id, direct_unit, suppliers(name), discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
      .eq('warehouse_id', wh).order('created_at', { ascending: false })),
    q(sb.from('building_units').select('*').eq('building_id', b.id).order('id')),
    q(sb.rpc('plot_spending')),
  ]);
  // المصروف = قيمة أوامر الشراء بعد المرتجع (بدون المسودة والملغاة)
  const spentPos = orders.filter(poCounts);
  const spend = spend0.filter((x) => x.warehouse_id === wh);
  const sumSpend = (list, k = 'spent') => list.reduce((s2, x) => s2 + Number(x[k]), 0);
  const spent = sumSpend(spend);
  const bud = budgetState(b, spent);
  const unitSpent = (uid) => sumSpend(spend.filter((x) => x.unit_id === uid));
  const unitsSpent = sumSpend(spend.filter((x) => x.unit_id));

  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="#/buildings">${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>${esc(nm(b))} <small class="muted-code">${esc(b.code)}</small> ${bBadge(b.status)}</h1>
      <div class="btn-row">
        ${can('po') ? `<button class="btn" data-act="po">+ ${esc(t('po_for_site'))}</button>` : ''}
        ${can('units_add') ? `<button class="btn" data-act="unit">+ ${esc(t('add_bunit'))}</button>` : ''}
        ${can('buildings_edit') ? `<button class="btn" data-act="edit">${esc(t('edit'))}</button>` : ''}
        ${can('del_buildings') ? `<button class="btn danger" data-act="delete">${esc(t('delete'))}</button>` : ''}
        ${seeOrders ? `<button class="btn" data-act="excel">⤓ ${esc(t('export_excel'))}</button>` : ''}
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    <div class="card card-pad" style="margin-bottom:16px"><div class="meta">
      <div><small>${esc(t('address'))}</small>${esc(bAddress(b) || '—')}</div>
      <div><small>${esc(t('client_name'))}</small>${esc(b.client_name || '—')}</div>
      <div><small>${esc(t('engineer'))}</small>${esc(b.engineer || '—')}</div>
      <div><small>${esc(t('guard_phone'))}</small>${b.guard_phone ? `<a href="tel:${esc(b.guard_phone)}" class="tel">📞 ${esc(b.guard_phone)}</a>` : '—'}</div>
      <div><small>${esc(t('plot_location'))}</small>${plotMapUrl(b) ? `<span class="btn-row">${plotLocButtons(b)}</span>` : '—'}</div>
      ${b.notes ? `<div><small>${esc(t('notes'))}</small>${esc(b.notes)}</div>` : ''}
    </div></div>
    ${bud && bud.lvl !== 'ok' ? `<div class="notice ${bud.lvl === 'over' ? 'danger' : ''}">${bud.lvl === 'over' ? '⚠️' : '💰'} <strong>${esc(t(bud.lvl === 'over' ? 'budget_is_over' : 'budget_is_near'))}</strong> — ${esc(budgetLeftText(bud))}</div>` : ''}
    <div class="grid kpis">
      ${noMoney ? '' : `<div class="card kpi"><div class="label">${esc(t('plot_spent'))}</div><div class="value">${esc(money(spent))}</div></div>`}
      ${bud || isAdmin() ? `<div class="card kpi"><div class="label">${esc(t('budget'))} ${bud ? budgetBadge(bud) : ''}</div>
        ${bud ? `<div class="value">${esc(money(bud.amount))}</div>
        <div class="bar budget-bar ${bud.lvl}"><i style="width:${Math.min(100, bud.pct)}%"></i></div><small class="muted">${esc(budgetLeftText(bud))}</small>` : ''}
        ${isAdmin() ? `<div class="no-print" style="margin-top:8px"><button class="btn sm" data-act="budget">💰 ${esc(t(bud ? 'budget_edit' : 'budget_set'))}</button></div>` : ''}</div>` : ''}
      ${noMoney ? '' : `<div class="card kpi"><div class="label">${esc(t('units_spent'))}</div><div class="value">${esc(money(unitsSpent))}</div></div>
      <div class="card kpi"><div class="label">${esc(t('orders'))}</div><div class="value">${num(sumSpend(spend, 'orders'), 0)}</div></div>`}
      <div class="card kpi"><div class="label">${esc(t('bunits'))}</div><div class="value">${num(units.length, 0)}</div></div>
    </div>
    <div class="tabs no-print">
      <button class="active" data-tab="units">${esc(t('bunits'))} (${units.length})</button>
      ${seeOrders ? `<button data-tab="orders">${esc(t('orders'))} (${orders.length})</button>` : ''}
    </div>
    <div class="card" id="tab-orders" hidden><div class="table-wrap"><table><thead><tr>
      <th>${esc(t('number'))}</th><th>${esc(t('order_date'))}</th><th>${esc(t('supplier'))}</th><th>${esc(t('pr_dest'))}</th><th class="num">${esc(t('total'))}</th><th>${esc(t('status'))}</th></tr></thead><tbody>
      ${orders.map((o) => `<tr style="cursor:pointer" data-go="#/orders/${o.id}"><td><strong>${esc(o.number)}</strong></td><td>${esc(dt(o.order_date))}</td>
        <td>${esc(o.suppliers?.name)}</td><td>${esc(destText(o))}</td><td class="num">${num(poDue(o))}${poWas(o)}</td><td>${badge(o.status)}</td></tr>`).join('')
        || `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`}
    </tbody>${spentPos.length ? `<tfoot><tr><td colspan="4">${esc(t('plot_spent'))}</td><td class="num">${esc(money(spent))}</td><td></td></tr></tfoot>` : ''}</table></div></div>
    <div class="card" id="tab-units">
      <div class="card-pad no-print btn-row" style="padding-bottom:0">
        ${can('units_add') ? `<button class="btn primary sm" data-act="unit">+ ${esc(t('add_bunit'))}</button>` : ''}
        <button class="btn sm" data-act="units-tpl">⤓ ${esc(t('dl_template'))}</button>
        ${can('units_add') ? `<button class="btn sm" data-act="units-imp">⤒ ${esc(t('upload_template'))}</button>` : ''}
      </div>
      <div class="table-wrap"><table><thead><tr>
      <th class="ln">#</th><th>${esc(t('unit_no'))}</th><th>${esc(t('unit_type'))}</th><th>${esc(t('floor'))}</th>${noMoney ? '' : `<th class="num">${esc(t('unit_spent'))}</th>`}<th>${esc(t('warranties'))}</th><th>${esc(t('notes'))}</th><th></th></tr></thead><tbody>
      ${units.map((u, i) => `<tr><td class="ln">${i + 1}</td><td><strong>${esc(u.unit_no)}</strong></td><td>${esc(utLabel(u.unit_type))}</td>
        <td>${esc(u.floor || '')}</td>${noMoney ? '' : `<td class="num">${num(unitSpent(u.id))}</td>`}
        <td>${(() => { const ws = unitWarranties(u.id); const a = ws.filter((w) => wState(w) === 'active').length;
          return ws.length ? `<span class="badge ${a ? 'ok' : ''}">${a} ${esc(t('w_active'))}</span> <small class="muted">/ ${ws.length}</small>` : '<span class="muted">—</span>'; })()}</td>
        <td>${esc(u.notes || '')}</td>
        <td class="actions no-print"><button class="btn sm" data-uitems="${u.id}">🔧 ${esc(t('unit_items'))}${unitBasicItems(u.id).length ? ` (${unitBasicItems(u.id).length})` : ''}</button>
          <button class="btn sm" data-uwar="${u.id}">🛡 ${esc(t('warranties'))}</button>
          ${canView('reports') && reportTabs().includes('units') ? `<button class="btn sm primary" data-urep="${u.id}">▤ ${esc(t('unit_report'))}</button>` : ''}
          ${can('units_edit') ? `<button class="btn sm" data-uedit="${u.id}">${esc(t('edit'))}</button>
          <button class="btn sm danger" data-udel="${u.id}">${esc(t('delete'))}</button>` : ''}</td></tr>`).join('')
        || `<tr><td colspan="99" class="empty">${esc(t('bunits_empty'))}</td></tr>`}
    </tbody></table></div></div>`;

  $$('[data-tab]', el).forEach((btn) => { btn.onclick = () => {
    $$('[data-tab]', el).forEach((x) => x.classList.toggle('active', x === btn));
    ['orders', 'units'].forEach((k) => { $(`#tab-${k}`, el).hidden = k !== btn.dataset.tab; });
  }; });
  const refresh = async (tab) => {
    await pageBuildingDetail(el, id);
    if (tab) $(`[data-tab="${tab}"]`, el)?.click();
  };
  $$('[data-uwar]', el).forEach((btn) => { btn.onclick = async () => {
    await warrantyList(b, units.find((x) => x.id === Number(btn.dataset.uwar)));
    refresh('units');
  }; });
  $$('[data-uitems]', el).forEach((btn) => { btn.onclick = async () => {
    await unitItemsList(b, units.find((x) => x.id === Number(btn.dataset.uitems)));
    refresh('units');
  }; });
  $$('[data-urep]', el).forEach((btn) => { btn.onclick = () => {
    state.repPreset = { b: b.id, u: Number(btn.dataset.urep) };
    location.hash = '#/reports/units';
  }; });
  $$('[data-uedit]', el).forEach((btn) => { btn.onclick = async () => {
    const u = units.find((x) => x.id === Number(btn.dataset.uedit));
    if (await unitForm(b, u)) refresh('units');
  }; });
  $$('[data-udel]', el).forEach((btn) => { btn.onclick = async () => {
    if (!await confirmBox(t('confirm_delete'))) return;
    try { await q(sb.from('building_units').delete().eq('id', Number(btn.dataset.udel))); toast(t('deleted')); refresh('units'); }
    catch (e) { toast(errMsg(e), true); }
  }; });
  $('[data-loc-wa]', el)?.addEventListener('click', () => sendPlotLocation(b));
  $$('[data-act]', el).forEach((btn) => { btn.onclick = async () => {
    const act = btn.dataset.act;
    try {
      if (act === 'excel') {
        downloadExcel(`plot_${b.code}`, [t('number'), t('order_date'), t('supplier'), t('pr_dest'), t('total'), t('returned_value'), t('rp_net'), t('status')],
          spentPos.map((o) => [o.number, o.order_date, o.suppliers?.name, destText(o), poNet(o), returnsValue(o.purchase_returns), poDue(o), t(`st_${o.status}`)]),
          `${t('plot_spent')} — ${nm(b)}`);
        return;
      }
      if (act === 'po') { const nid = await orderForm(null, { warehouse_id: wh }); if (nid) { toast(t('saved')); await offerBalancePay(nid); location.hash = `#/orders/${nid}`; } }
      if (act === 'unit' && await unitForm(b)) refresh('units');
      if (act === 'units-tpl') { const tp = unitsTemplate(b); downloadExcel(tp.name, tp.headers, tp.rows, `${t('bunits')} — ${nm(b)}`, tp.lists, [], []); return; }
      if (act === 'units-imp' && await importUnits(b)) refresh('units');
      if (act === 'budget' && await budgetForm(b)) refresh();
      if (act === 'edit' && await buildingForm(b)) refresh();
      if (act === 'delete' && await confirmBox(t('confirm_delete'))) {
        await q(sb.from('buildings').delete().eq('id', b.id));
        await loadRefs(); toast(t('deleted')); location.hash = '#/buildings';
      }
    } catch (e) { toast(errMsg(e), true); }
  }; });
}

// =====================================================================
//  Excel upload (رفع Excel): items & stock
// =====================================================================
const both = (k) => [dict.ar[k], dict.en[k]];
const F_SKU = [...both('sku'), 'الرمز', 'رمز', 'كود', 'كود الصنف', 'رقم الصنف', 'code', 'item code', 'sku code'];
const F_NAME = [...both('name_ar'), ...both('item'), 'اسم الصنف', 'الاسم', 'الاسم بالعربي', 'الاسم العربي', 'arabic name', 'name', 'item name', 'description', 'الوصف'];
const ITEM_FIELDS = {
  sku: F_SKU,
  name_ar: F_NAME,
  name_en: [...both('name_en'), 'الاسم بالانجليزي', 'الاسم الانجليزي', 'english name', 'name en'],
  category: [...both('category'), 'الفئة', 'المجموعة', 'group', 'category name'],
  unit: [...both('unit'), 'وحدة القياس', 'uom'],
  reorder_level: [...both('reorder_level'), 'حد الطلب', 'الحد الادنى', 'min', 'minimum', 'reorder', 'min qty'],
  unit_cost: [...both('unit_cost'), 'التكلفة', 'السعر', 'سعر الوحدة', 'cost', 'price', 'unit price'],
};
const STOCK_FIELDS = {
  sku: F_SKU,
  warehouse: [...both('wh_code'), ...both('warehouse'), ...both('building'), ...both('plot_code'), 'رمز المخزن', 'اسم المخزن', 'المستودع', 'الموقع', 'store', 'location', 'site', 'warehouse code'],
  quantity: [...both('quantity'), 'الرصيد', 'الكميه المتوفره', 'الكمية الحالية', 'qty', 'balance', 'stock', 'on hand'],
  unit_cost: ITEM_FIELDS.unit_cost,
  name_ar: F_NAME,
};

const toNum = (v) => {
  if (v === null || v === undefined || v === '') return null;
  if (typeof v === 'number') return v;
  const s = String(v).replace(/[٠-٩]/g, (d) => '٠١٢٣٤٥٦٧٨٩'.indexOf(d)).replace(/٫/g, '.').replace(/[,\s٬]/g, '');
  return s === '' ? null : Number(s);
};
const str = (v) => (v === null || v === undefined ? '' : String(v).trim());

// Shared dialog: template download, file pick, preview, then commit
function importDialog({ title, template, optionsHtml = '', analyze, columns }) {
  let result = null;
  let rows = null;
  return openModal({
    title, wide: true, submitLabel: t('import_now'),
    body: `
      <div class="imp-help">
        <p>${esc(t('import_help'))}</p>
        <button type="button" class="btn sm" id="imp-template">⤓ ${esc(t('download_template'))}</button>
      </div>
      ${optionsHtml}
      <label class="imp-drop" id="imp-drop">
        <input type="file" id="imp-file" accept=".xlsx,.csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,text/csv">
        <span class="imp-drop-ico">⤒</span>
        <strong id="imp-file-name">${esc(t('choose_excel'))}</strong>
        <small>${esc(t('excel_formats'))}</small>
      </label>
      <div id="imp-result"></div>`,
    onOpen: (form) => {
      const submit = $('button[type=submit]', form);
      submit.disabled = true;
      $('#imp-template', form).onclick = () => downloadExcel(template.name, template.headers, template.rows, title, template.lists || {}, [], []);
      const render = async () => {
        if (!rows) return;
        const box = $('#imp-result', form);
        try {
          result = await analyze(rows, form);
        } catch (e) { result = null; submit.disabled = true; box.innerHTML = `<div class="notice danger">${esc(errMsg(e))}</div>`; return; }
        const counts = result.lines.reduce((a, l) => { a[l.status] = (a[l.status] || 0) + 1; return a; }, {});
        const ok = result.lines.filter((l) => l.status !== 'error' && l.status !== 'skip').length;
        submit.disabled = ok === 0;
        submit.textContent = `${t('import_now')} (${ok})`;
        const label = { new: t('imp_new'), update: t('imp_update'), skip: t('imp_skip'), error: t('imp_error') };
        const cls = { new: 'ok', update: 'info', skip: '', error: 'danger' };
        box.innerHTML = `
          <div class="imp-summary">${['new', 'update', 'skip', 'error'].filter((k) => counts[k]).map((k) => `<span class="badge ${cls[k]}">${esc(label[k])}: ${counts[k]}</span>`).join(' ')}
            <span class="muted">${esc(t('imp_total'))}: ${result.lines.length}</span></div>
          ${counts.error ? `<div class="notice danger">${esc(t('imp_errors_note'))}</div>` : ''}
          <div class="table-wrap imp-table"><table><thead><tr><th>#</th>${columns.map((c) => `<th>${esc(c)}</th>`).join('')}<th>${esc(t('status'))}</th></tr></thead><tbody>
          ${result.lines.slice(0, 300).map((l) => `<tr class="imp-${l.status}"><td>${l.line}</td>${l.cells.map((c) => `<td>${esc(c ?? '')}</td>`).join('')}
            <td><span class="badge ${cls[l.status]}">${esc(label[l.status])}</span>${l.msg ? ` <small class="muted">${esc(l.msg)}</small>` : ''}</td></tr>`).join('')}
          </tbody></table></div>
          ${result.lines.length > 300 ? `<p class="hint">${esc(t('imp_more'))} ${result.lines.length - 300}</p>` : ''}`;
      };
      $('#imp-file', form).onchange = async (e) => {
        const file = e.target.files[0];
        if (!file) return;
        $('#imp-file-name', form).textContent = file.name;
        $('#imp-result', form).innerHTML = `<div class="empty">${esc(t('loading'))}</div>`;
        try { rows = await readSpreadsheet(file); } catch (err) { rows = null; submit.disabled = true; $('#imp-result', form).innerHTML = `<div class="notice danger">${esc(errMsg(err))}</div>`; return; }
        render();
      };
      $$('[data-reanalyze]', form).forEach((x) => { x.onchange = render; });
    },
    onSubmit: async () => {
      if (!result) { toast(t('choose_excel'), true); return false; }
      const n = await result.commit();
      await loadRefs();
      toast(`${t('imp_done')}: ${n}`);
      return true;
    },
  });
}

function findHeader(rows, fields, required) {
  const found = mapColumns(rows, fields, required);
  if (!found) throw new Error('NO_HEADER');
  const data = rows.slice(found.headerRow + 1)
    .map((r, i) => ({ r, line: found.headerRow + 2 + i }))
    .filter(({ r }) => r.some((v) => str(v) !== ''));
  return { ...found, data, get: (r, k) => (k in found.map ? r[found.map[k]] : undefined) };
}

// ---------- Items ----------
function importItems() {
  const unitDefault = 'حبة';
  return importDialog({
    title: `${t('upload_excel')} — ${t('items')}`,
    columns: [t('sku'), t('name_ar'), t('category'), t('unit'), t('unit_cost')],
    template: {
      name: 'items_template',
      headers: [t('sku'), t('name_ar'), t('name_en'), t('category'), t('unit'), t('reorder_level'), t('unit_cost')],
      rows: [['C-001', 'إسمنت بورتلاندي', 'Portland cement', 'مواد بناء', 'كيس', 50, 1.25],
        ['R-012', 'حديد تسليح 12 مم', 'Rebar 12mm', 'حديد', 'ربطة', 2, 285]],
      lists: { 4: allUnits().map(([ar]) => ar) },
    },
    analyze: async (rows) => {
      const h = findHeader(rows, ITEM_FIELDS, ['sku']);
      const existing = new Map(state.refs.items.map((i) => [i.sku.toLowerCase(), i]));
      const cats = new Map();
      state.refs.categories.forEach((c) => { cats.set(normalizeHeader(c.name_ar), c); if (c.name_en) cats.set(normalizeHeader(c.name_en), c); });
      const seen = new Map(); const seenNames = new Map();
      const lines = h.data.map(({ r, line }) => {
        const sku = str(h.get(r, 'sku'));
        const name = str(h.get(r, 'name_ar')) || str(h.get(r, 'name_en'));
        const cat = str(h.get(r, 'category'));
        const cost = toNum(h.get(r, 'unit_cost'));
        const reorder = toNum(h.get(r, 'reorder_level'));
        const L = { line, cells: [sku, name, cat, str(h.get(r, 'unit')), str(h.get(r, 'unit_cost'))], sku, data: { name, nameEn: str(h.get(r, 'name_en')), cat, unit: str(h.get(r, 'unit')), cost, reorder } };
        if (!sku) return { ...L, status: 'error', msg: t('imp_no_sku') };
        if (Number.isNaN(cost) || (cost !== null && cost < 0)) return { ...L, status: 'error', msg: `${t('unit_cost')}: ${t('imp_bad_number')}` };
        if (Number.isNaN(reorder) || (reorder !== null && reorder < 0)) return { ...L, status: 'error', msg: `${t('reorder_level')}: ${t('imp_bad_number')}` };
        const ex = existing.get(sku.toLowerCase());
        if (!ex && !name) return { ...L, status: 'error', msg: t('imp_no_name') };
        const dn = name && (!ex || normName(ex.name_ar) !== normName(name)) && dupNameItem(name, ex?.id ?? null);
        if (dn) return { ...L, status: 'error', msg: `${t('dup_name_err')}: ${dn.sku}` };
        const nk = normName(name);
        if (nk && seenNames.has(nk) && seenNames.get(nk) !== sku.toLowerCase()) return { ...L, status: 'error', msg: `${t('dup_name_file')}: ${seenNames.get(nk)}` };
        if (nk) seenNames.set(nk, sku.toLowerCase());
        if (ex && !can('items_edit')) return { ...L, status: 'error', msg: t('imp_no_edit_perm') };
        L.status = ex ? 'update' : 'new';
        L.existing = ex;
        if (cat && !cats.has(normalizeHeader(cat))) L.msg = t('imp_new_category');
        if (seen.has(sku.toLowerCase())) { const prev = seen.get(sku.toLowerCase()); prev.status = 'skip'; prev.msg = t('imp_duplicate'); }
        seen.set(sku.toLowerCase(), L);
        return L;
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          // create missing categories
          const newCats = [...new Set(good.map((l) => l.data.cat).filter((c) => c && !cats.has(normalizeHeader(c))))];
          if (newCats.length) {
            const created = await q(sb.from('categories').insert(newCats.map((c) => ({ name_ar: c }))).select());
            created.forEach((c) => cats.set(normalizeHeader(c.name_ar), c));
          }
          const payload = good.map((l) => {
            const ex = l.existing || {};
            const d = l.data;
            return {
              sku: ex.sku || l.sku,
              name_ar: d.name || ex.name_ar,
              name_en: d.nameEn || ex.name_en || null,
              category_id: d.cat ? cats.get(normalizeHeader(d.cat))?.id ?? null : ex.category_id ?? null,
              unit: d.unit || ex.unit || unitDefault,
              reorder_level: d.reorder ?? ex.reorder_level ?? QTY_LIMIT,
              unit_cost: d.cost,
              active: ex.active ?? true,
            };
          });
          for (let i = 0; i < payload.length; i += 500) {
            await q(sb.rpc('items_import', { p_rows: payload.slice(i, i + 500) }));
          }
          return payload.length;
        },
      };
    },
  });
}

// ---------- Suppliers ----------
const SUPPLIER_FIELDS = {
  name: [...both('name'), ...both('supplier'), 'اسم المورد', 'المورد', 'الشركة', 'اسم الشركة', 'supplier name', 'company', 'company name', 'vendor', 'vendor name'],
  contact_person: [...both('contact_person'), 'المسؤول', 'الشخص المسؤول', 'جهة الاتصال', 'اسم المسؤول', 'contact', 'contact name'],
  phone: [...both('phone'), 'رقم الهاتف', 'الجوال', 'رقم الجوال', 'الموبايل', 'التلفون', 'هاتف', 'mobile', 'tel', 'telephone', 'phone number'],
  email: [...both('email'), 'الايميل', 'البريد', 'البريد الالكتروني', 'e-mail', 'mail'],
  address: [...both('address'), 'العنوان', 'المنطقة', 'address'],
};
const phoneStr = (v) => (typeof v === 'number' ? String(Math.round(v)) : str(v));

function importSuppliers() {
  return importDialog({
    title: `${t('upload_excel')} — ${t('suppliers')}`,
    columns: [t('name'), t('contact_person'), t('phone'), t('email'), t('address')],
    template: {
      name: 'suppliers_template',
      headers: [t('name'), t('contact_person'), t('phone'), t('email'), t('address')],
      rows: [['شركة الخليج لمواد البناء', 'أبو أحمد', '99887766', 'sales@gulf-build.com', 'الشويخ الصناعية'],
        ['مؤسسة النور للحديد', 'م. خالد', '66554433', '', 'الري']],
    },
    analyze: async (rows) => {
      const h = findHeader(rows, SUPPLIER_FIELDS, ['name']);
      const all = await q(sb.from('suppliers').select('*'));
      const byName = new Map(all.map((x) => [normalizeHeader(x.name), x]));
      const seen = new Map();
      const lines = h.data.map(({ r, line }) => {
        const d = {
          name: str(h.get(r, 'name')), contact_person: str(h.get(r, 'contact_person')), phone: phoneStr(h.get(r, 'phone')),
          email: str(h.get(r, 'email')), address: str(h.get(r, 'address')),
        };
        const L = { line, d, cells: [d.name, d.contact_person, d.phone, d.email, d.address] };
        if (!d.name) return { ...L, status: 'error', msg: t('imp_no_supplier_name') };
        if (d.email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(d.email)) return { ...L, status: 'error', msg: t('imp_bad_email') };
        const ex = byName.get(normalizeHeader(d.name));
        L.existing = ex;
        if (ex && !can('suppliers_edit')) return { ...L, status: 'error', msg: t('imp_no_edit_perm') };
        L.status = ex ? 'update' : 'new';
        const key = ex ? `id:${ex.id}` : `n:${normalizeHeader(d.name)}`;
        if (seen.has(key)) {
          // same supplier twice: keep the later row, fill its blanks from the earlier one
          const prev = seen.get(key);
          Object.keys(d).forEach((k) => { if (!d[k] && prev.d[k]) d[k] = prev.d[k]; });
          L.cells = [d.name, d.contact_person, d.phone, d.email, d.address];
          prev.status = 'skip'; prev.msg = `${t('imp_merged')} ${line}`;
        }
        seen.set(key, L);
        return L;
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          // only overwrite fields that have a value in the file
          const merge = (ex, d) => Object.fromEntries(['name', 'contact_person', 'phone', 'email', 'address']
            .map((k) => [k, d[k] || ex?.[k] || null]));
          const fresh = good.filter((l) => !l.existing).map((l) => ({ ...merge(null, l.d), active: true }));
          for (let i = 0; i < fresh.length; i += 500) await q(sb.from('suppliers').insert(fresh.slice(i, i + 500)));
          for (const l of good.filter((x) => x.existing)) {
            await q(sb.from('suppliers').update(merge(l.existing, l.d)).eq('id', l.existing.id));
          }
          return good.length;
        },
      };
    },
  });
}

// ---------- Buildings / plots ----------
const BUILDING_IMPORT_FIELDS = {
  code: [...both('plot_code'), 'رمز البناية', 'كود القسيمة', 'plot', 'code', 'plot code', 'building code'],
  name_ar: [...both('building'), ...both('name_ar'), 'اسم القسيمة', 'اسم البناية', 'البناية', 'الاسم', 'name', 'building name'],
  name_en: [...both('name_en'), 'الاسم بالانجليزي', 'english name'],
  area: [...both('area'), 'المنطقه', 'منطقة', 'area'],
  block: [...both('block'), 'قطعة', 'block'],
  plot_no: [...both('plot_no'), 'رقم القسيمه', 'plot no', 'plot number'],
  client_name: [...both('client_name'), 'المالك', 'العميل', 'اسم المالك', 'owner', 'client'],
  engineer: [...both('engineer'), 'الحارس', 'اسم الحارس', 'حارس البناية', 'guard', 'watchman'],
  guard_phone: [...both('guard_phone'), 'هاتف الحارس', 'جوال الحارس', 'رقم الحارس', 'guard phone'],
  status: [...both('status'), 'status'],
  notes: [...both('notes'), 'ملاحظة', 'note', 'notes'],
  location_url: [...both('plot_location'), 'اللوكيشن', 'لوكيشن', 'الموقع', 'رابط الموقع', 'location', 'map', 'google maps'],
};
function buildingTemplate() {
  return {
    name: 'plots_template',
    headers: [t('plot_code'), t('building'), t('area'), t('block'), t('plot_no'), t('client_name'), t('engineer'), t('guard_phone'), t('status'), t('notes'), t('plot_location')],
    rows: [['Q-125', 'فيلا الخيران', 'الخيران', '3', '125', 'أبو محمد', 'أبو سعد', '99123456', t('bst_active'), '', 'https://maps.app.goo.gl/...'],
      ['Q-88', 'عمارة السالمية', 'السالمية', '10', '88', 'شركة الريان', 'راجو', '66554433', t('bst_planned'), '', '']],
    lists: { 8: B_STATUSES.map((st) => t(`bst_${st}`)) },
  };
}
function parseBuildingStatus(v) {
  const n = normalizeHeader(v);
  if (!n) return null;
  return B_STATUSES.find((st) => st === n || normalizeHeader(dict.ar[`bst_${st}`]) === n || normalizeHeader(dict.en[`bst_${st}`]) === n) || undefined;
}
function importBuildings() {
  return importDialog({
    title: `${t('upload_excel')} — ${t('buildings')}`,
    columns: [t('plot_code'), t('building'), t('area'), t('engineer'), t('guard_phone'), t('status')],
    template: buildingTemplate(),
    analyze: async (rows) => {
      const h = findHeader(rows, BUILDING_IMPORT_FIELDS, ['code']);
      await loadRefs();
      const existing = new Map(state.refs.buildings.map((b) => [b.code.toLowerCase(), b]));
      const KEYS = ['name_ar', 'name_en', 'area', 'block', 'plot_no', 'client_name', 'engineer', 'guard_phone', 'notes', 'location_url'];
      const seen = new Map();
      const lines = h.data.map(({ r, line }) => {
        const code = str(h.get(r, 'code'));
        const d = Object.fromEntries(KEYS.map((k) => [k, k === 'guard_phone' || k === 'block' || k === 'plot_no' ? phoneStr(h.get(r, k)) : str(h.get(r, k))]));
        const stRaw = str(h.get(r, 'status'));
        d.status = parseBuildingStatus(stRaw);
        const L = { line, code, d, cells: [code, d.name_ar, d.area, d.engineer, d.guard_phone, stRaw] };
        if (!code) return { ...L, status: 'error', msg: t('imp_no_plot_code') };
        if (d.status === undefined) return { ...L, status: 'error', msg: `${t('status')}: ${stRaw}` };
        const ex = existing.get(code.toLowerCase());
        if (!ex && !d.name_ar) return { ...L, status: 'error', msg: t('imp_no_name') };
        L.existing = ex;
        if (ex && !can('buildings_edit')) return { ...L, status: 'error', msg: t('imp_no_edit_perm') };
        L.status = ex ? 'update' : 'new';
        if (seen.has(code.toLowerCase())) {
          const prev = seen.get(code.toLowerCase());
          Object.keys(d).forEach((k) => { if (!d[k] && prev.d[k]) d[k] = prev.d[k]; });
          prev.status = 'skip'; prev.msg = `${t('imp_merged')} ${line}`;
        }
        seen.set(code.toLowerCase(), L);
        return L;
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          const fresh = good.filter((l) => !l.existing).map((l) => ({
            code: l.code, ...Object.fromEntries(KEYS.map((k) => [k, l.d[k] || null])), status: l.d.status || 'active', active: true,
          }));
          for (let i = 0; i < fresh.length; i += 200) await q(sb.from('buildings').insert(fresh.slice(i, i + 200)));
          for (const l of good.filter((x) => x.existing)) {
            const upd = Object.fromEntries(KEYS.filter((k) => l.d[k]).map((k) => [k, l.d[k]]));
            if (l.d.status) upd.status = l.d.status;
            if (Object.keys(upd).length) await q(sb.from('buildings').update(upd).eq('id', l.existing.id));
          }
          return good.length;
        },
      };
    },
  });
}

// ---------- Main warehouses ----------
const WAREHOUSE_FIELDS = {
  code: [...both('code'), ...both('wh_code'), 'رمز', 'كود المخزن', 'كود', 'warehouse code', 'code'],
  name_ar: [...both('name_ar'), ...both('warehouse'), 'اسم المخزن', 'الاسم', 'name', 'warehouse name'],
  name_en: [...both('name_en'), 'الاسم بالانجليزي', 'english name'],
  location: [...both('location'), 'العنوان', 'المكان', 'المنطقة', 'address', 'location'],
};
// ---------- Units of a plot (وحدات القسيمة) ----------
const UNIT_FIELDS_XL = {
  unit_no: [...both('unit_no'), 'رقم الوحده', 'الوحدة', 'الوحده', 'رقم', 'unit', 'unit number', 'no'],
  unit_type: [...both('unit_type'), 'النوع', 'نوع الوحده', 'type'],
  floor: [...both('floor'), 'الطابق', 'level'],
  notes: [...both('notes'), 'ملاحظه', 'ملاحظة', 'note'],
};
const unitTypeOf = (v) => {
  const n = normalizeHeader(str(v));
  if (!n) return '';
  return UNIT_TYPES.find((x) => [x, dict.ar[`ut_${x}`], dict.en[`ut_${x}`]].some((l) => normalizeHeader(l) === n))
    ?? (state.refs.utypes ?? []).find((x) => normalizeHeader(x.name_ar) === n)?.name_ar ?? null;
};
function unitsTemplate(b) {
  const units = state.refs.bunits.filter((u) => u.building_id === b.id);
  return {
    name: `units_${b.code}`,
    headers: [t('unit_no'), t('unit_type'), t('floor'), t('notes')],
    rows: units.length ? units.map((u) => [u.unit_no, utLabel(u.unit_type), u.floor ?? '', u.notes ?? ''])
      : [['1', t('ut_apartment'), t('ground_floor'), ''], ['2', t('ut_shop'), t('ground_floor'), ''], ['3', t('ut_office'), '1', '']],
    lists: { 1: allUnitTypes().map(utLabel) },
  };
}
function importUnits(b) {
  return importDialog({
    title: `${t('upload_template')} — ${t('bunits')} · ${nm(b)}`,
    columns: [t('unit_no'), t('unit_type'), t('floor'), t('notes')],
    template: unitsTemplate(b),
    analyze: async (rows) => {
      const h = findHeader(rows, UNIT_FIELDS_XL, ['unit_no']);
      await loadRefs();
      // الوحدة تُعرَّف برقمها + دورها: نفس الرقم في دورين مختلفين = وحدتان مختلفتان
      const ukey = (no, floor) => `${String(no ?? '').trim().toLowerCase()}|${normalizeHeader(String(floor ?? ''))}`;
      const existing = new Map(state.refs.bunits.filter((u) => u.building_id === b.id).map((u) => [ukey(u.unit_no, u.floor), u]));
      const seen = new Map();
      const lines = h.data.map(({ r, line }) => {
        const no = phoneStr(h.get(r, 'unit_no'));
        const typeRaw = str(h.get(r, 'unit_type'));
        const type = unitTypeOf(typeRaw);
        const d = { unit_type: type || '', floor: phoneStr(h.get(r, 'floor')), notes: str(h.get(r, 'notes')) };
        const L = { line, no, d, cells: [no, type ? utLabel(type) : typeRaw, d.floor, d.notes] };
        if (!no) return { ...L, status: 'error', msg: t('imp_no_unit_no') };
        if (type === null) return { ...L, status: 'error', msg: `${t('imp_bad_unit_type')}: ${allUnitTypes().map(utLabel).join('، ')}` };
        const key = ukey(no, d.floor);
        L.existing = existing.get(key);
        if (L.existing && !can('units_edit')) return { ...L, status: 'error', msg: t('imp_no_edit_perm') };
        L.status = L.existing ? 'update' : 'new';
        if (seen.has(key)) {
          const prev = seen.get(key);
          Object.keys(d).forEach((k) => { if (!d[k] && prev.d[k]) d[k] = prev.d[k]; });
          prev.status = 'skip'; prev.msg = `${t('imp_merged')} ${line}`;
        }
        seen.set(key, L);
        return L;
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          const fresh = good.filter((l) => !l.existing).map((l) => ({
            building_id: b.id, unit_no: l.no, unit_type: l.d.unit_type || 'apartment', floor: l.d.floor || null, notes: l.d.notes || null,
          }));
          if (fresh.length) await q(sb.from('building_units').insert(fresh));
          for (const l of good.filter((x) => x.existing)) {
            const upd = Object.fromEntries(Object.entries(l.d).filter(([, v]) => v));
            if (Object.keys(upd).length) await q(sb.from('building_units').update(upd).eq('id', l.existing.id));
          }
          return good.length;
        },
      };
    },
  });
}

function importWarehouses() {
  return importDialog({
    title: `${t('upload_excel')} — ${t('warehouses')}`,
    columns: [t('code'), t('name_ar'), t('name_en'), t('location')],
    template: {
      name: 'warehouses_template',
      headers: [t('code'), t('name_ar'), t('name_en'), t('location')],
      rows: [['W1', 'المخزن الرئيسي', 'Main warehouse', 'الشويخ الصناعية'], ['W2', 'مخزن الجهراء', 'Jahra store', 'الجهراء']],
    },
    analyze: async (rows) => {
      const h = findHeader(rows, WAREHOUSE_FIELDS, ['code']);
      await loadRefs();
      const existing = new Map(state.refs.warehouses.map((w) => [w.code.toLowerCase(), w]));
      const seen = new Map();
      const lines = h.data.map(({ r, line }) => {
        const code = phoneStr(h.get(r, 'code'));
        const d = { name_ar: str(h.get(r, 'name_ar')), name_en: str(h.get(r, 'name_en')), location: str(h.get(r, 'location')) };
        const L = { line, code, d, cells: [code, d.name_ar, d.name_en, d.location] };
        if (!code) return { ...L, status: 'error', msg: t('imp_no_wh_code') };
        const ex = existing.get(code.toLowerCase());
        if (ex && ex.kind === 'site') return { ...L, status: 'error', msg: t('imp_site_wh') };
        if (!ex && !d.name_ar) return { ...L, status: 'error', msg: t('imp_no_name') };
        L.existing = ex;
        if (ex && !can('warehouses_edit')) return { ...L, status: 'error', msg: t('imp_no_edit_perm') };
        L.status = ex ? 'update' : 'new';
        const key = code.toLowerCase();
        if (seen.has(key)) {
          const prev = seen.get(key);
          Object.keys(d).forEach((k) => { if (!d[k] && prev.d[k]) d[k] = prev.d[k]; });
          prev.status = 'skip'; prev.msg = `${t('imp_merged')} ${line}`;
        }
        seen.set(key, L);
        return L;
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          const fresh = good.filter((l) => !l.existing).map((l) => ({
            code: l.code, name_ar: l.d.name_ar, name_en: l.d.name_en || null, location: l.d.location || null, kind: 'main', active: true,
          }));
          if (fresh.length) await q(sb.from('warehouses').insert(fresh));
          for (const l of good.filter((x) => x.existing)) {
            const upd = Object.fromEntries(Object.entries(l.d).filter(([, v]) => v));
            if (Object.keys(upd).length) await q(sb.from('warehouses').update(upd).eq('id', l.existing.id));
          }
          return good.length;
        },
      };
    },
  });
}

// ---------- Stock (opening balances / stock count / additions) ----------
function resolveWarehouse(value) {
  const v = str(value);
  if (!v) return null;
  const n = normalizeHeader(v);
  const W = state.refs.warehouses;
  return W.find((w) => w.code.toLowerCase() === v.toLowerCase())
    || W.find((w) => w.code.toLowerCase() === `site-${v.toLowerCase()}`)
    || W.find((w) => w.id === state.refs.buildings.find((b) => b.code.toLowerCase() === v.toLowerCase())?.warehouse_id)
    || W.find((w) => normalizeHeader(w.name_ar) === n || (w.name_en && normalizeHeader(w.name_en) === n))
    || W.find((w) => normalizeHeader(whLabel(w)) === n)
    || null;
}

function importStock() {
  const firstMain = state.refs.warehouses.find((w) => w.kind !== 'site' && w.active);
  const firstSite = state.refs.buildings[0];
  return importDialog({
    title: `${t('upload_excel')} — ${t('stock')}`,
    columns: [t('sku'), t('item'), t('warehouse'), t('imp_current'), t('quantity'), t('imp_change')],
    template: {
      name: 'stock_template',
      headers: [t('sku'), t('wh_code'), t('quantity'), t('unit_cost'), t('name_ar')],
      rows: [['C-001', firstMain?.code ?? 'W1', 500, 1.25, 'إسمنت بورتلاندي'],
        ['R-012', firstSite?.code ?? (firstMain?.code ?? 'W1'), 3.5, 285, 'حديد تسليح 12 مم']],
    },
    optionsHtml: `<div class="form-grid">
        <label class="field"><span>${esc(t('imp_mode'))}</span><select name="mode" data-reanalyze>
          ${can('move_adjust') ? `<option value="set">${esc(t('imp_mode_set'))}</option>` : ''}${can('move_in') ? `<option value="add">${esc(t('imp_mode_add'))}</option>` : ''}</select></label>
        <label class="field"><span>${esc(t('imp_default_wh'))}</span><select name="defwh" data-reanalyze>${whOptions({ empty: '—', selected: firstMain?.id })}</select></label>
      </div>`,
    analyze: async (rows, form) => {
      const h = findHeader(rows, STOCK_FIELDS, ['sku', 'quantity']);
      const mode = form.mode.value;
      const defWh = state.refs.warehouses.find((w) => String(w.id) === form.defwh.value) || null;
      const items = new Map(state.refs.items.map((i) => [i.sku.toLowerCase(), i]));
      const stockRows = await q(sb.from('stock').select('item_id, warehouse_id, quantity'));
      const bal = new Map(stockRows.map((s2) => [`${s2.item_id}:${s2.warehouse_id}`, Number(s2.quantity)]));
      const groups = new Map();
      const lines = h.data.map(({ r, line }) => {
        const sku = str(h.get(r, 'sku'));
        const qty = toNum(h.get(r, 'quantity'));
        const cost = toNum(h.get(r, 'unit_cost'));
        const name = str(h.get(r, 'name_ar'));
        const whRaw = h.get(r, 'warehouse');
        const wh = 'warehouse' in h.map && str(whRaw) ? resolveWarehouse(whRaw) : defWh;
        const item = items.get(sku.toLowerCase());
        const L = { line, sku, qty, cost, name, item, wh, cells: [sku, item ? nm(item) : name, wh ? whLabel(wh) : str(whRaw), '', str(h.get(r, 'quantity')), ''] };
        if (!sku) return { ...L, status: 'error', msg: t('imp_no_sku') };
        if (!item && !(name && can('items'))) return { ...L, status: 'error', msg: t('imp_unknown_item') };
        if (!wh) return { ...L, status: 'error', msg: str(whRaw) ? `${t('imp_unknown_wh')}: ${str(whRaw)}` : t('imp_no_wh') };
        if (qty === null || Number.isNaN(qty)) return { ...L, status: 'error', msg: `${t('quantity')}: ${t('imp_bad_number')}` };
        if (mode === 'set' && qty < 0) return { ...L, status: 'error', msg: t('imp_negative') };
        if (mode === 'add' && qty <= 0) return { ...L, status: 'error', msg: t('imp_positive') };
        if (cost !== null && (Number.isNaN(cost) || cost < 0)) return { ...L, status: 'error', msg: `${t('unit_cost')}: ${t('imp_bad_number')}` };
        const key = `${sku.toLowerCase()}:${wh.id}`;
        const g = groups.get(key);
        if (g && mode === 'set') { g.status = 'skip'; g.msg = t('imp_duplicate'); }
        L.key = key;
        groups.set(key, L);
        return L;
      });
      // compute balances and changes
      const addSum = new Map();
      lines.forEach((L) => {
        if (L.status === 'error' || L.status === 'skip') return;
        const cur = L.item ? (bal.get(`${L.item.id}:${L.wh.id}`) ?? 0) : 0;
        let target; let change;
        if (mode === 'set') { target = L.qty; change = target - cur; } else {
          const prev = addSum.get(L.key) ?? cur; target = prev + L.qty; change = L.qty; addSum.set(L.key, target);
        }
        L.change = Math.round(change * 1000) / 1000;
        L.cells[3] = num(cur, 3);
        L.cells[4] = num(target, 3);
        L.cells[5] = `${L.change > 0 ? '+' : ''}${num(L.change, 3)}`;
        if (L.change === 0) { L.status = 'skip'; L.msg = t('imp_no_change'); } else {
          L.status = L.item ? 'update' : 'new';
          if (!L.item) L.msg = t('imp_new_item');
        }
      });
      return {
        lines,
        commit: async () => {
          const good = lines.filter((l) => l.status === 'new' || l.status === 'update');
          // create unknown items that have a name
          const toCreate = [...new Map(good.filter((l) => !l.item).map((l) => [l.sku.toLowerCase(), l])).values()];
          if (toCreate.length) {
            const created = await q(sb.from('items').insert(toCreate.map((l) => ({
              sku: l.sku, name_ar: l.name, unit: 'حبة', unit_cost: l.cost ?? 0,
            }))).select(ITEM_COLS));
            created.forEach((it) => items.set(it.sku.toLowerCase(), it));
          }
          // counting the stock: the file's cost becomes the item cost. Adding stock: it goes into the average with the movement
          if (mode === 'set' && can('items_edit')) {
            const costs = new Map(good.filter((l) => l.cost !== null && l.item).map((l) => [l.item.id, l.cost]));
            for (const [id, cost] of costs) await q(sb.from('items').update({ unit_cost: cost }).eq('id', id));
          }
          const uid = state.session.user.id;
          const note = `${t('excel_import_note')} — ${today()}`;
          const moves = good.map((l) => ({
            movement_type: mode === 'set' ? 'adjustment' : 'receipt',
            item_id: (l.item || items.get(l.sku.toLowerCase())).id,
            warehouse_id: l.wh.id,
            quantity: l.change,
            unit_cost: l.cost,
            ref_type: 'excel', note, created_by: uid,
          }));
          for (let i = 0; i < moves.length; i += 300) await q(sb.from('stock_movements').insert(moves.slice(i, i + 300)));
          return moves.length;
        },
      };
    },
  });
}

// =====================================================================
//  المطلوب مني اليوم: only what waits for this account, by its permissions and its plots
//  (the database already limits the rows to the account's plots)
// =====================================================================
const TASK_KINDS = ['approve', 'price', 'final', 'send', 'receive', 'pay', 'rfq', 'draft', 'watch'];
const TASK_ICO = {
  approve: '<circle cx="12" cy="12" r="9"/><path d="m8 12.5 2.7 2.7L16 9.5"/>',
  price: '<path d="M20.6 13.4 13.4 20.6a2 2 0 0 1-2.8 0L3 13V3h10l7.6 7.6a2 2 0 0 1 0 2.8Z"/><circle cx="7.5" cy="7.5" r="1.3"/>',
  final: '<path d="M6 3h9l4 4v14H6z"/><path d="M15 3v4h4M9 14l2.2 2.2L15.5 12"/>',
  send: '<path d="M21 3 10 14M21 3l-7 18-4-7-7-4 18-7Z"/>',
  receive: '<path d="M21 8 12 3 3 8v8l9 5 9-5V8Z"/><path d="m3 8 9 5 9-5M12 13v8"/>',
  pay: '<rect x="2.5" y="5" width="19" height="14" rx="2.5"/><path d="M2.5 10h19M6 15h4"/>',
  rfq: '<path d="M4 5h16v11H9l-5 4V5Z"/><path d="M8 9h8M8 12h5"/>',
  draft: '<path d="M4 20h4L19 9l-4-4L4 16v4Z"/><path d="m13 7 4 4"/>',
  watch: '<path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12Z"/><circle cx="12" cy="12" r="3"/>',
};
const taskIco = (k) => `<span class="tk-ico" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${TASK_ICO[k]}</svg></span>`;
const PR_KINDS = ['contracting', 'maintenance'];
const canPayAny = () => canDoc('contracting', 'pay') || canDoc('maintenance', 'pay');
const canPoTasks = () => canView('orders') && ['approve', 'po', 'receive'].some((k) => can(k));
// accounts that can have something waiting: an approval step, purchase order work, quotations, or their own drafts
const hasTasks = () => canPoTasks() || (canPayAny() && canReadPo()) || can('pr_store')
  || PR_KINDS.some((k) => myInbox(k).length || canT(k, 'rfq') || canT(k, 'pr'));
const PAY_SOON_DAYS = 3;      // same as the payment reminder
const TASK_LATE_DAYS = 3;     // a step waiting this long is marked
const daysTo = (d) => Math.round((new Date(d) - new Date(today())) / 86400000);

// The admin can do every step, so a step that an employee already holds is not the admin's own:
// maintenance work is left to that employee, and a contracting request is shown only to follow it, with the employee's name.
// Only someone who covers every plot counts: what no one else can see must stay on the admin's page.
const CONTR_STEP = { submitted: 'price', returned: 'price', priced: 'gm', gm_approved: 'finance', fin_approved: 'price_final' };
const MAINT_STEP = { submitted: 'mprice', returned: 'mprice', priced: 'mprop', prop_approved: 'mgm', gm_approved: 'mfinance', fin_approved: 'mprice_final' };
// While someone is away their deputy holds the step instead, whoever the deputy is; the absent account only follows it.
async function stepHolders() {
  const me = state.profile.id;
  if (!isAdmin()) return (k) => { const d = depOf(me, k); return d ? [d.deputy_name] : []; };
  const staff = (await q(sb.from('profiles').select('id, full_name, role, perms, building_ids').eq('active', true).neq('role', 'admin'))).filter((u) => !u.building_ids?.length);
  return (...keys) => (depFor(me, keys[0]) ? [] : staff.filter((u) => !depOf(u.id, keys[0]) && keys.every((k) => perms.eff(u.role, u.perms, k) || depFor(u.id, k)))
    .map((u) => { const d = !perms.eff(u.role, u.perms, keys[0]) && depFor(u.id, keys[0]); return d ? `${u.full_name} (${behalfText(d.principal_name)})` : u.full_name; }));
}

// Statuses that wait for this account itself: the ones it can act on, without the steps another employee holds
const ownInbox = (kind, holders) => myInbox(kind).filter((x) => !holders((kind === 'maintenance' ? MAINT_STEP : CONTR_STEP)[x]).length);

async function loadTasks() {
  const uid = state.session.user.id;
  const holders = await stepHolders();
  const held = (...keys) => holders(...keys).length > 0;
  const step = { submitted: 'price', returned: 'price', priced: 'approve', prop_approved: 'approve', gm_approved: 'approve', fin_approved: 'final' };
  const place = (r) => [r.warehouses ? whLabel(r.warehouses) : '', r.unit_id ? unitLabel(unitById(r.unit_id)) : ''].filter(Boolean).join(' · ');
  const inboxOf = (kind) => {
    const st = myInbox(kind).filter((x) => kind !== 'maintenance' || !isAdmin() || !held(MAINT_STEP[x]));
    if (!st.length) return [];
    const x = sb.from('purchase_requests').select(`${PR_SELECT}, purchase_request_lines(quantity,unit_price), purchase_request_events(id,from_status,to_status,created_at)`).in('status', st);
    return q(kind === 'maintenance' ? x.eq('request_type', 'maintenance') : x.or('request_type.is.null,request_type.neq.maintenance'));
  };
  const poAct = canPoTasks(); const poPay = canPayAny() && canReadPo();
  const poRows = () => qAll(() => {
    const x = sb.from('purchase_orders').select('id, number, status, order_date, created_at, received_at, request_id, request_type, warehouse_id, unit_id, discount, paid, paid_amount, payment_method, due_date, suppliers(name), warehouses(code,name_ar,name_en,kind), purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))').order('id');
    return poPay ? x.neq('status', 'cancelled') : x.in('status', ['draft', 'approved', 'sent', 'partially_received']);
  });
  const rfqKinds = canView('rfq') ? PR_KINDS.filter((k) => canT(k, 'rfq') && !(k === 'maintenance' && held('mrfq'))) : [];
  const [prsC, prsM, drafts, pos, rfqs] = await Promise.all([
    inboxOf('contracting'), inboxOf('maintenance'),
    q(sb.from('purchase_requests').select('id, number, status, created_at, needed_by, request_type, warehouse_id, unit_id, warehouses(code,name_ar,name_en,kind), purchase_request_lines(id)').eq('status', 'draft').eq('requested_by', uid)),
    poAct || poPay ? poRows() : [],
    rfqKinds.length ? q(sb.from('rfqs').select('id, number, created_at, needed_by, request_type, warehouse_id, unit_id, warehouses(code,name_ar,name_en,kind), creator:profiles!rfqs_created_by_fkey(full_name), rfq_suppliers(id, sent_at, quoted_at)').eq('status', 'open')) : [],
  ]);
  const tasks = [];
  const add = (kind, r, o) => tasks.push({ kind, id: r.id, number: r.number, rt: r.request_type, place: place(r), level: 0, ...o });

  [...prsC, ...prsM].forEach((r) => {
    // since when it is at this step (reminders and edits do not change the step)
    const ev = r.purchase_request_events.filter((e) => e.to_status === r.status && e.from_status !== e.to_status).sort((a, b) => b.id - a.id)[0];
    const since = ev?.created_at ?? r.created_at;
    const total = prTotal(r.purchase_request_lines);
    const need = r.needed_by ? daysTo(r.needed_by) : null;
    const waited = Math.floor((Date.now() - new Date(since)) / 86400000);
    const key = (isMaint(r.request_type) ? MAINT_STEP : CONTR_STEP)[r.status];
    const others = isMaint(r.request_type) && isAdmin() ? [] : holders(key);
    const stand = (isAdmin() || !perms.eff(state.profile.role, state.profile.perms, key)) && depFor(uid, key);
    const wait = others.length ? `${prStatusTxt(r.status, r.request_type)}: ${others.join(t('tk_or'))}` : '';
    add(wait ? 'watch' : step[r.status], r, { href: prPath(r.request_type, r.id), act: wait ? '' : 'panel', wait, behalf: stand ? stand.principal_name : '', since, need: r.needed_by, needIn: need, who: r.requester?.full_name, supplier: r.suppliers?.name,
      amount: total ? total - Number(r.discount || 0) : null, lines: r.purchase_request_lines.length,
      note: r.status === 'returned' ? `${t('pst_returned')}${r.last_comment ? `: ${r.last_comment}` : ''}` : '',
      level: need != null && need < 0 ? 2 : (need === 0 || waited >= TASK_LATE_DAYS) ? 1 : 0 });
  });

  let later = [];
  pos.forEach((o) => {
    const s = o.status; const base = { href: `#/orders/${o.id}`, supplier: o.suppliers?.name, since: o.created_at, lines: o.purchase_order_lines.length };
    // an order made from a maintenance request goes with whoever gives its final approval, and paying it with whoever records maintenance payments
    const theirs = (k) => o.request_id && isMaint(o.request_type) && held('mprice_final') && held(k, 'view_orders');
    if (poAct) {
      if (s === 'draft' && can('approve')) add('approve', o, { ...base, amount: poNet(o), direct: true });
      else if (s === 'approved' && can('po')) { if (!theirs('po')) add('send', o, base); }
      else if (['approved', 'sent', 'partially_received'].includes(s) && can('receive') && !theirs('receive')) add('receive', o, { ...base, act: 'receive_all', note: s === 'partially_received' ? t('st_partially_received') : '' });
    }
    // paying: goods arrived, or the due date is near. A payment due later is only counted
    if (!poPay || !canDoc(o.request_type, 'pay') || s === 'draft') return;
    if (isMaint(o.request_type) && held('mpay', 'view_orders')) return;
    const left = poBal(o);
    if (left < 0.0005) return;
    const due = o.due_date ? daysTo(o.due_date) : null;
    const arrived = ['partially_received', 'received'].includes(s);
    // accounts without the orders page pay from the request page
    const href = canView('orders') ? base.href : o.request_id && (canOpen('requests') || canOpen('mrequests')) ? prPath(o.request_type, o.request_id) : null;
    if (!href) return;
    if (due != null && due > PAY_SOON_DAYS) { later.push({ due: o.due_date, left }); return; }
    if (due == null && !arrived) return;
    add('pay', o, { ...base, href, act: 'payment', amount: left, since: o.received_at ?? o.created_at, due: o.due_date, dueIn: due, note: o.paid ? t('pay_left') : '', level: due != null && due < 0 ? 2 : due != null ? 1 : 0 });
  });

  rfqs.filter((r) => rfqKinds.includes(prKind(r.request_type))).forEach((r) => {
    const sup = r.rfq_suppliers; const got = sup.filter((x) => x.quoted_at).length;
    const over = r.needed_by && daysTo(r.needed_by) <= 0;
    const unsent = !sup.some((x) => x.sent_at || x.quoted_at);
    const ready = got > 0 && (got === sup.length || over) && !(isMaint(r.request_type) && mpriceHidden());
    if (unsent || ready) add('rfq', r, { href: `#/rfq/${r.id}`, who: r.creator?.full_name, since: r.created_at, ready, note: ready ? srFill('tk_quotes', { n: num(got, 0), m: num(sup.length, 0) }) : t('tk_rfq_unsent') });
  });
  drafts.forEach((r) => add('draft', r, { href: prPath(r.request_type, r.id), since: r.created_at, lines: r.purchase_request_lines.length }));

  tasks.sort((a, b) => b.level - a.level || new Date(a.since) - new Date(b.since));
  later = later.sort((a, b) => a.due.localeCompare(b.due));
  showTaskCount(tasks.filter((x) => x.kind !== 'watch').length);
  return { tasks, later };
}

// the number beside the page in the side menu
let taskCountAt = 0;
function showTaskCount(n) {
  taskCountAt = Date.now();
  const c = $('#tk-count');
  if (c) { c.hidden = !n; c.textContent = n > 99 ? '99+' : num(n, 0); }
}
function refreshTaskCount(force = false) {
  if (!hasTasks() || (!force && Date.now() - taskCountAt < 20000)) return;
  taskCountAt = Date.now();
  loadTasks().catch(() => { /* the page itself shows the error */ });
}
// something new arrived: update the open page (unless a window is open over it) or the number only
function tasksChanged() {
  if (state.page === 'mytasks' && !$('.modal-back')) pageMyTasks($('#content')).catch(() => {});
  else refreshTaskCount(true);
}
// A task opens its page at the step itself: the receiving / payment window, or the approval box
function runTaskAct(el) {
  const a = state.taskAct;
  state.taskAct = null;
  if (!a || a.href !== location.hash) return;
  if (a.act === 'panel') $('.action-panel', el)?.scrollIntoView({ block: 'center' });
  else $(`[data-act="${a.act}"]`, el)?.click();
}

const countText = (key, n) => { const [one, two, few, many] = t(key).split('|'); return n === 1 ? one : n === 2 ? two : `${num(n, 0)} ${n % 100 >= 3 && n % 100 <= 10 ? few : many}`; };
function taskCard(x) {
  const when = x.kind === 'pay' && x.due ? { cls: x.dueIn <= 0 ? 'danger' : 'warn', txt: x.dueIn < 0 ? `${t('due_late')} · ${dt(x.due)}` : x.dueIn === 0 ? t('tk_due_today') : `${t('due_date')}: ${dt(x.due)}` }
    : x.need && x.needIn <= 0 ? { cls: 'danger', txt: x.needIn === 0 ? t('tk_need_today') : `${t('tk_need_late')} · ${dt(x.need)}` }
      : { cls: x.level ? 'warn' : '', txt: `${t(x.kind === 'pay' ? 'tk_arrived' : x.kind === 'draft' ? 'tk_started' : ['receive', 'send', 'rfq'].includes(x.kind) ? 'tk_created' : x.kind === 'watch' ? 'tk_there' : 'tk_waiting')} ${timeAgo(x.since)}` };
  const doc = ['send', 'receive', 'pay'].includes(x.kind) || x.direct ? 'po_doc' : x.kind === 'rfq' ? 'rfq_doc' : 'request_doc';
  const info = [x.supplier && ['supplier', x.supplier], x.who && ['requested_by', x.who], x.lines && ['lines', num(x.lines, 0)]].filter(Boolean);
  return `<a class="tk-card tk-${x.kind} lv-${x.level}" href="${esc(x.href)}" data-act-open="${esc(x.act ?? '')}">
    ${taskIco(x.kind)}
    <div class="tk-main">
      <div class="tk-title"><strong>${esc(t(doc))} <bdi>${esc(x.number)}</bdi></strong>${rtBadge(x.rt)}${x.behalf ? `<span class="badge dep">${esc(behalfText(x.behalf))}</span>` : ''}<span class="badge ${when.cls}">${esc(when.txt)}</span></div>
      ${x.place ? `<div class="tk-place">${esc(x.place)}</div>` : ''}
      <div class="tk-info">${info.map(([k, v]) => `<span>${esc(t(k))}: <b>${esc(v)}</b></span>`).join('')}</div>
      ${x.wait ? `<div class="tk-note">${esc(x.wait)}</div>` : ''}
      ${x.note ? `<div class="tk-note">${esc(x.note)}</div>` : ''}
    </div>
    <div class="tk-end">${x.amount != null ? `<span class="tk-amount">${esc(money(x.amount))}</span>` : ''}
      <span class="btn ${x.kind === 'watch' ? '' : 'primary'}">${esc(t(x.kind === 'rfq' && x.ready ? 'tk_do_rfq_pick' : `tk_do_${x.kind}`))}</span></div></a>`;
}

// "you stand in for …" / "… stands in for you", now or soon
function depBanners() {
  const me = state.session.user.id;
  return (state.deps ?? []).filter((d) => d.steps.length && d.to_date >= today() && [d.deputy_id, d.principal_id].includes(me)).map((d) => {
    const mine = d.deputy_id === me; const now = depNow(d);
    return `<div class="dep-banner ${now ? '' : 'soon'}"><span class="dep-ico" aria-hidden="true">${DEP_ICO}</span><div>
      <strong>${esc(srFill(mine ? (now ? 'dep_you_for' : 'dep_you_for_soon') : (now ? 'dep_for_you' : 'dep_for_you_soon'), { p: mine ? d.principal_name : d.deputy_name }))}</strong>
      <small>${esc(depSpan(d))}</small><small>${esc(depStepsText(d.steps))}</small></div></div>`;
  }).join('');
}

async function pageMyTasks(el) {
  const { tasks, later } = await loadTasks();
  if (state.page !== 'mytasks') return;   // moved to another page meanwhile
  const mine = tasks.filter((x) => x.kind !== 'watch').length;   // the followed requests wait for someone else
  const kinds = TASK_KINDS.filter((k) => tasks.some((x) => x.kind === k));
  if (!kinds.includes(state.taskKind)) state.taskKind = null;
  const shortcuts = ['requests', 'mrequests', 'orders', 'buildings'].filter(canView);
  const draw = () => {
    const shown = state.taskKind ? [state.taskKind] : kinds;
    el.innerHTML = `<div class="tk">
      <section class="tk-hero">
        <div><small>${esc(heroDay())}</small>
          <h1>${esc(greeting())}${state.lang === 'ar' ? '،' : ','} ${esc(state.profile.full_name || '')}</h1>
          <p>${esc(mine ? countText('tk_count', mine) : t('tk_none'))}</p></div>
        <div class="tk-total ${mine ? '' : 'done'}" aria-hidden="true">${mine ? num(mine, 0) : '✓'}</div>
        ${SADU}
      </section>
      ${depBanners()}
      ${kinds.length > 1 ? `<div class="tk-tiles">${kinds.map((k) => `<button class="tk-tile tk-${k} ${state.taskKind === k ? 'on' : ''}" data-kind="${k}" aria-pressed="${state.taskKind === k}">
        ${taskIco(k)}<b>${num(tasks.filter((x) => x.kind === k).length, 0)}</b><span>${esc(t(`tk_${k}`))}</span></button>`).join('')}</div>` : ''}
      ${state.taskKind ? `<button class="btn sm tk-all" data-kind="">${esc(t('tk_show_all'))}</button>` : ''}
      ${shown.map((k) => `<section class="tk-group tk-${k}"><h2>${esc(t(`tk_${k}_title`))}</h2>${k === 'pay' && tasks.filter((x) => x.kind === k).length > 1 ? `<button class="btn sm bp-open" data-batch-pay>💳 ${esc(t('bp_btn'))}</button>` : ''}${tasks.filter((x) => x.kind === k).map(taskCard).join('')}</section>`).join('')}
      ${tasks.length ? '' : `<div class="card tk-empty"><span>✓</span><h2>${esc(t('tk_none'))}</h2><p>${esc(t('tk_none_sub'))}</p>
        ${shortcuts.length ? `<div class="btn-row">${shortcuts.map((k) => `<a class="btn" href="#/${k}">${esc(t(k))}</a>`).join('')}</div>` : ''}</div>`}
      ${later.length ? `<p class="tk-later">💳 ${esc(srFill('tk_later', { n: countText('tk_pays', later.length), d: dt(later[0].due) }))}</p>` : ''}
    </div>`;
  };
  draw();
  el.onclick = (e) => {
    if (state.page !== 'mytasks') return;
    if (e.target.closest('[data-batch-pay]')) { batchPayDialog().then((ok) => ok && pageMyTasks(el)).catch((err) => toast(errMsg(err), true)); return; }
    const b = e.target.closest('[data-kind]');
    if (b) { state.taskKind = b.dataset.kind && b.dataset.kind !== state.taskKind ? b.dataset.kind : null; draw(); return; }
    const a = e.target.closest('[data-act-open]');
    if (a && !e.ctrlKey && !e.metaKey) state.taskAct = a.dataset.actOpen ? { href: a.getAttribute('href'), act: a.dataset.actOpen } : null;
  };
}

// =====================================================================
//  Dashboard
// =====================================================================
const DASH_ICO = {
  items: '<path d="M21 8 12 3 3 8v8l9 5 9-5V8Z"/><path d="m3 8 9 5 9-5M12 13v8"/>',
  value: '<rect x="2.5" y="6" width="19" height="13" rx="2.5"/><circle cx="12" cy="12.5" r="2.8"/><path d="M6 9.5v.01M18 15.5v.01"/>',
  low: '<path d="M12 4 2.8 19.5h18.4L12 4Z"/><path d="M12 10v4M12 17v.01"/>',
  po: '<path d="M6 3h9l4 4v14H6z"/><path d="M15 3v4h4M9 12h7M9 16h5"/>',
  pr: '<rect x="4" y="4" width="16" height="17" rx="2.5"/><path d="M9 3v3h6V3M8.5 13l2.5 2.5 4.5-5"/>',
  sites: '<path d="M4 21V9l8-5 8 5v12"/><path d="M9 21v-6h6v6M2.5 21h19"/>',
};
const dashIco = (k) => `<span class="kpi-ico" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">${DASH_ICO[k]}</svg></span>`;

// Horizontal ranked bars: [{ label, v, tip, href }]
function dashBars(rows, { empty = t('no_data'), fmt = money } = {}) {
  if (!rows.length || rows.every((r) => !r.v)) return `<div class="empty">${esc(empty)}</div>`;
  const max = Math.max(1, ...rows.map((r) => Math.abs(r.v)));
  return `<div class="dv-bars">${rows.map((r, i) => {
    const tag = r.href ? 'a' : 'div';
    return `<${tag} class="dv-row${r.muted ? ' muted' : ''}${r.cls ? ` ${r.cls}` : ''}" ${r.href ? `href="${esc(r.href)}"` : ''} data-tip="${esc(r.tip || `${r.label}: ${fmt(r.v)}`)}" style="--i:${i}">
      <span class="dv-lbl" title="${esc(r.label)}">${esc(r.label)}</span>
      <span class="dv-track"><i style="width:${Math.max(1.5, (Math.abs(r.v) / max) * 100)}%"></i></span>
      <span class="dv-val">${esc(fmt(r.v))}</span></${tag}>`;
  }).join('')}</div>`;
}

// Donut chart: [{ label, n, color }]
function dashDonut(parts, center, centerSub) {
  const total = parts.reduce((s, p) => s + p.n, 0);
  const R = 42, C = 2 * Math.PI * R, gap = parts.filter((p) => p.n).length > 1 ? 2.2 : 0;
  let off = 0;
  const segs = total ? parts.filter((p) => p.n).map((p) => {
    const len = (p.n / total) * C;
    const s = `<circle r="${R}" cx="60" cy="60" fill="none" stroke="${p.color}" stroke-width="14" stroke-dasharray="${Math.max(0.01, len - gap)} ${C}" stroke-dashoffset="${-off}" data-tip="${esc(`${p.label}: ${num(p.n, 0)} (${Math.round((p.n / total) * 100)}%)`)}"/>`;
    off += len;
    return s;
  }).join('') : '';
  return `<div class="dv-donut">
    <div class="dv-ring"><svg viewBox="0 0 120 120"><circle r="${R}" cx="60" cy="60" fill="none" class="dv-ring-bg" stroke-width="14"/><g transform="rotate(-90 60 60)">${segs}</g></svg>
      <div class="dv-center"><b>${num(center, 0)}</b><small>${esc(centerSub)}</small></div></div>
    <ul class="dv-legend">${parts.map((p) => `<li data-tip="${esc(`${p.label}: ${num(p.n, 0)}`)}"><i style="background:${p.color}"></i><span>${esc(p.label)}</span><b>${num(p.n, 0)}</b><small>${total ? Math.round((p.n / total) * 100) : 0}%</small></li>`).join('')}</ul>
  </div>`;
}

// Amounts donut: [{ label, v (amount), n (orders), href }] — top 6 + others, total in the centre
function dashValDonut(rows0, n = 6) {
  const rows = rows0.filter((r) => r.v > 0).sort((a, b) => b.v - a.v);
  if (!rows.length) return `<div class="empty">${esc(t('no_data'))}</div>`;
  const list = rows.length <= n + 1 ? rows : [...rows.slice(0, n), { label: `${t('dash_others')} (${rows.length - n})`, v: rows.slice(n).reduce((x, r) => x + r.v, 0), n: rows.slice(n).reduce((x, r) => x + r.n, 0), muted: true }];
  const COLORS = ['#0b3a75', '#1f6fbf', '#3f9be0', '#b8903f', '#007a3d', '#8a5cc2', '#ce1126'];
  const total = list.reduce((x, r) => x + r.v, 0);
  const R = 42, C = 2 * Math.PI * R, gap = list.length > 1 ? 2.2 : 0;
  let off = 0;
  const parts = list.map((r, i) => ({ ...r, color: r.muted ? '#b5ab98' : COLORS[i % COLORS.length], pct: Math.round((r.v / total) * 100) }));
  const tip = (p) => `${p.label}: ${money(p.v)} · ${num(p.n, 0)} ${t('dash_orders_n')} (${p.pct}%)`;
  const segs = parts.map((p) => {
    const len = (p.v / total) * C;
    const sg = `<circle r="${R}" cx="60" cy="60" fill="none" stroke="${p.color}" stroke-width="14" stroke-dasharray="${Math.max(0.01, len - gap)} ${C}" stroke-dashoffset="${-off}" ${p.href ? `class="dv-link" data-go="${esc(p.href)}"` : ''} data-tip="${esc(tip(p))}"/>`;
    off += len;
    return sg;
  }).join('');
  return `<div class="dv-donut val-donut">
    <div class="dv-ring"><svg viewBox="0 0 120 120"><circle r="${R}" cx="60" cy="60" fill="none" class="dv-ring-bg" stroke-width="14"/><g transform="rotate(-90 60 60)">${segs}</g></svg>
      <div class="dv-center"><b>${esc(num(total, 3))}</b><small>${esc(CURRENCY[state.lang])}</small></div></div>
    <ul class="dv-legend">${parts.map((p) => `<li ${p.href ? `data-go="${esc(p.href)}" style="cursor:pointer"` : ''} data-tip="${esc(tip(p))}"><i style="background:${p.color}"></i><span>${esc(p.label)}</span><b>${esc(money(p.v))}</b><small>${p.pct}%</small></li>`).join('')}</ul>
  </div>`;
}

// Amounts column chart: [{ label, v (amount), n (orders), href }] — top 6 + others as vertical bars with amounts
// Orders whose supplier is not chosen yet («يُحدد عند الشراء»): their own line, outside the suppliers' totals
const laterSub = (n, key = 'dash_bal_later_sub') => srFill(key, { n: countText('bp_orders', n) });
const laterLineHtml = (sum, n, href = '', key) => `<${href ? `a href="${href}"` : 'div'} class="bal-later">
  <span><strong>${esc(t('dash_bal_later'))}</strong><small>${esc(laterSub(n, key))}</small></span>
  <b>${esc(money(sum))}</b></${href ? 'a' : 'div'}>`;
function dashValCols(rows0, n = 6) {
  const rows = rows0.filter((r) => r.v > 0).sort((a, b) => b.v - a.v);
  if (!rows.length) return `<div class="empty">${esc(t('no_data'))}</div>`;
  const list = rows.length <= n + 1 ? rows : [...rows.slice(0, n), { label: `${t('dash_others')} (${rows.length - n})`, v: rows.slice(n).reduce((x, r) => x + r.v, 0), n: rows.slice(n).reduce((x, r) => x + r.n, 0), muted: true }];
  const COLORS = ['#0b3a75', '#1f6fbf', '#3f9be0', '#b8903f', '#007a3d', '#8a5cc2', '#ce1126'];
  const total = list.reduce((x, r) => x + r.v, 0);
  const max = Math.max(...list.map((r) => r.v));
  const parts = list.map((r, i) => ({ ...r, color: r.muted ? '#b5ab98' : COLORS[i % COLORS.length], pct: Math.round((r.v / total) * 100) }));
  const tip = (p) => `${p.label}: ${money(p.v)} · ${num(p.n, 0)} ${t('dash_orders_n')} (${p.pct}%)`;
  return `<div class="val-cols">
    <div class="vc-plot">${parts.map((p) => `<div class="vc-col" ${p.href ? `data-go="${esc(p.href)}" style="cursor:pointer"` : ''} data-tip="${esc(tip(p))}">
      <b class="vc-amt">${esc(num(p.v, 3))}</b><small class="vc-pct">${p.pct}%</small>
      <div class="vc-bar" style="height:${Math.max(3, (p.v / max) * 100)}%;background:${p.color}"></div>
      <span class="vc-lbl">${esc(p.label)}</span></div>`).join('')}</div>
    <div class="vc-total">${esc(t('total'))}: <strong>${esc(money(total))}</strong></div>
  </div>`;
}

// Supplier balances: two donuts side by side, لنا (green) and علينا (red), one segment per supplier in each,
// its total in the middle and its own suppliers underneath; the final balance closes the card
function dashBalDonut(rows, fmtAbs) {
  if (!rows.length) return `<div class="empty">${esc(t('no_data'))}</div>`;
  const R = 42, C = 2 * Math.PI * R;
  const SIDES = [
    { k: 'our', word: t('ss_our'), title: t('ss_total_our'), none: t('dash_bal_none_our'), colors: ['#007a3d', '#2e9d5f', '#5cb884', '#8fd1aa', '#bfe5cd'], list: rows.filter((r) => r.v < 0) },
    { k: 'due', word: t('ss_due'), title: t('ss_total_due'), none: t('dash_bal_none_due'), colors: ['#ce1126', '#e0475a', '#ec7a88', '#f5aab3', '#fbd3d8'], list: rows.filter((r) => r.v > 0) },
  ].map((s) => ({ ...s, total: s.list.reduce((x, r) => x + Math.abs(r.v), 0) }));
  const side = (s) => {
    const parts = s.list.map((r, i) => {
      const a = Math.abs(r.v), share = (a / s.total) * 100, pct = `${share < 1 ? Math.max(0.1, share).toFixed(1) : Math.round(share)}%`;
      return { ...r, a, pct, color: s.colors[Math.min(i, 4)], tip: `${r.label}: ${fmtAbs(a)} ${s.word} (${pct})` };
    });
    const gap = parts.length > 1 ? 2.2 : 0;
    let off = 0;
    const segs = parts.map((p) => {
      const len = (p.a / s.total) * C;
      const sg = `<circle r="${R}" cx="60" cy="60" fill="none" stroke="${p.color}" stroke-width="14" stroke-dasharray="${Math.max(0.6, len - gap)} ${C}" stroke-dashoffset="${-off}" ${p.href ? `class="dv-link" data-go="${esc(p.href)}"` : ''} data-tip="${esc(p.tip)}"/>`;
      off += len;
      return sg;
    }).join('');
    return `<section class="bal-half ${s.k}">
      <h4>${esc(s.title)}</h4>
      <div class="dv-ring"><svg viewBox="0 0 120 120" aria-hidden="true"><circle r="${R}" cx="60" cy="60" fill="none" class="dv-ring-bg" stroke-width="14"/><g transform="rotate(-90 60 60)">${segs}</g></svg>
        <div class="dv-center"><b class="bal-${s.k}">${esc(num(s.total, 3))}</b><small><em class="bal-w ${s.k}">${esc(s.word)}</em></small></div></div>
      ${parts.length ? `<ul class="dv-legend">${parts.map((p) => `<li ${p.href ? `data-go="${esc(p.href)}" style="cursor:pointer"` : ''} data-tip="${esc(p.tip)}"><i style="background:${p.color}"></i><span>${esc(p.label)}</span><b>${esc(fmtAbs(p.a))}</b><small>${esc(p.pct)}</small></li>`).join('')}</ul>` : `<p class="bal-none">${esc(s.none)}</p>`}
    </section>`;
  };
  const net = SIDES[1].total - SIDES[0].total, even = Math.abs(net) < 0.0005, nk = net > 0 ? 'due' : 'our';
  return `<div class="bal-donut">
    <div class="bal-halves">${SIDES.map(side).join('')}</div>
    <div class="bal-net"><span>${esc(t('ss_final'))}</span><b class="${even ? '' : `bal-${nk}`}">${esc(fmtAbs(Math.abs(net)))}${even ? '' : ` <em class="bal-w ${nk}">${esc(t(`ss_${nk}`))}</em>`}</b></div>
  </div>`;
}

// One floating tooltip for every [data-tip] mark in the page
function dashTips(el) {
  let tip = $('#dv-tip');
  if (!tip) { tip = document.createElement('div'); tip.id = 'dv-tip'; tip.className = 'dv-tip'; document.body.appendChild(tip); }
  const hide = () => tip.classList.remove('on');
  const show = (e) => {
    const m = e.target.closest?.('[data-tip]');
    if (!m || !el.contains(m)) return hide();
    tip.textContent = m.dataset.tip;
    tip.classList.add('on');
    const w = tip.offsetWidth, h = tip.offsetHeight;
    tip.style.left = `${Math.min(window.innerWidth - w - 8, Math.max(8, e.clientX - w / 2))}px`;
    tip.style.top = `${Math.max(8, e.clientY - h - 14)}px`;
  };
  el.addEventListener('pointermove', show);
  el.addEventListener('pointerdown', show);
  el.addEventListener('pointerleave', hide);
  window.addEventListener('hashchange', hide, { once: true });
}

// Light 3D touch: cards lean toward the mouse with a moving glare, and the hero's towers and logo shift
// with depth. Mouse only (phones and tablets keep a press effect from CSS), and off when the device asks
// for reduced motion. One animation frame per move, transforms only, so the page stays light.
function dashTilt(el) {
  if (!matchMedia('(hover: hover) and (pointer: fine)').matches || matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  let cur = null, ev = null, raf = 0;
  const VARS = ['--rx', '--ry', '--gx', '--gy', '--px', '--py'];
  const leave = (c) => { c.classList.remove('tilting'); VARS.forEach((v) => c.style.removeProperty(v)); };
  const paint = () => {
    raf = 0;
    if (!cur || !ev) return;
    const r = cur.getBoundingClientRect();
    const x = Math.min(1, Math.max(0, (ev.clientX - r.left) / r.width)), y = Math.min(1, Math.max(0, (ev.clientY - r.top) / r.height));
    // small cards lean more than wide chart cards, so the wide ones don't swing far at their edges
    const max = cur.classList.contains('kpi') ? 8 : cur.classList.contains('hero') ? 1.6 : Math.max(1.2, Math.min(3.5, 1400 / r.width));
    const s = cur.style;
    s.setProperty('--rx', `${((0.5 - y) * max).toFixed(2)}deg`);
    s.setProperty('--ry', `${((x - 0.5) * max).toFixed(2)}deg`);
    s.setProperty('--gx', `${(x * 100).toFixed(1)}%`);
    s.setProperty('--gy', `${(y * 100).toFixed(1)}%`);
    s.setProperty('--px', (x - 0.5).toFixed(3));
    s.setProperty('--py', (y - 0.5).toFixed(3));
  };
  el.addEventListener('pointermove', (e) => {
    if (e.pointerType !== 'mouse') return;
    const c = e.target.closest?.('.tilt, .hero-3d');
    if (c !== cur) { if (cur) leave(cur); cur = c && el.contains(c) ? c : null; cur?.classList.add('tilting'); }
    ev = e;
    if (cur && !raf) raf = requestAnimationFrame(paint);
  });
  el.addEventListener('pointerleave', () => { if (cur) leave(cur); cur = null; });
}

async function pageDashboard(el) {
  const safe = (p, fb) => p.catch(() => fb);
  const [totals, stockRows, openPO, pendingPR, recent, poRows, supEnts, prRows] = await Promise.all([
    q(sb.from('v_item_totals').select('*').eq('active', true)),
    q(sb.from('v_stock').select('warehouse_id, stock_value')),
    q(sb.from('purchase_orders').select('id', { count: 'exact', head: true }).in('status', ['draft', 'approved', 'sent', 'partially_received'])),
    stepHolders().then((holders) => Promise.all(PR_KINDS.map((kind) => {
      const st = ownInbox(kind, holders);
      if (!st.length) return 0;
      const x = sb.from('purchase_requests').select('id', { count: 'exact', head: true }).in('status', st);
      return q(kind === 'maintenance' ? x.eq('request_type', 'maintenance') : x.or('request_type.is.null,request_type.neq.maintenance'));
    }))),
    q(sb.from('stock_movements').select('*, items(sku,name_ar,name_en,unit), warehouses(code,name_ar,name_en)').order('created_at', { ascending: false }).limit(8)),
    canView('orders') ? safe(q(sb.from('purchase_orders').select('supplier_id, warehouse_id, discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))').not('status', 'in', '(draft,cancelled)')), []) : Promise.resolve([]),
    canBalance() ? safe(supplierEntries(), []) : Promise.resolve([]),
    canView('requests') ? safe(q(sb.from('purchase_requests').select('warehouse_id').not('status', 'in', '(cancelled,draft)')), []) : Promise.resolve([]),
  ]);
  const low = totals.filter((r) => r.below_reorder && Number(r.reorder_level) > 0);
  const totalValue = totals.reduce((s, r) => s + Number(r.total_value || 0), 0);
  const valOf = (ids) => stockRows.filter((s) => ids.includes(s.warehouse_id)).reduce((a, s) => a + Number(s.stock_value || 0), 0);
  const siteIds = state.refs.warehouses.filter((w) => w.kind === 'site').map((w) => w.id);
  const byWh = state.refs.warehouses.filter((w) => w.kind !== 'site').map((w) => ({ w, v: valOf([w.id]) }));
  if (siteIds.length) byWh.push({ w: { name_ar: `${t('wh_sites')} (${siteIds.length})`, name_en: `${t('wh_sites')} (${siteIds.length})` }, v: valOf(siteIds) });
  const blds = state.refs.buildings.filter((b) => b.active);
  const activeSites = blds.filter((b) => b.status === 'active').length;

  // ---- suppliers: purchases & balances (top 7 + others) ----
  const supName = (id) => { const s = state.refs.suppliers.find((x) => x.id === id); return s ? s.name : '-'; };
  const topN = (rows, n = 7) => {
    const sorted = rows.filter((r) => r.v).sort((a, b) => b.v - a.v);
    if (sorted.length <= n + 1) return sorted;
    const rest = sorted.slice(n);
    return [...sorted.slice(0, n), { label: `${t('dash_others')} (${rest.length})`, v: rest.reduce((s, r) => s + r.v, 0), muted: true }];
  };
  const spendAgg = new Map();
  poRows.forEach((o) => {
    const a = spendAgg.get(o.supplier_id) ?? { v: 0, n: 0 };
    a.v += poDue(o); a.n += 1;
    spendAgg.set(o.supplier_id, a);
  });
  // each supplier's account balance (as in the supplier statement): positive = علينا (we owe), negative = لنا
  const netBy = new Map();
  supEnts.forEach((e) => netBy.set(e.sid, (netBy.get(e.sid) ?? 0) + e.due - e.our));
  // a supplier's details page (its account statement), when the account can open it
  const supHref = (id) => (id && canBalance() && canOpen('suppliers') ? `#/suppliers/${id}` : '');
  // علينا: the full statement (unpaid orders included) — the prepaid balance page has no orders, so it would look empty
  const dueHref = (id) => (id && canView('reports') && reportTabs().includes('suppliers') ? `#/reports/suppliers/${id}` : supHref(id));
  const balFmt = (v) => (Math.abs(v) < 0.0005 ? money(0) : `${money(Math.abs(v))} ${t(v > 0 ? 'ss_due' : 'ss_our')}`);
  // orders whose supplier is not chosen yet: owed to nobody so far, so they stay out of both circles and get their own line
  const later = state.refs.supLater;
  const laterSum = later ? netBy.get(later) ?? 0 : 0;
  const laterN = supEnts.filter((e) => e.sid === later && e.k === 0).length;
  const laterLine = laterSum < 0.0005 ? '' : laterLineHtml(laterSum, laterN, dueHref(later));
  const balRows = [...netBy].filter(([id, v]) => Math.abs(v) >= 0.0005 && !(laterLine && id === later)).sort((a, b) => Math.abs(b[1]) - Math.abs(a[1]))
    .map(([id, v]) => ({ label: supName(id), v, cls: v > 0 ? 'due' : 'our', tip: `${supName(id)}: ${balFmt(v)}`, href: v > 0 ? dueHref(id) : supHref(id) }));
  const showSpend = canView('orders'), showBal = canBalance();
  // most ordered-from suppliers (by number of POs) & most requested plots (by number of PRs)
  const cnt = (n, u) => `${num(n, 0)} ${t(u)}`;
  const topCount = (rows, u, n = 6) => rows.filter((r) => r.v).sort((a, b) => b.v - a.v).slice(0, n).map((r) => ({ ...r, tip: `${r.label}: ${cnt(r.v, u)}` }));
  const supCount = topCount([...spendAgg].map(([id, a]) => ({ label: supName(id), v: a.n })), 'dash_orders_n');
  // purchase order value per plot warehouse (amounts donut)
  const poByWh = new Map();
  poRows.forEach((o) => {
    if (!o.warehouse_id) return;
    const a = poByWh.get(o.warehouse_id) ?? { v: 0, n: 0 };
    a.v += poDue(o); a.n += 1;
    poByWh.set(o.warehouse_id, a);
  });
  const laterBuy = spendAgg.get(later);
  const laterBuyLine = laterBuy?.v > 0 ? laterLineHtml(laterBuy.v, laterBuy.n, dueHref(later), 'dash_top_later_sub') : '';
  const supVal = [...spendAgg].filter(([id]) => id !== later).map(([id, a]) => ({ label: supName(id), v: a.v, n: a.n, href: supHref(id) }));
  const bldVal = blds.filter((b) => b.warehouse_id && poByWh.has(b.warehouse_id)).map((b) => ({ label: `${b.code} — ${nm(b)}`, v: poByWh.get(b.warehouse_id).v, n: poByWh.get(b.warehouse_id).n, href: canView('buildings') ? `#/buildings/${b.id}` : '' }));
  const prByWh = new Map();
  prRows.forEach((r) => { if (r.warehouse_id) prByWh.set(r.warehouse_id, (prByWh.get(r.warehouse_id) || 0) + 1); });

  // ---- plots: status donut & stock value per plot ----
  const ST = [
    { k: 'active', color: 'var(--primary)' }, { k: 'planned', color: 'var(--gold)' },
    { k: 'on_hold', color: 'var(--kw-red)' }, { k: 'completed', color: 'var(--kw-green)' },
  ];
  const stParts = ST.map((s) => ({ label: t(`bst_${s.k}`), n: blds.filter((b) => b.status === s.k).length, color: s.color }));
  const bldCount = topCount(blds.filter((b) => b.warehouse_id).map((b) => ({ label: `${b.code} — ${nm(b)}`, v: prByWh.get(b.warehouse_id) || 0, href: canView('buildings') ? `#/buildings/${b.id}` : '' })), 'dash_requests_n');
  const bldStock = topN(blds.filter((b) => b.warehouse_id).map((b) => ({ label: `${b.code} — ${nm(b)}`, v: valOf([b.warehouse_id]), href: canView('buildings') ? `#/buildings/${b.id}` : '' })), 8);

  const kpi = (k, label, value, href, extra = '') => `<${href ? `a href="${href}"` : 'div'} class="card kpi kpi-${k} tilt ${extra}">${dashIco(k)}
      <div class="kpi-body"><div class="label">${esc(label)}</div><div class="value">${value}</div></div></${href ? 'a' : 'div'}>`;

  el.innerHTML = `<div class="dash">
    <section class="hero hero-3d">
      <div class="hero-text">
        <div class="hero-date"><span id="hero-day">${esc(heroDay())}</span><span class="hero-sep">•</span><span class="hero-clock" id="hero-clock">${esc(heroTime())}</span></div>
        <h1><span id="hero-greet">${esc(greeting())}</span>${state.lang === 'ar' ? '،' : ','} ${esc(state.profile.full_name || '')}</h1>
        <p>${esc(t('hero_sub'))}</p>
      </div>
      <div class="hero-logo"><img src="${LOGO.light}" alt="${esc(COMPANY_NAME[state.lang])}"></div>
      <div class="hero-art">${TOWERS_SVG}</div>
      ${SADU}
    </section>
    ${viewOnly() ? `<div class="notice">${esc(t('viewer_notice'))}</div>` : ''}
    <div class="grid kpis">
      ${canReadPo() ? kpi('po', t('kpi_open_po'), num(openPO, 0), '#/orders') : ''}
      ${kpi('pr', t('kpi_pending_pr'), num(pendingPR[0] + pendingPR[1], 0), !pendingPR[0] && pendingPR[1] ? '#/mrequests' : '#/requests')}
    </div>
    ${showBal ? `<div class="grid dash-row dash-row-a">
      <div class="card card-pad dash-card tilt">
        <div class="dash-head"><div><h3>${esc(t('dash_sup_title'))}</h3><small class="dash-sub">${esc(t('dash_sup_bal_sub')).replace(esc(t('ss_our_col')), `<em class="bal-w our">${esc(t('ss_our_col'))}</em>`).replace(esc(t('ss_due_col')), `<em class="bal-w due">${esc(t('ss_due_col'))}</em>`)}</small></div></div>
        <div id="sup-chart">${dashBalDonut(balRows, money)}${laterLine}</div>
      </div>
    </div>` : ''}
    ${showSpend || canView('requests') ? `<div class="grid dash-row dash-row-c">
      ${showSpend ? `<div class="card card-pad dash-card tilt"><div class="dash-head"><div><h3>${esc(t('dash_top_sup'))}</h3><small class="dash-sub">${esc(t('dash_top_val_sub'))}</small></div></div>
        ${dashValCols(supVal)}${laterBuyLine}</div>` : ''}
      ${showSpend ? `<div class="card card-pad dash-card tilt"><div class="dash-head"><div><h3>${esc(t('dash_top_bld'))}</h3><small class="dash-sub">${esc(t('dash_top_val_sub'))}</small></div></div>
        ${dashValCols(bldVal)}</div>` : canView('requests') ? `<div class="card card-pad dash-card tilt"><div class="dash-head"><div><h3>${esc(t('dash_top_bld'))}</h3><small class="dash-sub">${esc(t('dash_top_bld_sub'))}</small></div></div>
        ${dashBars(bldCount, { fmt: (v) => num(v, 0) })}</div>` : ''}
    </div>` : ''}
  </div>`;

  dashTips(el);
  dashTilt(el);
  startHeroClock();
}

function movementsTable(rows, { admin = false } = {}) {
  if (!rows.length) return `<div class="empty">${esc(t('no_data'))}</div>`;
  return `<div class="table-wrap"><table><thead><tr>
      <th>${esc(t('date'))}</th><th>${esc(t('type'))}</th><th>${esc(t('item'))}</th><th>${esc(t('warehouse'))}</th>
      <th class="num">${esc(t('quantity'))}</th><th>${esc(t('note'))}</th><th>${esc(t('user'))}</th>${admin ? '<th class="no-print"></th>' : ''}</tr></thead><tbody>
    ${rows.map((m) => `<tr><td>${esc(dt(m.created_at, true))}</td><td>${esc(t(`mv_${m.movement_type}`))}</td>
      <td>${esc(m.items?.sku)} — ${esc(nm(m.items))}</td><td>${esc(nm(m.warehouses) || m.warehouses?.code)}</td>
      <td class="num ${m.quantity < 0 ? 'neg' : 'pos'}">${m.quantity > 0 ? '+' : ''}${num(m.quantity, 3)} ${esc(m.items?.unit)}</td>
      <td>${esc(m.note)}</td><td>${esc(m.profiles?.full_name ?? '')}</td>
      ${admin ? `<td class="no-print">${m.ref_type === 'po_return' ? '' : `<div class="act-btns">
        <button class="btn sm" data-mv-edit="${m.id}" title="${esc(t('edit'))}">✎ <span>${esc(t('edit'))}</span></button>
        <button class="btn sm danger" data-mv-del="${m.id}" title="${esc(t('delete'))}">✕</button></div>`}</td>` : ''}</tr>`).join('')}
  </tbody></table></div>`;
}

// Admin: edit a movement (quantity, unit cost, note, date). Transfers change both sides.
function movementEditForm(m) {
  const pad = (n) => String(n).padStart(2, '0');
  const d = new Date(m.created_at);
  const local = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
  const isAdj = m.movement_type === 'adjustment';
  const qty = isAdj ? Number(m.quantity) : Math.abs(Number(m.quantity));
  const body = `
    <div class="hint">${esc(t(`mv_${m.movement_type}`))} — ${esc(m.items?.sku)} — ${esc(nm(m.items))} — ${esc(m.warehouses?.code)}</div>
    ${m.ref_type === 'transfer' ? `<div class="hint">${esc(t('mv_transfer_hint'))}</div>` : ''}
    <div class="form-grid">
      <label class="field req"><span>${esc(t('quantity'))}</span><input name="qty" type="number" step="any" ${isAdj ? '' : 'min="0"'} value="${qty}" required></label>
      ${m.movement_type === 'receipt' ? `<label class="field"><span>${esc(t('unit_cost'))}</span><input name="cost" type="number" step="0.001" min="0" value="${m.unit_cost == null ? '' : Number(Number(m.unit_cost).toFixed(3))}"></label>` : ''}
      <label class="field req"><span>${esc(t('date'))}</span><input name="when" type="datetime-local" value="${local}" required></label>
    </div>
    ${isAdj ? `<div class="hint">${esc(t('adj_hint'))}</div>` : ''}
    <label class="field"><span>${esc(t('note'))}</span><input name="note" value="${esc(m.note ?? '')}"></label>`;
  return openModal({
    title: t('mv_edit_title'), body,
    onSubmit: async (form) => {
      const v = Number(form.qty.value);
      if (!v || (!isAdj && v < 0)) { toast(t('err_required'), true); return false; }
      await q(sb.rpc('admin_update_movement', {
        p_id: m.id, p_qty: v,
        p_unit_cost: form.cost ? (form.cost.value === '' ? null : Number(form.cost.value)) : (m.unit_cost ?? null),
        p_note: form.note.value.trim() || null,
        p_date: form.when.value ? new Date(form.when.value).toISOString() : null,
      }));
      return true;
    },
  });
}

// =====================================================================
//  Stock
// =====================================================================
async function pageStock(el) {
  const cost = !mpriceHidden();
  const rows = sortSku(await q(sb.from('v_stock').select('*').order('sku')));
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('stock'))}</h1>
      ${can('move_in') || can('move_adjust') ? `<button class="btn" id="xl-import">⤒ ${esc(t('upload_excel'))}</button>` : ''}<button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button></div>
    <div class="card">
      <div class="toolbar">
        <input id="search" placeholder="${esc(t('search'))}">
        <select id="wh">${whOptions({ all: true, empty: `${t('warehouse')}: ${t('all')}` })}</select>
        <label class="check" style="margin:0"><input type="checkbox" id="low"> ${esc(t('rep_low'))}</label>
      </div>
      <div class="table-wrap"><table><thead><tr>
        <th>${esc(t('sku'))}</th><th>${esc(t('item'))}</th><th>${esc(t('category'))}</th><th>${esc(t('warehouse'))}</th>
        <th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th>${cost ? `<th class="num">${esc(t('unit_cost'))}</th><th class="num">${esc(t('value'))}</th>` : ''}
      </tr></thead><tbody id="tbody"></tbody><tfoot id="tfoot"></tfoot></table></div>
    </div>`;
  let list = rows;
  const draw = () => {
    const term = $('#search', el).value.trim().toLowerCase();
    const wh = $('#wh', el).value;
    const low = $('#low', el).checked;
    list = rows.filter((r) => (!wh || String(r.warehouse_id) === wh)
      && (!term || `${r.sku} ${r.item_name_ar} ${r.item_name_en}`.toLowerCase().includes(term))
      && (!low || Number(r.quantity) <= Number(r.reorder_level)));
    $('#tbody', el).innerHTML = list.length ? list.map((r) => `<tr>
      <td>${esc(r.sku)}</td><td>${esc(nm(r, 'item_name'))}</td><td>${esc(nm(r, 'category_name'))}</td><td>${esc(nm(r, 'warehouse_name'))}</td>
      <td class="num"><span class="qty ${qtyCls(r.quantity, r.reorder_level)}">${num(r.quantity, 3)}</span></td><td>${esc(r.unit)}</td>
      ${cost ? `<td class="num">${num(r.unit_cost)}</td><td class="num">${num(r.stock_value)}</td>` : ''}</tr>`).join('')
      : `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`;
    if (cost) $('#tfoot', el).innerHTML = `<tr><td colspan="7">${esc(t('total'))}</td><td class="num">${esc(money(list.reduce((s, r) => s + Number(r.stock_value || 0), 0)))}</td></tr>`;
  };
  draw();
  $('#search', el).oninput = draw; $('#wh', el).onchange = draw; $('#low', el).onchange = draw;
  $('#xl-import', el)?.addEventListener('click', async () => { if (await importStock()) route(); });
  $('#csv', el).onclick = () => downloadExcel('stock',
    [t('sku'), t('item'), t('wh_code'), t('warehouse'), t('quantity'), t('unit'), ...(cost ? [t('unit_cost'), t('value')] : [])],
    list.map((r) => [r.sku, nm(r, 'item_name'), r.warehouse_code, nm(r, 'warehouse_name'), r.quantity, r.unit, ...(cost ? [r.unit_cost, r.stock_value] : [])]), t('stock'));
}

// =====================================================================
//  Movements
// =====================================================================
async function pageMovements(el) {
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('movements'))}</h1>
      ${canMoveAny() || can('pr_store') ? `<div class="btn-row">
        ${can('pr_store') ? `<button class="btn" id="pr-store">🛒 ${esc(t('pr_for_store'))}</button>` : ''}
        ${can('move_in') ? `<button class="btn primary" data-mv="receipt">+ ${esc(t('new_receipt'))}</button>` : ''}
        ${can('move_out') ? `<button class="btn" data-mv="issue">− ${esc(t('new_issue'))}</button>` : ''}
        ${can('move_transfer') ? `<button class="btn" data-mv="transfer">⇄ ${esc(t('new_transfer'))}</button>` : ''}
        ${can('move_adjust') ? `<button class="btn" data-mv="adjustment">± ${esc(t('new_adjustment'))}</button>` : ''}
      </div>` : ''}
    </div>
    <div class="card">
      <div class="toolbar">
        <select id="f-type"><option value="">${esc(t('type'))}: ${esc(t('all'))}</option>
          ${['receipt', 'issue', 'transfer_in', 'transfer_out', 'adjustment', 'return_out'].map((k) => `<option value="${k}">${esc(t(`mv_${k}`))}</option>`).join('')}</select>
        <select id="f-wh">${whOptions({ all: true, empty: `${t('warehouse')}: ${t('all')}` })}</select>
        <select id="f-item">${options(state.refs.items, { label: itemLabel, empty: `${t('item')}: ${t('all')}` })}</select>
        <input type="date" id="f-from" title="${esc(t('date_from'))}"><input type="date" id="f-to" title="${esc(t('date_to'))}">
        <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button>
      </div>
      <div id="list"></div>
    </div>`;
  let rows = [];
  const load = async () => {
    let qry = sb.from('stock_movements').select('*, items(sku,name_ar,name_en,unit), warehouses(code,name_ar,name_en), profiles(full_name)')
      .order('created_at', { ascending: false }).limit(500);
    const v = (id) => $(id, el).value;
    if (v('#f-type')) qry = qry.eq('movement_type', v('#f-type'));
    if (v('#f-wh')) qry = qry.eq('warehouse_id', v('#f-wh'));
    if (v('#f-item')) qry = qry.eq('item_id', v('#f-item'));
    if (v('#f-from')) qry = qry.gte('created_at', v('#f-from'));
    if (v('#f-to')) qry = qry.lt('created_at', new Date(new Date(v('#f-to')).getTime() + 864e5).toISOString());
    rows = await q(qry);
    $('#list', el).innerHTML = movementsTable(rows, { admin: isAdmin() });
    $$('[data-mv-edit]', el).forEach((b) => { b.onclick = async () => {
      const m = rows.find((r) => r.id === Number(b.dataset.mvEdit));
      if (m && await movementEditForm(m)) { toast(t('saved')); load(); }
    }; });
    $$('[data-mv-del]', el).forEach((b) => { b.onclick = async () => {
      const m = rows.find((r) => r.id === Number(b.dataset.mvDel));
      if (!m || !await confirmBox(m.ref_type === 'transfer' ? `${t('confirm_delete')} ${t('mv_transfer_hint')}` : t('confirm_delete'))) return;
      try { await q(sb.rpc('admin_delete_movement', { p_id: m.id })); toast(t('deleted')); load(); }
      catch (e) { toast(errMsg(e), true); }
    }; });
  };
  $$('.toolbar select, .toolbar input', el).forEach((i) => { i.onchange = () => load().catch((e) => toast(errMsg(e), true)); });
  $('#csv', el).onclick = () => downloadExcel('movements',
    [t('date'), t('type'), t('sku'), t('item'), t('warehouse'), t('quantity'), t('note'), t('user')],
    rows.map((m) => [xlDate(m.created_at), t(`mv_${m.movement_type}`), m.items?.sku, nm(m.items), m.warehouses?.code, m.quantity, m.note, m.profiles?.full_name]), t('movements'));
  $('#pr-store', el)?.addEventListener('click', () => newRequestDialog({ store: true }));
  $$('[data-mv]', el).forEach((b) => { b.onclick = async () => { if (await movementForm(b.dataset.mv)) { toast(t('saved')); load(); } }; });
  await load();
}

async function availableQty(itemId, whId) {
  if (!itemId || !whId) return null;
  const r = await q(sb.from('stock').select('quantity').eq('item_id', itemId).eq('warehouse_id', whId).maybeSingle());
  return r ? Number(r.quantity) : 0;
}

function movementForm(kind, preset = {}) {
  const isTransfer = kind === 'transfer';
  const titles = { receipt: 'new_receipt', issue: 'new_issue', transfer: 'new_transfer', adjustment: 'new_adjustment' };
  const body = `
    <label class="field req"><span>${esc(t('item'))}</span><select name="item" required>${options(activeI(), { label: itemLabel, empty: '—' })}</select></label>
    <div class="form-grid">
      <label class="field req"><span>${esc(t(isTransfer ? 'from_wh' : 'warehouse'))}</span><select name="wh" required>${whOptions({ empty: '—', selected: preset.wh })}</select></label>
      ${isTransfer ? `<label class="field req"><span>${esc(t('to_wh'))}</span><select name="to" required>${whOptions({ empty: '—', selected: preset.to })}</select></label>` : ''}
      <label class="field req"><span>${esc(t('quantity'))}</span><input name="qty" type="number" step="any" ${kind === 'adjustment' ? '' : 'min="0"'} required></label>
      ${kind === 'receipt' && !mpriceHidden() ? `<label class="field"><span>${esc(t('unit_cost'))}</span><input name="cost" type="number" step="0.001" min="0"></label>` : ''}
      ${kind === 'issue' ? unitFieldHtml() : ''}
    </div>
    ${kind === 'adjustment' ? `<div class="hint">${esc(t('adj_hint'))}</div>` : ''}
    <div class="hint" id="avail"></div>
    <label class="field"><span>${esc(t('note'))}</span><input name="note"></label>`;
  return openModal({
    title: preset.title || t(titles[kind]), body,
    onOpen: (form) => {
      if (kind === 'issue') bindUnitField(form, 'wh', preset.unit);
      searchableSelect(form.item);
      const upd = async () => {
        const a = await availableQty(form.item.value, form.wh.value).catch(() => null);
        $('#avail', form).textContent = a == null ? '' : `${t('available')}: ${num(a, 3)}`;
      };
      form.item.onchange = () => {
        upd();
        const it = state.refs.items.find((i) => String(i.id) === form.item.value);
        if (form.cost && it && !form.cost.value) form.cost.value = it.unit_cost;
      };
      form.wh.onchange = upd;
      if (preset.wh) upd();
    },
    onSubmit: async (form) => {
      const item = Number(form.item.value);
      const wh = Number(form.wh.value);
      const qty = Number(form.qty.value);
      const note = form.note.value.trim() || null;
      if (!qty || (kind !== 'adjustment' && qty < 0)) { toast(t('err_required'), true); return false; }
      if (isTransfer) {
        await q(sb.rpc('transfer_stock', { p_item: item, p_from: wh, p_to: Number(form.to.value), p_qty: qty, p_note: note }));
      } else {
        const signed = kind === 'issue' ? -Math.abs(qty) : qty;
        const unit_cost = form.cost && form.cost.value !== '' ? Number(form.cost.value) : null;
        await q(sb.from('stock_movements').insert({
          movement_type: kind, item_id: item, warehouse_id: wh, quantity: signed, unit_cost,
          ref_type: 'manual', note, created_by: state.session.user.id,
          ...(kind === 'issue' && form.unit_id?.value ? { unit_id: Number(form.unit_id.value) } : {}),
        }));
      }
      return true;
    },
  });
}

// =====================================================================
//  Lines editor (used by requests & orders)
// =====================================================================
function linesEditorHtml(withPrice, { lineSup = false } = {}) {
  return `
    <div class="table-wrap"><table class="lines-table"><thead><tr>
      <th class="ln-col">${esc(t('line_no'))}</th><th style="min-width:${lineSup ? 210 : 240}px">${esc(t('item'))}</th>
      ${lineSup ? `<th style="min-width:150px">${esc(t('line_supplier'))}</th>` : ''}<th style="width:120px">${esc(t('quantity'))}</th><th style="width:110px">${esc(t('unit'))}</th>
      ${withPrice ? `<th style="width:130px">${esc(t('unit_price'))}</th><th>${esc(t('price_history'))}</th><th class="num" style="width:110px">${esc(t('total'))}</th>` : ''}<th></th>
    </tr></thead><tbody id="lines"></tbody>
    ${withPrice ? `<tfoot id="lfoot"><tr><td colspan="${lineSup ? 7 : 6}">${esc(t('total'))}</td><td class="num" id="grand"></td><td></td></tr></tfoot>` : ''}
    </table></div>
    ${withPrice ? '<div id="rise-box"></div>' : ''}
    <button type="button" class="btn sm" id="add-line" style="margin-top:8px">+ ${esc(t('add_line'))}</button>`;
}

function initLinesEditor(form, withPrice, initial = [], { keepIds = false, lineSup = false, skipPo = null, noRise = false, returnedOf = () => 0, onRecalc = () => {} } = {}) {
  const body = $('#lines', form);
  const recalc = () => {
    $$('tr', body).forEach((tr, i) => { $('.ln', tr).textContent = i + 1; });   // automatic line numbers
    if (!withPrice) return;
    let g = 0;
    const priced = [];
    $$('tr', body).forEach((tr) => {
      const v = Number($('[name=lqty]', tr).value || 0) * Number($('[name=lprice]', tr).value || 0);
      g += v;
      $('.ltotal', tr).textContent = num(v);
      const itemId = $('[name=litem]', tr).value;
      const price = Number($('[name=lprice]', tr).value || 0);
      const ln = { item_id: itemId, unit: $('[name=lunit]', tr).value, quantity: $('[name=lqty]', tr).value, unit_price: price };
      const rise = noRise ? null : priceRise(ln, skipPo);
      if (rise) priced.push(ln);
      $('.lhist', tr).innerHTML = itemId ? priceHistoryHtml(itemId, price, rise) + (pstat(itemId) ? `<button type="button" class="btn sm ph-use" data-use="${pstat(itemId).last_price}">${esc(t('use_last'))}</button>` : '') + riseHtml(rise) : '';
      const p = pstat(itemId);
      $('[name=lprice]', tr).classList.toggle('above-avg', !!(rise || (p && price > Number(p.avg_price))));
    });
    $('#rise-box', form).innerHTML = riseNoticeHtml(priced, { skipPo });
    $('#grand', form).textContent = money(g);
    onRecalc();
    if (lineSup) {   // مجموع كل مورد (كل مورد يصدر له أمر شراء منفصل)
      const head = form.elements.supplier_id?.value;
      const sums = new Map();
      $$('tr', body).forEach((tr) => {
        const sid = $('[name=lsup]', tr).value || head || '';
        const v = Number($('[name=lqty]', tr).value || 0) * Number($('[name=lprice]', tr).value || 0);
        sums.set(sid, (sums.get(sid) ?? 0) + v);
      });
      $$('#lfoot .sup-sum', form).forEach((x) => x.remove());
      if (sums.size > 1) $('#lfoot', form).insertAdjacentHTML('afterbegin', [...sums].map(([sid, v]) => `<tr class="sup-sum"><td colspan="7">${esc(t('total'))} — ${esc(supNameOf(sid) || t('no_supplier'))}</td><td class="num">${esc(money(v))}</td><td></td></tr>`).join(''));
    }
  };
  const add = (l = {}) => {
    const tr = document.createElement('tr');
    tr.innerHTML = `
      <td class="ln"></td>
      <td><select name="litem">${options(activeI(), { label: itemLabel, selected: l.item_id, empty: '—' })}</select></td>
      ${lineSup ? `<td class="lsup"><select name="lsup">${options(activeS().some((x) => x.id === l.supplier_id) || !l.supplier_id ? activeS() : [...activeS(), ...state.refs.suppliers.filter((x) => x.id === l.supplier_id)], { label: (x) => x.name, selected: l.supplier_id, empty: t('sup_same_as_pr') })}</select></td>` : ''}
      <td><input name="lqty" type="number" step="any" min="0" placeholder="${esc(t('quantity'))}" value="${esc(l.quantity ?? '')}"></td>
      <td class="lunit"><select name="lunit">${pickUnitOptions(l.unit || state.refs.items.find((i) => i.id === l.item_id)?.unit)}</select></td>
      ${withPrice ? `<td><input name="lprice" type="number" step="0.001" min="0" placeholder="${esc(t('unit_price'))}" value="${esc(l.unit_price ?? '')}"></td><td class="lhist"></td><td class="num ltotal"></td>` : ''}
      <td><button type="button" class="btn sm danger" data-rm>✕</button></td>`;
    body.appendChild(tr);
    if (keepIds && l.id) tr.dataset.lid = l.id;
    if (lineSup && l.list_price != null) tr.dataset.list = l.list_price;   // no longer used; earlier entries are kept as they are
    const recv = Number(l.received_qty || 0);
    if (keepIds && recv > 0) {   // received lines: the admin may correct them (confirmed on save), unless goods were returned on the line
      if (returnedOf(l.id) > 0) {
        $('[name=litem]', tr).disabled = true;
        $('[data-rm]', tr).disabled = true;
        $('[data-rm]', tr).title = t('err_LINE_HAS_RETURN');
        $('[name=lqty]', tr).min = returnedOf(l.id);
      }
      $('[name=lqty]', tr).title = `${t('received')}: ${num(recv, 3)}`;
      $('[name=lqty]', tr).insertAdjacentHTML('afterend', `<small class="muted recv-note">${esc(t('received'))}: ${num(recv, 3)}</small>`);
    }
    $('[data-rm]', tr).onclick = () => { tr.remove(); recalc(); };
    searchableSelect($('[name=litem]', tr));
    if (lineSup) {
      searchableSelect($('[name=lsup]', tr));
      const si = $('.lsup .ss-input', tr); if (si) si.placeholder = t('sup_same_as_pr');   // فارغ = مورد الطلب
      $('[name=lsup]', tr).addEventListener('change', recalc);
    }
    bindUnitSelect($('[name=lunit]', tr));
    if (withPrice) $('[name=lunit]', tr).addEventListener('change', recalc);
    // when the item changes, the unit list jumps to that item's unit (still changeable)
    const showUnit = () => {
      const it = state.refs.items.find((i) => String(i.id) === $('[name=litem]', tr).value);
      if (it) { $('[name=lunit]', tr).innerHTML = pickUnitOptions(it.unit); $('[name=lunit]', tr).dataset.prev = $('[name=lunit]', tr).value; }
    };
    if (withPrice) $('.lhist', tr).onclick = (e) => { if (e.target.dataset.use) { $('[name=lprice]', tr).value = e.target.dataset.use; recalc(); } };
    $('[name=litem]', tr).onchange = (e) => {
      showUnit();
      const it = state.refs.items.find((i) => String(i.id) === e.target.value);
      if (withPrice && it && !$('[name=lprice]', tr).value) $('[name=lprice]', tr).value = pstat(it.id)?.last_price ?? it.unit_cost;
      recalc();
    };
    $$('input', tr).forEach((i) => { i.oninput = recalc; });
    recalc();
  };
  $('#add-line', form).onclick = () => add();
  if (lineSup) form.elements.supplier_id?.addEventListener('change', recalc);
  (initial.length ? initial : [{}]).forEach(add);
  return () => $$('tr', body).map((tr) => ({
    ...(keepIds && tr.dataset.lid ? { id: Number(tr.dataset.lid) } : {}),
    item_id: Number($('[name=litem]', tr).value),
    quantity: Number($('[name=lqty]', tr).value),
    unit: $('[name=lunit]', tr).value || null,
    ...(withPrice ? { unit_price: Number($('[name=lprice]', tr).value || 0) } : {}),
    ...(lineSup ? { supplier_id: $('[name=lsup]', tr).value ? Number($('[name=lsup]', tr).value) : null, list_price: tr.dataset.list ? Number(tr.dataset.list) : null } : {}),
  })).filter((l) => l.item_id && l.quantity > 0);
}

// تصحيح البنود المستلمة في أمر الشراء (مدير النظام): ما الذي تغيّر بين البنود المحفوظة وما في النافذة
function receivedFixes(po, lines) {
  const item = (id) => state.refs.items.find((i) => i.id === Number(id));
  return po.purchase_order_lines.filter((l) => Number(l.received_qty) > 0).flatMap((l) => {
    const now = lines.find((x) => x.id === l.id);
    const name = itemLabel(item(l.item_id) ?? l.items);
    if (!now) return [t('fix_del').replace('{i}', () => name).replace('{q}', () => num(l.received_qty, 3))];
    const out = [];
    if (now.item_id !== l.item_id) out.push(t('fix_item').replace('{i}', () => name).replace('{n}', () => itemLabel(item(now.item_id))));
    if (now.quantity < Number(l.received_qty)) out.push(t('fix_qty').replace('{i}', () => itemLabel(item(now.item_id))).replace('{a}', () => num(l.received_qty, 3)).replace('{b}', () => num(now.quantity, 3)));
    return out;
  });
}
// أثر التصحيح: الإجمالي والمدفوع والمخزن
function receivedFixHtml(po, fixes, lines, disc) {
  const ret = returnsValue(po.purchase_returns);
  const was = poNet(po) - ret; const net = poTotal(lines) - disc - ret;
  const left = net - poPaid(po);
  const rows = [t('fix_total').replace('{a}', () => money(was)).replace('{b}', () => money(net))];
  if (po.paid && po.payment_method === 'balance') rows.push(t('fix_pay_balance'));
  else if (po.paid) {
    rows.push(`${t('fix_paid').replace('{a}', () => money(poPaid(po)))}${Math.abs(left) < 0.0005 ? '' : ` ${t(left < 0 ? 'pay_over' : 'pay_left')}: ${money(Math.abs(left))}`}`);
  }
  rows.push(t(po.direct_unit ? 'fix_stock_none' : 'fix_stock'));
  return `<ul class="fix-list">${fixes.map((x) => `<li>${esc(x)}</li>`).join('')}</ul>
    <div class="fix-effect">${rows.map((x) => `<div>${esc(x)}</div>`).join('')}</div>`;
}

// صنف بدون كمية (أو كمية بدون صنف): تنبيه بدل أن يُحذف السطر بصمت
const linesComplete = (form) => {
  const bad = $$('#lines tr', form).find((tr) => !!$('[name=litem]', tr).value !== Number($('[name=lqty]', tr).value) > 0);
  if (bad) { toast(t('err_line_incomplete').replace('{n}', $('.ln', bad).textContent), true); $('[name=lqty]', bad).focus(); }
  return !bad;
};

// saved on an order: average supplier offer minus the chosen one (rfq_saving, set in the database) + the supplier discount
const poSaved = (o) => Number(o.rfq_saving || 0) + Number(o.discount || 0);

// =====================================================================
//  Purchase requests — approval workflow
//  1) requester submits → 2) purchasing manager prices & picks supplier → 3) general manager
//  approves / rejects / returns → 4) purchasing manager final-approves → purchase order is issued
// =====================================================================
const PR_OPEN = ['submitted', 'priced', 'prop_approved', 'returned', 'gm_approved', 'fin_approved'];
const prStatusTxt = (s, rt) => t(isMaint(rt) && ['submitted', 'priced'].includes(s) ? `mpst_${s}` : `pst_${s}`);
const prBadge = (s, rt) => `<span class="badge ${{ draft: '', submitted: 'warn', priced: 'info', prop_approved: 'info', returned: 'danger', gm_approved: 'info', fin_approved: 'info', rejected: 'danger', ordered: 'ok', cancelled: '' }[s] ?? ''}">${esc(prStatusTxt(s, rt))}</span>`;
const prTotal = (lines) => lines.reduce((s2, l) => s2 + Number(l.quantity) * Number(l.unit_price || 0), 0);
// Statuses waiting for the current user's action
function myInbox(kind = 'contracting') {
  if (kind === 'maintenance') {
    return [...(can('mprice') ? ['submitted', 'returned'] : []), ...(can('mprop') ? ['priced'] : []), ...(can('mgm') ? ['prop_approved'] : []),
      ...(can('mfinance') ? ['gm_approved'] : []), ...(can('mprice_final') ? ['fin_approved'] : [])];
  }
  return [...(can('price') ? ['submitted', 'returned'] : []), ...(can('gm') ? ['priced'] : []),
    ...(can('finance') ? ['gm_approved'] : []), ...(can('price_final') ? ['fin_approved'] : [])];
}
const PR_SELECT = '*, warehouses(code,name_ar,name_en,kind), suppliers(name), requester:profiles!purchase_requests_requested_by_fkey(full_name)';

// =====================================================================
//  طلب عرض سعر فقط (RFQ) — no approvals:
//  1) anyone who submits purchase requests asks for items  2) purchasing sends to suppliers, records prices, compares, picks the best
// =====================================================================
const RFQ_SELECT = '*, warehouses(code,name_ar,name_en,kind), creator:profiles!rfqs_created_by_fkey(full_name), rfq_lines(*, items(sku,name_ar,name_en,unit)), rfq_suppliers(*, suppliers(id,name,phone), rfq_quotes(*))';
const rfqBadge = (s) => `<span class="badge ${s === 'open' ? 'warn' : 'ok'}">${esc(t(`rfq_${s}`))}</span>`;

function rfqSuppliersPicker(selected = [], exclude = []) {
  const sel = new Set(selected.map(Number));
  const ex = new Set(exclude.map(Number));
  const list = state.refs.suppliers.filter((x) => !ex.has(x.id) && (x.active !== false || sel.has(x.id)));
  return `<div class="field full"><span>${esc(t('rfq_pick_suppliers'))} <small class="muted">(${esc(t('rfq_pick_hint'))})</small></span>
    <div class="msel">
      <div class="msel-box" tabindex="0" role="button"><span class="msel-chips"></span><span class="msel-caret">▾</span></div>
      <div class="msel-panel" hidden>
        <input type="search" class="sup-filter" placeholder="🔍 ${esc(t('search'))}">
        <div class="msel-list">${list.map((x) => `<label class="sup-opt" data-name="${esc(normAr(`${x.name} ${x.phone ?? ''}`))}"><input type="checkbox" name="sup" value="${x.id}" data-label="${esc(x.name)}" ${sel.has(x.id) ? 'checked' : ''}>
          <span>${esc(x.name)}${srSmall(x.id)}</span>${x.phone ? `<small class="muted" dir="ltr">${esc(x.phone)}</small>` : ''}</label>`).join('') || `<div class="empty">${esc(t('no_data'))}</div>`}</div>
      </div>
    </div></div>`;
}
function bindSuppliersPicker(form, placeholder = null) {
  const box = $('.msel', form);
  if (!box) return;
  const panel = $('.msel-panel', box); const f = $('.sup-filter', box); const chips = $('.msel-chips', box);
  const draw = () => {
    const on = $$('[name=sup]:checked', box);
    chips.innerHTML = on.length ? on.map((c) => `<span class="msel-chip">${esc(c.dataset.label)}<b data-un="${c.value}">×</b></span>`).join('')
      : `<span class="muted">${placeholder ? esc(placeholder) : `— ${esc(t('rfq_pick_placeholder'))} —`}</span>`;
  };
  const openP = (v) => { panel.hidden = !v; box.classList.toggle('open', v); if (v) { f.value = ''; f.dispatchEvent(new Event('input')); f.focus(); } };
  $('.msel-box', box).onclick = (e) => {
    const un = e.target.closest('[data-un]');
    if (un) { e.stopPropagation(); $(`[name=sup][value="${un.dataset.un}"]`, box).checked = false; draw(); return; }
    openP(panel.hidden);
  };
  $('.msel-box', box).onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); openP(panel.hidden); } };
  f.oninput = () => { const w = normAr(f.value); $$('.sup-opt', box).forEach((o) => { o.hidden = !!w && !o.dataset.name.includes(w); }); };
  f.onkeydown = (e) => { if (e.key === 'Escape') { e.stopPropagation(); openP(false); } if (e.key === 'Enter') e.preventDefault(); };
  box.addEventListener('change', draw);
  document.addEventListener('mousedown', (e) => { if (!box.contains(e.target)) openP(false); });
  draw();
}
const pickedSuppliers = (form) => $$('[name=sup]:checked', form).map((x) => Number(x.value));

// new / edit (the requester: items only; purchasing may also pick suppliers)
// kind: مقاولات أو صيانة، من الصفحة التي فُتح منها (أو نوع الطلب نفسه عند التعديل)
function rfqForm(r = null, kind = prKind(r?.request_type)) {
  let getLines; let wCheck = () => true;
  const withSup = canT(kind, 'rfq') && !r;
  return openModal({
    title: r ? `${t('edit')} — ${r.number}` : `📋 ${t('rfq_new')}`, wide: true,
    submitLabel: r ? t('save') : t('submit_request'),
    body: `<div class="notice">${esc(t(isMaint(kind) ? 'rfq_no_approvals_m' : 'rfq_no_approvals'))}</div>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('deliver_to'))}</span><select name="warehouse_id" required>${whOptions({ selected: r?.warehouse_id, empty: '—', only: plotScoped() ? 'site' : undefined })}</select></label>
        ${unitFieldHtml()}
        <div class="field"><span>${esc(t('req_type'))}</span><div style="padding:8px 0">${rtBadge(kind)}</div></div>
        <label class="field"><span>${esc(t('rfq_reply_by'))}</span><input type="date" name="needed_by" value="${esc(r?.needed_by ?? '')}"></label>
        <label class="field full"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(r?.notes ?? '')}"></label>
        ${withSup ? rfqSuppliersPicker() : ''}
      </div>
      <h3>${esc(t('lines'))}</h3>${linesEditorHtml(false)}`,
    onOpen: (form) => {
      getLines = initLinesEditor(form, false, r?.rfq_lines ?? []);
      bindUnitField(form, 'warehouse_id', r?.unit_id);
      bindSuppliersPicker(form);
      // الصيانة: تنبيه الكفالة وتكرار الصنف لنفس الوحدة، كما في طلب شراء الصيانة
      if (isMaint(kind)) wCheck = bindWarrantyWarn(form, () => form.unit_id.value, () => getLines(), {});
    },
    onSubmit: async (form) => {
      // a row with an item but no quantity (or a quantity with no item) is an error, not silently dropped
      const half = $$('#lines tr', form).some((tr) => {
        const it = $('[name=litem]', tr).value, qty = Number($('[name=lqty]', tr).value);
        return (it && !(qty > 0)) || (!it && qty > 0);
      });
      const lines = getLines().map((l) => ({ item_id: l.item_id, quantity: l.quantity, unit: l.unit }));
      if (!lines.length || half) { toast(t('err_RFQ_EMPTY'), true); return false; }
      if (!wCheck()) return false;
      const head = {
        warehouse_id: Number(form.warehouse_id.value), unit_id: form.unit_id.value ? Number(form.unit_id.value) : null,
        request_type: kind, needed_by: form.needed_by.value || null, notes: form.notes.value.trim() || null,
      };
      const sups = withSup ? pickedSuppliers(form) : [];
      const id = await q(sb.rpc('save_rfq', { p_id: r?.id ?? null, p_head: head, p_lines: lines, p_sups: sups }));
      return id;
    },
  });
}

// purchasing enters one supplier's prices
function rfqQuoteForm(r, x) {
  const qp = Object.fromEntries((x.rfq_quotes ?? []).map((qq) => [qq.rfq_line_id, qq.unit_price]));
  return openModal({
    title: `💰 ${t('rfq_enter_prices')} — ${x.suppliers?.name ?? ''}`, wide: true,
    body: `<div class="table-wrap"><table class="quote-table"><thead><tr><th class="ln">#</th><th>${esc(t('item'))}</th><th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th>
        <th>${esc(t('unit_price'))}</th><th class="num">${esc(t('total'))}</th></tr></thead><tbody>
      ${r.rfq_lines.map((l, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(`${l.items?.sku ?? ''} — ${nm(l.items)}`)}</td><td class="num">${num(l.quantity, 3)}</td>
        <td>${esc(l.unit || l.items?.unit || '')}</td>
        <td><input type="number" step="0.001" min="0" name="p_${l.id}" value="${qp[l.id] ?? ''}" data-q="${l.quantity}" placeholder="0.000" style="max-width:140px"><div data-rise="${l.id}"></div></td>
        <td class="num" data-tot="${l.id}">—</td></tr>`).join('')}
      </tbody><tfoot><tr><td colspan="5"><strong>${esc(t('total'))}</strong></td><td class="num"><strong id="q-sum">—</strong></td></tr></tfoot></table></div>
      <div class="form-grid" style="margin-top:12px">
        <label class="field"><span>${esc(t('rfq_delivery_days'))}</span><input type="number" min="0" step="1" name="days" value="${x.delivery_days ?? ''}"></label>
        <label class="field"><span>${esc(t('notes'))}</span><input name="qnotes" value="${esc(x.quote_notes ?? '')}"></label>
      </div><p class="hint">${esc(t('rfq_prices_hint'))}</p>`,
    onOpen: (form) => {
      const calc = () => {
        let sum = 0; let any = false;
        $$('input[name^=p_]', form).forEach((inp) => {
          const id = inp.name.slice(2); const v = inp.value === '' ? null : Number(inp.value) * Number(inp.dataset.q);
          $(`[data-tot="${id}"]`, form).textContent = v == null ? '—' : num(v);
          const l = r.rfq_lines.find((z) => String(z.id) === id);
          const x = priceRise({ ...l, unit_price: inp.value });
          $(`[data-rise="${id}"]`, form).innerHTML = x ? riseHtml(x) : pstat(l.item_id) ? `<small class="muted">${esc(t('last_price'))}: ${num(pstat(l.item_id).last_price)}</small>` : '';
          if (v != null) { sum += v; any = true; }
        });
        $('#q-sum', form).textContent = any ? money(sum) : '—';
      };
      form.addEventListener('input', calc); calc();
    },
    onSubmit: async (form) => {
      const rows = r.rfq_lines.map((l) => ({ l, v: form[`p_${l.id}`].value })).filter((z) => z.v !== '');
      await q(sb.from('rfq_quotes').delete().eq('rfq_supplier_id', x.id));
      if (rows.length) await q(sb.from('rfq_quotes').insert(rows.map((z) => ({ rfq_supplier_id: x.id, rfq_line_id: z.l.id, unit_price: Number(z.v) }))));
      await q(sb.from('rfq_suppliers').update({
        quoted_at: rows.length ? new Date().toISOString() : null,
        delivery_days: form.days.value === '' ? null : Number(form.days.value), quote_notes: form.qnotes.value.trim() || null,
      }).eq('id', x.id));
      return true;
    },
  });
}

// offers with their totals; complete = the supplier priced every line
function rfqOffers(r) {
  const price = (x, l) => { const v = x.rfq_quotes.find((qq) => qq.rfq_line_id === l.id)?.unit_price; return v == null ? null : Number(v); };
  const all = r.rfq_suppliers.filter((x) => (x.rfq_quotes ?? []).length).map((x) => ({
    x, name: x.suppliers?.name ?? '', prices: r.rfq_lines.map((l) => price(x, l)),
    total: Math.round(r.rfq_lines.reduce((s, l) => s + (price(x, l) ?? 0) * Number(l.quantity), 0) * 1e6) / 1e6,
    complete: r.rfq_lines.every((l) => price(x, l) != null),
  }));
  const ranked = all.filter((o) => o.complete).sort((a, b) => a.total - b.total || (a.x.delivery_days ?? 999) - (b.x.delivery_days ?? 999));
  return { all, ranked, best: ranked[0] ?? null, avg: ranked.length > 1 ? ranked.reduce((s, o) => s + o.total, 0) / ranked.length : null };
}
const rfqDays = (d) => (d == null ? '—' : d === 0 ? t('dur_same_day') : durText(d * 1440));

// price comparison: winners' podium (complete offers), unit prices with the cheapest per line highlighted, then the saving
function rfqComparisonHtml(r, canPick) {
  const { all, ranked, best, avg } = rfqOffers(r);
  if (!all.length) return `<div class="empty">${esc(t('rfq_no_quotes'))}</div>`;
  const isChosen = (o) => r.chosen_supplier_id === o.x.supplier_id;
  const place = (o, i) => (o ? `<div class="pod-col p${i + 1}">
      ${best && o.total === best.total ? `<b class="pod-badge">★ ${esc(t('rfq_lowest'))}</b>` : ''}
      <h4>${isChosen(o) ? '✓ ' : ''}${esc(o.name)}</h4><strong>${money(o.total)}</strong><small>${esc(t('rfq_deliver'))}: ${esc(rfqDays(o.x.delivery_days))}</small>
      <div class="pod-block" aria-hidden="true"><span>${i + 1}</span></div></div>` : '');
  const target = all.find(isChosen) ?? best;
  // saved = the average of the complete offers minus the chosen one, as trg_po_rfq_saving stores it on the order
  const diff = target?.complete && avg != null ? Math.round((avg - target.total) * 1000) / 1000 : null;
  const bar = target ? `<div class="rfq-win"><div>${diff > 0 ? `<strong>${esc(t('rfq_saved').replace('{v}', money(diff)))}</strong><small>${esc(t(target === best ? 'rfq_saved_best' : 'rfq_saved_sub').replace('{a}', money(avg)))}</small>`
      : `<small>${esc(t(avg == null ? 'rfq_one_offer' : 'rfq_same_price'))}</small>`}</div>
      ${canPick && target === best ? `<button class="btn rfq-win-btn no-print" data-pick="${best.x.supplier_id}">${esc(t('rfq_pick').replace('{s}', best.name))}</button>` : isChosen(target) ? `<b>✓ ${esc(target.name)}</b>` : ''}</div>` : '';
  const lowest = r.rfq_lines.map((l, i) => { const ps = all.map((o) => o.prices[i]).filter((v) => v != null); return ps.length > 1 ? Math.min(...ps) : null; });
  const ch = (o) => (isChosen(o) ? 'chosen' : '');
  return `${ranked.length ? `<div class="podium"><div class="pod-top"><span>${esc(t('rfq_got').replace('{q}', all.length).replace('{n}', r.rfq_suppliers.length))}</span></div>
      <div class="pod-towers">${TOWERS_SVG}</div><div class="pod-row">${place(ranked[1], 1)}${place(ranked[0], 0)}${place(ranked[2], 2)}</div>${SADU}</div>` : ''}
    <div class="table-wrap"><table class="cmp-table"><thead><tr><th>${esc(t('rfq_unit_price'))}</th>${all.map((o) => `<th class="num ${ch(o)}">${isChosen(o) ? '✓ ' : ''}${esc(o.name)}</th>`).join('')}</tr></thead><tbody>
    ${r.rfq_lines.map((l, i) => `<tr><td data-label=""><div class="cmp-item">${itemArt(l.items?.name_ar, l.items?.name_en)}<span><strong>${esc(nm(l.items))}</strong> <small class="muted">${num(l.quantity, 3)} ${esc(l.unit || l.items?.unit || '')}</small>${pstat(l.item_id) ? `<small class="muted no-print cmp-last">${esc(t('last_price'))}: ${num(pstat(l.item_id).last_price)}</small>` : ''}</span></div></td>
        ${all.map((o) => `<td class="num ${ch(o)}">${o.prices[i] == null ? '<span class="muted">—</span>' : `<span class="${o.prices[i] === lowest[i] ? 'low' : ''}">${fils(o.prices[i])}</span>`}</td>`).join('')}</tr>`).join('')}</tbody>
    <tfoot>
      <tr><td data-label=""><strong>${esc(t('total'))}</strong></td>${all.map((o) => `<td class="num ${ch(o)}"><strong>${money(o.total)}</strong>${o.complete ? '' : `<br><small class="muted">${esc(t('rfq_incomplete'))}</small>`}</td>`).join('')}</tr>
      <tr><td data-label=""><strong>${esc(t('rfq_deliver'))}</strong></td>${all.map((o) => `<td class="num ${ch(o)}">${esc(rfqDays(o.x.delivery_days))}</td>`).join('')}</tr>
      ${all.some((o) => supRate(o.x.supplier_id)?.score != null) ? `<tr class="no-print"><td data-label=""><strong>${esc(t('sr_title'))}</strong></td>${all.map((o) => `<td class="num ${ch(o)}">${srSmall(o.x.supplier_id) || esc(t('sr_none'))}</td>`).join('')}</tr>` : ''}
      ${all.some((o) => o.x.quote_notes) ? `<tr><td data-label="">${esc(t('notes'))}</td>${all.map((o) => `<td class="${ch(o)}"><small>${esc(o.x.quote_notes ?? '')}</small></td>`).join('')}</tr>` : ''}
      ${canPick ? `<tr class="no-print"><td data-label=""></td>${all.map((o) => `<td class="num"><button class="btn sm" data-pick="${o.x.supplier_id}">✓ ${esc(t('rfq_choose'))}</button></td>`).join('')}</tr>` : ''}
    </tfoot></table></div>${bar}`;
}

// the supplier's own pricing link: WhatsApp or copy
async function rfqLinkDialog(r, x) {
  const token = await q(sb.rpc('rfq_link_make', { p_rfq_supplier: x.id }));
  const link = new URL(`quote.html#${token}`, location.href).href;
  const message = t('rfq_link_msg').replace('{num}', r.number).replace('{link}', link).replace('{company}', COMPANY_NAME[state.lang])
    + (r.needed_by ? `\n${t('rfq_reply_by')}: ${dt(r.needed_by)}` : '');
  const sent = () => { if (!x.sent_at) { x.sent_at = new Date().toISOString(); sb.from('rfq_suppliers').update({ sent_at: x.sent_at }).eq('id', x.id).then(() => {}); } };
  const phone = waNumber(x.suppliers?.phone);
  return openModal({
    title: `🔗 ${t('rfq_link_title')} — ${x.suppliers?.name ?? ''}`,
    body: `<div class="notice">${esc(t('rfq_link_note'))}</div>
      <label class="field"><span>${esc(t('wa_message'))}</span><textarea name="msg" rows="7">${esc(message)}</textarea></label>
      <div class="wa-row"><strong>${esc(x.suppliers?.name ?? '')}</strong>
        ${phone ? `<button type="button" class="btn sm wa-btn" data-wa="${esc(phone)}">📲 ${esc(x.suppliers.phone)}</button>` : `<small class="muted">${esc(t('wa_no_number'))}</small>`}</div>
      <div class="wa-row"><input name="wa_free" type="tel" dir="ltr" placeholder="9xxxxxxx"><button type="button" class="btn sm wa-btn" data-wa-free>📲 ${esc(t('send'))}</button></div>
      <div class="wa-row"><input name="link" dir="ltr" readonly value="${esc(link)}"><button type="button" class="btn sm" data-copy>⧉ ${esc(t('rfq_link_copy'))}</button></div>`,
    onOpen: (form) => {
      const go = (n) => { window.open(waLink(n, form.msg.value), '_blank'); sent(); };
      const b = $('[data-wa]', form); if (b) b.onclick = () => go(b.dataset.wa);
      $('[data-wa-free]', form).onclick = () => {
        if (!waNumber(form.wa_free.value)) { toast(t('wa_bad_number'), true); form.wa_free.focus(); return; }
        go(form.wa_free.value);
      };
      $('[data-copy]', form).onclick = async () => {
        try { await navigator.clipboard.writeText(link); } catch { form.link.select(); document.execCommand('copy'); }
        toast(t('rfq_link_copied')); sent();
      };
    },
  });
}

const rfqQuoted = (x) => !!x.quoted_at || (x.rfq_quotes ?? []).length > 0;
function rfqStepper(r) {
  const st = [['done'], [r.status === 'closed' ? 'done' : 'current']];
  return `<div class="stepper rfq-stepper">${[[1, 'rfq_step1', 'rfq_step1_who'], [2, 'rfq_step2', isMaint(r.request_type) ? 'mstep2_who' : 'rfq_step2_who']].map(([n, a, b], i) => `<div class="step ${st[i][0]}">
    <div class="dot">${st[i][0] === 'done' ? '✓' : n}</div><div class="lbl">${esc(t(a))}<small>${esc(t(b))}</small></div></div>`).join('<div class="bar-line"></div>')}
    <div class="rfq-progress muted">${esc(t('rfq_progress').replace('{s}', r.rfq_suppliers.filter((x) => x.sent_at).length).replace('{q}', r.rfq_suppliers.filter(rfqQuoted).length).replace('{n}', r.rfq_suppliers.length))}</div></div>`;
}

async function pageRfq(el, id) {
  if (!id) { location.hash = '#/requests'; return; }
  await loadRefs();
  const r = await q(sb.from('rfqs').select(RFQ_SELECT).eq('id', id).single());
  r.rfq_lines.sort((a, b) => a.id - b.id);
  r.rfq_suppliers.sort((a, b) => a.id - b.id);
  const open = r.status === 'open';
  const canR = canT(r.request_type, 'rfq'); const canP = canT(r.request_type, 'pr');
  const mine = r.created_by === state.session.user.id;
  const ownerEdit = mine && open && !r.rfq_suppliers.length;
  const u = r.unit_id ? unitById(r.unit_id) : null;
  const chosen = r.rfq_suppliers.find((x) => x.supplier_id === r.chosen_supplier_id);
  // يطلب عروض الأسعار والسعر مخفي عنه: يختار الموردين ويرسل لهم، ولا تظهر له الأسعار ولا المقارنة
  const noPrice = isMaint(r.request_type) && mpriceHidden();
  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="${prPath(r.request_type)}" data-rfq-back>${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>${esc(t('rfq_doc'))} — ${esc(r.number)} ${rfqBadge(r.status)}</h1>
      <div class="btn-row no-print">
        ${(canR && open) || ownerEdit ? `<button class="btn" data-act="edit">✎ ${esc(t('edit'))}</button>` : ''}
        ${canR && canP && !r.pr_id ? `<button class="btn ${open ? '' : 'primary'}" data-act="to-pr">⇢ ${esc(t('rfq_to_pr'))}</button>` : ''}
        ${canR && !open ? `<button class="btn" data-act="reopen">${esc(t('rfq_reopen'))}</button>` : ''}
        ${canR || ownerEdit || canT(r.request_type, 'del_pr') ? `<button class="btn danger" data-act="del">${esc(t('delete'))}</button>` : ''}
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    ${rfqStepper(r)}
    <div class="card card-pad meta">
      <div><small>${esc(t('requested_by'))}</small>${esc(r.creator?.full_name ?? '—')}</div>
      <div><small>${esc(t('date'))}</small>${esc(dt(r.created_at))}</div>
      <div><small>${esc(t('deliver_to'))}</small>${esc(r.warehouses ? whLabel(r.warehouses) : '—')}</div>
      ${u ? `<div><small>${esc(t('bunit'))}</small>${esc(unitLabel(u))}</div>` : ''}
      <div><small>${esc(t('req_type'))}</small>${rtBadge(r.request_type) || '—'}</div>
      <div><small>${esc(t('rfq_reply_by'))}</small>${esc(r.needed_by ? dt(r.needed_by) : '—')}</div>
      ${chosen ? `<div><small>${esc(t('rfq_chosen'))}</small><strong>✓ ${esc(chosen.suppliers?.name ?? '')}</strong></div>` : ''}
      ${r.pr_id ? `<div><small>${esc(t('request_doc'))}</small><a href="${prPath(r.request_type, r.pr_id)}">${esc(t('open_pr'))}</a></div>` : ''}
      ${r.notes ? `<div><small>${esc(t('notes'))}</small>${esc(r.notes)}</div>` : ''}
    </div>
    <div class="card"><div class="table-wrap"><table><thead><tr>
      <th class="ln">${esc(t('line_no'))}</th><th>${esc(t('item'))}</th><th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th></tr></thead><tbody>
      ${r.rfq_lines.map((l, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(`${l.items?.sku ?? ''} — ${nm(l.items)}`)}</td>
        <td class="num">${num(l.quantity, 3)}</td><td>${esc(l.unit || l.items?.unit || '')}</td></tr>`).join('')}
    </tbody></table></div></div>
    ${noPrice && !canR ? '' : `<div class="card"><div class="card-pad rfq-sec-head"><h3>${esc(t('rfq_suppliers'))}</h3>
      ${canR && open ? `<button class="btn sm primary no-print" data-act="add-sup">+ ${esc(t('rfq_add_suppliers'))}</button>` : ''}</div>
      ${canR && open ? `<p class="hint no-print" style="margin:0 16px 8px">${esc(t('rfq_send_hint'))}</p>` : ''}
      <div class="table-wrap"><table><thead><tr><th>${esc(t('supplier'))}</th><th>${esc(t('phone'))}</th><th>${esc(t('rfq_sent_col'))}</th><th>${esc(t('rfq_quote_col'))}</th><th class="no-print"></th></tr></thead><tbody>
      ${r.rfq_suppliers.map((x) => `<tr class="${x.supplier_id === r.chosen_supplier_id ? 'row-chosen' : ''}"><td><strong>${x.supplier_id === r.chosen_supplier_id ? '✓ ' : ''}${esc(x.suppliers?.name ?? '')}</strong></td><td dir="ltr">${esc(x.suppliers?.phone ?? '—')}</td>
        <td>${x.sent_at ? `<span class="badge ok" style="white-space:nowrap">✓ ${esc(t('rfq_sent'))}</span> <small class="muted">${esc(dt(x.sent_at, true))}</small>` : `<span class="badge">${esc(t('rfq_not_sent'))}</span>`}</td>
        <td>${rfqQuoted(x) ? `<span class="badge ok" style="white-space:nowrap">✓ ${esc(t('rfq_quoted'))}</span>` : `<span class="badge">${esc(t('rfq_waiting'))}</span>`}</td>
        <td class="actions rfq-acts no-print">${canR ? `${open ? `<button class="btn sm primary" data-link="${x.id}">🔗 ${esc(t('rfq_link'))}</button>` : ''}
          <button class="btn sm" data-send="${x.id}">📄 ${esc(t('rfq_send'))}</button>
          ${open ? `${noPrice ? '' : `<button class="btn sm" data-quote="${x.id}">💰 ${esc(t('rfq_enter_prices'))}</button>`}
          <button class="btn sm danger" data-rm="${x.id}">✕</button>` : ''}` : ''}</td></tr>`).join('')
        || `<tr><td colspan="99" class="empty">${esc(t(canR ? 'rfq_no_suppliers' : isMaint(r.request_type) ? 'rfq_wait_purchasing_m' : 'rfq_wait_purchasing'))}</td></tr>`}
      </tbody></table></div></div>
    ${noPrice ? '' : `<div class="card"><div class="card-pad"><h3 style="margin:0">⚖ ${esc(t('rfq_compare'))}</h3></div>${rfqComparisonHtml(r, canR && open)}</div>`}`}`;
  const refresh = () => pageRfq(el, id);
  const wrap = (fn) => async () => { try { await fn(); } catch (e) { toast(errMsg(e), true); } };

  $$('[data-send]', el).forEach((b) => { b.onclick = wrap(async () => {
    const x = r.rfq_suppliers.find((s) => s.id === Number(b.dataset.send));
    await sendPdfDialog({
      title: `${t('rfq_doc')} ${r.number} — ${x.suppliers?.name ?? ''}`,
      makeFile: () => buildRfqPdf(r, x.suppliers),
      caption: t('rfq_caption').replace('{num}', `${t('rfq_doc')}: ${r.number}`).replace('{company}', COMPANY_NAME[state.lang])
        + (r.needed_by ? `\n${t('rfq_reply_by')}: ${dt(r.needed_by)}` : ''),
      recips: [{ name: x.suppliers?.name, sub: t('supplier'), phone: x.suppliers?.phone }],
      linkPrefix: `rfq_pdf/${r.id}`,
      onSent: () => { if (!x.sent_at) { x.sent_at = new Date().toISOString(); sb.from('rfq_suppliers').update({ sent_at: x.sent_at }).eq('id', x.id).then(() => {}); } },
    });
    refresh();
  }); });
  $$('[data-link]', el).forEach((b) => { b.onclick = wrap(async () => {
    await rfqLinkDialog(r, r.rfq_suppliers.find((s) => s.id === Number(b.dataset.link))); refresh();
  }); });
  $$('[data-quote]', el).forEach((b) => { b.onclick = wrap(async () => {
    const x = r.rfq_suppliers.find((s) => s.id === Number(b.dataset.quote));
    if (await rfqQuoteForm(r, x)) { toast(t('saved')); refresh(); }
  }); });
  $$('[data-rm]', el).forEach((b) => { b.onclick = wrap(async () => {
    if (!(await confirmBox(t('confirm_delete')))) return;
    await q(sb.from('rfq_suppliers').delete().eq('id', Number(b.dataset.rm))); refresh();
  }); });
  $$('[data-pick]', el).forEach((b) => { b.onclick = wrap(async () => {
    const sid = Number(b.dataset.pick);
    const o = rfqOffers(r).all.find((z) => z.x.supplier_id === sid);
    // له صلاحية طلب الشراء: يختار ويُنشأ الطلب مباشرة. غيره: يعتمد العرض فقط، ويحوّله صاحب الصلاحية
    if (canP) {
      const prId = await openModal({
        title: t('rfq_award_confirm').replace('{s}', o.name).replace('{v}', money(o.total)), submitLabel: t('rfq_award_ok'),
        body: `<div class="notice">${esc(t('rfq_award_hint'))}</div>${r.request_type ? '' : reqTypeField('')}`,
        onSubmit: (form) => q(sb.rpc('rfq_award', { p_rfq: r.id, p_supplier: sid, p_total: o.total, p_type: r.request_type || form.request_type.value })),
      });
      if (prId) { toast(t('saved')); location.hash = prPath(r.request_type, prId); } else refresh();
      return;
    }
    if (!(await confirmBox(t('rfq_choose_confirm').replace('{s}', o.name)))) return;
    await q(sb.from('rfqs').update({ status: 'closed', chosen_supplier_id: sid, closed_at: new Date().toISOString() }).eq('id', r.id));
    toast(t('saved')); refresh();
  }); });
  $$('[data-act]', el).forEach((b) => { b.onclick = wrap(async () => {
    const act = b.dataset.act;
    if (act === 'edit') { if (await rfqForm(r)) { toast(t('saved')); refresh(); } }
    if (act === 'reopen') { await q(sb.from('rfqs').update({ status: 'open', chosen_supplier_id: null, closed_at: null }).eq('id', r.id)); refresh(); }
    if (act === 'add-sup') {
      const ok = await openModal({
        title: `+ ${t('rfq_add_suppliers')} — ${r.number}`, wide: true,
        body: rfqSuppliersPicker([], r.rfq_suppliers.map((x) => x.supplier_id)),
        onOpen: (form) => bindSuppliersPicker(form),
        onSubmit: async (form) => {
          const sups = pickedSuppliers(form);
          if (!sups.length) { toast(t('rfq_need_supplier'), true); return false; }
          await q(sb.from('rfq_suppliers').insert(sups.map((s) => ({ rfq_id: r.id, supplier_id: s }))));
          return true;
        },
      });
      if (ok) { toast(t('saved')); refresh(); }
    }
    if (act === 'del') {
      if (!(await confirmBox(`${t('delete')} — ${r.number}؟`))) return;
      await q(sb.from('rfqs').delete().eq('id', r.id)); toast(t('deleted')); location.hash = prPath(r.request_type);
    }
    if (act === 'to-pr') {
      const chosenX = chosen;
      const prId = await openModal({
        title: `⇢ ${t('rfq_to_pr')} — ${r.number}`,
        body: `<div class="notice">${esc(t('rfq_to_pr_hint'))}</div>
          ${isMaint(r.request_type) ? '<input type="hidden" name="request_type" value="maintenance">' : reqTypeField(r.request_type ?? '')}
          <label class="field" ${noPrice ? 'hidden' : ''}><span>${esc(t('supplier'))}</span><select name="supplier_id"><option value="">—</option>
            ${(noPrice ? [] : r.rfq_suppliers).map((x) => `<option value="${x.supplier_id}" ${x.supplier_id === r.chosen_supplier_id ? 'selected' : ''}>${esc(x.suppliers?.name ?? '')}</option>`).join('')}</select></label>`,
        submitLabel: t('submit_request'),
        onSubmit: async (form) => {
          const sid = form.supplier_id.value ? Number(form.supplier_id.value) : null;
          const offer = rfqOffers(r).all.find((o) => o.x.supplier_id === sid);
          if (offer) return q(sb.rpc('rfq_award', { p_rfq: r.id, p_supplier: sid, p_total: offer.total, p_type: form.request_type.value }));
          const sx = r.rfq_suppliers.find((x) => x.supplier_id === sid) ?? chosenX;
          const priceOf = (l) => (sx?.rfq_quotes ?? []).find((qq) => qq.rfq_line_id === l.id)?.unit_price ?? null;
          const pr = await q(sb.from('purchase_requests').insert({
            warehouse_id: r.warehouse_id, unit_id: r.unit_id, request_type: form.request_type.value, needed_by: r.needed_by,
            direct_unit: state.refs.warehouses.find((w) => w.id === r.warehouse_id)?.kind === 'site',
            notes: [r.notes, `${t('rfq_from')} ${r.number}`].filter(Boolean).join(' — '),
            supplier_id: sid, requested_by: state.session.user.id,
          }).select().single());
          try {
            await q(sb.from('purchase_request_lines').insert(r.rfq_lines.map((l) => ({ request_id: pr.id, item_id: l.item_id, quantity: l.quantity, unit: l.unit, unit_price: sid ? priceOf(l) : null }))));
          } catch (e) { await sb.from('purchase_requests').delete().eq('id', pr.id); throw e; }
          await sb.from('rfqs').update({ status: 'closed', pr_id: pr.id, chosen_supplier_id: sid ?? r.chosen_supplier_id, closed_at: r.closed_at ?? new Date().toISOString() }).eq('id', r.id);
          return pr.id;
        },
      });
      if (prId) { toast(t('saved')); location.hash = prPath(r.request_type, prId); } // يفتح بنوع الطلب نفسه
    }
  }); });
}

// اسم مقدّم الطلب أو المورد بخط عريض (بدون دائرة الحرف الأول)
const rmUser = (name) => name ? `<strong>${esc(name)}</strong>` : '—';

async function pageRequests(el, id, kind = 'contracting') {
  if (id) return pageRequestDetail(el, Number(id));
  const maint = kind === 'maintenance';
  const maskP = maint && mpriceHidden();
  let prQ = sb.from('purchase_requests').select(`${PR_SELECT}, purchase_request_lines(quantity,unit_price)`).order('created_at', { ascending: false });
  prQ = maint ? prQ.eq('request_type', 'maintenance') : prQ.or('request_type.is.null,request_type.neq.maintenance');
  const rfqQ = sb.from('rfqs').select('*, warehouses(code,name_ar,name_en,kind), creator:profiles!rfqs_created_by_fkey(full_name), rfq_lines(id), rfq_suppliers(id, sent_at, quoted_at)').order('created_at', { ascending: false });
  const [rows, rfqs, holders] = await Promise.all([
    maskP ? q(sb.rpc('maint_requests_masked')) : q(prQ),
    q(maint ? rfqQ.eq('request_type', 'maintenance') : rfqQ.or('request_type.is.null,request_type.neq.maintenance')),
    stepHolders(),
  ]);
  const only = prInboxOnly(kind); // page hidden for this account: show its approval inbox only
  const inbox = only ? myInbox(kind) : ownInbox(kind, holders);   // what waits for someone else stays in the open tab, with its stage
  const drafts = rows.filter((r) => r.status === 'draft');   // مسودات المستخدم (لا يرى غيره مسوداته)
  let tab = only ? 'inbox' : state.reqTab === 'rfq' ? 'rfq' : rows.some((r) => inbox.includes(r.status)) ? 'inbox' : 'open';
  state.reqTab = null;
  if (window.__rfqBack) { tab = 'rfq'; window.__rfqBack = 0; }
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t(maint ? 'mrequests' : 'requests'))}</h1>
      <div class="btn-row">
        ${(canT(kind, 'pr') || canT(kind, 'rfq')) && !only ? `<button class="btn" id="add-rfq">📋 ${esc(t('rfq_new'))}</button>` : ''}
        ${can('pr_store') ? `<button class="btn" id="add-store">🛒 ${esc(t('pr_for_store'))}</button>` : ''}
        ${can(maint ? 'mpr' : 'pr') ? `<button class="btn primary" id="add">+ ${esc(t(maint ? 'new_mrequest' : 'new_request'))}</button>` : ''}</div></div>
    <div class="workflow-strip">${prSteps(kind).map(([a, b], i) => `<div><b>${i + 1}</b><span>${esc(a)}</span><small>${esc(b)}</small></div>`).join('<i>›</i>')}</div>
    <div class="tabs">
      ${inbox.length ? `<button data-tab="inbox">${esc(t('tab_inbox'))} (${rows.filter((r) => inbox.includes(r.status)).length})</button>` : ''}
      ${only ? '' : `<button data-tab="open">${esc(t('tab_open'))} (${rows.filter((r) => PR_OPEN.includes(r.status)).length})</button>
      ${drafts.length ? `<button data-tab="drafts">📝 ${esc(t('tab_drafts'))} (${drafts.length})</button>` : ''}
      <button data-tab="all">${esc(t('tab_all'))} (${rows.length})</button>
      <button data-tab="rfq">📋 ${esc(t('rfqs_tab'))} (${rfqs.length})</button>`}
    </div>
    <div class="card"><div class="table-wrap"><table class="rep-modern"><thead><tr>
      <th>${esc(t('number'))}</th><th>${esc(t('req_type'))}</th><th>${esc(t('date'))}</th><th>${esc(t('requested_by'))}</th><th>${esc(t('deliver_to'))}</th>
      ${maskP ? '' : `<th>${esc(t('supplier'))}</th>`}<th class="num">${esc(t('lines'))}</th>${maskP ? '' : `<th class="num">${esc(t('total'))}</th>`}<th>${esc(t('status'))}</th></tr></thead>
      <tbody id="tbody"></tbody></table></div></div>`;
  const prHead = $('thead', el).innerHTML;
  const draw = () => {
    $$('[data-tab]', el).forEach((b) => b.classList.toggle('active', b.dataset.tab === tab));
    if (tab === 'rfq') {
      $('thead', el).innerHTML = `<tr><th>${esc(t('number'))}</th><th>${esc(t('date'))}</th><th>${esc(t('requested_by'))}</th><th>${esc(t('deliver_to'))}</th>
        <th class="num">${esc(t('lines'))}</th>${maskP ? '' : `<th>${esc(t('rfq_suppliers_short'))}</th>`}<th>${esc(t('status'))}</th></tr>`;
      $('#tbody', el).innerHTML = rfqs.length ? rfqs.map((x) => `<tr style="cursor:pointer" data-rfq="${x.id}">
        <td><strong>${esc(x.number)}</strong></td><td><span class="rm-date">${esc(dt(x.created_at))}</span></td><td>${rmUser(x.creator?.full_name)}</td>
        <td>${x.warehouses ? `<span class="rm-place">${esc(whLabel(x.warehouses))}</span>` : ''}${x.unit_id ? `<br><small class="muted">${esc(t('bunit'))}: ${esc(unitLabel(unitById(x.unit_id)))}</small>` : ''}</td>
        <td class="num">${x.rfq_lines.length}</td>${maskP ? '' : `<td>${x.rfq_suppliers.length ? `${x.rfq_suppliers.length} — ${esc(t('rfq_quoted'))}: ${x.rfq_suppliers.filter((s) => s.quoted_at).length}` : `<span class="muted">${esc(t(maint ? 'rfq_wait_purchasing_m' : 'rfq_wait_purchasing'))}</span>`}</td>`}
        <td>${rfqBadge(x.status)}</td></tr>`).join('') : `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`;
      return;
    }
    $('thead', el).innerHTML = prHead;
    const list = rows.filter((r) => tab === 'all' || (tab === 'open' ? PR_OPEN.includes(r.status) : tab === 'drafts' ? r.status === 'draft' : inbox.includes(r.status)));
    $('#tbody', el).innerHTML = list.length ? list.map((r) => `<tr style="cursor:pointer" data-id="${r.id}" class="${inbox.includes(r.status) ? 'row-attn' : ''}">
      <td><strong>${esc(r.number)}</strong></td><td>${rtBadge(r.request_type) || '—'}</td><td><span class="rm-date">${esc(dt(r.created_at, true))}</span></td><td>${rmUser(r.requester?.full_name)}</td>
      <td>${r.warehouses ? `<span class="rm-place">${esc(whLabel(r.warehouses))}</span>` : ''}${r.unit_id ? `<br><small class="muted">${esc(t('bunit'))}: ${esc(unitLabel(unitById(r.unit_id)))}</small>` : ''}</td>${maskP ? '' : `<td>${esc(r.suppliers?.name ?? '—')}</td>`}
      <td class="num">${r.purchase_request_lines.length}</td>
      ${maskP ? '' : `<td class="num">${prTotal(r.purchase_request_lines) ? `<span class="rm-num">${num(prTotal(r.purchase_request_lines))}</span>` : '—'}</td>`}
      <td>${prBadge(r.status, r.request_type)}</td></tr>`).join('') : `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`;
  };
  draw();
  $$('[data-tab]', el).forEach((b) => { b.onclick = () => { tab = b.dataset.tab; draw(); }; });
  $('#tbody', el).onclick = (e) => {
    const tr = e.target.closest('tr[data-id]'); if (tr) location.hash = prPath(kind, tr.dataset.id);
    const rq = e.target.closest('tr[data-rfq]'); if (rq) location.hash = `#/rfq/${rq.dataset.rfq}`;
  };
  $('#add-rfq', el)?.addEventListener('click', async () => {
    await loadRefs();
    const nid = await rfqForm(null, kind);
    if (nid) { toast(t('saved')); location.hash = `#/rfq/${nid}`; }
  });

  $('#add', el)?.addEventListener('click', () => newRequestDialog({ kind }));
  $('#add-store', el)?.addEventListener('click', () => newRequestDialog({ store: true, kind }));
}

// هل يُكرَّر الطلب كطلب للمخزن؟ (طلب القسيمة الذي حُوّل لمخزنها عند التسعير يُكرَّر كطلب قسيمة عادي)
const copyIsStore = (r) => r.warehouses?.kind !== 'site' || (!r.direct_unit && !r.unit_id && can('pr_store'));
const canCopyPr = (r) => r.status !== 'draft' && (copyIsStore(r) ? can('pr_store') : canT(r.request_type, 'pr'));

// طلب شراء جديد: العادي للقسائم (بدون تخزين)، و"طلب شراء للمخزن" للمخازن (يُخزَّن) — نفس المراحل
// "حفظ الطلب" يحفظه مسودة لا يراها غير صاحبها، ويُعدَّل بنفس النافذة (draft) ثم يُقدَّم
// "تكرار الطلب" (copy): طلب جديد معبّأ بأصناف طلب سابق وكمياته ووجهته، يراجعه المستخدم ثم يقدّمه (بدون أسعار أو مورد)
async function newRequestDialog({ store = false, draft = null, copy = null, kind = 'contracting' } = {}) {
  if (draft) { store = !draft.direct_unit; kind = prKind(draft.request_type); }
  if (copy) { store = copyIsStore(copy); kind = prKind(copy.request_type); }
  const from = draft ?? copy;   // مصدر التعبئة
  // صنف موقوف لا يُطلب من جديد: يُستبعد مع تنبيه باسمه
  const stopped = copy ? copy.purchase_request_lines.filter((l) => !activeI().some((i) => i.id === l.item_id)) : [];
  const fromLines = (from?.purchase_request_lines ?? []).filter((l) => !stopped.includes(l));
  const maint = kind === 'maintenance';
  let getLines;
  let wCheck = () => true;
  const header = (form) => ({
    warehouse_id: Number(form.warehouse_id.value), unit_id: !store && form.unit_id.value ? Number(form.unit_id.value) : null,
    request_type: kind, needed_by: form.needed_by.value || null, notes: form.notes.value.trim() || null,
  });
  // كتابة الطلب وبنوده: جديد (مسودة أو مقدَّم) أو تحديث مسودة موجودة
  const save = async (form, status, lines) => {
    if (draft) {
      await q(sb.from('purchase_requests').update(header(form)).eq('id', draft.id));
      await q(sb.from('purchase_request_lines').delete().eq('request_id', draft.id));
      if (lines.length) await q(sb.from('purchase_request_lines').insert(lines.map((l) => ({ ...l, request_id: draft.id }))));
      if (status === 'submitted') await q(sb.rpc('pr_action', { p_id: draft.id, p_action: 'submit', p_comment: null }));
      return draft.id;
    }
    const pr = await q(sb.from('purchase_requests').insert({
      ...header(form),
      // طلب القسيمة بدون تخزين (مدير المشتريات يغيّره عند التسعير)، وطلب المخزن يُخزَّن
      direct_unit: !store, status, requested_by: state.session.user.id,
    }).select().single());
    try {
      if (lines.length) await q(sb.from('purchase_request_lines').insert(lines.map((l) => ({ ...l, request_id: pr.id }))));
    } catch (e) { await sb.from('purchase_requests').delete().eq('id', pr.id); throw e; }
    return pr.id;
  };
  let savedDraft = false;
  const newId = await openModal({
    title: draft ? `${t('edit_draft')} — ${draft.number}` : copy ? `${t('repeat_request')} — ${copy.number}` : `${t(store ? 'pr_for_store' : maint ? 'new_mrequest' : 'new_request')}${store ? ` — ${t(`rt_${kind}`)}` : ''}`, wide: true,
    body: `${copy ? `<div class="notice">${esc(t('repeat_hint'))}</div>` : ''}
      ${stopped.length ? `<div class="notice danger">${esc(t('repeat_stopped'))}: ${esc(stopped.map((l) => nm(l.items)).join('، '))}</div>` : ''}
      <div class="form-grid">
        <label class="field req"><span>${esc(t(store ? 'warehouse' : 'building'))}</span><select name="warehouse_id" required>${whOptions({ empty: '—', only: store ? undefined : 'site', selected: from?.warehouse_id })}</select></label>
        ${store ? '' : unitFieldHtml()}
        <div class="field"><span>${esc(t('req_type'))}</span><div style="padding:8px 0">${rtBadge(kind)}</div></div>
        <label class="field"><span>${esc(t('needed_by'))}</span><input type="date" name="needed_by" value="${esc(draft?.needed_by ?? '')}"></label>
        <label class="field full"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(draft?.notes ?? '')}"></label></div>
      <h3>${esc(t('lines'))}</h3>${linesEditorHtml(false)}`,
    submitLabel: t('submit_request'),
    onOpen: (form, close) => {
      getLines = initLinesEditor(form, false, fromLines.map((l) => ({ item_id: l.item_id, quantity: l.quantity, unit: l.unit })));
      // زر "حفظ الطلب" بجانب "تقديم الطلب": يحفظ بدون تقديم ولا يحتاج كل الحقول
      const sub = $('button[type=submit]', form);
      const keep = document.createElement('button');
      keep.type = 'button'; keep.className = 'btn'; keep.textContent = `💾 ${t('save_draft')}`;
      sub.before(keep);
      keep.onclick = async () => {
        if (!form.warehouse_id.value) { toast(t('err_required'), true); form.warehouse_id.focus(); return; }
        // صنف بدون كمية لا يُحفظ، فننبّه بدل أن يضيع
        if ($$('#lines tr', form).some((tr) => $('[name=litem]', tr).value && !(Number($('[name=lqty]', tr).value) > 0))) { toast(t('draft_need_qty'), true); return; }
        keep.disabled = true;
        try { const id = await save(form, 'draft', getLines()); savedDraft = true; close(id); } catch (e) { toast(errMsg(e), true); keep.disabled = false; }
      };
      if (store) return;
      bindUnitField(form, 'warehouse_id', from?.unit_id ?? null);
      wCheck = bindWarrantyWarn(form, () => form.unit_id.value, () => getLines(), draft ? { pr: draft.id } : {});
    },
    onSubmit: async (form) => {
      if (!linesComplete(form)) return false;
      const lines = getLines();
      if (!lines.length) { toast(t('err_NEED_LINES'), true); return false; }
      if (!wCheck()) return false;
      return save(form, 'submitted', lines);
    },
  });
  if (newId) { toast(t(savedDraft ? 'draft_saved' : 'saved')); location.hash = prPath(kind, newId); }
  return newId;
}

function prStepper(r) {
  // step index of current status
  const cur = isMaint(r.request_type)
    ? { draft: 1, submitted: 2, returned: 2, priced: 3, prop_approved: 4, gm_approved: 5, fin_approved: 6, ordered: 7, rejected: r.fin_at ? 5 : r.gm_at ? 4 : 3, cancelled: 1 }[r.status]
    : { draft: 1, submitted: 2, returned: 2, priced: 3, gm_approved: 4, fin_approved: 5, ordered: 6, rejected: r.fin_at ? 4 : 3, cancelled: 1 }[r.status];
  // تاريخ ووقت إنجاز كل مرحلة (آخر حدث للمرحلة، بتوقيت الكويت)
  const acts = isMaint(r.request_type) ? ['submit', 'price', 'prop_approve', 'gm_approve', 'fin_approve', 'final_approve']
    : ['submit', 'price', 'gm_approve', 'fin_approve', 'final_approve'];
  const evs = r.purchase_request_events ?? [];
  const at = (a) => [...evs].reverse().find((e) => e.action === a)?.created_at;
  return `<div class="stepper">${prSteps(r.request_type).map(([title, who], i) => {
    const n = i + 1;
    let cls = n < cur ? 'done' : n === cur ? 'current' : '';
    if (n === cur && (r.status === 'rejected' || r.status === 'cancelled')) cls = 'stopped';
    if (r.status === 'cancelled' && n === 1) cls = 'stopped';
    const when = cls === 'done' ? at(acts[i]) : null;
    return `<div class="step ${cls}"><div class="dot">${cls === 'done' ? '✓' : cls === 'stopped' ? '✕' : n}</div>
      <div class="lbl">${esc(title)}<small>${esc(who)}</small>${when ? `<time class="step-at">🕒 ${esc(dt(when, true))}</time>` : ''}</div></div>`;
  }).join('<div class="bar-line"></div>')}</div>`;
}

async function pageRequestDetail(el, id) {
  const freshPrices = refreshPriceStats();
  // بدون السعر والمورد: قاعدة البيانات ترسل الطلب من غيرهما
  const masked = mpriceHidden() ? (await q(sb.rpc('maint_requests_masked', { p_id: id })))[0] : null;
  const r = masked ?? await q(sb.from('purchase_requests')
    .select(`${PR_SELECT}, purchase_request_lines(*, items(sku,name_ar,name_en,unit)), purchase_request_events(*, profiles(full_name, role))`)
    .eq('id', id).single());
  r.purchase_request_lines.sort((a, b) => a.id - b.id);
  r.purchase_request_events.sort((a, b) => a.id - b.id);
  // أوامر الشراء الصادرة من الطلب (أمر لكل مورد)
  const pos = ['ordered'].includes(r.status) || r.po_id
    ? await q(sb.from('purchase_orders').select('id, number, status, supplier_id, request_type, request_id, invoice_no, invoice_path, invoice_name, invoice_files, payment_method, cheque_no, paid, due_date, proof_path, proof_name, proof_files, suppliers(name)').eq('request_id', r.id).order('id')) : [];
  const po = pos.find((x) => x.id === r.po_id) ?? pos[0] ?? null;
  const s = r.status;
  const rt = r.request_type;
  const maint = isMaint(rt);
  const steps = prSteps(rt);
  // عنوان لوحة المرحلة: رقم المرحلة في مسار هذا النوع
  const stepHead = (n) => `${esc(steps[n - 1][0])} — ${esc(steps[n - 1][1])}`;
  const mine = r.requested_by === state.session.user.id;
  const canPrice = canT(rt, 'price') && ['submitted', 'returned'].includes(s);
  const canProp = maint && can('mprop') && s === 'priced';
  const canGM = canT(rt, 'gm') && s === (maint ? 'prop_approved' : 'priced');
  const canFin = canT(rt, 'finance') && s === 'gm_approved';
  const canFinal = canT(rt, 'price_final') && s === 'fin_approved';
  // الفاتورة والدفع: على الطلب قبل صدور الأمر، ثم على أمر الشراء (وتبقى هنا لمن لا تفتح له صفحة الأوامر)
  const doc = pos.length ? (canView('orders') || !po ? null : { kind: 'po', rec: po }) : { kind: 'pr', rec: r };
  const docRec = doc?.rec ?? r;
  const docOpen = doc && !canPrice && !['draft', 'cancelled', 'rejected'].includes(s) && doc.rec.status !== 'cancelled';
  const lines = r.purchase_request_lines;
  const hasPrices = lines.some((l) => l.unit_price != null);
  // مورد كل بند: مورده الخاص أو مورد الطلب
  const lineSid = (l) => l.supplier_id ?? r.supplier_id ?? null;
  const supIds = [...new Set(lines.map(lineSid))];
  const multiSup = supIds.length > 1;
  const supSum = (sid) => prTotal(lines.filter((l) => lineSid(l) === sid));
  // وجهة الطلب داخل القسيمة: مخزن القسيمة أو إحدى وحداتها (بدون تخزين)
  const isSite = r.warehouses?.kind === 'site';
  const destUnits = canPrice && isSite && isAdmin() ? unitsOfWh(r.warehouse_id) : [];
  const destNow = r.direct_unit ? (r.unit_id ? String(r.unit_id) : 'plot') : 'store';

  // ميزانية القسيمة: تنبيه لمن يوافق على الطلب قبل إصدار أمر الشراء
  const budgetHtml = PR_OPEN.includes(s) && hasPrices ? await budgetNoticeHtml(r.warehouse_id, prTotal(lines) - Number(r.discount || 0)).catch(() => '') : '';

  // ارتفاع السعر عن آخر شراء: قبل صدور الأمر فقط، لأن سعر الأمر نفسه يصير بعدها «آخر سعر»
  await freshPrices;
  const rises = PR_OPEN.includes(s) && hasPrices;
  const readOnlyLines = `<div class="table-wrap"><table><thead><tr>
      <th class="ln-col">${esc(t('line_no'))}</th><th>${esc(t('item'))}</th><th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th>
      ${multiSup ? `<th>${esc(t('line_supplier'))}</th>` : ''}
      ${hasPrices ? `<th class="num">${esc(t('unit_price'))}</th><th class="no-print">${esc(t('price_history'))}</th><th class="num">${esc(t('total'))}</th>` : ''}</tr></thead><tbody>
      ${lines.map((l, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(l.items.sku)} — ${esc(nm(l.items))}</td><td class="num">${num(l.quantity, 3)}</td><td>${esc(l.unit || l.items.unit)}</td>
        ${multiSup ? `<td>${esc(supNameOf(lineSid(l)) || '—')}</td>` : ''}
        ${hasPrices ? `<td class="num ${pstat(l.item_id) && (Number(l.unit_price) > Number(pstat(l.item_id).avg_price) || (rises && priceRise(l))) ? 'neg' : ''}">${num(l.unit_price)}</td><td class="no-print lhist">${priceHistoryHtml(l.item_id, Number(l.unit_price), rises ? priceRise(l) : null)}${rises ? riseHtml(priceRise(l)) : ''}</td><td class="num">${num(Number(l.quantity) * Number(l.unit_price || 0))}</td>` : ''}</tr>`).join('')}
    </tbody>${hasPrices ? `<tfoot>${multiSup ? supIds.map((sid) => `<tr class="sup-sum"><td colspan="6">${esc(t('total'))} — ${esc(supNameOf(sid) || t('no_supplier'))}</td><td class="no-print"></td><td class="num">${esc(money(supSum(sid)))}</td></tr>`).join('') : ''}
      <tr><td colspan="${multiSup ? 6 : 5}">${esc(t('total'))}</td><td class="no-print"></td><td class="num">${esc(money(prTotal(lines)))}</td></tr>
      ${Number(r.discount) > 0 ? `<tr><td colspan="${multiSup ? 6 : 5}">${esc(t('po_discount'))}${multiSup ? ` — ${esc(supNameOf(r.supplier_id) || '')}` : ''}</td><td class="no-print"></td><td class="num">- ${esc(money(r.discount))}</td></tr>
      <tr><td colspan="${multiSup ? 6 : 5}">${esc(t('po_net'))}</td><td class="no-print"></td><td class="num">${esc(money(prTotal(lines) - Number(r.discount)))}</td></tr>` : ''}</tfoot>` : ''}</table></div>`;

  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="${prPath(rt)}">${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>${esc(t(maint ? 'mrequest_doc' : 'request_doc'))} — ${esc(r.number)} ${prBadge(s, rt)}</h1>
      <div class="btn-row">
        ${pos.map((x) => `<a class="btn primary" href="#/orders/${x.id}">${esc(t('view_po'))} ${esc(x.number)}${pos.length > 1 ? ` — ${esc(x.suppliers?.name ?? '')}` : ''}</a>`).join('')}
        ${s === 'draft' && mine ? `<button class="btn" data-act="draft-edit">✎ ${esc(t('edit_draft'))}</button>
          <button class="btn primary" data-act="draft-submit">${esc(t('submit_request'))}</button>
          <button class="btn danger" data-act="draft-del">✕ ${esc(t('delete_draft'))}</button>` : ''}
        ${s === 'submitted' && (mine || canT(rt, 'del_pr')) ? `<button class="btn danger" data-act="cancel">${esc(t('cancel_request'))}</button>` : ''}
        ${docOpen && canDoc(rt, 'invoice') ? `<button class="btn" data-act="invoice">📄 ${esc(t('supplier_invoice'))}</button>` : ''}
        ${docOpen && canDoc(rt, 'pay') ? `<button class="btn" data-act="payment">💳 ${esc(t('payment'))}</button>` : ''}
        ${canCopyPr(r) ? `<button class="btn" data-act="copy">🔁 ${esc(t('repeat_request'))}</button>` : ''}
        ${PR_OPEN.includes(s) ? `<button class="btn" data-act="remind">⏰ ${esc(t('send_reminder'))}</button>` : ''}
        ${s === 'draft' ? '' : `<button class="btn wa-main" data-act="wa">📲 ${esc(t('whatsapp'))}</button>`}
        ${isAdmin() ? `<button class="btn" data-act="admin-edit">✎ ${esc(t('admin_edit'))}</button>
          <button class="btn danger" data-act="admin-del">✕ ${esc(t('admin_delete'))}</button>` : ''}
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    ${prStepper(r)}
    ${s === 'draft' ? `<div class="notice">📝 ${esc(t('draft_hint'))}</div>` : ''}
    ${budgetHtml}
    ${rises && !canPrice ? riseNoticeHtml(lines, { tip: canProp || canGM || canFin || canFinal ? 'rise_tip_ok' : 'rise_tip_info' }) : ''}
    ${PR_OPEN.includes(s) && r.unit_id ? warrantyNoticeHtml(warrantyHits(r.unit_id, lines.map((l) => l.item_id)), r.unit_id) : ''}
    ${PR_OPEN.includes(s) && r.unit_id ? '<div class="w-box" id="pr-repeat"></div>' : ''}
    ${r.last_comment && ['returned', 'rejected'].includes(s) ? `<div class="notice ${s === 'rejected' ? 'danger' : ''}"><strong>${esc(t('gm_comment'))}:</strong> ${esc(r.last_comment)}</div>` : ''}
    <div class="card card-pad" style="margin-bottom:16px"><div class="meta">
      <div><small>${esc(t('requested_by'))}</small>${esc(r.requester?.full_name)}</div>
      <div><small>${esc(t('req_type'))}</small>${rtBadge(r.request_type) || '—'}</div>
      <div><small>${esc(t('date'))}</small>${esc(dt(r.created_at, true))}</div>
      <div><small>${esc(t('deliver_to'))}</small>${esc(r.warehouses ? whLabel(r.warehouses) : '—')}</div>
      ${r.unit_id ? `<div><small>${esc(t('bunit'))}</small>${esc(unitLabel(unitById(r.unit_id)))}</div>` : ''}
      ${r.warehouses?.kind === 'site' ? `<div><small>${esc(t('pr_dest'))}</small>${esc(destText(r))}</div>` : ''}
      <div><small>${esc(t('needed_by'))}</small>${esc(dt(r.needed_by) || '—')}</div>
      ${masked ? '' : `<div><small>${esc(t('supplier'))}</small>${multiSup ? esc(supIds.map((x) => supNameOf(x) || '—').join('، ')) : esc(r.suppliers?.name ?? '—')}</div>`}
      ${invoiceMeta(docRec)}
      ${docRec.payment_method || docRec.paid || docRec.due_date || proofFiles(docRec).length ? paymentMeta(docRec) : ''}
      ${r.notes ? `<div><small>${esc(t('notes'))}</small>${esc(r.notes)}</div>` : ''}
    </div></div>

    ${canPrice ? `
    <form class="card card-pad action-panel" id="price-form" novalidate>
      <h3>${stepHead(2)}</h3>
      <p class="hint" style="margin:0 0 12px">${esc(t(maint ? 'mprices_hint' : 'prices_hint'))}</p>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('supplier'))}</span><select name="supplier_id">${supOptions(activeS(), r.supplier_id)}</select></label>
        <label class="field"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(r.notes ?? '')}"></label>
        ${isSite && isAdmin() ? `<label class="field req"><span>${esc(t('pr_dest'))}</span><select name="dest">
          <option value="plot" ${destNow === 'plot' ? 'selected' : ''}>${esc(t('dest_plot'))} — ${esc(t('no_storage'))}</option>
          ${destUnits.map((u) => `<option value="${u.id}" ${String(u.id) === destNow ? 'selected' : ''}>${esc(t('dest_unit'))}: ${esc(unitLabel(u))} — ${esc(t('no_storage'))}</option>`).join('')}
          <option value="store" ${destNow === 'store' ? 'selected' : ''}>${esc(t('dest_store'))}</option>
        </select></label>` : isSite ? `<label class="field"><span>${esc(t('pr_dest'))}</span><input value="${esc(destText(r))}" disabled title="${esc(t('dest_admin_only'))}"><small class="hint">🔒 ${esc(t('dest_admin_only'))}</small></label>` : ''}
      </div>
      ${canDoc(rt, 'invoice') ? invoiceFieldsHtml(r) : ''}
      ${canDoc(rt, 'pay') ? paymentFieldsHtml(r) : ''}
      <p class="hint" style="margin:12px 0 6px">${esc(t('line_sup_hint'))}</p>
      ${linesEditorHtml(true, { lineSup: true })}
      ${discountFieldHtml(r)}
      <p class="hint" style="margin:4px 0 0">${esc(t('pr_disc_hint'))}</p>
      <label class="field" style="margin-top:14px"><span>${esc(t('comment'))}</span><input name="comment" placeholder="${esc(t('comment_optional'))}"></label>
      <div class="btn-row">
        <button type="button" class="btn" data-save="draft">${esc(t('save'))}</button>
        <button type="button" class="btn primary" data-save="send">${esc(t(maint ? 'send_prop' : 'send_gm'))}</button>
      </div>
    </form>` : `<div class="card" style="margin-bottom:16px">${readOnlyLines}</div>`}

    ${canProp ? `
    <div class="card card-pad action-panel gm">
      <h3>${stepHead(3)}</h3>
      <label class="field"><span>${esc(t('comment'))}</span><textarea class="decide-comment" rows="2" placeholder="${esc(t('comment_required_hint'))}"></textarea></label>
      <div class="btn-row">
        <button class="btn primary" data-gm="prop_approve">✓ ${esc(t('gm_approve'))}</button>
        <button class="btn" data-gm="prop_return">↺ ${esc(t('gm_return'))}</button>
        <button class="btn danger" data-gm="prop_reject">✕ ${esc(t('gm_reject'))}</button>
      </div>
    </div>` : ''}

    ${canGM ? `
    <div class="card card-pad action-panel gm">
      <h3>${stepHead(maint ? 4 : 3)}</h3>
      <label class="field"><span>${esc(t('comment'))}</span><textarea class="decide-comment" rows="2" placeholder="${esc(t('comment_required_hint'))}"></textarea></label>
      <div class="btn-row">
        <button class="btn primary" data-gm="gm_approve">✓ ${esc(t('gm_approve'))}</button>
        <button class="btn" data-gm="gm_return">↺ ${esc(t('gm_return'))}</button>
        <button class="btn danger" data-gm="gm_reject">✕ ${esc(t('gm_reject'))}</button>
      </div>
    </div>` : ''}

    ${canFin ? `
    <div class="card card-pad action-panel gm fin">
      <h3>${stepHead(maint ? 5 : 4)}</h3>
      <label class="field"><span>${esc(t('comment'))}</span><textarea class="decide-comment" rows="2" placeholder="${esc(t('comment_required_hint'))}"></textarea></label>
      <div class="btn-row">
        <button class="btn primary" data-gm="fin_approve">✓ ${esc(t('gm_approve'))}</button>
        <button class="btn" data-gm="fin_return">↺ ${esc(t('gm_return'))}</button>
        <button class="btn danger" data-gm="fin_reject">✕ ${esc(t('gm_reject'))}</button>
      </div>
    </div>` : ''}

    ${canFinal ? `
    <div class="card card-pad action-panel final">
      <h3>${stepHead(maint ? 6 : 5)}</h3>
      <p class="hint" style="margin:0 0 12px">${esc(t('final_hint'))}</p>
      ${multiSup ? `<div class="notice">${esc(t('final_split_hint').replace('{n}', supIds.length))}</div>` : ''}
      <button class="btn primary" id="final-btn">✓ ${esc(t('final_approve'))}</button>
    </div>` : ''}

    <div class="card card-pad" style="margin-top:16px"><h3>${esc(t('approvals'))}</h3>
      <ol class="timeline">${r.purchase_request_events.map((e) => `<li class="ev-${esc(e.action)}">
        <div><strong>${esc(t(maint && e.action === 'price' ? 'ev_mprice' : `ev_${e.action}`))}</strong> — ${esc(e.profiles?.full_name ?? '')} <span class="muted">(${esc(t(`role_${e.profiles?.role ?? 'viewer'}`))})</span>${e.on_behalf_name ? ` <span class="badge dep">${esc(behalfText(e.on_behalf_name))}</span>` : ''}</div>
        <small>${esc(dt(e.created_at, true))}</small>${e.comment ? `<div class="ev-comment">${esc(e.comment)}</div>` : ''}</li>`).join('')}</ol>
      ${['draft', 'cancelled', 'rejected'].includes(s) ? '' : `<form class="delay-form no-print" id="delay-form">
        <label class="field"><span>${esc(t('delay_note'))}</span><input name="note" maxlength="500" placeholder="${esc(t('delay_note_ph'))}"></label>
        <button class="btn">${esc(t('save'))}</button></form>`}
    </div>`;

  bindInvoiceLinks($('.meta', el));
  const refresh = () => pageRequestDetail(el, id);
  const act = async (action, comment = null) => {
    const res = await q(sb.rpc('pr_action', { p_id: r.id, p_action: action, p_comment: comment }));
    toast(t('saved'));
    return res;
  };

  // optional: why the request was late, in the employee's own words (shown in the performance report)
  $('#delay-form', el)?.addEventListener('submit', async (e) => {
    e.preventDefault();
    const f = e.target; const note = f.note.value.trim(); const b = $('button', f);
    if (!note) { f.note.focus(); return; }
    b.disabled = true;
    try { await q(sb.rpc('pr_delay_note', { p_id: r.id, p_note: note })); toast(t('saved')); refresh(); } catch (err) { toast(errMsg(err), true); b.disabled = false; }
  });

  // repeat-request warning for the reviewers (the pricing form shows its own)
  const rpBox = $('#pr-repeat', el);
  if (rpBox && !canPrice) repeatHits(r.unit_id, lines.map((l) => l.item_id), { pr: r.id }).then((h) => { rpBox.innerHTML = repeatNoticeHtml(h, r.unit_id); });

  if (canPrice) {
    const form = $('#price-form', el);
    bindSupplierAdd(form.supplier_id);
    const getLines = initLinesEditor(form, true, lines, { lineSup: true });
    bindInvoiceFields(form);
    bindPaymentFields(form);
    // the discount is on the lines of the request's supplier (its purchase order)
    const mainTotal = () => poTotal(getLines().filter((l) => !l.supplier_id || String(l.supplier_id) === form.supplier_id.value));
    bindDiscountField(form, mainTotal);
    const unitNow = () => (form.dest ? (/^\d+$/.test(form.dest.value) ? Number(form.dest.value) : null) : r.unit_id);
    const wCheck = bindWarrantyWarn(form, () => unitNow(), () => getLines(), { pr: r.id });
    $$('[data-save]', form).forEach((b) => { b.onclick = async () => {
      if (b.dataset.save === 'send' && !wCheck()) return;
      if (!linesComplete(form)) return;
      if (!checkPayment(form)) return;
      if (!(await checkInvoiceDup(form, form.supplier_id.value, 'pr', r.id))) return;
      b.disabled = true;
      try {
        const newLines = getLines();
        if (!newLines.length) throw new Error('NEED_LINES');
        const disc = readDiscount(form, mainTotal());
        if (disc === false) { b.disabled = false; return; }
        const inv = readInvoice(form);
        await q(sb.from('purchase_requests').update({
          supplier_id: form.supplier_id.value ? Number(form.supplier_id.value) : null, notes: form.notes.value.trim() || null, ...inv, discount: disc,
          ...(form.dest ? { unit_id: unitNow(), direct_unit: form.dest.value !== 'store' } : {}),
        }).eq('id', r.id));
        await saveInvoiceFiles(form, 'pr', r.id);
        await savePayment(form, 'pr', r.id, r);
        await q(sb.from('purchase_request_lines').delete().eq('request_id', r.id));
        await q(sb.from('purchase_request_lines').insert(newLines.map((l) => ({ ...l, unit_price: l.unit_price || null, request_id: r.id }))));
        if (b.dataset.save === 'send') await act('price', form.comment.value);
        else toast(t('saved'));
        refresh();
      } catch (e) { toast(errMsg(e), true); b.disabled = false; }
    }; });
  }
  $$('[data-gm]', el).forEach((b) => { b.onclick = async () => {
    const box = $('.decide-comment', b.closest('.action-panel'));
    const comment = box.value.trim();
    const action = b.dataset.gm;
    if (!action.endsWith('_approve') && !comment) { toast(t('err_NEED_COMMENT'), true); box.focus(); return; }
    if (!(await confirmBox(`${t(action.replace(/^(fin|prop)_/, 'gm_'))}${state.lang === 'ar' ? '؟' : '?'}`))) return;
    try { await act(action, comment); refresh(); } catch (e) { toast(errMsg(e), true); }
  }; });
  $('#final-btn', el)?.addEventListener('click', async () => {
    if (!(await confirmBox(t('final_confirm')))) return;
    try {
      const poId = await act('final_approve');
      if (multiSup) { refresh(); return; }   // أكثر من مورد: تظهر أزرار أوامر الشراء في صفحة الطلب
      if (poId) await offerBalancePay(poId); if (poId) location.hash = `#/orders/${poId}`; else refresh();
    } catch (e) { toast(errMsg(e), true); }
  });
  $('[data-act=invoice]', el)?.addEventListener('click', async () => { if (await docInvoiceDialog(doc.kind, doc.rec)) refresh(); });
  $('[data-act=payment]', el)?.addEventListener('click', async () => { if (await docPaymentDialog(doc.kind, doc.rec)) refresh(); });
  $('[data-act=cancel]', el)?.addEventListener('click', async () => {
    if (!(await confirmBox(`${t('cancel_request')}?`))) return;
    try { await act('cancel'); refresh(); } catch (e) { toast(errMsg(e), true); }
  });
  $('[data-act=copy]', el)?.addEventListener('click', async (e) => {
    const b = e.currentTarget;
    b.disabled = true;
    try { await loadRefs(); newRequestDialog({ copy: r }); } catch (err) { toast(errMsg(err), true); } finally { b.disabled = false; }
  });
  // المسودة: تعديل / تقديم / حذف (صاحبها فقط)
  $('[data-act=draft-edit]', el)?.addEventListener('click', async () => {
    if (await newRequestDialog({ draft: r })) refresh();
  });
  $('[data-act=draft-submit]', el)?.addEventListener('click', async () => {
    // صنف تحت الكفالة يحتاج الإقرار في نافذة التعديل
    if (r.unit_id && warrantyHits(r.unit_id, lines.map((l) => l.item_id)).length) {
      if (await newRequestDialog({ draft: r })) refresh();
      return;
    }
    if (!lines.length) { toast(t('err_NEED_LINES'), true); return; }
    if (!(await confirmBox(t(maint ? 'mdraft_submit_confirm' : 'draft_submit_confirm')))) return;
    try { await act('submit'); refresh(); } catch (e) { toast(errMsg(e), true); }
  });
  $('[data-act=draft-del]', el)?.addEventListener('click', async () => {
    if (!(await confirmBox(`${t('delete_draft')} — ${r.number}؟`))) return;
    try { await q(sb.from('purchase_requests').delete().eq('id', r.id)); toast(t('deleted')); location.hash = prPath(rt); } catch (e) { toast(errMsg(e), true); }
  });
  $('[data-act=admin-edit]', el)?.addEventListener('click', async () => {
    if (await adminPrForm(r)) { toast(t('saved')); refresh(); }
  });
  $('[data-act=remind]', el)?.addEventListener('click', async () => {
    const waitText = (d) => (state.lang !== 'ar' ? (d < 1 ? t('remind_today') : `${d} ${t('remind_days')}`)
      : d < 1 ? t('remind_today') : d === 1 ? 'يوم واحد' : d === 2 ? 'يومان' : d <= 10 ? `${d} أيام` : `${d} يوماً`);
    // who is holding the request now, and since when
    const who = steps[({ submitted: 2, returned: 2, priced: 3, prop_approved: 4, gm_approved: maint ? 5 : 4, fin_approved: maint ? 6 : 5 }[s] ?? 1) - 1][1];
    const lastEv = [...r.purchase_request_events].reverse().find((e) => !['remind', 'admin_edit', 'delay_note'].includes(e.action));
    const days = Math.floor((Date.now() - new Date(lastEv?.created_at || r.created_at)) / 86400000);
    const sent = await openModal({
      title: `${t('send_reminder')} — ${r.number}`,
      submitLabel: `⏰ ${t('send_reminder')}`,
      body: `<p class="hint" style="margin:0 0 12px">${esc(t('remind_to'))}: <strong>${esc(who)}</strong><br>
        ${esc(t('remind_waiting'))}: <strong>${esc(waitText(days))}</strong></p>
        <label class="field"><span>${esc(t('comment'))}</span><textarea name="note" rows="2" placeholder="${esc(t('comment_optional'))}"></textarea></label>`,
      onSubmit: async (f) => q(sb.rpc('pr_remind', { p_id: r.id, p_note: f.note.value.trim() || null })),
    });
    if (sent == null) return;
    toast(t('reminder_sent'));
    refresh();
  });
  $('[data-act=wa]', el)?.addEventListener('click', () => {
    // who acts next on this request
    const next = (maint
      ? { submitted: ['maint_purchasing'], returned: ['maint_purchasing'], priced: ['property_manager'], prop_approved: ['general_manager'], gm_approved: ['finance_manager', 'finance'], fin_approved: ['maint_purchasing'], ordered: ['storekeeper'] }
      : { submitted: ['purchasing'], returned: ['purchasing'], priced: ['general_manager'], gm_approved: ['finance_manager', 'finance'], fin_approved: ['purchasing'], ordered: ['storekeeper'] })[s] ?? [];
    const total = prTotal(lines);
    const msg = [t('wa_greeting'), `${t(`wa_pr_${s}`)}`, `${t(maint ? 'mrequest_doc' : 'request_doc')}: ${r.number}`,
      r.request_type ? `${t('req_type')}: ${t(`rt_${r.request_type}`)}` : '',
      r.warehouses ? `${t('deliver_to')}: ${whLabel(r.warehouses)}${r.unit_id ? ` — ${t('bunit')} ${unitById(r.unit_id)?.unit_no ?? ''}` : ''}` : '',
      // invoice value after the supplier discount (if any)
      total ? (Number(r.discount) > 0 ? `${t('po_net')}: ${money(total - Number(r.discount))} (${t('po_discount')}: ${money(r.discount)})` : `${t('total')}: ${money(total)}`) : '', `${t('wa_link')}: ${appLink(prPath(rt, r.id))}`].filter(Boolean).join('\n');
    whatsappDialog({ title: r.number, message: msg, roles: next, userIds: ['ordered', 'rejected', 'returned', 'cancelled'].includes(s) ? [r.requested_by] : [] });
  });
  $('[data-act=admin-del]', el)?.addEventListener('click', async () => {
    if (po) { toast(t('err_PR_HAS_PO'), true); return; }
    if (!(await confirmBox(`${t('admin_delete')} — ${r.number}؟`))) return;
    try { await q(sb.rpc('admin_delete_pr', { p_id: r.id })); toast(t('deleted')); location.hash = prPath(rt); }
    catch (e) { toast(errMsg(e), true); }
  });
  runTaskAct(el);
}

// The type of a request is locked while it is in approval (each type has its own steps): says who has it now and what to do.
// Same rule as admin_set_request_type in the database.
function typeLockMsg(r) {
  const maint = r.request_type === 'maintenance';
  if (r.status === 'fin_approved') return t('type_lock_final');
  const who = { priced: maint ? 'role_property_manager' : 'role_general_manager', prop_approved: 'role_general_manager', gm_approved: 'type_lock_fin' }[r.status];
  return who ? t('type_lock').replaceAll('{who}', t(who)) : '';
}
// Admin: correct a request at any stage
const isAdmin = () => state.profile?.role === 'admin';
function adminPrForm(r) {
  let getLines;
  const typeChanged = (form) => (form.request_type.value || null) !== (r.request_type ?? null);
  return openModal({
    title: `${t('admin_edit')} — ${r.number}`, wide: true,
    body: `<div class="notice">${esc(t('admin_pr_hint'))}</div>
      <div class="form-grid">
        <label class="field req"><span>${esc(t('deliver_to'))}</span><select name="warehouse_id" required>${whOptions({ selected: r.warehouse_id, empty: '—' })}</select></label>
        ${unitFieldHtml()}
        ${reqTypeField(r.request_type ?? '', false)}
        <label class="field"><span>${esc(t('supplier'))}</span><select name="supplier_id">${supOptions(state.refs.suppliers, r.supplier_id)}</select></label>
        <label class="field"><span>${esc(t('needed_by'))}</span><input type="date" name="needed_by" value="${esc(r.needed_by ?? '')}"></label>
        <label class="field full"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(r.notes ?? '')}"></label></div>
      <div class="notice danger" id="type-lock" role="alert" hidden></div>
      ${invoiceFieldsHtml(r)}
      ${paymentFieldsHtml(r)}
      <h3>${esc(t('lines'))}</h3>${linesEditorHtml(true, { lineSup: true })}
      <label class="field" style="margin-top:14px"><span>${esc(t('edit_reason'))}</span><input name="comment" placeholder="${esc(t('comment_optional'))}"></label>`,
    onOpen: (form) => {
      bindSupplierAdd(form.supplier_id);
      getLines = initLinesEditor(form, true, r.purchase_request_lines, { lineSup: true, noRise: !PR_OPEN.includes(r.status) }); bindUnitField(form, 'warehouse_id', r.unit_id);
      bindInvoiceFields(form);
      bindPaymentFields(form);
      bindWarrantyWarn(form, () => form.unit_id.value, () => getLines(), { pr: r.id });
      form.request_type.addEventListener('change', () => {
        const msg = typeChanged(form) ? typeLockMsg(r) : '';
        const box = $('#type-lock', form);
        box.textContent = msg; box.hidden = !msg;
      });
    },
    onSubmit: async (form) => {
      // before anything is written, so a refused type never leaves a half-saved edit
      const lock = typeChanged(form) && typeLockMsg(r);
      if (lock) { toast(lock, true); form.request_type.focus(); return false; }
      if (!linesComplete(form)) return false;
      const lines = getLines();
      if (!lines.length) { toast(t('err_NEED_LINES'), true); return false; }
      if (!checkPayment(form)) return false;
      if (!(await checkInvoiceDup(form, form.supplier_id.value, 'pr', r.id))) return false;
      await q(sb.rpc('admin_update_pr', {
        p_id: r.id,
        p_head: { warehouse_id: form.warehouse_id.value, unit_id: form.unit_id.value, supplier_id: form.supplier_id.value,
          needed_by: form.needed_by.value, notes: form.notes.value, comment: form.comment.value },
        p_lines: lines,
      }));
      const inv = readInvoice(form);
      if (inv.invoice_no !== (r.invoice_no ?? null)) {
        await q(sb.rpc('admin_set_invoice', { p_kind: 'pr', p_id: r.id, p_no: inv.invoice_no ?? '',
          p_path: r.invoice_path ?? '', p_name: r.invoice_name ?? '' }));
      }
      await saveInvoiceFiles(form, 'pr', r.id);
      await savePayment(form, 'pr', r.id, r);
      if (typeChanged(form)) {
        // the request may have moved to an approval step while this window was open
        await q(sb.rpc('admin_set_request_type', { p_kind: 'pr', p_id: r.id, p_type: form.request_type.value }))
          .catch((e) => { throw String(e?.message).includes('INVALID_STATUS') ? new Error('TYPE_LOCKED') : e; });
      }
      return true;
    },
  });
}

// Signatures of the people on one document (kind: pr | po | ret), only for whoever can see it: user id → image
const docSigs = async (kind, id) => new Map((await q(sb.rpc('doc_signatures', { p_kind: kind, p_id: Number(id) }))).map((x) => [x.user_id, x.signature]));

// Approval signatures block (printed on purchase orders created from a request)
async function approvalSignatures(requestId) {
  const [ev, rq, sigOf] = await Promise.all([
    q(sb.from('purchase_request_events').select('action, created_at, user_id, on_behalf_name, profiles(full_name)').eq('request_id', requestId).order('id')),
    q(sb.from('purchase_requests').select('request_type').eq('id', requestId).maybeSingle()).catch(() => null),
    docSigs('pr', requestId),
  ]);
  const last = (a) => [...ev].reverse().find((e) => e.action === a);
  // طلب الصيانة: توقيع مدير قسم العقار بعد التسعير، والمشتريات = مسؤول مشتريات الصيانة
  const maint = isMaint(rq?.request_type);
  const boxes = [['sig_requester', last('submit')], ['sig_purchasing', last('price')], ...(maint ? [['sig_prop', last('prop_approve')]] : []),
    ['sig_gm', last('gm_approve')], ['sig_finance', last('fin_approve')], ['sig_final', last('final_approve')]];
  const lbl = (k) => t(maint && ['sig_purchasing', 'sig_final'].includes(k) ? `m${k}` : k);
  // all shown on screen; printing (before or after receiving) shows every signature that was actually given
  return sigGrid(boxes.map(([k, e]) => ({ label: lbl(k), name: e?.profiles?.full_name, behalf: e?.on_behalf_name, sig: sigOf.get(e?.user_id), at: e?.created_at, noPrint: !e })), true);
}
// fitPrint: printed boxes share the full row (columns = boxes that are printed, not all boxes)
function sigGrid(boxes, fitPrint = false) {
  const pcols = fitPrint ? `;--sig-pcols:${Math.max(1, boxes.filter((b) => !b.noPrint).length)}` : '';
  return `<div class="sig-grid" style="--sig-cols:${boxes.length}${pcols}">${boxes.map((b) => `<div class="sig${b.noPrint ? ' no-print' : ''}">
    <small>${esc(b.label)}</small><strong>${esc(b.name ?? '—')}</strong>${b.behalf ? `<em class="sig-behalf">${esc(behalfText(b.behalf))}</em>` : ''}
    <span>${esc(b.at ? dt(b.at, true) : '')}</span>
    <div class="sig-img">${b.sig ? `<img src="${esc(b.sig)}" alt="">` : ''}</div>
    <div class="sig-line">${esc(t('signature'))}</div></div>`).join('')}</div>`;
}

// =====================================================================
//  Purchase orders
// =====================================================================
const poTotal = (lines) => lines.reduce((s, l) => s + Number(l.quantity) * Number(l.unit_price), 0);
// order value after the supplier discount (مبلغ بالدينار على الأمر كله)
const poNet = (o) => poTotal(o.purchase_order_lines || []) - Number(o.discount || 0);
// value of one return / of the order's returns, less their share of the order's discount
const retNet = (r) => poTotal(r.purchase_return_lines || []) - Number(r.discount || 0);
const returnsValue = (returns) => (returns || []).reduce((s, r) => s + retNet(r), 0);
// what the order is really worth now: after the discount and its returns; needs purchase_returns in the query
const poDue = (o) => Math.round((poNet(o) - returnsValue(o.purchase_returns)) * 1000) / 1000;
// under that amount, only when something was returned: the value before the return, and what was returned
const poWas = (o) => { const v = returnsValue(o.purchase_returns); return v > 0.0005 ? `<span class="po-was"><s title="${esc(t('po_before_ret'))}">${esc(num(poNet(o)))}</s><span class="po-ret">↩ ${esc(t('po_returned'))} ${esc(num(v))}</span></span>` : ''; };
// what a line of a return is worth after the discount, as a share of its price
const retFactor = (r) => { const g = poTotal(r.purchase_return_lines || []); return g ? retNet(r) / g : 1; };
// actually paid on the order: the saved amount (paid from the supplier balance = all that is due); needs purchase_returns in the query
const poPaid = (o) => (!o.paid ? 0 : o.payment_method === 'balance' ? poDue(o) : Number(o.paid_amount ?? poNet(o)));
// still due on the order: positive = علينا, negative = لنا. A cancelled order is worth nothing, but what was paid on it stays لنا
const poBal = (o) => (o.status === 'cancelled' ? (o.payment_method === 'balance' ? 0 : -poPaid(o)) : poDue(o) - poPaid(o));
// supplier discount field (amount in KWD for the whole order) + live net after discount
const discountFieldHtml = (po = {}) => `<div class="form-grid"><label class="field"><span>${esc(t('po_discount'))} (${esc(CURRENCY[state.lang])})</span>
  <input type="number" name="discount" step="0.001" min="0" value="${Number(po.discount) > 0 ? Number(po.discount) : ''}" placeholder="0.000"></label>
  <div class="field"><span>${esc(t('po_net'))}</span><strong data-net style="display:block;padding:10px 0;font-size:1.05em"></strong></div></div>`;
function bindDiscountField(form, linesTotal) {
  const upd = () => { const el = $('[data-net]', form); if (el) el.textContent = money(linesTotal() - Number(form.discount.value || 0)); };
  form.addEventListener('input', upd); form.addEventListener('change', upd); form.addEventListener('click', () => setTimeout(upd)); upd();
}
// reads the field; false (with a message) when it is negative or more than the order total
function readDiscount(form, linesTotal) {
  const d = Math.round(Number(form.discount.value || 0) * 1000) / 1000;
  if (!(d >= 0)) { toast(t('err_DISCOUNT_INVALID'), true); form.discount.focus(); return false; }
  if (d > Math.round(linesTotal * 1000) / 1000) { toast(t('err_DISCOUNT_OVER_TOTAL'), true); form.discount.focus(); return false; }
  return d;
}
const saveDiscount = (id, d, old) => (d === Number(old || 0) ? null : q(sb.rpc('set_po_discount', { p_id: id, p_amount: d })));
// total lines for messages: with a discount → total, discount, net; otherwise the total only
const poTotalLines = (o) => (Number(o.discount) > 0
  ? [`${t('total')}: ${money(poTotal(o.purchase_order_lines || []))}`, `${t('po_discount')}: ${money(o.discount)}`, `${t('po_net')}: ${money(poNet(o))}`]
  : [`${t('total')}: ${money(poNet(o))}`]);

async function pageOrders(el, id) {
  if (id) return pageOrderDetail(el, Number(id));
  const rows = await q(sb.from('purchase_orders')
    .select('*, suppliers(name), warehouses(code,name_ar,name_en), purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
    .order('created_at', { ascending: false }));
  // أوامر المقاولات وأوامر الصيانة كلٌّ في تبويبه (an order without a type counts as contracting, as in the requests pages)
  const split = canContracting() || rows.some((r) => !isMaint(r.request_type));   // an account closed off from contracting has maintenance orders only
  const ofKind = (k) => (k ? rows.filter((r) => prKind(r.request_type) === k) : rows);
  let kind = split ? state.poKind ?? '' : '';   // stays chosen after opening an order and coming back
  const title = () => t(kind ? `orders_${kind}` : 'orders');
  el.innerHTML = `
    <div class="page-head"><h1 id="po-title">${esc(title())}</h1>
      <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button>
      ${canPayAny() ? `<button class="btn" id="batch-pay">💳 ${esc(t('bp_btn'))}</button>` : ''}
      ${can('po') ? `<button class="btn primary" id="add">+ ${esc(t('new_order'))}</button>` : ''}</div>
    ${split ? `<div class="tabs po-kinds">${['', ...PR_KINDS].map((k) => `<button data-kind="${k}">${esc(t(k ? `orders_${k}` : 'orders_all'))} (${num(ofKind(k).length)})</button>`).join('')}</div>` : ''}
    <div class="card">
      <div class="toolbar"><select id="f-st"><option value="">${esc(t('status'))}: ${esc(t('all'))}</option>
        ${['draft', 'approved', 'sent', 'partially_received', 'received', 'cancelled'].map((s) => `<option value="${s}">${esc(t(`st_${s}`))}</option>`).join('')}
        <option disabled>──────────</option>
        <option value="paid:yes">${esc(t('paid_yes'))}</option><option value="paid:no">${esc(t('paid_no'))}</option>
      </select><input id="search" placeholder="${esc(t('search'))}"></div>
      <div class="table-wrap"><table class="rep-modern"><thead><tr>
        <th>${esc(t('number'))}</th><th>${esc(t('req_type'))}</th><th>${esc(t('order_date'))}</th><th>${esc(t('supplier'))}</th><th>${esc(t('warehouse'))}</th>
        <th>${esc(t('received_date'))}</th><th class="num">${esc(t('total'))}</th><th>${esc(t('status'))}</th><th>${esc(t('payment'))}</th></tr></thead>
        <tbody id="tbody"></tbody><tfoot id="po-foot"></tfoot></table></div>
    </div>`;
  let list = rows;
  // count and total of the orders shown, with what was actually paid and what is still due (after returns); cancelled orders are left out unless they are what is being filtered
  const listSum = () => {
    const counted = $('#f-st', el).value === 'cancelled' ? list : list.filter((r) => r.status !== 'cancelled');
    const sum = (f) => Math.round(counted.reduce((s, r) => s + f(r), 0) * 1000) / 1000;
    return { count: counted.length, skipped: list.length - counted.length, total: sum(poDue), paid: sum(poPaid), unpaid: sum((r) => (r.status === 'cancelled' ? 0 : Math.max(poBal(r), 0))), returned: sum((r) => returnsValue(r.purchase_returns)) };
  };
  const sumNote = (s) => [s.skipped ? t('po_sum_skipped').replace('{n}', num(s.skipped)) : '', s.returned > 0 ? `${t('po_after_ret_sum')}: ${money(s.returned)}` : ''].filter(Boolean).join(' · ');
  const draw = () => {
    const st = $('#f-st', el).value;
    const term = $('#search', el).value.trim().toLowerCase();
    const stOk = (r) => (!st || (st === 'paid:yes' ? !!r.paid : st === 'paid:no' ? !r.paid : r.status === st));
    $$('[data-kind]', el).forEach((b) => b.classList.toggle('active', b.dataset.kind === kind));
    $('#po-title', el).textContent = title();
    list = ofKind(kind).filter((r) => stOk(r) && (!term || `${r.number} ${r.suppliers?.name}`.toLowerCase().includes(term)));
    $('#tbody', el).innerHTML = list.length ? list.map((r) => `<tr style="cursor:pointer" data-id="${r.id}">
      <td><strong>${esc(r.number)}</strong></td><td>${rtBadge(r.request_type) || '—'}</td><td><span class="rm-date">${esc(poOrderDt(r))}</span></td><td>${rmUser(r.suppliers?.name)}</td>
      <td>${r.warehouses ? `<span class="rm-place">${esc(nm(r.warehouses))}</span>` : ''}${r.unit_id ? `<br><small class="muted">${esc(t('bunit'))}: ${esc(unitLabel(unitById(r.unit_id)))}</small>` : ''}</td><td>${r.received_date ? `<span class="rm-date">${esc(poRecvDt(r))}</span>` : '—'}</td><td class="num"><span class="rm-num">${num(poDue(r))}</span>${poWas(r)}</td>
      <td>${badge(r.status)}</td><td>${r.payment_method ? `<small>${esc(t(`pm_${r.payment_method}`))}</small> ` : ''}${paidBadge(r)}${payLeft(r)}${r.due_date && !r.paid ? `<br><small class="muted">${esc(t('due_date'))}: ${esc(dt(r.due_date))}</small>${dueBadge(r)}` : ''}</td></tr>`).join('') : `<tr><td colspan="99" class="empty">${esc(t('no_data'))}</td></tr>`;
    const s = listSum();
    $('#po-foot', el).innerHTML = list.length ? `<tr><td colspan="6">${esc(t('po_count'))}: ${num(s.count)}${sumNote(s) ? ` <small class="muted">${esc(sumNote(s))}</small>` : ''}</td>
      <td class="num" data-label="${esc(t('po_sum'))}"><span class="rm-num">${esc(money(s.total))}</span></td>
      ${[true, false].map((paid) => `<td data-label=""><div class="po-split">${paidBadge({ paid })}<span class="rm-num">${esc(money(paid ? s.paid : s.unpaid))}</span></div></td>`).join('')}</tr>` : '';
  };
  draw();
  $$('[data-kind]', el).forEach((b) => { b.onclick = () => { kind = b.dataset.kind; state.poKind = kind; draw(); }; });
  $('#f-st', el).onchange = draw; $('#search', el).oninput = draw;
  $('#tbody', el).onclick = (e) => { const tr = e.target.closest('tr[data-id]'); if (tr) location.hash = `#/orders/${tr.dataset.id}`; };
  $('#csv', el).onclick = () => {
    const s = listSum();
    const ret = list.some((r) => returnsValue(r.purchase_returns) > 0);   // two more columns before the total, only when there are returns
    const gap = ret ? ['', ''] : [];
    downloadExcel('purchase_orders',
      [t('number'), t('req_type'), t('order_date'), t('supplier'), t('warehouse'), t('received_date'), ...(ret ? [t('po_before_ret'), t('returned_value'), t('po_after_ret')] : [t('total')]), t('status'), t('pay_method'), t('cheque_no'), t('pay_status'), t('due_date')],
      list.map((r) => [r.number, r.request_type ? t(`rt_${r.request_type}`) : '', poOrderDt(r), r.suppliers?.name, nm(r.warehouses), poRecvDt(r), ...(ret ? [poNet(r), returnsValue(r.purchase_returns)] : []), poDue(r), t(`st_${r.status}`),
        r.payment_method ? t(`pm_${r.payment_method}`) : '', r.cheque_no ?? '', t(r.paid ? 'paid_yes' : 'paid_no'), r.due_date ? dt(r.due_date) : '']), title(), {},
      list.length ? [[t('po_sum'), '', `${t('po_count')}: ${s.count}`, sumNote(s), '', '', ...gap, s.total],
        [t('paid_yes'), '', '', '', '', '', ...gap, s.paid], [t('paid_no'), '', '', '', '', '', ...gap, s.unpaid]] : []);
  };
  $('#batch-pay', el)?.addEventListener('click', async () => {
    try { if (await batchPayDialog()) await pageOrders(el); } catch (e) { toast(errMsg(e), true); }
  });
  $('#add', el)?.addEventListener('click', async () => {
    await refreshPriceStats();
    const newId = await orderForm(null, kind ? { request_type: kind } : {});
    if (newId) { toast(t('saved')); await offerBalancePay(newId); location.hash = `#/orders/${newId}`; }
  });
}

function orderForm(po = null, preset = {}) {
  let getLines;
  let wCheck = () => true;
  const admin = !!(po && po.status !== 'draft');   // completed PO corrected by the system admin
  const recvd = admin && po.purchase_order_lines.some((l) => Number(l.received_qty) > 0);
  return openModal({
    title: po ? `${admin ? t('admin_edit') : t('edit')} — ${po.number}` : t('new_order'), wide: true,
    body: `${admin ? `<div class="notice">${esc(t(recvd ? 'admin_po_hint_recv' : 'admin_po_hint'))}</div>` : ''}<div class="form-grid">
        <label class="field req"><span>${esc(t('supplier'))}</span><select name="supplier_id" required>${supOptions(activeS(), po?.supplier_id)}</select></label>
        <label class="field req"><span>${esc(t('warehouse'))}</span><select name="warehouse_id" required ${recvd ? 'disabled' : ''}>${whOptions({ selected: po?.warehouse_id ?? preset.warehouse_id, empty: '—' })}</select></label>
        ${unitFieldHtml()}
        ${reqTypeField(po?.request_type ?? preset.request_type ?? (canContracting() ? '' : 'maintenance'), !po?.request_id)}
        <label class="field req"><span>${esc(t('order_date'))}</span><input type="date" name="order_date" value="${esc(po?.order_date ?? today())}" required></label>
        <label class="field full"><span>${esc(t('notes'))}</span><input name="notes" value="${esc(po?.notes ?? '')}"></label></div>
      ${canDoc(po?.request_type, 'invoice') ? invoiceFieldsHtml(po ?? {}) : ''}
      ${canDoc(po?.request_type, 'pay') ? paymentFieldsHtml(po ?? {}) : ''}
      <h3>${esc(t('lines'))}</h3>${linesEditorHtml(true)}
      ${recvd ? '<div id="fix-box" class="notice" hidden></div>' : ''}
      ${discountFieldHtml(po ?? {})}`,
    onOpen: (form) => {
      bindSupplierAdd(form.supplier_id);
      const showFix = () => {
        if (!recvd || !getLines) return;
        const lines = getLines(); const fixes = receivedFixes(po, lines); const box = $('#fix-box', form);
        box.hidden = !fixes.length;
        box.innerHTML = fixes.length ? `<strong>${esc(t('fix_title'))}</strong>${receivedFixHtml(po, fixes, lines, Number(form.discount?.value || 0))}` : '';
      };
      getLines = initLinesEditor(form, true, po?.purchase_order_lines ?? [], { keepIds: admin, skipPo: po?.number ?? null, onRecalc: showFix,
        returnedOf: (id) => (po?.purchase_returns ?? []).reduce((s2, r) => s2 + r.purchase_return_lines.filter((x) => x.po_line_id === id).reduce((s3, x) => s3 + Number(x.quantity), 0), 0) }); bindUnitField(form, 'warehouse_id', po?.unit_id ?? preset.unit_id);
      wCheck = bindWarrantyWarn(form, () => form.unit_id.value, () => getLines(), { po: po?.id, pr: po?.request_id });
      bindInvoiceFields(form);
      bindPaymentFields(form);
      bindDiscountField(form, () => poTotal(getLines()));
      form.discount?.addEventListener('input', showFix);
    },
    onSubmit: async (form) => {
      if (!linesComplete(form)) return false;
      const lines = getLines();
      if (!lines.length) { toast(t('err_required'), true); return false; }
      const disc = readDiscount(form, poTotal(lines));
      if (disc === false) return false;
      if (!admin && !wCheck()) return false;
      if (!checkPayment(form)) return false;
      if (!(await checkInvoiceDup(form, form.supplier_id.value, 'po', po?.id, po?.request_id))) return false;
      const fixes = recvd ? receivedFixes(po, lines) : [];
      if (fixes.length && !(await openModal({ title: t('fix_ask'), stack: true, submitLabel: t('fix_yes'), onSubmit: async () => true,
        body: receivedFixHtml(po, fixes, lines, disc) }))) return false;
      const saveInvoice = async (id) => {
        await saveDiscount(id, disc, po?.discount);
        await savePayment(form, 'po', id, po ?? {});
        const inv = readInvoice(form);
        if ('invoice_no' in inv && inv.invoice_no !== (po?.invoice_no ?? null)) {
          if (admin) {
            await q(sb.rpc('admin_set_invoice', { p_kind: 'po', p_id: id, p_no: inv.invoice_no ?? '',
              p_path: po?.invoice_path ?? '', p_name: po?.invoice_name ?? '' }));
          } else await q(sb.rpc('set_invoice_no', { p_kind: 'po', p_id: id, p_no: inv.invoice_no ?? '' }));
        }
        await saveInvoiceFiles(form, 'po', id);
      };
      const head = {
        supplier_id: Number(form.supplier_id.value), warehouse_id: Number(form.warehouse_id.value),
        unit_id: form.unit_id?.value ? Number(form.unit_id.value) : null,
        request_type: form.request_type.value || null,
        order_date: form.order_date.value, expected_date: po?.expected_date ?? null, notes: form.notes.value.trim() || null,
      };
      if (admin) {
        await q(sb.rpc('admin_update_po', { p_id: po.id, p_head: { ...head, fix_received: fixes.length > 0 }, p_lines: lines }));
        if (head.request_type !== (po.request_type ?? null)) await q(sb.rpc('admin_set_request_type', { p_kind: 'po', p_id: po.id, p_type: head.request_type ?? '' }));
        await saveInvoice(po.id);
        return po.id;
      }
      if (po) {
        await q(sb.from('purchase_orders').update(head).eq('id', po.id));
        await q(sb.from('purchase_order_lines').delete().eq('order_id', po.id));
        try {
          await q(sb.from('purchase_order_lines').insert(lines.map((l) => ({ ...l, order_id: po.id }))));
        } catch (e) { // e.g. paid from the supplier balance and the balance does not cover the new total: put the old lines back
          await sb.from('purchase_order_lines').insert(po.purchase_order_lines.map((l) => ({
            order_id: po.id, item_id: l.item_id, quantity: l.quantity, unit: l.unit, unit_price: l.unit_price })));
          throw e;
        }
        await saveInvoice(po.id);
        return po.id;
      }
      const row = await q(sb.from('purchase_orders').insert(head).select().single());
      try {
        await q(sb.from('purchase_order_lines').insert(lines.map((l) => ({ ...l, order_id: row.id }))));
      } catch (e) { await sb.from('purchase_orders').delete().eq('id', row.id); throw e; }
      try { await saveInvoice(row.id); } catch (e) { toast(errMsg(e), true); }
      return row.id;
    },
  });
}

// =====================================================================
//  Purchase order as PDF (drawn on canvas → JPEG pages → minimal PDF)
//  Canvas does the Arabic shaping and RTL, so no PDF font is needed.
// =====================================================================
const PDF_W = 1240; const PDF_H = 1754;                 // A4 at 150 dpi
function pdfFromJpegs(jpegs) {                          // [{ bytes, w, h }] → Uint8Array
  const enc = new TextEncoder();
  const parts = []; const offs = []; let len = 0;
  const push = (x) => { const b = typeof x === 'string' ? enc.encode(x) : x; parts.push(b); len += b.length; };
  const obj = (n, body) => { offs[n] = len; push(`${n} 0 obj\n`); body(); push('\nendobj\n'); };
  const n = jpegs.length;
  push('%PDF-1.4\n%\xE2\xE3\xCF\xD3\n');
  obj(1, () => push('<< /Type /Catalog /Pages 2 0 R >>'));
  obj(2, () => push(`<< /Type /Pages /Count ${n} /Kids [${jpegs.map((_, i) => `${3 + i * 3} 0 R`).join(' ')}] >>`));
  jpegs.forEach((j, i) => {
    const p = 3 + i * 3;
    const [pw, ph] = j.w > j.h ? ['841.89', '595.28'] : ['595.28', '841.89'];
    const draw = `q ${pw} 0 0 ${ph} 0 0 cm /Im0 Do Q`;
    obj(p, () => push(`<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${pw} ${ph}] /Resources << /XObject << /Im0 ${p + 1} 0 R >> >> /Contents ${p + 2} 0 R >>`));
    obj(p + 1, () => { push(`<< /Type /XObject /Subtype /Image /Width ${j.w} /Height ${j.h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ${j.bytes.length} >>\nstream\n`); push(j.bytes); push('\nendstream'); });
    obj(p + 2, () => push(`<< /Length ${draw.length} >>\nstream\n${draw}\nendstream`));
  });
  const xref = len; const total = 3 + n * 3;
  push(`xref\n0 ${total}\n0000000000 65535 f \n`);
  for (let i = 1; i < total; i += 1) push(`${String(offs[i]).padStart(10, '0')} 00000 n \n`);
  push(`trailer\n<< /Size ${total} /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF`);
  const out = new Uint8Array(len); let o = 0;
  parts.forEach((b) => { out.set(b, o); o += b.length; });
  return out;
}
const loadImg = (src) => new Promise((res) => { if (!src) { res(null); return; } const i = new Image(); i.onload = () => res(i); i.onerror = () => res(null); i.src = src; });

// Generic A4 document renderer used by the purchase order and the request for quotation
// spec: { number, title, status, meta: [[label, value]], cols: [[label, widthFraction, align]], rows: [[...]],
//         total: { label, value } | null, notes, sigTitle, sigs: [{ label, name, sig, at }], fileName }
// live clock in the welcome banner
// morning greeting from midnight until noon, evening greeting from noon until midnight (device local time)
function greeting() { const h = new Date().getHours(); return t(h < 12 ? 'welcome_morning' : 'welcome_evening'); }
const heroDay = () => new Date().toLocaleDateString(locale(), { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
const heroTime = () => new Date().toLocaleTimeString(locale(), { hour: 'numeric', minute: '2-digit', second: '2-digit' });
let heroClockTimer = null;
function startHeroClock() {
  clearInterval(heroClockTimer);
  heroClockTimer = setInterval(() => {
    const c = document.getElementById('hero-clock');
    if (!c) { clearInterval(heroClockTimer); heroClockTimer = null; return; }
    c.textContent = heroTime();
    const d = document.getElementById('hero-day'); const day = heroDay();
    if (d && d.textContent !== day) d.textContent = day;
    const g = document.getElementById('hero-greet'); const gr = greeting();
    if (g && g.textContent !== gr) g.textContent = gr;
  }, 1000);
}

// live clock in the side menu (hidden on the dashboard, see route())
let sideClockTimer = null;
function startSideClock() {
  clearInterval(sideClockTimer);
  sideClockTimer = setInterval(() => {
    const c = document.getElementById('side-time');
    if (!c) { clearInterval(sideClockTimer); sideClockTimer = null; return; }
    c.textContent = heroTime();
    const d = document.getElementById('side-day'); const day = heroDay();
    if (d && d.textContent !== day) d.textContent = day;
  }, 1000);
}

async function renderDocPdf(spec) {
  const rtl = state.lang === 'ar';
  const F = rtl ? '"Tajawal", "Noto Kufi Arabic", "Segoe UI", Tahoma, sans-serif' : '"Tajawal", "Segoe UI", Arial, sans-serif';
  const FB = rtl ? '"Noto Kufi Arabic", "Tajawal", "Segoe UI", Tahoma, sans-serif' : F;
  try { await Promise.all(['500 20px "Tajawal"', '700 20px "Tajawal"', '700 20px "Noto Kufi Arabic"'].map((f) => document.fonts.load(f))); } catch { /* fonts optional */ }
  const NAVY = '#0b3a75'; const INK = '#1d2433'; const MUTED = '#6b7280'; const LINE = '#d9cdb4'; const SAND = '#f4ede0';
  const [PW, PH] = spec.landscape ? [PDF_H, PDF_W] : [PDF_W, PDF_H];   // تقرير أعمدته كثيرة: صفحة بالعرض
  const M = 70; const CW = PW - M * 2;
  const sigs = spec.sigs ?? [];
  const [logo, mark, ...sigImgs] = await Promise.all([loadImg(LOGO.dark), loadImg(LOGO.mark), ...sigs.map((x) => loadImg(x.sig))]);

  const pages = [];
  let c; let ctx; let y;
  const X = (x) => (rtl ? PW - x : x);                // x measured from the reading start
  const text = (s, x, yy, { size = 22, weight = 500, color = INK, align = 'start', font = F, max, dir } = {}) => {
    ctx.font = `${weight} ${size}px ${font}`; ctx.fillStyle = color;
    ctx.direction = dir || (rtl ? 'rtl' : 'ltr'); ctx.textAlign = dir && align !== 'start' && align !== 'end' ? align : (dir ? ({ start: rtl ? 'right' : 'left', end: rtl ? 'left' : 'right' })[align] : align); ctx.textBaseline = 'alphabetic';
    let str = String(s ?? '');
    if (max && ctx.measureText(str).width > max) { while (str.length > 1 && ctx.measureText(`${str}…`).width > max) str = str.slice(0, -1); str += '…'; }
    ctx.fillText(str, X(x), yy);
  };
  const hline = (yy, color = LINE, w = 1.5) => { ctx.strokeStyle = color; ctx.lineWidth = w; ctx.beginPath(); ctx.moveTo(M, yy); ctx.lineTo(PW - M, yy); ctx.stroke(); };
  const newPage = () => {
    c = document.createElement('canvas'); c.width = PW; c.height = PH; ctx = c.getContext('2d');
    ctx.fillStyle = '#fff'; ctx.fillRect(0, 0, PW, PH);
    ['#007a3d', '#ffffff', '#ce1126', '#000000'].forEach((col, i) => { ctx.fillStyle = col; ctx.fillRect(0, i * 4, PW, 4); });   // Kuwait flag stripe
    if (logo) { const h = 70; const w = h * (logo.width / logo.height || 3.86); ctx.drawImage(logo, rtl ? M : PW - M - w, 40, w, h); }
    const co = state.company ?? {}; const lines = coLines(co); const hw = CW - 320;   // عرض الترويسة بجانب الشعار
    const name = co.name || COMPANY_NAME[state.lang];
    ctx.font = `800 30px ${FB}`;
    const ns = Math.max(18, Math.min(30, Math.floor((30 * hw) / ctx.measureText(name).width)));
    text(name, M, lines.length > 1 ? 66 : 80, { size: ns, weight: 800, color: NAVY, font: FB, max: hw });
    if (lines.length > 1) lines.forEach((x, i) => text(x, M, 95 + i * 26, { size: 18, color: MUTED, max: hw }));
    else text(lines[0] ?? SYSTEM_NAME[state.lang], M, 112, { size: 19, color: MUTED, max: hw });
    hline(135, NAVY, 3);
    y = 135;
    pages.push(c);
  };
  const footer = () => pages.forEach((pc, i) => {
    c = pc; ctx = pc.getContext('2d');
    if (mark) {                                             // company mark (no name) as a faint watermark in the middle of the page
      const w = PW * 0.5; const h = w * (mark.height / mark.width || 1.53);
      ctx.save(); ctx.globalAlpha = 0.07; ctx.drawImage(mark, (PW - w) / 2, (PH - h) / 2, w, h); ctx.restore();
    }
    hline(PH - 70, LINE, 1);
    text(spec.number ? `${spec.number} — ${today()}` : today(), M, PH - 40, { size: 17, color: MUTED, dir: 'ltr' });
    text(`${i + 1} / ${pages.length}`, PW - M, PH - 40, { size: 17, color: MUTED, align: 'end', dir: 'ltr' });
  });
  const LIMIT = PH - 100;

  newPage();
  y += 60;
  text(spec.number ? `${spec.title}  ${spec.number}` : spec.title, M, y, { size: 38, weight: 800, color: NAVY, font: FB });
  if (spec.status) text(spec.status, PW - M, y, { size: 22, weight: 700, color: MUTED, align: 'end' });
  y += 30;
  if (spec.subtitle) { text(spec.subtitle, M, y + 14, { size: 20, color: MUTED, max: CW }); y += 40; }
  const colW = CW / 2;
  spec.meta.forEach(([k, v], i) => {
    const cx = M + (i % 2) * colW; const cy = y + 20 + Math.floor(i / 2) * 62;
    text(k, cx, cy + 14, { size: 17, color: MUTED });
    text(v, cx, cy + 44, { size: 22, weight: 700, max: colW - 20 });
  });
  y += 20 + Math.ceil(spec.meta.length / 2) * 62 + 24;

  const wrap = (s, size, max) => {
    ctx.font = `500 ${size}px ${F}`;
    return String(s).split(/\s+/).reduce((out, w) => {
      const last = out[out.length - 1];
      if (last && ctx.measureText(`${last} ${w}`).width <= max) out[out.length - 1] = `${last} ${w}`; else out.push(w);
      return out;
    }, []);
  };
  // one table: { title, cols: [[label, widthFraction|null]], rows, foot, subs }; null widths are fitted to the content
  // subs: for each row, the lines written under it from the second column to the end of the table; footSub: the same under the total
  const FS = spec.fontSize ?? 20; const HS = Math.max(FS - 2, 13);
  const drawTable = ({ title, cols: cols0, rows, foot, subs, footSub }) => {
    if (title) {
      if (y + 140 > LIMIT) { newPage(); y += 30; }
      y += 16; text(title, M, y + 22, { size: 24, weight: 800, color: NAVY, font: FB }); y += 40;
    }
    let cols = cols0;
    if (cols.some(([, f]) => f == null)) {
      const need = cols.map(([h], k) => {
        ctx.font = `700 ${HS}px ${F}`; let w = ctx.measureText(String(h ?? '')).width;
        ctx.font = `500 ${FS}px ${F}`;
        [...rows.slice(0, 300), ...(foot ? [foot] : [])].forEach((r) => { w = Math.max(w, ctx.measureText(String(r[k] ?? '')).width); });
        return Math.min(w + 24, CW * 0.45);
      });
      const sum = need.reduce((a, b) => a + b, 0);
      cols = cols.map(([h, , a], k) => [h, need[k] / sum, a]);
    }
    const colX = []; let acc = M;
    cols.forEach(([, f]) => { colX.push(acc); acc += f * CW; });
    const cellX = (i) => colX[i] + (cols[i][1] * CW) / 2;   // headers and cells in the middle of their column
    const subX = colX[1] + 10;                              // the lines under a row start with the second column
    const head = () => {
      ctx.fillStyle = SAND; ctx.fillRect(M, y, CW, 50);
      cols.forEach(([h], i) => text(h, cellX(i), y + 33, { size: HS, weight: 700, color: '#5b4a2a', align: 'center', max: cols[i][1] * CW - 20 }));
      y += 50;
    };
    head();
    const RH = spec.rowHeight ?? (FS >= 20 ? 48 : 42);
    if (!rows.length) { text(t('no_data'), M + 10, y + 34, { size: FS, color: MUTED }); y += RH; }
    rows.forEach((vals, n) => {
      const sub = (subs?.[n] ?? []).flatMap((x) => wrap(x, FS, M + CW - subX - 10)); const SL = FS + 12;
      if (y + RH + sub.length * SL > LIMIT - 60) { newPage(); y += 30; head(); }
      if (n % 2) { ctx.fillStyle = '#f8f1e3'; ctx.fillRect(M, y, CW, RH + sub.length * SL); }   // one white row, one beige
      vals.forEach((v, k) => text(v, cellX(k), y + RH / 2 + 8, { size: FS, weight: k === 0 ? 700 : 500, color: k === 0 ? NAVY : INK, align: 'center', max: cols[k][1] * CW - 20 }));
      // empty cells to be filled by hand get a dotted line
      vals.forEach((v, k) => {
        if (v !== '' || !spec.fillBlanks) return;
        const x0 = colX[k] + 10; const x1 = colX[k] + cols[k][1] * CW - 10;
        ctx.setLineDash([3, 4]); ctx.strokeStyle = '#b9a77f'; ctx.lineWidth = 1; ctx.beginPath();
        ctx.moveTo(rtl ? PW - x1 : x0, y + RH - 12); ctx.lineTo(rtl ? PW - x0 : x1, y + RH - 12); ctx.stroke(); ctx.setLineDash([]);
      });
      y += RH;
      sub.forEach((x) => { text(x, subX, y + FS - 4, { size: FS, color: MUTED, max: M + CW - subX - 10 }); y += SL; });
      hline(y, '#ece3d2', 1);
    });
    if (foot && rows.length) {
      const sub = footSub ? wrap(footSub, FS, M + CW - subX - 10) : []; const SL = FS + 12; const FH = RH + sub.length * SL;
      if (y + FH > LIMIT) { newPage(); y += 30; }
      ctx.fillStyle = SAND; ctx.fillRect(M, y, CW, FH); hline(y, NAVY, 2);
      foot.forEach((v, k) => text(v, cellX(k), y + RH / 2 + 8, { size: FS, weight: 800, color: NAVY, align: 'center', max: cols[k][1] * CW - 20 }));
      sub.forEach((x, n) => text(x, subX, y + RH + FS - 4 + n * SL, { size: FS, weight: 700, color: NAVY, max: M + CW - subX - 10 }));
      y += FH;
    }
  };
  (spec.tables ?? [{ cols: spec.cols, rows: spec.rows }]).forEach(drawTable);
  (spec.subtotals ?? []).forEach((st) => {
    if (y + 50 > LIMIT) { newPage(); y += 30; }
    text(st.label, M + 10, y + 34, { size: 21, weight: 700, color: MUTED, font: FB });
    text(st.value, PW - M - 10, y + 34, { size: 22, weight: 700, align: 'end', font: FB });
    y += 48;
  });
  if (spec.total) {
    if (y + 60 > LIMIT) { newPage(); y += 30; }
    hline(y, NAVY, 3);
    text(spec.total.label, M + 10, y + 40, { size: 24, weight: 800, font: FB });
    text(spec.total.value, PW - M - 10, y + 40, { size: 26, weight: 800, color: NAVY, align: 'end', font: FB });
    y += 70;
  } else y += 20;
  (spec.notes ?? []).filter(Boolean).forEach((n) => {
    if (y + 40 > LIMIT) { newPage(); y += 30; }
    text(n, M, y + 10, { size: 19, color: MUTED, max: CW }); y += 36;
  });

  if (sigs.length) {
    const SH = 230; const gap = 16;
    const per = sigs.length > 5 ? 3 : sigs.length;   // ستة توقيعات (الصيانة) في صفّين حتى لا تُقص الأسماء
    const rowsN = Math.ceil(sigs.length / per);
    if (y + rowsN * (SH + gap) + 24 > LIMIT) { newPage(); y += 30; }
    y += 20;
    text(spec.sigTitle ?? t('approvals'), M, y + 10, { size: 22, weight: 800, color: NAVY, font: FB });
    y += 30;
    const bw = Math.min((CW - gap * (per - 1)) / per, CW / 2);
    const top = y;
    sigs.forEach((sg, n) => {
      const i = n % per; y = top + Math.floor(n / per) * (SH + gap);
      const bx = rtl ? PW - M - (i + 1) * bw - i * gap : M + i * (bw + gap);
      ctx.strokeStyle = LINE; ctx.lineWidth = 1.5; ctx.strokeRect(bx, y, bw, SH);
      const sx = rtl ? PW - (bx + bw - 14) : bx + 14;      // reading-start x inside the box
      text(sg.label, sx, y + 30, { size: 16, color: MUTED, max: bw - 28 });
      text(sg.name ?? '—', sx, y + 60, { size: 20, weight: 700, max: bw - 28 });
      if (sg.behalf) text(behalfText(sg.behalf), sx, y + 82, { size: 15, max: bw - 28 });
      if (sg.at) text(dt(sg.at, true), sx, y + (sg.behalf ? 101 : 86), { size: 15, color: MUTED, max: bw - 28 });
      const img = sigImgs[n];
      if (img) { const mh = sg.behalf ? 78 : 90; const mw = bw - 40; const r = Math.min(mw / img.width, mh / img.height); ctx.drawImage(img, bx + (bw - img.width * r) / 2, y + (sg.behalf ? 112 : 100) + (mh - img.height * r) / 2, img.width * r, img.height * r); }
      ctx.setLineDash([4, 4]); ctx.strokeStyle = '#b9a77f'; ctx.beginPath(); ctx.moveTo(bx + 14, y + SH - 30); ctx.lineTo(bx + bw - 14, y + SH - 30); ctx.stroke(); ctx.setLineDash([]);
      text(sg.foot ?? t('signature'), sx, y + SH - 10, { size: 14, color: MUTED });
    });
    y = top + rowsN * (SH + gap);
  }
  if (spec.footNote) {                                      // ملاحظة الشركة أسفل المستند
    const ls = spec.footNote.split('\n').flatMap((x) => (x.trim() ? wrap(x.trim(), 19, CW - 44) : ['']));
    const FH = ls.length * 30 + 28;
    if (y + 10 + FH > LIMIT) { newPage(); y += 20; }
    y += 10;
    ctx.fillStyle = SAND; ctx.fillRect(M, y, CW, FH);
    ctx.fillStyle = NAVY; ctx.fillRect(rtl ? PW - M - 5 : M, y, 5, FH);
    ls.forEach((x, i) => text(x, M + 24, y + 36 + i * 30, { size: 19, max: CW - 44 }));
    y += FH;
  }
  footer();

  const jpegs = await Promise.all(pages.map(async (pc) => {
    const blob = await new Promise((res) => pc.toBlob(res, 'image/jpeg', 0.9));
    return { bytes: new Uint8Array(await blob.arrayBuffer()), w: PW, h: PH };
  }));
  return new File([pdfFromJpegs(jpegs)], spec.fileName ?? `${spec.number}.pdf`, { type: 'application/pdf' });
}

// delivery details shared by PO and RFQ documents
function deliveryMeta(rec) {
  const b = state.refs.buildings.find((x) => x.warehouse_id === rec.warehouse_id);
  const u = rec.unit_id ? unitById(rec.unit_id) : null;
  return [
    [t('deliver_to'), `${nm(rec.warehouses)}${u ? ` — ${t('bunit')} ${u.unit_no}` : ''}`],
    ...(b && bAddress(b) ? [[t('address'), bAddress(b)]] : []),
    ...(b?.guard_phone ? [[t('engineer'), `${b.engineer ?? ''} ${b.guard_phone}`.trim()]] : []),
  ];
}

async function buildPoPdf(po) {
  let sigs;
  const sigOf = await docSigs('po', po.id);
  const maint = isMaint(po.request_type);   // نفس توقيعات الشاشة: مدير قسم العقار ومسؤول مشتريات الصيانة
  if (po.request_id) {
    const ev = await q(sb.from('purchase_request_events').select('action, created_at, user_id, on_behalf_name, profiles(full_name)').eq('request_id', po.request_id).order('id'));
    const last = (a) => [...ev].reverse().find((e) => e.action === a);
    // only the purchasing manager's signature (final approval; pricing step if there is none);
    // a fully received order carries every signature that was given
    sigs = (po.status === 'received'
      ? [['sig_requester', last('submit')], ['sig_purchasing', last('price')], ...(maint ? [['sig_prop', last('prop_approve')]] : []), ['sig_gm', last('gm_approve')], ['sig_finance', last('fin_approve')], ['sig_final', last('final_approve')]].filter(([, e]) => e)
      : [last('final_approve') ? ['sig_final', last('final_approve')] : ['sig_purchasing', last('price')]])
      .map(([k, e]) => ({ label: t(maint && ['sig_purchasing', 'sig_final'].includes(k) ? `m${k}` : k), name: e?.profiles?.full_name, behalf: e?.on_behalf_name, sig: sigOf.get(e?.user_id), at: e?.created_at }));
  } else {
    sigs = [{ label: t('sig_created'), name: po.creator?.full_name, sig: sigOf.get(po.created_by), at: po.created_at }];
    if (po.status === 'received' && po.approver) sigs.push({ label: t('sig_gm'), name: po.approver.full_name, sig: sigOf.get(po.approved_by) });
  }
  const ls = po.purchase_order_lines;
  return renderDocPdf({
    number: po.number, title: t('po_doc'), status: t(`st_${po.status}`),
    meta: [
      [t('supplier'), `${po.suppliers?.name ?? ''}${po.suppliers?.phone ? `  ${po.suppliers.phone}` : ''}`],
      [t('order_date'), poOrderDt(po)],
      ...deliveryMeta(po).slice(0, 1),
      [t('received_date'), poRecvDt(po) || '—'],
      ...deliveryMeta(po).slice(1),
      ...(po.request_type ? [[t('req_type'), t(`rt_${po.request_type}`)]] : []),
      ...(po.purchase_requests?.number ? [[t('request_doc'), po.purchase_requests.number]] : []),
      ...(po.payment_method ? [[t('pay_method'), `${t(`pm_${po.payment_method}`)}${po.cheque_no ? ` — ${po.cheque_no}` : ''}`]] : []),
      ...(po.invoice_no ? [[t('invoice_no'), po.invoice_no]] : []),
    ],
    cols: [['#', 0.06, 'start'], [t('item'), 0.42, 'start'], [t('quantity'), 0.12, 'end'], [t('unit'), 0.1, 'start'], [t('unit_price'), 0.14, 'end'], [t('total'), 0.16, 'end']],
    rows: ls.map((l, i) => [i + 1, `${l.items?.sku ?? ''} — ${nm(l.items)}`, num(l.quantity, 3), l.unit || l.items?.unit || '', num(l.unit_price), num(Number(l.quantity) * Number(l.unit_price))]),
    subtotals: Number(po.discount) > 0 ? [{ label: t('total'), value: money(poTotal(ls)) }, { label: t('po_discount'), value: `- ${money(po.discount)}` }] : [],
    total: { label: Number(po.discount) > 0 ? t('po_net') : t('total'), value: money(poNet(po)) },
    notes: [po.notes ? `${t('notes')}: ${po.notes}` : ''],
    sigs, footNote: state.company?.po_note,
  });
}

// Request for quotation for one supplier: price columns left empty for the supplier to fill
function buildRfqPdf(r, sup) {
  return renderDocPdf({
    number: r.number, title: t('rfq_doc'), fileName: `${r.number}${sup ? `-${sup.id}` : ''}.pdf`,
    meta: [
      [t('rfq_to'), sup ? `${sup.name}${sup.phone ? `  ${sup.phone}` : ''}` : '—'],
      [t('date'), dt(r.created_at)],
      ...deliveryMeta(r).slice(0, 1),
      [t('rfq_reply_by'), r.needed_by ? dt(r.needed_by) : '—'],
      ...deliveryMeta(r).slice(1),
      ...(r.request_type ? [[t('req_type'), t(`rt_${r.request_type}`)]] : []),
    ],
    cols: [['#', 0.06, 'start'], [t('item'), 0.42, 'start'], [t('quantity'), 0.12, 'end'], [t('unit'), 0.1, 'start'], [t('unit_price'), 0.14, 'end'], [t('total'), 0.16, 'end']],
    rows: r.rfq_lines.map((l, i) => [i + 1, `${l.items?.sku ?? ''} — ${nm(l.items)}`, num(l.quantity, 3), l.unit || l.items?.unit || '', '', '']),
    fillBlanks: true, rowHeight: 56,
    total: { label: t('total'), value: '..................' },
    notes: [t('rfq_note'), r.notes ? `${t('notes')}: ${r.notes}` : ''],
    sigTitle: t('rfq_supplier_sign'),
    sigs: [{ label: t('rfq_supplier_sign'), name: sup?.name ?? '', foot: t('rfq_stamp') }],
  });
}

// Send a PDF: share sheet (phone) / download / view / link by WhatsApp
async function sendPdfDialog({ title, makeFile, caption, recips, linkPrefix, onSent }) {
  let file = null; let link = null;
  const sent = () => { try { onSent?.(); } catch { /* ignore */ } };
  const getLink = async () => {
    if (link) return link;
    const path = `${linkPrefix}/${Date.now()}.pdf`;
    const { error } = await sb.storage.from('invoices').upload(path, file, { contentType: 'application/pdf', upsert: false });
    if (error) throw error;
    const { data, error: e2 } = await sb.storage.from('invoices').createSignedUrl(path, 60 * 60 * 24 * 7);
    if (e2) throw e2;
    link = data.signedUrl;
    return link;
  };
  const canShareFiles = () => !!(navigator.canShare && file && navigator.canShare({ files: [file] }));
  return openModal({
    title: `📄 ${title}`,
    body: `<div id="pdf-state" class="pdf-state">⏳ ${esc(t('pdf_making'))}</div>
      <div id="pdf-actions" hidden>
        <div class="btn-row pdf-main">
          <button type="button" class="btn primary" id="pdf-share">📤 ${esc(t('pdf_share'))}</button>
          <button type="button" class="btn" id="pdf-dl">⤓ ${esc(t('pdf_download'))}</button>
          <button type="button" class="btn" id="pdf-view">👁 ${esc(t('pdf_view'))}</button>
        </div>
        <p class="hint" id="pdf-hint"></p>
        <label class="field"><span>${esc(t('pdf_caption'))}</span><textarea name="msg" rows="4">${esc(caption)}</textarea></label>
        <h4 class="wa-h">${esc(t('pdf_send_link'))}</h4>
        ${recips.map((r) => `<div class="wa-row"><div><strong>${esc(r.name || '—')}</strong> <small class="muted">${esc(r.sub)}</small></div>
          ${waNumber(r.phone) ? `<button type="button" class="btn sm wa-btn" data-wa="${esc(waNumber(r.phone))}">📲 ${esc(r.phone)}</button>` : `<small class="muted">${esc(t('wa_no_number'))}</small>`}</div>`).join('')
          || `<div class="empty">${esc(t('wa_nobody'))}</div>`}
        <div class="wa-row"><input name="wa_free" type="tel" dir="ltr" placeholder="9xxxxxxx"><button type="button" class="btn sm wa-btn" data-wa-free>📲 ${esc(t('send'))}</button></div>
      </div>`,
    onOpen: async (form) => {
      try { file = await makeFile(); } catch (e) { $('#pdf-state', form).textContent = errMsg(e); return; }
      $('#pdf-state', form).textContent = `✓ ${file.name} — ${(file.size / 1024).toFixed(0)} KB`;
      $('#pdf-actions', form).hidden = false;
      const share = $('#pdf-share', form);
      if (canShareFiles()) $('#pdf-hint', form).textContent = t('pdf_hint_share');
      else { share.hidden = true; $('#pdf-hint', form).textContent = t('pdf_hint_desktop'); }
      share.onclick = async () => {
        try { await navigator.share({ files: [file], title: file.name, text: form.msg.value }); sent(); } catch (e) { if (e?.name !== 'AbortError') toast(errMsg(e), true); }
      };
      const url = URL.createObjectURL(file);
      $('#pdf-dl', form).onclick = () => { const a = document.createElement('a'); a.href = url; a.download = file.name; document.body.appendChild(a); a.click(); a.remove(); sent(); };
      $('#pdf-view', form).onclick = () => window.open(url, '_blank');
      const sendLink = async (num) => {
        const w = window.open('', '_blank');
        try {
          const l = await getLink();
          const msg = `${form.msg.value}\n\n📄 ${t('pdf_link_label')}: ${l}`;
          if (w) w.location = waLink(num, msg); else location.href = waLink(num, msg);
          sent();
        } catch (e) { w?.close(); toast(errMsg(e), true); }
      };
      $$('[data-wa]', form).forEach((x) => { x.onclick = () => sendLink(x.dataset.wa); });
      $('[data-wa-free]', form).onclick = () => {
        if (!waNumber(form.wa_free.value)) { toast(t('wa_bad_number'), true); return; }
        sendLink(form.wa_free.value);
      };
    },
  });
}

async function sendPoPdf(po, target) {
  const isSupplier = target === 'supplier';
  const caption = isSupplier
    ? `${t('wa_greeting')}\n${t('wa_po_to_supplier')} ${COMPANY_NAME[state.lang]}\n${t('po_doc')}: ${po.number}\n${poTotalLines(po).join('\n')}\n${t('wa_supplier_confirm')}`
    : `${t('wa_greeting')}\n${t('wa_po_to_storekeeper')}\n${t('po_doc')}: ${po.number} — ${po.suppliers?.name ?? ''}\n${t('wa_confirm_receipt')}: ${appLink(`#/orders/${po.id}`)}`;
  let recips = [];
  if (isSupplier) recips = [{ name: po.suppliers?.name, sub: t('supplier'), phone: po.suppliers?.phone }];
  else {
    const people = await q(sb.from('profiles').select('id, full_name, role, whatsapp, active').eq('role', 'storekeeper'));
    recips = people.filter((p) => p.active && p.role === 'storekeeper').map((p) => ({ name: p.full_name, sub: t('role_storekeeper'), phone: p.whatsapp }));
  }
  return sendPdfDialog({
    title: `${t(isSupplier ? 'wa_send_supplier' : 'wa_send_storekeeper')} — ${po.number}`,
    makeFile: () => buildPoPdf(po), caption, recips, linkPrefix: `po_pdf/${po.id}`,
  });
}

// ---- WhatsApp messages for a purchase order ----
function poDeliveryInfo(po) {
  const b = state.refs.buildings.find((x) => x.warehouse_id === po.warehouse_id);
  const u = po.unit_id ? unitById(po.unit_id) : null;
  return [
    `${t('deliver_to')}: ${nm(po.warehouses)}${u ? ` — ${t('bunit')} ${u.unit_no}` : ''}`,
    b && bAddress(b) ? `${t('address')}: ${bAddress(b)}` : '',
    b?.guard_phone ? `${t('engineer')}: ${b.engineer ?? ''} ${b.guard_phone}`.trim() : '',
  ];
}
function poSupplierMessage(po) {
  const ls = po.purchase_order_lines;
  return [t('wa_greeting'), `${t('wa_po_to_supplier')} ${COMPANY_NAME[state.lang]}`,
    `${t('po_doc')}: ${po.number}`, `${t('order_date')}: ${dt(po.order_date)}`, '',
    ...ls.map((l, i) => `${i + 1}) ${nm(l.items)} — ${num(l.quantity, 3)} ${l.unit || l.items.unit || ''} × ${num(l.unit_price)} = ${num(Number(l.quantity) * Number(l.unit_price))}`),
    '', ...poTotalLines(po),
    ...(po.payment_method ? [`${t('pay_method')}: ${t(`pm_${po.payment_method}`)}`] : []),
    ...poDeliveryInfo(po).filter(Boolean), ...(po.notes ? [`${t('notes')}: ${po.notes}`] : []), '', t('wa_supplier_confirm'),
  ].join('\n').replace(/\n{3,}/g, '\n\n').trim();
}
function poStorekeeperMessage(po) {
  const ls = po.purchase_order_lines;
  return [t('wa_greeting'), t('wa_po_to_storekeeper'), `${t('po_doc')}: ${po.number}`,
    `${t('supplier')}: ${po.suppliers?.name ?? ''}${po.suppliers?.phone ? ` — ${po.suppliers.phone}` : ''}`, ...poDeliveryInfo(po).filter(Boolean), '',
    ...ls.map((l, i) => `${i + 1}) ${nm(l.items)} — ${num(Number(l.quantity) - Number(l.received_qty || 0), 3)} ${l.unit || l.items.unit || ''}`),
    '', `${t('wa_confirm_receipt')}: ${appLink(`#/orders/${po.id}`)}`,
  ].join('\n').replace(/\n{3,}/g, '\n\n').trim();
}
const sendPoToSupplier = (po) => whatsappDialog({
  title: `${t('wa_send_supplier')} — ${po.number}`, message: poSupplierMessage(po), others: false,
  extra: [{ name: po.suppliers?.name, sub: t('supplier'), phone: po.suppliers?.phone }],
  note: waNumber(po.suppliers?.phone) ? '' : t('wa_supplier_no_phone'),
});
const sendPoToStorekeeper = (po) => whatsappDialog({
  title: `${t('wa_send_storekeeper')} — ${po.number}`, message: poStorekeeperMessage(po), roles: ['storekeeper'], others: false,
});

async function pageOrderDetail(el, id) {
  const company = loadCompany().catch(() => {});   // آخر بيانات حفظها المدير، ولو كان الموقع مفتوحاً من قبل
  const po = await q(sb.from('purchase_orders')
    .select('*, suppliers(*), warehouses(code,name_ar,name_en,kind), purchase_requests(number), creator:profiles!purchase_orders_created_by_fkey(full_name), approver:profiles!purchase_orders_approved_by_fkey(full_name), purchase_order_lines(*, items(sku,name_ar,name_en,unit))')
    .eq('id', id).single());
  po.purchase_order_lines.sort((a, b) => a.id - b.id);
  const sigOf = await docSigs('po', po.id);
  const returns = await q(sb.from('purchase_returns')
    .select('*, creator:profiles!purchase_returns_created_by_fkey(full_name), purchase_return_lines(*, items(sku,name_ar,name_en,unit))')
    .eq('order_id', po.id).order('created_at'));
  po.purchase_returns = returns;
  // orders paid together in one payment have exactly the same payment time
  if (po.paid && po.paid_at) po.pay_mates = await q(sb.from('purchase_orders').select('id, number').eq('supplier_id', po.supplier_id).eq('paid', true).eq('paid_at', po.paid_at).neq('id', po.id).order('id'));
  await company;
  const returnedOf = (lineId) => returns.reduce((s2, r) => s2 + r.purchase_return_lines.filter((x) => x.po_line_id === lineId).reduce((s3, x) => s3 + Number(x.quantity), 0), 0);
  const canReturn = po.status !== 'cancelled' && can('po_return')
    && po.purchase_order_lines.some((l) => Number(l.received_qty) - returnedOf(l.id) > 0);
  const receivable = ['approved', 'sent', 'partially_received'].includes(po.status) && can('receive');
  const canArrive = ['partially_received', 'received'].includes(po.status) && can('receive');
  const s = po.status;
  // أمر شراء مباشر لم يُعتمد بعد: تنبيه إن كان سيتجاوز ميزانية القسيمة
  if (s === 'draft') await refreshPriceStats();
  const budgetHtml = s === 'draft' ? await budgetNoticeHtml(po.warehouse_id, poNet(po)).catch(() => '') : '';
  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="#/orders">${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>${esc(t('po_doc'))} — ${esc(po.number)} ${badge(s)}</h1>
      <div class="btn-row">
        ${s === 'draft' && can('po_edit') ? `<button class="btn" data-act="edit">${esc(t('edit'))}</button>` : ''}
        ${s === 'draft' && can('approve') ? `<button class="btn primary" data-act="approved">${esc(t('approve'))}</button>` : ''}
        ${s === 'approved' && can('po') ? `<button class="btn primary" data-act="sent">${esc(t('send_supplier'))}</button>` : ''}
        ${receivable ? `<button class="btn primary" data-act="receive_all">${esc(t('receive'))}</button>` : ''}
        ${['approved', 'sent', 'partially_received'].includes(s) && (can('po') || can('receive')) ? `<button class="btn wa-main" data-act="wa-store">📲 ${esc(t('wa_storekeeper_btn'))}</button>` : ''}
        ${['sent', 'partially_received'].includes(s) && can('po') ? `<button class="btn wa-main" data-act="wa-supplier">📲 ${esc(t('wa_supplier_btn'))}</button>` : ''}
        ${['draft', 'approved', 'sent'].includes(s) && can('po_del') ? `<button class="btn danger" data-act="cancelled">${esc(t('cancel_order'))}</button>` : ''}
        ${s === 'draft' && can('po_del') ? `<button class="btn danger" data-act="delete">${esc(t('delete'))}</button>` : ''}
        <button class="btn wa-main" data-act="wa">📲 ${esc(t('whatsapp'))}</button>
        ${s !== 'cancelled' && canDoc(po.request_type, 'invoice') ? `<button class="btn" data-act="invoice">📄 ${esc(t('supplier_invoice'))}</button>` : ''}
        ${(s !== 'cancelled' || po.paid) && canDoc(po.request_type, 'pay') ? `<button class="btn" data-act="payment">💳 ${esc(t('payment'))}</button>` : ''}
        ${canReturn ? `<button class="btn" data-act="return">↩ ${esc(t('ret_new'))}</button>` : ''}
        ${s !== 'draft' && isAdmin() ? `<button class="btn" data-act="admin-edit">✎ ${esc(t('admin_edit'))}</button>
          <button class="btn danger" data-act="admin-del">✕ ${esc(t('admin_delete'))}</button>` : ''}
        <button class="btn" data-act="excel">⤓ ${esc(t('export_excel'))}</button>
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    ${budgetHtml}
    ${s === 'draft' ? riseNoticeHtml(po.purchase_order_lines, { list: true, tip: can('approve') ? 'rise_tip_ok' : 'rise_tip_info' }) : ''}
    <div class="card card-pad" style="margin-bottom:16px"><div class="meta">
      <div><small>${esc(t('supplier'))}</small><strong>${esc(po.suppliers?.name)}</strong><br>${esc(po.suppliers?.phone ?? '')} ${esc(po.suppliers?.email ?? '')}</div>
      <div><small>${esc(t('warehouse'))}</small>${esc(nm(po.warehouses))}</div>
      ${po.unit_id ? `<div><small>${esc(t('bunit'))}</small>${esc(unitLabel(unitById(po.unit_id)))}</div>` : ''}
      ${po.warehouses?.kind === 'site' ? `<div><small>${esc(t('pr_dest'))}</small>${esc(destText(po))}</div>` : ''}
      <div><small>${esc(t('req_type'))}</small>${rtBadge(po.request_type) || '—'}</div>
      <div><small>${esc(t('order_date'))}</small>${esc(poOrderDt(po))}</div>
      <div><small>${esc(t('received_date'))}</small>${esc(poRecvDt(po) || '—')}</div>
      ${canArrive || po.arrived_at ? `<div><small>${esc(t('arrived_at'))}</small>${esc(po.arrived_at ? dt(po.arrived_at, true) : '—')}${canArrive ? ` <button class="btn sm no-print" data-act="arrived" title="${esc(t('edit'))}">✎</button>` : ''}</div>` : ''}
      ${invoiceMeta(po)}
      ${paymentMeta(po)}
      ${po.purchase_requests ? `<div><small>${esc(t('request_doc'))}</small><a href="${prPath(po.request_type, po.request_id)}">${esc(po.purchase_requests.number)}</a></div>` : ''}
      <div><small>${esc(t('user'))}</small>${esc(po.creator?.full_name)}${po.approver ? ` / ${esc(t('st_approved'))}: ${esc(po.approver.full_name)}` : ''}</div>
      ${po.notes ? `<div><small>${esc(t('notes'))}</small>${esc(po.notes)}</div>` : ''}
    </div></div>
    <div class="card"><div class="table-wrap"><table><thead><tr>
      <th class="ln-col">${esc(t('line_no'))}</th><th>${esc(t('item'))}</th><th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th><th class="num">${esc(t('unit_price'))}</th>
      <th class="num">${esc(t('total'))}</th><th class="num no-print">${esc(t('received'))}</th><th class="num no-print">${esc(t('remaining'))}</th>${receivable ? '<th class="no-print"></th>' : ''}
    </tr></thead><tbody>
      ${po.purchase_order_lines.map((l, i) => { const rem = Number(l.quantity) - Number(l.received_qty); return `<tr>
        <td class="ln">${i + 1}</td><td>${esc(l.items.sku)} — ${esc(nm(l.items))}</td><td class="num">${num(l.quantity, 3)}</td><td>${esc(l.unit || l.items.unit)}</td>
        <td class="num">${num(l.unit_price)}</td><td class="num">${num(l.quantity * l.unit_price)}</td>
        <td class="num no-print">${num(l.received_qty, 3)}</td><td class="num no-print ${rem > 0 ? 'neg' : 'pos'}">${num(rem, 3)}</td>
        ${receivable ? `<td class="no-print">${rem > 0 ? `<button class="btn sm" data-recv="${l.id}">${esc(t('receive'))}</button>` : '✓'}</td>` : ''}</tr>`; }).join('')}
    </tbody><tfoot>${Number(po.discount) > 0 ? `<tr><td colspan="5">${esc(t('total'))}</td><td class="num">${esc(money(poTotal(po.purchase_order_lines)))}</td><td colspan="3" class="no-print"></td></tr>
      <tr><td colspan="5">${esc(t('po_discount'))}</td><td class="num">- ${esc(money(po.discount))}</td><td colspan="3" class="no-print"></td></tr>` : ''}
      <tr><td colspan="5">${esc(t(Number(po.discount) > 0 ? 'po_net' : 'total'))}</td><td class="num">${esc(money(poNet(po)))}</td><td colspan="3" class="no-print"></td></tr>
      ${returns.length ? `<tr class="no-print"><td colspan="5">↩ ${esc(t('returned_value'))}</td><td class="num">- ${esc(money(returnsValue(returns)))}</td><td colspan="3"></td></tr>
      <tr class="no-print"><td colspan="5">${esc(t('po_after_ret'))}</td><td class="num"><strong>${esc(money(poDue(po)))}</strong></td><td colspan="3"></td></tr>` : ''}</tfoot>
    </table></div></div>
    <div style="margin-top:16px">${po.request_id ? await approvalSignatures(po.request_id)
      : sigGrid([{ label: t('sig_created'), name: po.creator?.full_name, sig: sigOf.get(po.created_by), at: po.created_at },
        { label: t('sig_gm'), name: po.approver?.full_name, sig: sigOf.get(po.approved_by), noPrint: !po.approver }])}</div>
    ${poNoteHtml()}
    ${returns.length ? `<div class="card card-pad no-print" style="margin-top:16px"><h3>↩ ${esc(t('ret_docs'))}</h3>
      <div class="table-wrap"><table><thead><tr><th>${esc(t('ret_doc'))}</th><th>${esc(t('date'))}</th><th>${esc(t('invoice_no'))}</th>
        <th class="num">${esc(t('lines'))}</th><th class="num">${esc(t('total'))}</th><th></th></tr></thead><tbody>
        ${returns.map((r) => `<tr style="cursor:pointer" data-ret-open="${r.id}"><td><strong>${esc(r.number)}</strong></td><td>${esc(dt(r.return_date))}</td>
          <td>${esc(r.invoice_no ?? '—')}</td><td class="num">${num(r.purchase_return_lines.length, 0)}</td>
          <td class="num">${esc(money(retNet(r)))}</td><td><a class="btn sm" href="#/returns/${r.id}">${esc(t('view'))}</a></td></tr>`).join('')}
      </tbody></table></div></div>` : ''}`;

  bindInvoiceLinks($('.meta', el));
  $$('[data-ret-open]', el).forEach((tr) => { tr.onclick = () => { location.hash = `#/returns/${tr.dataset.retOpen}`; }; });
  const refresh = () => pageOrderDetail(el, id);
  $$('[data-recv]', el).forEach((b) => { b.onclick = async () => {
    const l = po.purchase_order_lines.find((x) => String(x.id) === b.dataset.recv);
    const rem = Number(l.quantity) - Number(l.received_qty);
    const ok = await openModal({
      title: `${t('receive')} — ${l.items.sku} ${nm(l.items)}`,
      body: `<label class="field req"><span>${esc(t('receive_qty'))} (${esc(t('remaining'))}: ${num(rem, 3)})</span>
        <input name="qty" type="number" inputmode="decimal" step="any" min="0" max="${rem}" value="" placeholder="0" required></label>
        ${arrivedField()}
        <label class="field"><span>${esc(t('note'))}</span><input name="note"></label>`,
      onSubmit: async (f) => {
        if (!(Number(f.qty.value) > 0)) { toast(t('recv_nothing'), true); return false; }
        const arrived = readArrived(f); if (arrived === false) return false;
        await q(sb.rpc('receive_po_line_at', { p_line_id: l.id, p_qty: Number(f.qty.value), p_note: f.note.value.trim() || null, p_arrived: arrived }));
        return true;
      },
    });
    if (ok) { toast(t('saved')); loadSupRates(); refresh(); }
  }; });

  $$('[data-act]', el).forEach((b) => { b.onclick = async () => {
    const act = b.dataset.act;
    try {
      if (act === 'excel') {
        downloadExcel(po.number, [t('line_no'), t('sku'), t('item'), t('quantity'), t('unit'), t('unit_price'), t('total'), t('received')],
          [...po.purchase_order_lines.map((l, i) => [i + 1, l.items.sku, nm(l.items), Number(l.quantity), l.unit || l.items.unit, Number(l.unit_price), Number(l.quantity) * Number(l.unit_price), Number(l.received_qty)]),
            ...(Number(po.discount) > 0 ? [['', '', t('total'), '', '', '', poTotal(po.purchase_order_lines), ''], ['', '', t('po_discount'), '', '', '', -Number(po.discount), ''],
              ['', '', t('po_net'), '', '', '', poNet(po), '']] : []),
            ...(returns.length ? [...(Number(po.discount) > 0 ? [] : [['', '', t('total'), '', '', '', poNet(po), '']]),
              ['', '', t('returned_value'), '', '', '', -returnsValue(returns), ''], ['', '', t('po_after_ret'), '', '', '', poDue(po), '']] : [])],
          `${t('po_doc')} ${po.number} — ${po.suppliers?.name ?? ''}`);
        return;
      }
      if (act === 'edit' || act === 'admin-edit') { if (await orderForm(po)) { toast(t('saved')); await loadRefs(); refresh(); } return; }
      if (act === 'wa') {
        const ls = po.purchase_order_lines;
        const head = [t('wa_greeting'), `${t('po_doc')}: ${po.number} — ${t(`st_${s}`)}`, `${t('supplier')}: ${po.suppliers?.name ?? ''}`,
          `${t('warehouse')}: ${nm(po.warehouses)}${po.unit_id ? ` — ${t('bunit')} ${unitById(po.unit_id)?.unit_no ?? ''}` : ''}`,
          ...ls.slice(0, 15).map((l, i) => `${i + 1}) ${nm(l.items)} — ${num(l.quantity, 3)} ${l.unit || l.items.unit || ''}`),
          ls.length > 15 ? `… +${ls.length - 15}` : '', ...poTotalLines(po),
          ...(returns.length ? [`${t('returned_value')}: ${money(returnsValue(returns))}`, `${t('po_after_ret')}: ${money(poDue(po))}`] : [])];
        const internal = [...head, `${t('wa_link')}: ${appLink(`#/orders/${po.id}`)}`].filter(Boolean).join('\n');
        // PO PDF like the print layout (before full receiving it carries the purchasing signature only), sent with the message (share on phone / download / signed link)
        const buyer = isMaint(po.request_type) ? 'maint_purchasing' : 'purchasing';
        const roles = ['sent', 'approved', 'partially_received'].includes(s) ? ['storekeeper', buyer] : [buyer];
        const people = (await q(sb.from('profiles').select('id, full_name, role, whatsapp, active').order('full_name')))
          .filter((p) => p.active && p.id !== state.session.user.id);
        const person = (p) => ({ name: p.full_name, sub: t(`role_${p.role}`), phone: p.whatsapp });
        const recips = [
          ...(po.suppliers?.phone ? [{ name: po.suppliers.name, sub: t('supplier'), phone: po.suppliers.phone }] : []),
          ...people.filter((p) => roles.includes(p.role)).map(person),
          ...people.filter((p) => !roles.includes(p.role) && waNumber(p.whatsapp)).map(person),
        ];
        await sendPdfDialog({ title: po.number, makeFile: () => buildPoPdf(po), caption: internal, recips, linkPrefix: `po_pdf/${po.id}` });
        return;
      }
      if (act === 'invoice') { if (await docInvoiceDialog('po', po)) refresh(); return; }
      if (act === 'payment') {
        const pick = po.paid || s === 'cancelled' ? null : await offerBalancePay(po.id);
        if (pick === 'balance') { refresh(); return; }
        const avail = canBalance() ? await supplierBalance(po.supplier_id) : null;
        const ok = await openModal({
          title: `${t('payment')} — ${po.number}`,
          body: `${avail != null ? `<div class="hint">💰 ${esc(t('sb_available'))}: <strong>${esc(money(avail))}</strong> — ${esc(t('total'))}: <strong>${esc(money(poDue(po)))}</strong>${returns.length ? ` <small class="muted">(${esc(t('sb_after_ret').replace('{r}', money(returnsValue(returns))))})</small>` : ''}</div>` : ''}
            ${paymentFieldsHtml(po, { balance: s !== 'cancelled', amount: s !== 'cancelled' })}
            ${s !== 'cancelled' && can('po_edit') ? discountFieldHtml(po) : ''}`,
          onOpen: (form) => { bindPaymentFields(form); if (form.discount) bindDiscountField(form, () => poTotal(po.purchase_order_lines)); },
          onSubmit: async (form) => {
            if (!checkPayment(form)) return false;
            const disc = form.discount ? readDiscount(form, poTotal(po.purchase_order_lines)) : Number(po.discount || 0);
            if (disc === false) return false;
            // paid from the supplier balance: settle the payment first, then the discount (and the other way round)
            if (po.paid && po.payment_method === 'balance') { await savePayment(form, 'po', po.id, po); await saveDiscount(po.id, disc, po.discount); }
            else { await saveDiscount(po.id, disc, po.discount); await savePayment(form, 'po', po.id, po); }
            return true;
          },
        });
        if (ok) { toast(t('saved')); refresh(); }
        return;
      }
      if (act === 'return') {
        const open = po.purchase_order_lines.map((l) => ({ l, max: Number(l.received_qty) - returnedOf(l.id) })).filter((x) => x.max > 0);
        const ok = await openModal({
          title: `${t('ret_new')} — ${po.number}`, wide: true,
          body: `<div class="meta" style="margin-bottom:12px">
              <div><small>${esc(t('po_doc'))}</small><strong>${esc(po.number)}</strong></div>
              <div><small>${esc(t('supplier'))}</small>${esc(po.suppliers?.name ?? '')}</div>
              <div><small>${esc(t('invoice_no'))}</small><strong>${esc(po.invoice_no ?? '—')}</strong></div></div>
            <label class="field req"><span>${esc(t('ret_date'))}</span><input name="rdate" type="date" value="${today()}" required></label>
            <div class="table-wrap"><table><thead><tr><th>${esc(t('item'))}</th><th class="num">${esc(t('received'))}</th><th class="num">${esc(t('ret_prev'))}</th>
              <th class="num">${esc(t('ret_qty'))}</th></tr></thead><tbody>
              ${open.map(({ l, max }) => `<tr><td>${esc(l.items.sku)} — ${esc(nm(l.items))} <small class="muted">${esc(l.unit || l.items.unit || '')}</small></td>
                <td class="num">${num(l.received_qty, 3)}</td><td class="num">${num(Number(l.received_qty) - max, 3)}</td>
                <td class="num"><input type="number" step="any" min="0" max="${max}" data-ret="${l.id}" placeholder="0" style="width:90px"></td></tr>`).join('')}
            </tbody></table></div>
            <label class="field"><span>${esc(t('notes'))}</span><textarea name="rnotes" rows="2"></textarea></label>`,
          submitLabel: t('ret_save'),
          onSubmit: async (f) => {
            const lines = [];
            for (const inp of $$('[data-ret]', f)) {
              const v = Number(inp.value || 0);
              if (!v) continue;
              if (v < 0 || v > Number(inp.max)) { toast(t('err_OVER_RETURN'), true); inp.focus(); return false; }
              lines.push({ line_id: Number(inp.dataset.ret), qty: v });
            }
            if (!lines.length) { toast(t('err_NO_LINES'), true); return false; }
            return q(sb.rpc('create_purchase_return', { p_order: po.id, p_date: f.rdate.value, p_notes: f.rnotes.value.trim() || null, p_lines: lines }));
          },
        });
        if (ok) { toast(t('saved')); location.hash = `#/returns/${ok}`; }
        return;
      }
      if (act === 'admin-del') {
        const recv = po.purchase_order_lines.some((l) => Number(l.received_qty) > 0) || returns.length > 0;
        const msg = `${t('admin_delete')} — ${po.number}؟${recv ? ` ${t('admin_del_po_recv')}` : ''}${po.request_id ? ` ${t('admin_del_po_pr')}` : ''}`;
        if (!(await confirmBox(msg))) return;
        await q(sb.rpc('admin_delete_po', { p_id: po.id }));
        toast(t('deleted')); location.hash = '#/orders'; return;
      }
      if (act === 'delete') {
        if (!(await confirmBox(t('confirm_delete')))) return;
        await q(sb.from('purchase_orders').delete().eq('id', po.id));
        toast(t('deleted')); location.hash = '#/orders'; return;
      }
      if (act === 'arrived') {
        const ok = await openModal({
          title: `${t('arrived_at')} — ${po.number}`, body: arrivedField(po.arrived_at),
          onSubmit: async (f) => {
            const arrived = readArrived(f); if (arrived === false) return false;
            await q(sb.rpc('set_po_arrived', { p_order_id: po.id, p_at: arrived }));
            return true;
          },
        });
        if (ok) { toast(t('saved')); loadSupRates(); refresh(); }
        return;
      }
      if (act === 'receive_all') {
        // receiving screen: items and quantities only (no prices); qty cannot exceed what remains on the PO.
        // Quantities start empty so the storekeeper types what actually arrived (an empty line = nothing received).
        const rows = po.purchase_order_lines.map((l, i) => ({ l, n: i + 1, rem: Number(l.quantity) - Number(l.received_qty) })).filter((x) => x.rem > 0);
        const ok = await openModal({
          title: `${t('receive')} — ${po.number}`, wide: true, submitLabel: t('recv_confirm'),
          body: `<p class="muted">${esc(t('recv_hint'))}</p>
            <div class="table-wrap"><table><thead><tr><th class="ln-col">${esc(t('line_no'))}</th><th>${esc(t('item'))}</th>
              <th class="num">${esc(t('quantity'))}</th><th>${esc(t('unit'))}</th><th class="num">${esc(t('receive_qty'))}</th></tr></thead><tbody>
              ${rows.map((x) => `<tr><td class="ln">${x.n}</td><td>${esc(x.l.items.sku)} — ${esc(nm(x.l.items))}</td>
                <td class="num">${num(x.rem, 3)}</td><td>${esc(x.l.unit || x.l.items.unit)}</td>
                <td class="num"><input name="rq" data-line="${x.l.id}" data-max="${x.rem}" type="number" inputmode="decimal" step="any" min="0" max="${x.rem}" value="" placeholder="0" style="width:90px"></td></tr>`).join('')}
            </tbody></table></div>
            ${arrivedField()}
            <label class="field"><span>${esc(t('note'))}</span><input name="note"></label>`,
          onOpen: (f) => { $$('[name=rq]', f).forEach((inp) => { inp.addEventListener('input', () => {
            const max = Number(inp.dataset.max);
            if (Number(inp.value) > max) { inp.value = max; toast(`${t('recv_over')} (${num(max, 3)})`, true); }
            if (inp.value !== '' && Number(inp.value) < 0) inp.value = 0;
          }); }); },
          onSubmit: async (f) => {
            const lines = $$('[name=rq]', f).map((inp) => ({ line_id: Number(inp.dataset.line), qty: Number(inp.value || 0), max: Number(inp.dataset.max) }));
            if (lines.some((x) => !(x.qty >= 0) || x.qty > x.max)) { toast(t('recv_over'), true); return false; }
            if (!lines.some((x) => x.qty > 0)) { toast(t('recv_nothing'), true); return false; }
            const arrived = readArrived(f); if (arrived === false) return false;
            await q(sb.rpc('receive_po_batch_at', { p_order_id: po.id, p_lines: lines.map(({ line_id, qty }) => ({ line_id, qty })), p_note: f.note.value.trim() || null, p_arrived: arrived }));
            return true;
          },
        });
        if (ok) { toast(t('saved')); loadSupRates(); refresh(); }
        return;
      }
      if (act === 'wa-store') { await sendPoPdf(po, 'storekeeper'); return; }
      if (act === 'wa-supplier') { await sendPoPdf(po, 'supplier'); return; }
      if (act === 'pdf') { await sendPoPdf(po, 'supplier'); return; }
      if (act === 'cancelled' && !(await confirmBox(`${t('cancel_order')}?${po.paid && po.payment_method !== 'balance' ? ` ${t('cancel_paid_note').replace('{a}', money(poPaid(po)))}` : ''}`))) return;
      await q(sb.rpc('set_po_status', { p_id: po.id, p_status: act }));
      toast(t('saved')); await refresh();
      // after "sent to supplier": send the order by WhatsApp, then tell the storekeeper
      if (act === 'sent') {
        const fresh = { ...po, status: 'sent' };
        await sendPoPdf(fresh, 'supplier');
        await sendPoPdf(fresh, 'storekeeper');
      }
    } catch (e) { toast(errMsg(e), true); }
  }; });
  runTaskAct(el);
}

// =====================================================================
//  Return invoice (فاتورة مرتجع): its own page, print and PDF
// =====================================================================
async function pageReturnDetail(el, id) {
  if (!id) { location.hash = '#/orders'; return; }
  const r = await q(sb.from('purchase_returns')
    .select('*, suppliers(name, phone), warehouses(code,name_ar,name_en), purchase_orders(number, order_date), creator:profiles!purchase_returns_created_by_fkey(full_name), purchase_return_lines(*, items(sku,name_ar,name_en,unit))')
    .eq('id', id).single());
  const sigOf = await docSigs('ret', r.id);
  const ls = r.purchase_return_lines.sort((a, b) => a.id - b.id);
  const rDisc = Number(r.discount || 0);
  el.innerHTML = `
    <div class="page-head"><a class="btn no-print" href="#/orders/${r.order_id}">${state.lang === 'ar' ? '→' : '←'} ${esc(t('back'))}</a>
      <h1>${esc(t('ret_doc'))} — ${esc(r.number)}</h1>
      <div class="btn-row">
        <button class="btn" data-act="pdf">⤓ ${esc(t('export_pdf'))}</button>
        <button class="btn" data-act="excel">⤓ ${esc(t('export_excel'))}</button>
        <button class="btn" data-print>${esc(t('print'))}</button>
      </div></div>
    <div class="card card-pad" style="margin-bottom:16px"><div class="meta">
      <div><small>${esc(t('supplier'))}</small><strong>${esc(r.suppliers?.name ?? '')}</strong>${r.suppliers?.phone ? `<br>${esc(r.suppliers.phone)}` : ''}</div>
      <div><small>${esc(t('invoice_no'))}</small><strong>${esc(r.invoice_no ?? '—')}</strong></div>
      <div><small>${esc(t('po_doc'))}</small><a href="#/orders/${r.order_id}">${esc(r.purchase_orders?.number ?? '')}</a></div>
      <div><small>${esc(t('ret_date'))}</small>${esc(dt(r.return_date))}</div>
      <div><small>${esc(t('warehouse'))}</small>${esc(nm(r.warehouses))}</div>
      <div><small>${esc(t('user'))}</small>${esc(r.creator?.full_name ?? '')}</div>
      ${r.notes ? `<div><small>${esc(t('notes'))}</small>${esc(r.notes)}</div>` : ''}
    </div></div>
    <div class="card"><div class="table-wrap"><table><thead><tr>
      <th class="ln-col">${esc(t('line_no'))}</th><th>${esc(t('item'))}</th><th class="num">${esc(t('ret_qty'))}</th><th>${esc(t('unit'))}</th>
      <th class="num">${esc(t('unit_price'))}</th><th class="num">${esc(t('total'))}</th></tr></thead><tbody>
      ${ls.map((x, i) => `<tr><td class="ln">${i + 1}</td><td>${esc(x.items?.sku)} — ${esc(nm(x.items))}</td><td class="num">${num(x.quantity, 3)}</td>
        <td>${esc(x.unit || x.items?.unit || '')}</td><td class="num">${num(x.unit_price)}</td><td class="num">${num(x.quantity * x.unit_price)}</td></tr>`).join('')}
    </tbody><tfoot>${rDisc > 0 ? `<tr><td colspan="5">${esc(t('total'))}</td><td class="num">${esc(money(poTotal(ls)))}</td></tr>
      <tr><td colspan="5">${esc(t('ret_discount'))}</td><td class="num">- ${esc(money(rDisc))}</td></tr>` : ''}
      <tr><td colspan="5">${esc(t(rDisc > 0 ? 'po_net' : 'total'))}</td><td class="num">${esc(money(retNet(r)))}</td></tr></tfoot></table></div></div>
    <div class="card card-pad" style="margin-top:16px">${sigGrid([{ label: t('ret_by'), name: r.creator?.full_name, sig: sigOf.get(r.created_by), at: r.created_at }]).replace('--sig-cols:1', '--sig-cols:4')}</div>`;

  $$('[data-act]', el).forEach((b) => { b.onclick = async () => {
    try {
      if (b.dataset.act === 'excel') {
        downloadExcel(r.number, [t('line_no'), t('sku'), t('item'), t('ret_qty'), t('unit'), t('unit_price'), t('total')],
          [...ls.map((x, i) => [i + 1, x.items?.sku, nm(x.items), Number(x.quantity), x.unit || x.items?.unit, Number(x.unit_price), Number(x.quantity) * Number(x.unit_price)]),
            ...(rDisc > 0 ? [['', '', t('ret_discount'), '', '', '', -rDisc], ['', '', t('po_net'), '', '', '', retNet(r)]] : [])],
          `${t('ret_doc')} ${r.number} — ${r.suppliers?.name ?? ''} — ${t('invoice_no')}: ${r.invoice_no ?? ''}`);
        return;
      }
      b.disabled = true;
      const file = await renderDocPdf({
        number: r.number, title: t('ret_doc'), fileName: `${r.number}.pdf`,
        meta: [
          [t('supplier'), `${r.suppliers?.name ?? ''}${r.suppliers?.phone ? `  ${r.suppliers.phone}` : ''}`],
          [t('invoice_no'), r.invoice_no ?? '—'],
          [t('po_doc'), r.purchase_orders?.number ?? ''],
          [t('ret_date'), dt(r.return_date)],
          [t('warehouse'), nm(r.warehouses)],
        ],
        cols: [['#', 0.06, 'start'], [t('item'), 0.42, 'start'], [t('ret_qty'), 0.12, 'end'], [t('unit'), 0.1, 'start'], [t('unit_price'), 0.14, 'end'], [t('total'), 0.16, 'end']],
        rows: ls.map((x, i) => [i + 1, `${x.items?.sku ?? ''} — ${nm(x.items)}`, num(x.quantity, 3), x.unit || x.items?.unit || '', num(x.unit_price), num(Number(x.quantity) * Number(x.unit_price))]),
        subtotals: rDisc > 0 ? [{ label: t('total'), value: money(poTotal(ls)) }, { label: t('ret_discount'), value: `- ${money(rDisc)}` }] : [],
        total: { label: t(rDisc > 0 ? 'po_net' : 'total'), value: money(retNet(r)) },
        notes: [r.notes ? `${t('notes')}: ${r.notes}` : ''],
        sigs: [{ label: t('ret_by'), name: r.creator?.full_name, sig: sigOf.get(r.created_by), at: r.created_at }],
      });
      const a = document.createElement('a'); a.href = URL.createObjectURL(file); a.download = file.name;
      document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } catch (e) { toast(errMsg(e), true); } finally { b.disabled = false; }
  }; });
}

// =====================================================================
//  Reports
// =====================================================================
// ---- Report period presets (ربع / نصف / ثلاثة أرباع / سنوي) ----
const PERIODS = { q1: [1, 3], q2: [4, 6], q3: [7, 9], q4: [10, 12], h1: [1, 6], h2: [7, 12], '9m': [1, 9], year: [1, 12] };
function periodRange(per, year) {
  const m = PERIODS[per];
  if (!m || !year) return null;
  const pad = (n) => String(n).padStart(2, '0');
  const lastDay = new Date(year, m[1], 0).getDate();
  return [`${year}-${pad(m[0])}-01`, `${year}-${pad(m[1])}-${pad(lastDay)}`];
}
const monthName = (y, m, withYear = true) => new Date(y, m - 1, 1).toLocaleDateString(locale(), withYear ? { month: 'long', year: 'numeric' } : { month: 'long' });
const periodYears = () => { const y = new Date().getFullYear(); return Array.from({ length: 8 }, (_, i) => y - i); };
const periodOptions = () => `<option value="">${esc(t('per_custom'))}</option>
  <optgroup label="${esc(t('per_g_quarter'))}">${['q1', 'q2', 'q3', 'q4'].map((k) => `<option value="${k}">${esc(t(`per_${k}`))}</option>`).join('')}</optgroup>
  <optgroup label="${esc(t('per_g_half'))}">${['h1', 'h2'].map((k) => `<option value="${k}">${esc(t(`per_${k}`))}</option>`).join('')}</optgroup>
  <optgroup label="${esc(t('per_g_other'))}">${['9m', 'year'].map((k) => `<option value="${k}">${esc(t(`per_${k}`))}</option>`).join('')}</optgroup>`;

// Supplier account movements (كشف حساب المورد) for the given suppliers (all when empty), sorted by date.
// The payment is the amount actually paid; what was paid on an order cancelled later stays لنا until it is marked unpaid (refunded).
// علينا (due): purchase orders and manual withdrawals from our prepaid balance; لنا (our): PO payments, deposits and returns.
// A PO paid "from the supplier balance" is covered by the deposit already counted, so neither it nor its withdrawal is counted again.
async function supplierEntries(sids = null) {
  let pq = sb.from('purchase_orders').select('id, number, status, order_date, supplier_id, invoice_no, payment_method, cheque_no, paid, paid_at, paid_amount, discount, purchase_order_lines(quantity,unit_price)')
    .neq('status', 'draft');
  let rq = sb.from('purchase_returns').select('id, number, return_date, supplier_id, invoice_no, discount, purchase_orders(number), purchase_return_lines(quantity,unit_price)');
  let lq = sb.from('supplier_ledger').select('id, supplier_id, kind, amount, entry_date, order_id, payment_method, cheque_no, notes');
  if (sids?.length) { pq = pq.in('supplier_id', sids); rq = rq.in('supplier_id', sids); lq = lq.in('supplier_id', sids); }
  const [pos, rets, led] = await Promise.all([q(pq), q(rq), q(lq)]);
  const day = (v) => String(v ?? '').slice(0, 10);
  const pm = (m, c) => (m ? `${t(`pm_${m}`)}${c ? ` ${c}` : ''}` : '');
  // every movement: { sid, date, desc, doc, inv, our (لنا), due (علينا), href, k (sort) }
  const ents = [];
  pos.forEach((o) => {
    const v = poNet(o);
    const off = o.status === 'cancelled';
    const fromBal = o.paid && o.payment_method === 'balance';
    if (v && !off) ents.push({ sid: o.supplier_id, date: day(o.order_date), desc: t('ss_purchase') + (fromBal ? ` (${t('ss_paid_bal')})` : ''), doc: o.number, inv: o.invoice_no ?? '', our: 0, due: v, href: `#/orders/${o.id}`, k: 0 });
    const paid = fromBal ? 0 : poPaid(o);
    if (paid) ents.push({ sid: o.supplier_id, date: day(o.paid_at || o.order_date), desc: [t('ss_payment'), pm(o.payment_method, o.cheque_no), off ? t('ss_cancelled') : ''].filter(Boolean).join(' — '), doc: o.number, inv: o.invoice_no ?? '', our: paid, due: 0, href: `#/orders/${o.id}`, k: 1 });
  });
  rets.forEach((r) => {
    const v = retNet(r);
    if (v) ents.push({ sid: r.supplier_id, date: day(r.return_date), desc: `${t('ss_return')}${r.purchase_orders?.number ? ` — ${r.purchase_orders.number}` : ''}`, doc: r.number, inv: r.invoice_no ?? '', our: v, due: 0, href: `#/returns/${r.id}`, k: 2 });
  });
  led.filter((x) => !x.order_id).forEach((x) => {
    const dep = x.kind === 'deposit';
    ents.push({ sid: x.supplier_id, date: day(x.entry_date), desc: [t(dep ? 'ss_deposit' : 'ss_withdraw'), pm(x.payment_method, x.cheque_no), x.notes ?? ''].filter(Boolean).join(' — '),
      doc: '', inv: '', our: dep ? Number(x.amount) : 0, due: dep ? 0 : Number(x.amount), href: `#/suppliers/${x.supplier_id}`, k: 3 });
  });
  return ents.sort((a, b) => a.date.localeCompare(b.date) || a.k - b.k || String(a.doc).localeCompare(String(b.doc)));
}

// Materials delivered straight to the plot or one of its units (orders without storage): they never pass through the
// plot store, so they have no stock movements. Received = supplied and consumed on site; a return is taken off the consumption.
// Dated by the receiving date (order date while only partly received); values are net of the order's discount.
async function directDeliveries(from, to, whIds) {
  if (!whIds.length) return [];
  // orders are closed to this account: quantities and values per item only
  if (!canReadPo()) {
    const rows = await q(sb.rpc('report_direct_deliveries', { p_from: from || null, p_to: to || null, p_wh: whIds }));
    return rows.map((x) => ({ ...x, sup: Number(x.sup), supVal: Number(x.supVal), ret: Number(x.ret), retVal: Number(x.retVal) }));
  }
  // an empty from / to means no limit on that side
  const range = (col) => [from && `${col}.gte.${from}`, to && `${col}.lte.${to}`].filter(Boolean);
  let pq = sb.from('purchase_orders').select('id, warehouse_id, unit_id, discount, purchase_order_lines(item_id,quantity,received_qty,unit_price)')
    .eq('direct_unit', true).not('status', 'in', '(draft,cancelled)').in('warehouse_id', whIds);
  if (from || to) pq = pq.or(`and(${range('received_date').join(',')}),and(received_date.is.null,${range('order_date').join(',')})`);
  let rq = sb.from('purchase_returns').select('id, warehouse_id, discount, purchase_orders!inner(direct_unit,unit_id), purchase_return_lines(item_id,quantity,unit_price)')
    .eq('purchase_orders.direct_unit', true).in('warehouse_id', whIds);
  if (from) rq = rq.gte('return_date', from);
  if (to) rq = rq.lte('return_date', to);
  const [pos, rets] = await Promise.all([q(pq), q(rq)]);
  const out = [];
  pos.forEach((o) => {
    const gross = poTotal(o.purchase_order_lines);
    const f = gross ? poNet(o) / gross : 1;
    o.purchase_order_lines.forEach((l) => {
      const n = Number(l.received_qty);
      if (n) out.push({ warehouse_id: o.warehouse_id, unit_id: o.unit_id, item_id: l.item_id, sup: n, supVal: n * Number(l.unit_price) * f, ret: 0, retVal: 0 });
    });
  });
  rets.forEach((r) => r.purchase_return_lines.forEach((l) => out.push({ warehouse_id: r.warehouse_id, unit_id: r.purchase_orders?.unit_id ?? null, item_id: l.item_id,
    sup: 0, supVal: 0, ret: Number(l.quantity), retVal: Number(l.quantity) * Number(l.unit_price) * retFactor(r) })));
  return out;
}

// تقييم الأداء: أقل مدة (بالدقائق) تُحسب في تقييم السرعة
// Working time on Kuwait time (same settings as the approval reminders: hours, weekend days 1 = Monday … 7 = Sunday, holidays)
const WORK_DEFAULT = { start: '08:00', end: '17:00', weekend: [5], holidays: [] };
const hm = (v) => { const [h, m] = String(v).split(':').map(Number); return h * 60 + (m || 0); };
const isWorkDay = (day, cfg) => !cfg.weekend.includes(new Date(`${day}T00:00:00Z`).getUTCDay() || 7) && !cfg.holidays.includes(day);
// calls fn(day) for every Kuwait date from a to b (YYYY-MM-DD), both included
const eachDay = (a, b, fn) => { for (let d = new Date(`${a}T00:00:00Z`); d <= new Date(`${b}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + 1)) fn(d.toISOString().slice(0, 10)); };
// working days (as a fraction) between two moments
function workDays(from, to, cfg) {
  const a = new Date(from).getTime(); const b = new Date(to).getTime();
  let ms = 0;
  eachDay(kwDay(from), kwDay(to), (day) => {
    if (!isWorkDay(day, cfg)) return;
    const midnight = new Date(`${day}T00:00:00+03:00`).getTime();
    ms += Math.max(0, Math.min(b, midnight + hm(cfg.end) * 6e4) - Math.max(a, midnight + hm(cfg.start) * 6e4));
  });
  return ms / 6e4 / (hm(cfg.end) - hm(cfg.start));
}

async function pageReports(el, tab = 'valuation') {
  const tabs = reportTabs();
  if (!tabs.length) { location.hash = '#/dashboard'; return; }
  if (!tabs.includes(tab)) tab = tabs[0];
  const labels = { valuation: 'rep_valuation', low: 'rep_low', item: 'rep_item', consumption: 'rep_consumption', units: 'rep_units', movements: 'rep_movements', purchases: 'rep_purchases', payments: 'rep_payments', returns: 'rep_returns', suppliers: 'rep_suppliers', transport: 'rep_transport', monthly: 'rep_monthly', plots: 'rep_plots', speed: 'rep_speed' };
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('reports'))}</h1>
      <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button><button class="btn" id="pdf">${'⤓ ' + esc(t('export_pdf'))}</button><button class="btn" data-print>${esc(t('print'))}</button></div>
    <div class="tabs no-print">${tabs.map((k) => `<button class="${k === tab ? 'active' : ''}" data-tab="${k}">${esc(t(labels[k]))}</button>`).join('')}</div>
    <div class="card"><div id="rep-filters"></div><div id="rep"></div></div>`;
  $$('[data-tab]', el).forEach((b) => { b.onclick = () => { location.hash = `#/reports/${b.dataset.tab}`; }; });
  $('.tabs .active', el).scrollIntoView({ block: 'nearest', inline: 'center' });   // the strip scrolls sideways on phones

  let csv = { headers: [], rows: [] };
  let csvTitle = '';
  let fileTag = '';   // added to the name of the Excel and PDF files
  // chosen period as text, e.g. "الربع الأول 2026 (01/01/2026 – 31/03/2026)"
  const periodText = () => {
    const per = $('#per', el)?.value; const from = $('#from', el)?.value; const to = $('#to', el)?.value;
    const range = from || to ? `${from ? dt(from) : '…'} – ${to ? dt(to) : '…'}` : '';
    if (per) return `${t(`per_${per}`)} ${$('#pyear', el).value}${range ? ` (${range})` : ''}`;
    return range;
  };
  $('#csv', el).onclick = () => {
    const p = periodText();
    downloadExcel(`report_${tab}${fileTag}`, csv.headers, csv.rows, (csvTitle || t(labels[tab])) + (p ? ` — ${p}` : ''));
  };
  // PDF: the tables shown on screen, as displayed (same engine as the purchase order PDF)
  let pdfTabs = [];
  let pdfMeta = [];   // extra lines above the PDF table (name, value)
  $('#pdf', el).onclick = async () => {
    if (!pdfTabs.length) { toast(t('no_data'), true); return; }
    const btn = $('#pdf', el); btn.disabled = true;
    try {
      const sub = $('#rep .rep-sub', el)?.textContent.trim();
      const per = $('#per', el)?.value ? `${t('period')}: ${t(`per_${$('#per', el).value}`)} ${$('#pyear', el).value}` : '';
      const maxCols = Math.max(...pdfTabs.map((x) => x.cols.length));
      const wide = maxCols > 6; const many = maxCols > 9 || tab === 'speed';
      const file = await renderDocPdf({
        number: '', title: csvTitle || t(labels[tab]), fileName: `report_${tab}${fileTag}_${today()}.pdf`,
        subtitle: [per, sub || periodText()].filter(Boolean).join(' · '),
        meta: [[t('date'), dt(today())], ...pdfMeta],
        tables: pdfTabs, landscape: many, fontSize: wide ? 16 : 20,
      });
      const a = document.createElement('a'); a.href = URL.createObjectURL(file); a.download = file.name;
      document.body.appendChild(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } catch (e) { toast(errMsg(e), true); } finally { btn.disabled = false; }
  };
  const table = (headers, rows, numCols = [], foot = null) => {
    csv = { headers, rows: rows.map((r) => r.map((c) => (typeof c === 'object' && c ? c.v : c))) };
    pdfTabs.push({ cols: headers.map((h, i) => [h, null, numCols.includes(i) ? 'end' : 'start']),
      rows: rows.map((r) => r.map((c) => String((typeof c === 'object' && c ? c.d : c) ?? ''))), foot: foot?.map((c) => String(c ?? '')) });
    if (!rows.length) return `<div class="empty">${esc(t('no_data'))}</div>`;
    // modern look for every report: numbers bold, لنا (green) / علينا (red) pills, zero faded
    const pillCol = headers.map((h) => (h === t('ss_our_col') ? 'our' : h === t('ss_due_col') ? 'due' : ''));
    const cell = (c, i) => {
      const d = esc(typeof c === 'object' && c ? c.d : c);
      if (!numCols.includes(i) || d === '') return d;
      const v = typeof c === 'object' && c ? Number(c.v) : Number(c);
      if (pillCol[i]) return v > 0.0005 ? `<span class="rm-pill ${pillCol[i]}"><span class="rm-num">${d}</span></span>` : `<span class="rm-zero">${d}</span>`;
      return `<span class="rm-num">${d}</span>`;
    };
    return `<div class="table-wrap"><table class="rep-modern"><thead><tr>${headers.map((h, i) => `<th class="${numCols.includes(i) ? 'num' : ''}">${esc(h)}</th>`).join('')}</tr></thead>
      <tbody>${rows.map((r) => `<tr>${r.map((c, i) => `<td class="${numCols.includes(i) ? 'num' : ''}">${cell(c, i)}</td>`).join('')}</tr>`).join('')}</tbody>
      ${foot ? `<tfoot><tr>${foot.map((c, i) => `<td class="${numCols.includes(i) ? 'num' : ''}">${esc(c)}</td>`).join('')}</tr></tfoot>` : ''}</table></div>`;
  };
  const N = (v, d = 3) => ({ v, d: num(v, d) });

  if (tab === 'valuation' || tab === 'low') {
    pdfTabs = [];
    // تحت حد الطلب: only items that have entered a warehouse (a stock row stays at zero once consumed);
    // items bought straight for a plot or unit are never stocked, so they are not "low"
    const [totals, stocked] = await Promise.all([
      q(sb.from('v_item_totals').select('*').eq('active', true).order('sku')),
      tab === 'low' ? q(sb.from('items').select('id, stock!inner(item_id)').eq('active', true)) : [],
    ]);
    let rows = sortSku(totals);
    if (tab === 'low') {
      const inStock = new Set(stocked.map((x) => x.id));
      rows = rows.filter((r) => inStock.has(r.item_id) && r.below_reorder && Number(r.reorder_level) > 0);
    }
    const total = rows.reduce((s, r) => s + Number(r.total_value || 0), 0);
    $('#rep', el).innerHTML = tab === 'valuation'
      ? table([t('sku'), t('item'), t('unit'), t('quantity'), t('unit_cost'), t('value')],
        rows.map((r) => [r.sku, nm(r), r.unit, N(r.total_qty, 3), N(r.unit_cost), N(r.total_value)]), [3, 4, 5],
        [t('total'), '', '', '', '', money(total)])
      : table([t('sku'), t('item'), t('unit'), t('quantity'), t('reorder_level')],
        rows.map((r) => [r.sku, nm(r), r.unit, N(r.total_qty, 3), N(r.reorder_level, 3)]), [3, 4]);
    return;
  }

  if (tab === 'monthly') {
    // month + year instead of the from / to dates; opens on the current month (Kuwait time)
    const [cy, cm] = kwDay(new Date()).split('-').map(Number);
    $('#rep-filters', el).innerHTML = `<div class="toolbar">
      <label>${esc(t('rm_month'))}</label><select id="mmonth">${Array.from({ length: 12 }, (_, i) => `<option value="${i + 1}" ${i + 1 === cm ? 'selected' : ''}>${esc(monthName(cy, i + 1, false))}</option>`).join('')}</select>
      <select id="myear">${periodYears().map((y) => `<option value="${y}" ${y === cy ? 'selected' : ''}>${y}</option>`).join('')}</select>
      <select id="mbld">${options(state.refs.buildings, { label: (b) => `${b.code} — ${nm(b)}`, empty: `${t('building')}: ${t('all')}` })}</select>
      <button class="btn primary" id="run">${esc(t('run'))}</button></div>`;
    const go = () => runMonthly().catch((e) => toast(errMsg(e), true));
    $('#run', el).onclick = go;
    ['#mmonth', '#myear', '#mbld'].forEach((id) => { $(id, el).onchange = go; });
    await runMonthly();
    return;
  }

  const preset = ['units', 'suppliers', 'item'].includes(tab) ? (state.repPreset || {}) : {};
  state.repPreset = null;
  // #/reports/suppliers/<id>: opens the statement of that supplier
  if (tab === 'suppliers' && !preset.s) preset.s = Number(location.hash.split('/')[3]) || null;
  $('#rep-filters', el).innerHTML = `<div class="toolbar">
    ${tab === 'item' ? `<select id="ritem" data-kind="item">${options(state.refs.items, { label: itemLabel, selected: preset.i, empty: `${t('item')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'units' ? `<select id="ubld">${options(state.refs.buildings, { label: (b) => `${b.code} — ${nm(b)}`, selected: preset.b, empty: `— ${t('choose_plot')} —` })}</select>
      <select id="unit"></select>` : ''}
    <label>${esc(t('period'))}</label><select id="per">${periodOptions()}</select>
    <select id="pyear">${periodYears().map((y) => `<option value="${y}" ${y === new Date().getFullYear() ? 'selected' : ''}>${y}</option>`).join('')}</select>
    <label>${esc(t('date_from'))}</label><input type="date" id="from" value="${['units', 'suppliers', 'item', 'plots'].includes(tab) ? '' : `${today().slice(0, 8)}01`}">
    <label>${esc(t('date_to'))}</label><input type="date" id="to" value="${today()}">
    ${['movements', 'speed'].includes(tab) ? `<select id="wh">${whOptions({ all: true, empty: `${t(tab === 'speed' ? 'rs_place' : 'warehouse')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'suppliers' ? `<select id="ssup">${options(state.refs.suppliers, { label: (x) => x.name, selected: preset.s, empty: `${t('supplier')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'returns' ? `<select id="rsup">${options(state.refs.suppliers, { label: (x) => x.name, empty: `${t('supplier')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'purchases' ? `<div class="msel rep-msel">
      <div class="msel-box" tabindex="0" role="button"><span class="msel-chips"></span><span class="msel-caret">▾</span></div>
      <div class="msel-panel" hidden>
        <input type="search" class="sup-filter" placeholder="🔍 ${esc(t('search'))}">
        <div class="msel-list">${state.refs.suppliers.map((x) => `<label class="sup-opt" data-name="${esc(normAr(`${x.name} ${x.phone ?? ''}`))}"><input type="checkbox" name="sup" value="${x.id}" data-label="${esc(x.name)}">
          <span>${esc(x.name)}</span>${x.phone ? `<small class="muted" dir="ltr">${esc(x.phone)}</small>` : ''}</label>`).join('') || `<div class="empty">${esc(t('no_data'))}</div>`}</div>
      </div></div>` : ''}
    ${['units', 'purchases'].includes(tab) ? `<select id="rtype"><option value="">${esc(t('req_type'))}: ${esc(t('all'))}</option>
      ${REQ_TYPES.map((x) => `<option value="${x}">${esc(t(`rt_${x}`))}</option>`).join('')}</select>` : ''}
    ${tab === 'payments' ? `<select id="pstat"><option value="">${esc(t('pay_status'))}: ${esc(t('all'))}</option>
      <option value="no">${esc(t('paid_no'))}</option><option value="yes">${esc(t('paid_yes'))}</option></select>
      <select id="pbld">${options(state.refs.buildings, { label: (b) => `${b.code} — ${nm(b)}`, empty: `${t('building')}: ${t('all')}` })}</select>
      <select id="punit" disabled><option value="">${esc(t('all_units'))}</option></select>
      <select id="psup">${options(state.refs.suppliers, { label: (x) => x.name, empty: `${t('supplier')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'transport' ? `<select id="tbld">${options(state.refs.buildings, { label: (b) => `${b.code} — ${nm(b)}`, empty: `${t('building')}: ${t('all')}` })}</select>` : ''}
    ${tab === 'consumption' ? `<select id="bld">${options(state.refs.buildings, { label: (b) => `${b.code} — ${nm(b)}`, empty: `${t('building')}: ${t('all')}` })}</select>` : ''}
    <button class="btn primary" id="run">${esc(t('run'))}</button></div>`;
  if (tab === 'item') searchableSelect($('#ritem', el));
  if (tab === 'purchases') bindSuppliersPicker($('#rep-filters', el), `${t('supplier')}: ${t('all')}`);
  const run = async () => {
    csvTitle = ''; pdfTabs = [];
    const from = $('#from', el).value;
    const to = $('#to', el).value;
    // حركات المخزن ضمن الفترة: يوم الكويت كاملاً، والتاريخ الفارغ = بلا حد من جهته
    const moveRange = (qry) => {
      if (from) qry = qry.gte('created_at', `${from}T00:00:00+03:00`);
      if (to) qry = qry.lte('created_at', `${to}T23:59:59.999+03:00`);
      return qry;
    };
    if (tab === 'units') return runUnits(from, to);
    if (tab === 'payments') return runPayments(from, to);
    if (tab === 'suppliers') return runSuppliers(from, to);
    if (tab === 'transport') return runTransport(from, to);
    if (tab === 'speed') return runSpeed(from, to);
    if (tab === 'item') return runItem(from, to);
    if (tab === 'plots') return runPlots(from, to);
    if (tab === 'returns') {
      let qry = sb.from('purchase_returns').select('id, number, return_date, invoice_no, order_id, supplier_id, discount, purchase_orders(number), suppliers(name), purchase_return_lines(id, quantity, unit_price, unit, items(sku,name_ar,name_en,unit))')
        .order('return_date').order('id');
      if (from) qry = qry.gte('return_date', from);
      if (to) qry = qry.lte('return_date', to);
      if ($('#rsup', el).value) qry = qry.eq('supplier_id', $('#rsup', el).value);
      const rets = await q(qry);
      const lines = rets.flatMap((r) => r.purchase_return_lines.sort((a, b) => a.id - b.id).map((x) => ({ r, x, v: Number(x.quantity) * Number(x.unit_price) * retFactor(r) })));   // after the order's discount
      const total = lines.reduce((s2, { v }) => s2 + v, 0);
      $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('ret_count'))}: <strong>${num(rets.length, 0)}</strong> · ${esc(t('total'))}: <strong>${esc(money(total))}</strong></div>`
        + table([t('ret_doc'), t('date'), t('po_doc'), t('invoice_no'), t('supplier'), t('sku'), t('item'), t('ret_qty'), t('unit'), t('unit_price'), rets.some((r) => Number(r.discount) > 0) ? t('po_net') : t('value')],
          lines.map(({ r, x, v }) => [r.number, { v: xlDate(r.return_date), d: dt(r.return_date) }, r.purchase_orders?.number ?? '', r.invoice_no ?? '', r.suppliers?.name ?? '',
            x.items?.sku, nm(x.items), N(x.quantity, 3), x.unit || x.items?.unit || '', N(x.unit_price), N(v)]),
          [7, 9, 10], [t('total'), '', '', '', '', '', '', '', '', '', money(total)]);
      $$('#rep tbody tr', el).forEach((tr, i) => { if (!lines[i]) return; tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/returns/${lines[i].r.id}`; }; });
      return;
    }
    if (tab === 'movements') {
      let qry = moveRange(sb.from('stock_movements').select('*, items(sku,name_ar,name_en,unit), warehouses(code), profiles(full_name)')).order('created_at');
      if ($('#wh', el).value) qry = qry.eq('warehouse_id', $('#wh', el).value);
      const rows = await q(qry);
      $('#rep', el).innerHTML = table([t('date'), t('type'), t('sku'), t('item'), t('warehouse'), t('quantity'), t('note'), t('user')],
        rows.map((m) => [{ v: xlDate(m.created_at), d: dt(m.created_at, true) }, t(`mv_${m.movement_type}`), m.items?.sku, nm(m.items), m.warehouses?.code, N(m.quantity, 3), m.note ?? '', m.profiles?.full_name ?? '']), [5]);
    } else if (tab === 'consumption' && $('#bld', el).value) {
      const direct = await directDeliveries(from, to, [state.refs.buildings.find((x) => String(x.id) === $('#bld', el).value).warehouse_id]);
      // one plot: line per item
      const b = state.refs.buildings.find((x) => String(x.id) === $('#bld', el).value);
      const [rows, bal] = await Promise.all([
        q(moveRange(sb.from('stock_movements').select('movement_type, quantity, item_id, unit_cost, items(sku,name_ar,name_en,unit)')
          .eq('warehouse_id', b.warehouse_id))),
        q(sb.from('stock').select('item_id, quantity').eq('warehouse_id', b.warehouse_id)),
      ]);
      const agg = {};
      rows.forEach((m) => {
        const a = agg[m.item_id] ??= { it: m.items, sup: 0, use: 0, ret: 0, useVal: 0 };
        const qn = Number(m.quantity);
        if (m.movement_type === 'issue') { a.use += -qn; a.useVal += -qn * Number(m.unit_cost ?? itemById(m.item_id)?.unit_cost ?? 0); }
        else if (m.movement_type === 'transfer_out') a.ret += -qn;
        else if (m.movement_type !== 'adjustment') a.sup += qn;
      });
      direct.forEach((d) => {
        const a = agg[d.item_id] ??= { it: itemById(d.item_id), sup: 0, use: 0, ret: 0, useVal: 0 };
        a.sup += d.sup; a.use += d.sup - d.ret; a.ret += d.ret; a.useVal += d.supVal - d.retVal;
      });
      const balOf = (id) => Number(bal.find((x) => x.item_id === Number(id))?.quantity ?? 0);
      const list = Object.entries(agg).sort((x, y) => y[1].useVal - x[1].useVal);
      csvTitle = `${t('rep_consumption')} — ${b.code} ${nm(b)}`;
      $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(b.code)} — ${esc(nm(b))}</strong>${b.area ? ` · ${esc(b.area)}` : ''} · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}</div>`
        + table([t('sku'), t('item'), t('unit'), t('qty_supplied'), t('qty_consumed'), t('qty_returned'), t('site_balance'), t('consumed_value')],
          list.map(([id, a]) => [a.it?.sku, nm(a.it), a.it?.unit, N(a.sup, 3), N(a.use, 3), N(a.ret, 3), N(balOf(id), 3), N(a.useVal)]), [3, 4, 5, 6, 7],
          [t('total'), '', '', '', '', '', '', money(list.reduce((s2, [, a]) => s2 + a.useVal, 0))]);
    } else if (tab === 'consumption') {
      const blds = state.refs.buildings;
      const rows = blds.length ? await q(moveRange(sb.from('stock_movements').select('movement_type, quantity, warehouse_id, unit_cost, item_id')
        .in('warehouse_id', blds.map((b) => b.warehouse_id)))) : [];
      const direct = await directDeliveries(from, to, blds.map((b) => b.warehouse_id));
      const agg = Object.fromEntries(blds.map((b) => [b.warehouse_id, { b, sup: 0, use: 0, ret: 0 }]));
      rows.forEach((m) => {
        const a = agg[m.warehouse_id];
        if (!a) return;
        const v = Number(m.quantity) * Number(m.unit_cost ?? itemById(m.item_id)?.unit_cost ?? 0);
        if (m.movement_type === 'issue') a.use += -v;
        else if (m.movement_type === 'transfer_out') a.ret += -v;
        else if (m.movement_type !== 'adjustment') a.sup += v;
      });
      direct.forEach((d) => {
        const a = agg[d.warehouse_id];
        if (a) { a.sup += d.supVal; a.use += d.supVal - d.retVal; a.ret += d.retVal; }
      });
      const list = Object.values(agg).filter((a) => a.sup || a.use || a.ret).sort((x, y) => y.use - x.use);
      const sum = (k) => money(list.reduce((s2, a) => s2 + a[k], 0));
      $('#rep', el).innerHTML = table([t('plot_code'), t('building'), t('area'), t('supplied_value'), t('consumed_value'), t('returned_value')],
        list.map((a) => [a.b.code, nm(a.b), a.b.area ?? '', N(a.sup), N(a.use), N(a.ret)]), [3, 4, 5],
        [t('total'), '', '', sum('sup'), sum('use'), sum('ret')]);
    } else {
      // one line per purchase order: supplier, order date, value, delivery place (plot / warehouse + unit), لنا / علينا
      // علينا: what is still unpaid on the order (value − its returns − what was paid); لنا: paid more than that
      const rt = $('#rtype', el).value;
      const sids = pickedSuppliers($('#rep-filters', el));
      let qry = sb.from('purchase_orders').select('id, number, order_date, status, request_type, supplier_id, warehouse_id, unit_id, paid, paid_amount, payment_method, invoice_no, suppliers(name), warehouses(code,name_ar,name_en), discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
        .not('status', 'in', '(draft,cancelled)').order('order_date').order('id');
      if (from) qry = qry.gte('order_date', from);
      if (to) qry = qry.lte('order_date', to);
      if (rt) qry = qry.eq('request_type', rt);
      if (sids.length) qry = qry.in('supplier_id', sids);
      const rows = (await q(qry)).filter((o) => !rt || o.request_type === rt);
      const place = (o) => {
        const b = state.refs.buildings.find((y) => y.warehouse_id === o.warehouse_id);
        const u = o.unit_id ? unitById(o.unit_id) : null;
        return [b ? `${t('place_plot')} ${nm(b)}` : nm(o.warehouses), u ? `${t('place_unit')} ${u.unit_no}` : ''].filter(Boolean).join(' — ');
      };
      rows.forEach((o) => {
        o.val = poDue(o);
        const bal = poBal(o);
        o.due = bal > 0.0005 ? bal : 0; o.our = bal < -0.0005 ? -bal : 0;
      });
      const tot = (f) => rows.reduce((s2, o) => s2 + o[f], 0);
      const picked = sids.map((x) => state.refs.suppliers.find((y) => y.id === x)?.name).filter(Boolean);
      csvTitle = [t('rep_purchases'), rt ? t(`rt_${rt}`) : '', picked.join('، ')].filter(Boolean).join(' — ');
      // summary cards on top, like the supplier statement
      const net = tot('due') - tot('our');
      const cards = `<div class="rep-sub">${esc(t('po_count'))}: <strong>${num(rows.length, 0)}</strong>${rt ? ` · ${esc(t('req_type'))}: ${rtBadge(rt)}` : ''} · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}</div>
        <div class="grid kpis rep-kpis">
          <div class="card kpi"><div class="label">${esc(t('po_total'))}</div><div class="value">${esc(money(tot('val')))}</div></div>
          <div class="card kpi"><div class="label">${esc(t('ss_total_our'))}</div><div class="value pos">${esc(money(tot('our')))}</div></div>
          <div class="card kpi"><div class="label">${esc(t('ss_total_due'))}</div><div class="value">${esc(money(tot('due')))}</div></div>
          <div class="card kpi"><div class="label">${esc(t('ss_final'))}</div><div class="value ${net < -0.0005 ? 'pos' : ''}">${esc(Math.abs(net) < 0.0005 ? money(0) : `${money(Math.abs(net))} ${t(net > 0 ? 'ss_due' : 'ss_our')}`)}</div></div>
        </div>`;
      $('#rep', el).innerHTML = cards + table([t('supplier'), t('invoice_no'), t('req_date'), t('delivery_place'), t('ss_our_col'), t('ss_due_col'), t('po_total')],
        rows.map((o) => [o.suppliers?.name ?? '-', o.invoice_no ?? '', { v: xlDate(o.order_date), d: dt(o.order_date) }, place(o), N(o.our), N(o.due), N(o.val)]), [4, 5, 6],
        [t('total'), '', '', '', money(tot('our')), money(tot('due')), money(tot('val'))]);
      // modern look: balanced columns, supplier initial, date / place chips, amounts with currency, لنا / علينا pills
      const tbl = $('#rep table', el);
      if (tbl) {
        tbl.classList.add('rep-fixed');
        tbl.insertAdjacentHTML('afterbegin', '<colgroup><col class="c-sup"><col class="c-inv"><col class="c-date"><col class="c-place"><col class="c-amt"><col class="c-amt"><col class="c-val"></colgroup>');
        const f3 = (v) => new Intl.NumberFormat(locale(), { minimumFractionDigits: 3, maximumFractionDigits: 3 }).format(Number(v || 0));
        const amt = (v) => `<span class="rm-amt"><span class="rm-num">${esc(f3(v))}</span> <small class="rm-cur">${esc(CURRENCY[state.lang])}</small></span>`;
        const pill = (v, cls) => (v > 0.0005 ? `<span class="rm-pill ${cls}">${amt(v)}</span>` : '<span class="rm-zero">0</span>');
        $$('tbody tr', tbl).forEach((tr, i) => {
          const o = rows[i]; if (!o) return;
          const c = tr.children; const name = o.suppliers?.name ?? '-';
          c[0].innerHTML = `<span class="rm-sup"><strong>${esc(name)}</strong></span>`;
          // supplier invoice number: a link to the purchase order details
          c[1].innerHTML = o.invoice_no ? `<a class="rm-inv" href="#/orders/${o.id}" title="${esc(o.number ?? '')}">🧾 ${esc(o.invoice_no)}</a>` : '<span class="rm-zero">—</span>';
          c[2].innerHTML = `<span class="rm-date">${esc(dt(o.order_date))}</span>`;
          c[3].innerHTML = place(o) ? `<span class="rm-place">📍 ${esc(place(o))}</span>` : '<span class="rm-zero">—</span>';
          c[4].innerHTML = pill(o.our, 'our');
          c[5].innerHTML = pill(o.due, 'due');
          c[6].innerHTML = amt(o.val) + poWas(o);
          // each line opens its purchase order
          tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/orders/${o.id}`; };
        });
        const ft = $('tfoot tr', tbl);
        if (ft) { ft.children[4].innerHTML = `<span class="rm-tot our">${amt(tot('our'))}</span>`; ft.children[5].innerHTML = `<span class="rm-tot due">${amt(tot('due'))}</span>`; ft.children[6].innerHTML = amt(tot('val')); }
      }
    }
  };
  // ---- Supplier statement (كشف حساب الموردين): what we owe the supplier (علينا) and what we have with them (لنا) ----
  // علينا: purchase orders (invoices) and manual withdrawals from our prepaid balance.
  // لنا: payments of purchase orders, prepaid deposits and purchase returns.
  // A PO paid "from the supplier balance" is covered by the deposit already counted, so neither it nor its withdrawal is counted again.
  async function runSuppliers(from, to) {
    const sid = $('#ssup', el).value ? Number($('#ssup', el).value) : null;
    const ents = await supplierEntries(sid ? [sid] : null);
    const inTo = (e) => !to || e.date <= to;
    const before = (e) => from && e.date < from;
    // balance as text: positive = علينا (we owe), negative = لنا
    const balTxt = (v) => (Math.abs(v) < 0.0005 ? money(0) : `${money(Math.abs(v))} ${t(v > 0 ? 'ss_due' : 'ss_our')}`);
    const balCell = (v) => ({ v: Number(v.toFixed(3)), d: balTxt(v) });
    const period = from || to ? ` · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}` : '';

    if (sid) {
      const sup = state.refs.suppliers.find((x) => x.id === sid);
      const list = ents.filter(inTo);
      const open = list.filter(before).reduce((s2, e) => s2 + e.due - e.our, 0);
      const rows = list.filter((e) => !before(e));
      let run = open;
      rows.forEach((e) => { run += e.due - e.our; e.run = run; });
      const our = rows.reduce((s2, e) => s2 + e.our, 0);
      const due = rows.reduce((s2, e) => s2 + e.due, 0);
      csvTitle = `${t('rep_suppliers')} — ${sup?.name ?? ''}`;
      const head = from ? [{ date: from, desc: t('ss_opening'), doc: '', inv: '', our: open < 0 ? -open : 0, due: open > 0 ? open : 0, run: open }] : [];
      const all = [...head, ...rows];
      $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(sup?.name ?? '')}</strong>${sup?.phone ? ` · ${esc(sup.phone)}` : ''}${period}</div>
        <div class="grid kpis rep-kpis">
          <div class="card kpi"><div class="label">${esc(t('ss_total_our'))}</div><div class="value pos">${esc(money(our + (open < 0 ? -open : 0)))}</div></div>
          <div class="card kpi"><div class="label">${esc(t('ss_total_due'))}</div><div class="value">${esc(money(due + (open > 0 ? open : 0)))}</div></div>
          <div class="card kpi"><div class="label">${esc(t('ss_final'))}</div><div class="value ${run < -0.0005 ? 'pos' : ''}">${esc(balTxt(run))}</div></div>
        </div>`
        + table([t('line_no'), t('date'), t('ss_desc'), t('ss_doc'), t('invoice_no'), t('ss_our_col'), t('ss_due_col'), t('ss_balance')],
          all.map((e, i) => [i + 1, { v: xlDate(e.date), d: dt(e.date) }, e.desc, e.doc, e.inv, N(e.our), N(e.due), balCell(e.run)]),
          [0, 5, 6, 7], [t('total'), '', '', '', '', money(all.reduce((s2, e) => s2 + e.our, 0)), money(all.reduce((s2, e) => s2 + e.due, 0)), balTxt(run)]);
      $$('#rep tbody tr', el).forEach((tr, i) => {
        const e = all[i]; if (!e) return;
        if (e.run < -0.0005) tr.lastElementChild.classList.add('pos');
        if (e.href) { tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = e.href; }; }
      });
      return;
    }
    // all suppliers: one line each
    const agg = new Map();
    ents.filter(inTo).forEach((e) => {
      const a = agg.get(e.sid) ?? { open: 0, buy: 0, ret: 0, paid: 0, dep: 0 };
      agg.set(e.sid, a);
      if (before(e)) { a.open += e.due - e.our; return; }
      if (e.k === 0) a.buy += e.due;
      else if (e.k === 1) a.paid += e.our;
      else if (e.k === 2) a.ret += e.our;
      else a.dep += e.our - e.due;
    });
    // orders with no supplier chosen yet stay out of the list and the totals, on their own line (as on the dashboard)
    const later = state.refs.supLater;
    const la = later ? agg.get(later) : null;
    const laterSum = la ? la.open + la.buy - la.ret - la.paid - la.dep : 0;
    const laterN = ents.filter((e) => e.sid === later && e.k === 0 && inTo(e)).length;
    const showLater = laterSum >= 0.0005;
    const list = state.refs.suppliers.filter((x) => agg.has(x.id) && !(showLater && x.id === later)).map((x) => {
      const a = agg.get(x.id);
      return { s: x, ...a, net: a.open + a.buy - a.ret - a.paid - a.dep };
    }).filter((r) => r.open || r.buy || r.ret || r.paid || r.dep).sort((a, b) => b.net - a.net);
    const sum = (k) => list.reduce((s2, r) => s2 + r[k], 0);
    const dueSum = list.reduce((s2, r) => s2 + Math.max(r.net, 0), 0);
    const ourSum = list.reduce((s2, r) => s2 + Math.max(-r.net, 0), 0);
    csvTitle = t('rep_suppliers');
    $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('ss_count'))}: <strong>${num(list.length, 0)}</strong>${period}</div>
      <div class="grid kpis rep-kpis">
        <div class="card kpi"><div class="label">${esc(t('ss_sum_due'))}</div><div class="value">${esc(money(dueSum))}</div></div>
        <div class="card kpi"><div class="label">${esc(t('ss_sum_our'))}</div><div class="value pos">${esc(money(ourSum))}</div></div>
        <div class="card kpi"><div class="label">${esc(t('ss_final'))}</div><div class="value ${dueSum - ourSum < -0.0005 ? 'pos' : ''}">${esc(balTxt(dueSum - ourSum))}</div></div>
      </div>${showLater ? `<div class="rep-later">${laterLineHtml(laterSum, laterN, `#/reports/suppliers/${later}`)}</div>` : ''}`
      + table([t('supplier'), ...(from ? [t('ss_opening')] : []), t('ss_purchases'), t('ss_returns'), t('ss_paid'), t('ss_deposits'), t('ss_due_col'), t('ss_our_col')],
        list.map((r) => [r.s.name, ...(from ? [balCell(r.open)] : []), N(r.buy), N(r.ret), N(r.paid), N(r.dep), N(r.net > 0.0005 ? r.net : 0), N(r.net < -0.0005 ? -r.net : 0)]),
        from ? [1, 2, 3, 4, 5, 6, 7] : [1, 2, 3, 4, 5, 6],
        [t('total'), ...(from ? [balTxt(sum('open'))] : []), money(sum('buy')), money(sum('ret')), money(sum('paid')), money(sum('dep')), money(dueSum), money(ourSum)]);
    if (showLater) {
      const line = `${t('dash_bal_later')}: ${money(laterSum)}`;
      pdfTabs[0].footSub = `${line} (${laterSub(laterN)})`;
      csv.rows.push([line, ...csv.headers.slice(1).map(() => '')]);
      $('.bal-later', el).onclick = (e) => { e.preventDefault(); $('#ssup', el).value = String(later); run(); };
    }
    // each supplier opens its detailed statement
    $$('#rep tbody tr', el).forEach((tr, i) => {
      const r = list[i]; if (!r) return;
      tr.style.cursor = 'pointer';
      tr.onclick = () => { $('#ssup', el).value = String(r.s.id); run(); };
    });
  }
  // ---- Paid / unpaid invoices (الفواتير المدفوعة وغير المدفوعة): purchase orders filtered by payment status, plot, unit and supplier ----
  async function runPayments(from, to) {
    let qry = sb.from('purchase_orders').select('id, number, order_date, status, warehouse_id, unit_id, supplier_id, invoice_no, payment_method, cheque_no, paid, paid_at, paid_amount, due_date, suppliers(name), warehouses(code,name_ar,name_en), discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
      .not('status', 'in', '(draft,cancelled)').order('order_date').order('id');
    if (from) qry = qry.gte('order_date', from);
    if (to) qry = qry.lte('order_date', to);
    const ps = $('#pstat', el).value;
    if (ps) qry = qry.eq('paid', ps === 'yes');
    const b = state.refs.buildings.find((x) => String(x.id) === $('#pbld', el).value);
    if (b) qry = qry.eq('warehouse_id', b.warehouse_id);
    const uid = $('#punit', el).value;
    if (uid) qry = qry.eq('unit_id', Number(uid));
    const sid = $('#psup', el).value;
    if (sid) qry = qry.eq('supplier_id', Number(sid));
    const rows = await q(qry);
    const place = (o) => { const x = state.refs.buildings.find((y) => y.warehouse_id === o.warehouse_id); return x ? `${x.code} — ${nm(x)}` : nm(o.warehouses); };
    const val = (o) => poDue(o);   // after returns, so paid + unpaid add up to it
    const paidSum = rows.reduce((s2, o) => s2 + poPaid(o), 0);                    // actually paid
    const unpaidSum = rows.reduce((s2, o) => s2 + Math.max(poBal(o), 0), 0);     // still due, after returns
    const retSum = rows.reduce((s2, o) => s2 + returnsValue(o.purchase_returns), 0);
    const sup = state.refs.suppliers.find((x) => String(x.id) === sid);
    const u = uid ? unitById(uid) : null;
    const parts = [ps ? t(ps === 'yes' ? 'paid_yes' : 'paid_no') : '', b ? `${b.code} ${nm(b)}` : '', u ? `${t('bunit')} ${u.unit_no}` : '', sup ? sup.name : ''].filter(Boolean);
    csvTitle = [t('rep_payments'), ...parts].join(' — ');
    $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('po_count'))}: <strong>${num(rows.length, 0)}</strong>
        · ${esc(t('paid_yes'))}: <strong>${esc(money(paidSum))}</strong>
        · ${esc(t('paid_no'))}: <strong>${esc(money(unpaidSum))}</strong>${retSum > 0 ? ` · ${esc(t('po_after_ret_sum'))}: <strong>${esc(money(retSum))}</strong>` : ''}</div>`
      + table([t('po_doc'), t('order_date'), t('supplier'), t('building'), t('bunit'), t('invoice_no'), t('pay_method'), t('cheque_no'), t('pay_status'), t('due_date'), t('paid_date'), t('value')],
        rows.map((o) => [o.number, { v: xlDate(o.order_date), d: dt(o.order_date) }, o.suppliers?.name ?? '', place(o), o.unit_id ? (unitById(o.unit_id)?.unit_no ?? '') : '',
          o.invoice_no ?? '', o.payment_method ? t(`pm_${o.payment_method}`) : '', o.cheque_no ?? '', t(o.paid ? 'paid_yes' : 'paid_no'),
          o.due_date ? { v: xlDate(o.due_date), d: dt(o.due_date) } : '', o.paid_at ? { v: xlDate(o.paid_at), d: dt(o.paid_at) } : '', N(val(o))]),
        [11], [t('total'), '', '', '', '', '', '', '', '', '', '', money(rows.reduce((s2, o) => s2 + val(o), 0))]);
    // payment status as a coloured badge on screen; each row opens its purchase order
    $$('#rep tbody tr', el).forEach((tr, i) => {
      const o = rows[i]; if (!o) return;
      tr.children[8].innerHTML = paidBadge(o) + payLeft(o);
      tr.children[11].insertAdjacentHTML('beforeend', poWas(o));
      const due = dueBadge(o); if (due) tr.children[9].insertAdjacentHTML('beforeend', `<br>${due}`);   // under the date, keeps the table narrow
      tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/orders/${o.id}`; };
    });
  }
  // ---- Transport cost (تكلفة النقل): purchase-order lines of the "أجور نقل" item, per plot ----
  async function runTransport(from, to) {
    const tIds = state.refs.items.filter((i) => normAr(i.name_ar).includes('اجور نقل') || normAr(i.name_en).includes('transport')).map((i) => i.id);
    const blds = state.refs.buildings;
    const bid = $('#tbld', el).value;
    const one = bid ? blds.find((x) => String(x.id) === bid) : null;
    const whs = (one ? [one] : blds).map((b) => b.warehouse_id).filter(Boolean);
    let pos = [];
    if (tIds.length && whs.length) {
      let qry = sb.from('purchase_orders').select('id, number, order_date, status, warehouse_id, unit_id, suppliers(name), purchase_order_lines!inner(id, item_id, quantity, unit_price, unit, items(sku,name_ar,name_en,unit))')
        .in('purchase_order_lines.item_id', tIds).in('warehouse_id', whs).not('status', 'in', '(draft,cancelled)').order('order_date').order('id');
      if (from) qry = qry.gte('order_date', from);
      if (to) qry = qry.lte('order_date', to);
      pos = await q(qry);
    }
    const lines = pos.flatMap((o) => o.purchase_order_lines.filter((l) => tIds.includes(l.item_id)).sort((a, b) => a.id - b.id).map((l) => ({ o, l, v: Number(l.quantity) * Number(l.unit_price) })));
    const total = lines.reduce((s2, x) => s2 + x.v, 0);
    const period = from || to ? ` · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}` : '';
    if (one) {
      csvTitle = `${t('rep_transport')} — ${one.code} ${nm(one)}`;
      $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(one.code)} — ${esc(nm(one))}</strong>${one.area ? ` · ${esc(one.area)}` : ''}${period} · ${esc(t('total'))}: <strong>${esc(money(total))}</strong></div>`
        + table([t('po_doc'), t('date'), t('supplier'), t('unit_no'), t('item'), t('quantity'), t('unit'), t('unit_price'), t('value')],
          lines.map(({ o, l, v }) => [o.number, { v: xlDate(o.order_date), d: dt(o.order_date) }, o.suppliers?.name ?? '', o.unit_id ? (unitById(o.unit_id)?.unit_no ?? '') : '',
            nm(l.items), N(l.quantity, 3), l.unit || l.items?.unit || '', N(l.unit_price), N(v)]), [5, 7, 8],
          [t('total'), '', '', '', '', num(lines.reduce((s2, x) => s2 + Number(x.l.quantity), 0), 3), '', '', money(total)]);
      $$('#rep tbody tr', el).forEach((tr, i) => { if (!lines[i]) return; tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/orders/${lines[i].o.id}`; }; });
      return;
    }
    // all plots: one line per plot; a click opens that plot's details
    const agg = new Map();
    lines.forEach(({ o, l, v }) => {
      const b = blds.find((x) => x.warehouse_id === o.warehouse_id); if (!b) return;
      const a = agg.get(b.id) ?? { b, qty: 0, pos: new Set(), val: 0 };
      a.qty += Number(l.quantity); a.pos.add(o.id); a.val += v; agg.set(b.id, a);
    });
    const list = [...agg.values()].sort((x, y) => y.val - x.val);
    csvTitle = t('rep_transport');
    $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('total'))}: <strong>${esc(money(total))}</strong>${period}</div>`
      + table([t('plot_code'), t('building'), t('area'), t('quantity'), t('po_count'), t('value')],
        list.map((a) => [a.b.code, nm(a.b), a.b.area ?? '', N(a.qty, 3), N(a.pos.size, 0), N(a.val)]), [3, 4, 5],
        [t('total'), '', '', num(list.reduce((s2, a) => s2 + a.qty, 0), 3), num(list.reduce((s2, a) => s2 + a.pos.size, 0), 0), money(total)]);
    $$('#rep tbody tr', el).forEach((tr, i) => { if (!list[i]) return; tr.style.cursor = 'pointer'; tr.onclick = () => { $('#tbld', el).value = String(list[i].b.id); run(); }; });
  }
  // ---- Performance evaluation (تقييم الأداء): the speed and the savings of the requests, each rated as a percentage ----
  // Contracting and maintenance requests are never mixed: one type is shown at a time, with its own ratings, delays, table and files.
  // Speed: a timer that runs in working hours only, from the submission of the request (requested_at) to the full receipt:
  //   fast = within one working day, medium = within two, slow = more than two.
  //   Every received request is rated, however short its time. One received on its submission day without a recorded time is fast
  //   too (it cannot exceed one working day). A request still not received counts as slow once two working days have passed.
  // Requests still in the approvals are included with their running time; they have no savings yet.
  // Time at each party: beside the rating of every request, the longest one marked. A request over one working day also says where
  // it is stopped now and what was written on it (return comments and delay notes). Empty for requests the user cannot see.
  // Delays by party: each delayed request counted once, on the party that held it longest, plus the average time of every party.
  // Savings: the average supplier offer minus the chosen one + the supplier discount, out of the value before them.
  // data: what was already fetched, so that switching the type is instant
  async function runSpeed(from, to, data = null) {
    const PR_EV = 'id, number, status, request_type, purchase_request_events(id, action, to_status, comment, created_at, profiles(full_name))';
    let qry = sb.from('purchase_orders').select(`id, number, status, request_type, requested_at, received_at, received_date, warehouse_id, unit_id, discount, rfq_saving, suppliers(name), warehouses(name_ar,name_en), purchase_requests!purchase_orders_request_id_fkey(${PR_EV}), purchase_order_lines(quantity,unit_price)`)
      .not('request_id', 'is', null).not('status', 'in', '(draft,cancelled)').order('requested_at');
    let pend = sb.from('purchase_requests').select(`${PR_EV}, created_at, warehouse_id, unit_id, suppliers(name), warehouses(name_ar,name_en)`).in('status', PR_OPEN);
    // the period is the submission day, on Kuwait time
    if (from) { qry = qry.gte('requested_at', `${from}T00:00:00+03:00`); pend = pend.gte('created_at', `${from}T00:00:00+03:00`); }
    if (to) { qry = qry.lte('requested_at', `${to}T23:59:59.999+03:00`); pend = pend.lte('created_at', `${to}T23:59:59.999+03:00`); }
    if ($('#wh', el).value) { qry = qry.eq('warehouse_id', $('#wh', el).value); pend = pend.eq('warehouse_id', $('#wh', el).value); }
    // min: working minutes on the timer, still running while not fully received. The first orders have a receiving date
    // without a time (approx): whole working days after the submission day
    const [orders, waiting, conf] = data ?? await Promise.all([q(qry), q(pend), q(sb.from('app_settings').select('value').eq('key', 'approval_reminders').maybeSingle()).catch(() => null)]);
    const cfg = { ...WORK_DEFAULT, ...(conf?.value ?? {}) };
    const dayMin = hm(cfg.end) - hm(cfg.start);
    const hours = (m) => durText(m, false, Infinity);
    const span = (m) => durText(m, false, dayMin, 'wday');
    const fill = (k, v) => Object.entries(v).reduce((x, [a, b]) => x.replace(`{${a}}`, () => b), t(k));
    const speedOf = (d) => (d <= 1 ? 'fast' : d <= 2 ? 'mid' : 'slow');
    const pos = [...orders, ...waiting.map((p) => ({ ...p, pending: true, requested_at: p.created_at, purchase_requests: p }))]
      .sort((a, b) => new Date(a.requested_at) - new Date(b.requested_at));
    const all = pos.map((o) => {
      const done = o.status === 'received' && (o.received_at || o.received_date);
      const approx = done && !o.received_at;
      let rate; let min;
      if (approx) {
        let n = 0; eachDay(kwDay(o.requested_at), o.received_date, (d) => { if (d > kwDay(o.requested_at) && isWorkDay(d, cfg)) n += 1; });
        min = n * dayMin;
        rate = speedOf(n);
      } else {
        const days = workDays(o.requested_at, done ? o.received_at : new Date(), cfg);
        min = days * dayMin;
        rate = !done ? (days > 2 ? 'slow' : 'open') : speedOf(days);
      }
      const saved = poSaved(o);
      return { o, done, approx, min, rate, saved, before: poNet(o) + saved, kind: o.purchase_requests?.request_type ?? o.request_type ?? 'untyped' };
    });
    const kindName = (k) => t(k === 'untyped' ? 'no_type' : `rs_k_${k}`);
    const kinds = [...PR_KINDS, 'untyped'].map((k) => ({ k, list: all.filter((r) => r.kind === k) }))
      .filter((x) => x.list.length || x.k === 'maintenance' || (x.k === 'contracting' && canContracting()));
    // the chosen type is kept in the address: #/reports/speed/maintenance
    const { k: kind, list: rows } = kinds.find((x) => x.k === location.hash.split('/')[3]) ?? kinds.find((x) => x.list.length) ?? kinds[0];
    const kindTitle = kindName(kind);
    csvTitle = `${t('rep_speed')} — ${kindTitle}`; fileTag = `_${kind}`; pdfTabs = [];
    const txt = (r) => (!r.done ? `${span(r.min)} ${t('rs_so_far')}` : r.approx ? (!r.min ? t('dur_same_day') : `${span(r.min)} ${t('rs_approx')}`) : span(r.min));
    const place = (o) => [nm(o.warehouses), o.unit_id && unitById(o.unit_id) ? `${t('bunit')} ${unitById(o.unit_id).unit_no}` : ''].filter(Boolean).join(' — ');
    const count = (k) => rows.filter((r) => r.rate === k).length;
    const CATS = ['fast', 'mid', 'slow'];
    const RATE_CLS = { fast: 'our', mid: 'mid', slow: 'due' };
    const rated = CATS.reduce((s2, k) => s2 + count(k), 0);
    const share = (k) => (rated ? (count(k) / rated) * 100 : null);
    const timed = rows.filter((r) => r.done && !r.approx);   // exact times only
    const rateTxt = (r) => (r.rate === 'open' && r.o.pending ? prStatusTxt(r.o.status, r.o.request_type) : t(`rs_r_${r.rate}`));
    const ordered = rows.filter((r) => !r.o.pending);
    // the party holding the request in each status; working minutes per party add up to the time of the request
    const PARTY = { submitted: 'purch', returned: 'purch', priced: 'gm', prop_approved: 'gm', gm_approved: 'fin', fin_approved: 'purch', ordered: 'supply' };
    const PARTIES = ['purch', 'prop', 'gm', 'fin', 'supply'];
    rows.forEach((r) => {
      r.at = {}; r.why = []; r.now = null; r.party = null;
      const pr = r.o.purchase_requests; const maint = isMaint(pr?.request_type);
      const evs = [...(pr?.purchase_request_events ?? [])].sort((a, b) => a.id - b.id);
      const moves = evs.filter((e) => e.to_status && e.to_status !== 'draft' && e.action !== 'admin_edit');
      const end = !r.done ? new Date().toISOString() : r.o.received_at ?? `${r.o.received_date}T${cfg.end}:00+03:00`;
      let stay = 0;
      moves.forEach((e, i) => {
        const k = maint && e.to_status === 'priced' ? 'prop' : PARTY[e.to_status]; if (!k) return;
        if (k === 'supply' && r.approx && !r.min) return;   // received the same day at an unknown time
        stay = workDays(e.created_at, moves[i + 1]?.created_at ?? end, cfg) * dayMin;
        r.at[k] = (r.at[k] ?? 0) + stay; r.now = k;
      });
      if (!r.now) return;
      if (r.done) r.now = null;
      r.party = PARTIES.reduce((a, k) => ((r.at[k] ?? 0) > (r.at[a] ?? 0) ? k : a));
      if (r.min <= dayMin) return;
      if (r.now) r.why.push(fill('rs_why_now', { s: t(`rs_st_${r.now}`), d: span(stay) }));
      evs.forEach((e) => {
        if (e.comment && /_return$/.test(e.action)) r.why.push(fill('rs_why_returned', { c: e.comment }));
        if (e.comment && e.action === 'delay_note') r.why.push(fill('rs_why_note', { u: e.profiles?.full_name || '—', c: e.comment }));
      });
    });
    const stays = (r) => PARTIES.filter((k) => r.at[k] >= 1).map((k) => ({ k, txt: `${t(`rs_st_${k}`)}: ${span(r.at[k])}` }));
    const staysTxt = (r) => stays(r).map((x) => x.txt).join(' · ');
    // total row: the time of each party over all the requests shown, in hours and not in days
    const sums = PARTIES.map((k) => [k, rows.reduce((s2, r) => s2 + (r.at[k] ?? 0), 0)]).filter(([, m]) => m >= 1);
    const sumsTxt = sums.map(([k, m]) => `${t(`rs_st_${k}`)}: ${hours(m)}`).join(' · ');
    const sumTop = Math.max(...sums.map(([, m]) => m));
    const late = rows.filter((r) => r.min > dayMin);
    // average: over the requests that have left the party
    const parties = [...PARTIES, 'na'].map((k) => {
      const list = late.filter((r) => (r.party ?? 'na') === k);
      const left = rows.filter((r) => r.at[k] != null && r.now !== k);
      return { k, name: t(`rs_st_${k}`), list, avg: left.length ? left.reduce((s2, r) => s2 + r.at[k], 0) / left.length : null };
    }).filter((p) => p.list.length || (p.k !== 'na' && (p.k !== 'prop' || isMaint(kind)))).sort((a, b) => b.list.length - a.list.length || (b.avg ?? 0) - (a.avg ?? 0));
    const reqs = (n) => { const [none, one, two, few, many] = t('rs_reqs').split('|'); return n === 0 ? none : n === 1 ? one : n === 2 ? two : `${num(n, 0)} ${n % 100 >= 3 && n % 100 <= 10 ? few : many}`; };
    const numbers = (p) => p.list.map((r) => r.o.purchase_requests?.number ?? r.o.number).join('، ');
    const avgTxt = (p) => (p.avg == null ? '—' : span(p.avg));
    const avg = timed.length ? span(timed.reduce((s2, r) => s2 + r.min, 0) / timed.length) : '—';
    const saved = rows.reduce((s2, r) => s2 + r.saved, 0);
    const before = rows.reduce((s2, r) => s2 + r.before, 0);
    const pctTxt = (v, d) => (v == null ? '—' : `${num(v, d)}%`);
    const save = before > 0 ? (saved / before) * 100 : null;
    const hour = (v) => new Date(`2026-01-01T${v}:00Z`).toLocaleTimeString(locale(), { hour: 'numeric', minute: hm(v) % 60 ? '2-digit' : undefined, timeZone: 'UTC' });
    const offDays = cfg.weekend.map((d) => new Date(Date.UTC(2024, 0, d)).toLocaleDateString(locale(), { weekday: 'long', timeZone: 'UTC' })).join('، ');
    const usual = cfg.start === '08:00' && cfg.end === '17:00' && String(cfg.weekend) === '5';
    const dayRule = [fill('rs_day_rule', { h: hours(dayMin), s: hour(cfg.start), e: hour(cfg.end), off: offDays || '—' }), usual ? t('rs_day_example') : ''].filter(Boolean).join(' ');
    const speedTxt = CATS.map((k) => `${t(`rs_r_${k}`)} ${pctTxt(share(k), 0)}`).join(' · ');
    const saveRule = fill('rs_save_rule', { s: money(saved), b: money(before) });
    // ring on a 0–100 scale; segs: [css class, percentage], one after the other
    const card = (cls, title, center, segs, rule, facts) => {
      let at = 0;
      const arcs = segs.map(([k, v]) => { const x = v > 0 ? `<circle class="val ${k}" cx="60" cy="60" r="51" pathLength="100" stroke-dasharray="${Math.min(100, v)} 100" stroke-dashoffset="${-at}"/>` : ''; at += v || 0; return x; }).join('');
      return `<section class="perf-card tilt ${cls}" data-perf="${cls}">
        <div class="perf-ring" role="img" aria-label="${esc(`${title}: ${center.join(' ')}`)}">
          <svg viewBox="0 0 120 120" aria-hidden="true"><circle class="trk" cx="60" cy="60" r="51" pathLength="100"/>${arcs}</svg>
          <div><strong dir="ltr">${esc(center[0])}</strong>${center[1] ? `<small>${esc(center[1])}</small>` : ''}</div></div>
        <div class="perf-body"><h3>${esc(title)}</h3><p>${esc(rule)}</p>
          <dl>${facts.map(([k, x, dot]) => `<div${dot ? ` data-f="${dot}"` : ''}><dt>${dot ? `<i class="${dot}"></i>` : ''}${esc(k)}</dt><dd>${esc(x)}</dd></div>`).join('')}</dl></div>
        <button type="button" class="perf-open no-print">${esc(t('rs_open'))}<span aria-hidden="true">${state.lang === 'ar' ? '‹' : '›'}</span></button></section>`;
    };
    const tbl = table([t('request_doc'), t('rs_rate'), t('rs_why'), t('rs_time'), t('supplier'), t('rs_place'), t('rs_submitted'), t('rs_received'), t('rs_saved')],
      rows.map((r) => [r.o.purchase_requests?.number ?? r.o.number, rateTxt(r), [staysTxt(r), ...r.why].filter(Boolean).join(' — '), txt(r), r.o.suppliers?.name ?? '', place(r.o),
        { v: xlDate(r.o.requested_at), d: dt(r.o.requested_at, true) }, !r.done ? '' : { v: r.o.received_at ? xlDate(r.o.received_at) : r.o.received_date, d: poRecvDt(r.o) },
        { v: Number(r.saved.toFixed(3)), d: r.saved > 0 ? `${num(r.saved)} (${pctTxt((r.saved / r.before) * 100, 1)})` : '0' }]), [8],
      [t('total'), '', sumsTxt, '', '', '', '', '', money(saved)]);
    const kindBtn = ({ k, list }) => {
      const n = list.filter((r) => CATS.includes(r.rate)).length;
      const fast = n ? `${pctTxt((list.filter((r) => r.rate === 'fast').length / n) * 100, 0)} ${t('rs_r_fast')}` : '';
      return `<button type="button" class="rk ${k}${k === kind ? ' on' : ''}" data-kind="${k}" aria-pressed="${k === kind}"><strong>${esc(kindName(k))}</strong><span>${esc([reqs(list.length), fast].filter(Boolean).join(' · '))}</span></button>`;
    };
    $('#rep', el).innerHTML = `<div class="rk-tabs no-print" role="group" aria-label="${esc(t('req_type'))}">${kinds.map(kindBtn).join('')}</div>
      <div class="rep-sub"><strong>${esc(kindTitle)}</strong> · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}</div>
      ${rows.length ? `<div class="perf">
        ${card('speed', t('rs_speed'), [pctTxt(share('fast'), 0), t('rs_r_fast')], CATS.map((k) => [k, share(k)]), t('rs_speed_rule'), [...CATS.map((k) => [t(`rs_r_${k}`), `${num(count(k))} (${pctTxt(share(k), 0)})`, k]), [t('rs_avg'), avg]])}
        ${card('save', t('rs_save'), [pctTxt(save, 1)], [['', save]], saveRule, [[t('rs_saved_kpi'), money(saved)], [t('rs_saved_n'), `${num(ordered.filter((r) => r.saved > 0).length)} / ${num(ordered.length)}`]])}
      </div><div class="perf-note"><p>${esc(dayRule)}</p><p>${esc(t('rs_save_src'))}</p></div>` : ''}
      ${rows.length ? `<section class="late"><h3>${esc(t('rs_late'))}</h3><p class="hint">${esc(late.length ? fill('rs_late_hint', { n: num(late.length, 0), t: num(rows.length, 0) }) : t('rs_late_none'))}</p>
        ${parties.map((p) => `<div class="late-row${p.list.length ? '' : ' none'}">
          <strong>${esc(p.name)}</strong><span class="late-bar" aria-hidden="true"><i style="width:${((p.list.length / (late.length || 1)) * 100).toFixed(1)}%"></i></span><b>${esc(reqs(p.list.length))}</b>
          <div><span>${esc(t('rs_late_avg'))}: ${esc(avgTxt(p))}</span>${p.list.map((r) => { const pr = r.o.purchase_requests; return `<a href="${pr ? prPath(pr.request_type, pr.id) : `#/orders/${r.o.id}`}">${esc(pr?.number ?? r.o.number)}</a>`; }).join('')}</div></div>`).join('')}</section>` : ''}
      <div id="perf-rows">${tbl}</div>`;
    $$('.rk', el).forEach((b) => { b.onclick = () => {
      history.replaceState(null, '', `#/reports/speed/${b.dataset.kind}`);
      runSpeed(from, to, [orders, waiting, conf]).then(() => $('.rk.on', el)?.focus({ preventScroll: true })).catch((e) => toast(errMsg(e), true));
    }; });
    // a card opens the requests behind its number, like the dashboard cards; a rating on the speed card opens that rating only
    const linkOf = (r) => (r.o.pending ? prPath(r.o.request_type, r.o.id) : `#/orders/${r.o.id}`);
    const openPerf = (kind, first) => {
      const speed = kind === 'speed';
      const tabs = (speed
        ? [['all', t('rs_all'), rows], ...CATS.map((k) => [k, t(`rs_r_${k}`), rows.filter((r) => r.rate === k)]), ['open', t('rs_f_open'), rows.filter((r) => r.rate === 'open')]].filter(([k, , l]) => k !== 'open' || l.length)
        : [['saved', t('rs_f_saved'), ordered.filter((r) => r.saved > 0)], ['none', t('rs_f_none'), ordered.filter((r) => !(r.saved > 0))]])
        .map(([k, label, l]) => ({ k, label, list: [...l].sort(speed ? (a, b) => b.min - a.min : (a, b) => b.saved - a.saved || b.before - a.before) }));
      const scale = Math.max(dayMin * 2.4, ...rows.map((r) => r.min));   // room after the two-day mark
      const topSaved = Math.max(...ordered.map((r) => r.saved), 0.001);
      const pct = (v) => Math.max(0, Math.min(100, v)).toFixed(1);
      const speedRow = (r) => {
        const st = stays(r);
        return `<div class="pf-track ${r.rate}" aria-hidden="true"><i style="width:${pct((r.min / scale) * 100)}%"></i>
            <s style="inset-inline-start:${pct((dayMin / scale) * 100)}%"></s><s style="inset-inline-start:${pct((dayMin * 2 / scale) * 100)}%"></s></div>
          ${st.length ? `<p class="pf-sub">${st.map((x) => `<span class="${x.k === r.party ? 'top' : ''}">${esc(x.txt)}</span>`).join('')}</p>` : ''}${r.why.map((w) => `<p class="pf-sub">${esc(w)}</p>`).join('')}`;
      };
      const saveRow = (r) => `${r.saved > 0 ? `<div class="pf-track save" aria-hidden="true"><i style="width:${pct((r.saved / topSaved) * 100)}%"></i></div>` : ''}
          <p class="pf-sub">${(r.saved > 0 ? [[t('rs_before'), r.before], [t('rs_after'), r.before - r.saved], [t('po_discount'), Number(r.o.discount || 0)], [t('rs_src_rfq'), Number(r.o.rfq_saving || 0)]].filter(([, v], i) => i < 2 || v > 0) : [[t('rs_value'), r.before]]).map(([k, v]) => `<span>${esc(k)}: <b>${esc(money(v))}</b></span>`).join('')}</p>`;
      const row = (r) => `<a class="pf-row" href="${linkOf(r)}">
          <div class="pf-top"><strong>${esc(r.o.purchase_requests?.number ?? r.o.number)}</strong><span class="pf-who">${esc([r.o.suppliers?.name, place(r.o)].filter(Boolean).join(' · '))}</span>
            ${speed ? `<b>${esc(txt(r))}</b><span class="pf-pill ${r.rate}">${esc(rateTxt(r))}</span>` : r.saved > 0 ? `<b class="pf-saved">${esc(money(r.saved))}</b><span class="pf-pill save">${esc(pctTxt((r.saved / r.before) * 100, 1))}</span>` : ''}</div>
          ${speed ? speedRow(r) : saveRow(r)}</a>`;
      const head = speed ? [[t('rs_speed'), `${pctTxt(share('fast'), 0)} ${t('rs_r_fast')}`], [t('rs_avg'), avg]] : [[t('rs_save'), pctTxt(save, 1)], [t('rs_saved_kpi'), money(saved)], [t('rs_before'), money(before)]];
      openModal({
        title: `${t(speed ? 'rs_speed' : 'rs_save')} — ${kindTitle}`, wide: true,
        body: `<div class="pf-head">${head.map(([k, v]) => `<div><span>${esc(k)}</span><strong>${esc(v)}</strong></div>`).join('')}</div>
          <div class="seg pf-seg">${tabs.map((x) => `<button type="button" data-k="${x.k}">${esc(x.label)} <small>${num(x.list.length, 0)}</small></button>`).join('')}</div>
          ${speed ? `<p class="pf-key">${esc(t('rs_marks'))}</p>` : ''}<div class="pf-list"></div>`,
        onOpen: (form, close) => {
          const show = (k) => {
            const x = tabs.find((y) => y.k === k) ?? tabs[0];
            $$('.pf-seg button', form).forEach((b) => { b.classList.toggle('on', b.dataset.k === x.k); b.setAttribute('aria-pressed', b.dataset.k === x.k); });
            $('.pf-list', form).innerHTML = x.list.map(row).join('') || `<div class="empty">${esc(t('rs_list_none'))}</div>`;
          };
          $$('.pf-seg button', form).forEach((b) => { b.onclick = () => show(b.dataset.k); });
          $('.pf-list', form).addEventListener('click', (e) => { if (e.target.closest('a')) close(null); });
          show(first);
        },
      });
    };
    $$('.perf-card', el).forEach((c) => { c.onclick = (e) => openPerf(c.dataset.perf, e.target.closest('[data-f]')?.dataset.f); });
    if ($('.perf', el)) dashTilt($('.perf', el));
    // PDF: the reason goes under its request at full width, so it is never cut
    if (rows.length) {
      const pt = pdfTabs[0]; const drop = (x) => x.filter((_, i) => i !== 2);
      pdfTabs[0] = { ...pt, cols: drop(pt.cols), rows: pt.rows.map(drop), foot: drop(pt.foot), subs: rows.map((r) => [staysTxt(r), ...r.why].filter(Boolean)), footSub: sumsTxt };
      pdfTabs.push({ title: t('rs_late'), cols: [[t('rs_party'), 0.3, 'start'], [t('rs_late_n'), 0.3, 'start'], [t('rs_late_avg'), 0.4, 'start']],
        rows: parties.map((p) => [p.name, reqs(p.list.length), avgTxt(p)]), subs: parties.map((p) => (p.list.length ? [numbers(p)] : [])) });
    }
    pdfMeta = rows.length ? [[t('rs_speed'), speedTxt], [t('rs_save'), pctTxt(save, 1)], [t('rs_avg'), avg]] : [];
    // Excel: the time also in hours, so it can be sorted and averaged; the two ratings under the table
    csv = { headers: [...csv.headers, t('rs_hours')], rows: [...csv.rows.map((c, i) => [...c, !rows[i].done ? '' : Number((rows[i].min / 60).toFixed(2))]),
      ...(rows.length ? [[t('total'), '', sumsTxt, '', '', '', '', '', Number(saved.toFixed(3))]] : []),
      ...(rows.length ? [[''], [t('rs_speed'), speedTxt, t('rs_speed_rule')], [dayRule], [t('rs_save'), pctTxt(save, 1), saveRule], [t('rs_save_src')]] : []),
      ...(rows.length ? [[''], [t('rs_late')], [t('rs_party'), t('rs_late_n'), t('rs_late_avg'), t('request_doc')], ...parties.map((p) => [p.name, p.list.length, avgTxt(p), numbers(p)])] : [])] };
    const ft = $('#perf-rows tfoot tr', el);
    if (ft && sums.length) {   // the parties side by side, from the rating column up to the savings
      [...ft.children].slice(2, 8).forEach((td) => td.remove());
      ft.children[1].colSpan = 7;
      ft.children[1].innerHTML = `<div class="rs-sums">${sums.map(([k, m]) => `<div class="${m === sumTop ? 'top' : ''}"><span>${esc(t(`rs_st_${k}`))}</span><strong>${esc(hours(m))}</strong></div>`).join('')}</div>`;
    }
    $$('#perf-rows tbody tr', el).forEach((tr, i) => {
      const r = rows[i]; if (!r) return;
      tr.children[1].innerHTML = `<span class="rm-pill ${RATE_CLS[r.rate] ?? 'off'}">${esc(rateTxt(r))}</span>`;
      tr.children[2].className = 'rs-why';
      const st = stays(r);
      tr.children[2].innerHTML = st.length || r.why.length ? `<div>${st.length ? `<p class="stays">${st.map((x) => `<span class="${x.k === r.party ? `top ${r.min > dayMin ? 'held' : ''}` : ''}">${esc(x.txt)}</span>`).join('')}</p>` : ''}${r.why.map((w) => `<p>${esc(w)}</p>`).join('')}</div>` : '';
      tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = linkOf(r); };
    });
  }
  // ---- Monthly spending (الملخص الشهري للمصروف): per plot and per material category, compared with the previous month ----
  // Spending = purchase orders of the month after their discount − returns made in the month. It is read from the orders
  // themselves, so orders delivered straight to a plot (no stock movement, no unit) are counted.
  // مصروف القسائم: totals per plot only (no suppliers, item prices or order numbers)
  async function runPlots(from, to) {
    const rows = await q(sb.rpc('plot_spending_report', { p_from: from || null, p_to: to || null }));
    const keys = ['maintenance', 'contracting', 'untyped', 'returned'];
    const list = rows.map((x) => {
      const a = { b: state.refs.buildings.find((y) => y.warehouse_id === x.warehouse_id), orders: Number(x.orders) };
      keys.forEach((k) => { a[k] = Number(x[k]); });
      a.net = a.maintenance + a.contracting + a.untyped - a.returned;
      return a;
    }).filter((a) => a.b).sort((x, y) => y.net - x.net);
    const sum = (k) => list.reduce((s2, a) => s2 + a[k], 0);
    const cols = [['maintenance', 'rt_maintenance'], ['contracting', 'rt_contracting'], ...(list.some((a) => a.untyped) ? [['untyped', 'no_type']] : []),
      ['returned', 'returned_value'], ['net', 'rp_net']];
    $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('rp_hint'))}</div>`
      + table([t('plot_code'), t('building'), t('po_count'), ...cols.map(([, l]) => t(l))],
        list.map((a) => [a.b.code, nm(a.b), N(a.orders, 0), ...cols.map(([k]) => N(a[k]))]), [2, ...cols.map((_, i) => i + 3)],
        [t('total'), '', num(sum('orders'), 0), ...cols.map(([k]) => money(sum(k)))]);
  }

  async function runMonthly() {
    csvTitle = ''; pdfTabs = [];
    const y = Number($('#myear', el).value); const m = Number($('#mmonth', el).value);
    const [py, pm] = m === 1 ? [y - 1, 12] : [y, m - 1];
    const ym = (yy, mm) => `${yy}-${String(mm).padStart(2, '0')}`;
    const cur = ym(y, m); const prev = ym(py, pm);
    const from = `${prev}-01`; const to = `${cur}-${String(new Date(y, m, 0).getDate()).padStart(2, '0')}`;
    const one = state.refs.buildings.find((x) => String(x.id) === $('#mbld', el).value);
    let oq = sb.from('purchase_orders').select('id, order_date, warehouse_id, discount, purchase_order_lines(item_id,quantity,unit_price)')
      .not('status', 'in', '(draft,cancelled)').gte('order_date', from).lte('order_date', to);
    let rq = sb.from('purchase_returns').select('id, return_date, warehouse_id, discount, purchase_return_lines(item_id,quantity,unit_price)')
      .gte('return_date', from).lte('return_date', to);
    if (one) { oq = oq.eq('warehouse_id', one.warehouse_id); rq = rq.eq('warehouse_id', one.warehouse_id); }
    const [pos, rets] = await Promise.all([q(oq), q(rq)]);

    const plots = new Map(); const cats = new Map();
    const tot = { cur: 0, prev: 0, ret: 0, pos: new Set() };
    const row = (map, key) => { if (!map.has(key)) map.set(key, { key, cur: 0, prev: 0, pos: new Set(), items: new Set() }); return map.get(key); };
    const add = (date, wh, itemId, v, poId) => {
      const k = String(date).slice(0, 7) === cur ? 'cur' : 'prev';
      [row(plots, wh ?? 0), row(cats, itemById(itemId)?.category_id ?? 0)].forEach((a) => {
        a[k] += v;
        if (k === 'cur' && poId) { a.pos.add(poId); a.items.add(itemId); }
      });
      tot[k] += v;
      if (k === 'cur' && poId) tot.pos.add(poId);
      if (k === 'cur' && !poId) tot.ret -= v;
    };
    pos.forEach((o) => {
      // the order's discount is spread over its lines by value, so both tables add up to the same net total
      const gross = poTotal(o.purchase_order_lines);
      const f = gross ? poNet(o) / gross : 0;
      o.purchase_order_lines.forEach((l) => add(o.order_date, o.warehouse_id, l.item_id, Number(l.quantity) * Number(l.unit_price) * f, o.id));
    });
    rets.forEach((r) => r.purchase_return_lines.forEach((l) => add(r.return_date, r.warehouse_id, l.item_id, -Number(l.quantity) * Number(l.unit_price) * retFactor(r), null)));

    const diffCell = (a) => { const v = Number((a.cur - a.prev).toFixed(3)) || 0; return { v, d: `${v > 0 ? '\u200e+' : ''}${num(v)}` }; };
    const pct = (v) => (v == null ? { v: '', d: '—' } : { v: Number(v.toFixed(1)), d: `${num(v, 1)}%` });
    const share = (a) => pct(tot.cur > 0 ? (a.cur / tot.cur) * 100 : null);
    const change = (a) => pct(a.prev > 0 ? ((a.cur - a.prev) / a.prev) * 100 : null);
    const plotOf = (wh) => state.refs.buildings.find((x) => x.warehouse_id === wh);
    const plotName = (wh) => { const b = plotOf(wh); return b ? `${b.code} — ${nm(b)}` : nm(state.refs.warehouses.find((x) => x.id === wh)) || t('rm_no_plot'); };
    const catName = (id) => (id ? nm(state.refs.categories.find((x) => x.id === id)) || t('rm_no_cat') : t('rm_no_cat'));
    const byVal = (a, b) => b.cur - a.cur || b.prev - a.prev;
    const pl = [...plots.values()].sort(byVal);
    const cl = [...cats.values()].sort((a, b) => !a.key - !b.key || byVal(a, b));   // uncategorised items: their own line, always last
    const mCur = monthName(y, m); const mPrev = monthName(py, pm);
    const head = (label, count) => [label, count, mCur, t('rm_share'), mPrev, t('rm_diff'), t('rm_change')];
    const body = (list, name, count) => list.map((a) => [name(a.key), N(count(a), 0), N(a.cur), share(a), N(a.prev), diffCell(a), change(a)]);
    const foot = (n) => [t('total'), n, money(tot.cur), '', money(tot.prev), diffCell(tot).d, change(tot).d];
    const nums = [1, 2, 3, 4, 5, 6];
    const secs = [];
    if (!one) secs.push({ title: t('rm_by_plot'), h: head(t('building'), t('po_count')), r: body(pl, plotName, (a) => a.pos.size), f: foot(num(tot.pos.size, 0)), list: pl });
    secs.push({ title: t('rm_by_cat'), h: head(t('category'), t('ri_count')), r: body(cl, catName, (a) => a.items.size), f: foot(num(cl.reduce((s2, a) => s2 + a.items.size, 0), 0)), list: cl });

    const html = secs.map((x) => `<h3 class="rep-h">${esc(x.title)}</h3><div data-msec>${table(x.h, x.r, nums, x.f)}</div>`).join('');
    secs.forEach((x, i) => { pdfTabs[i].title = x.title; });
    csvTitle = [t('rep_monthly'), mCur, one ? `${one.code} ${nm(one)}` : ''].filter(Boolean).join(' — ');
    const kpi = (label, value, cls = '') => `<div class="card kpi"><div class="label">${esc(label)}</div><div class="value ${cls}">${esc(value)}</div></div>`;
    const d = diffCell(tot);
    $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(mCur)}</strong>${one ? ` · <strong>${esc(one.code)} — ${esc(nm(one))}</strong>` : ''} · ${esc(t('rm_vs'))} ${esc(mPrev)}${cur === kwDay(new Date()).slice(0, 7) ? ` · ${esc(t('rm_open_month'))}` : ''}</div>
      <div class="grid kpis rep-kpis">
        ${kpi(`${t('rm_spent')} — ${mCur}`, money(tot.cur))}
        ${kpi(`${t('rm_spent')} — ${mPrev}`, money(tot.prev))}
        ${kpi(t('rm_diff'), `${d.v > 0 ? '\u200e+' : ''}${money(d.v)}${tot.prev > 0 ? ` (${change(tot).d})` : ''}`, d.v < 0 ? 'pos' : '')}
        ${kpi(t('po_count'), num(tot.pos.size, 0))}
        ${tot.ret > 0.0005 ? kpi(t('rm_returns'), money(tot.ret)) : ''}
      </div>${html}`;
    // difference: more spending in red, less in green; a plot line opens that plot's own summary
    $$('#rep [data-msec]', el).forEach((w, i) => $$('tbody tr', w).forEach((tr, j) => {
      const a = secs[i].list[j]; if (!a) return;
      const v = diffCell(a);
      if (tot.prev > 0) tr.children[5].innerHTML = Math.abs(v.v) < 0.0005 ? '<span class="rm-zero">0</span>' : `<span class="rm-pill ${v.v > 0 ? 'due' : 'our'}"><span class="rm-num" dir="ltr">${esc(v.d)}</span></span>`;
      const b = !one && i === 0 ? plotOf(a.key) : null;
      if (b) { tr.style.cursor = 'pointer'; tr.onclick = () => { $('#mbld', el).value = String(b.id); $('#mbld', el).onchange(); }; }
    }));
    // Excel: the sections in one sheet
    const flat = (r) => r.map((c) => (typeof c === 'object' && c ? c.v : c));
    const rows = [];
    secs.forEach((x, i) => {
      if (i) rows.push([''], [x.title], x.h);
      rows.push(...x.r.map(flat), [t('total'), '', Number(tot.cur.toFixed(3)), '', Number(tot.prev.toFixed(3)), d.v, change(tot).v]);
    });
    csv = { headers: secs[0].h, rows };
  }
  // ---- Item report (تقرير الصنف): purchases, suppliers, prices, receipts and stock of one item; or a summary of all items ----
  async function runItem(from, to) {
    const iid = $('#ritem', el).value ? Number($('#ritem', el).value) : null;
    const it = iid ? itemById(iid) : null;
    const period = from || to ? ` · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}` : '';
    const place = (o) => {
      const b = state.refs.buildings.find((y) => y.warehouse_id === o.warehouse_id);
      const u = o.unit_id ? unitById(o.unit_id) : null;
      const w = state.refs.warehouses.find((y) => y.id === o.warehouse_id);
      return [b ? `${t('place_plot')} ${nm(b)}` : (w ? nm(w) : ''), u ? `${t('place_unit')} ${u.unit_no}` : ''].filter(Boolean).join(' — ');
    };
    const whName = (id) => { const w = state.refs.warehouses.find((y) => y.id === id); return w ? `${w.code} — ${nm(w)}` : ''; };
    let qry = sb.from('purchase_orders').select('id, number, order_date, status, warehouse_id, unit_id, supplier_id, suppliers(name), purchase_order_lines!inner(id, item_id, quantity, unit_price, received_qty, unit)')
      .not('status', 'in', '(draft,cancelled)').order('order_date').order('id');
    if (iid) qry = qry.eq('purchase_order_lines.item_id', iid);
    if (from) qry = qry.gte('order_date', from);
    if (to) qry = qry.lte('order_date', to);
    const pos = await q(qry);
    const lines = pos.flatMap((o) => o.purchase_order_lines.filter((l) => !iid || l.item_id === iid).sort((a, b) => a.id - b.id)
      .map((l) => ({ o, l, v: Number(l.quantity) * Number(l.unit_price) })));
    const sumBy = (list, f) => list.reduce((s2, x) => s2 + f(x), 0);
    const kpi = (label, value) => `<div class="card kpi"><div class="label">${esc(label)}</div><div class="value">${esc(value)}</div></div>`;

    if (!it) {
      // all items: one line per item bought in the period; a click opens that item
      const totals = await q(sb.from('v_item_totals').select('item_id, total_qty'));
      const agg = new Map();
      lines.forEach(({ o, l, v }) => {
        const a = agg.get(l.item_id) ?? { it: itemById(l.item_id), qty: 0, rec: 0, val: 0, pos: new Set(), sups: new Set() };
        a.qty += Number(l.quantity); a.rec += Number(l.received_qty || 0); a.val += v; a.pos.add(o.id); if (o.supplier_id) a.sups.add(o.supplier_id);
        agg.set(l.item_id, a);
      });
      const bal = (id) => Number(totals.find((x) => x.item_id === id)?.total_qty ?? 0);
      const list = [...agg.entries()].filter(([, a]) => a.it).sort((x, y) => y[1].val - x[1].val);
      const total = sumBy(list, ([, a]) => a.val);
      csvTitle = t('rep_item');
      $('#rep', el).innerHTML = `<div class="rep-sub">${esc(t('ri_count'))}: <strong>${num(list.length, 0)}</strong> · ${esc(t('ri_value'))}: <strong>${esc(money(total))}</strong>${period}</div>`
        + table([t('sku'), t('item'), t('unit'), t('ri_qty_bought'), t('received'), t('avg_price'), t('po_count'), t('ri_sup_count'), t('ri_balance'), t('value')],
          list.map(([id, a]) => [a.it.sku, nm(a.it), a.it.unit ?? '', N(a.qty, 3), N(a.rec, 3), N(a.qty ? a.val / a.qty : 0), N(a.pos.size, 0), N(a.sups.size, 0), N(bal(id), 3), N(a.val)]),
          [3, 4, 5, 6, 7, 8, 9], [t('total'), '', '', '', '', '', '', '', '', money(total)]);
      $$('#rep tbody tr', el).forEach((tr, i) => {
        if (!list[i]) return; tr.style.cursor = 'pointer';
        tr.onclick = () => { $('#ritem', el).value = String(list[i][0]); $('#ritem', el).dispatchEvent(new Event('change', { bubbles: true })); run(); };
      });
      return;
    }

    // one item
    let mq = sb.from('stock_movements').select('created_at, movement_type, quantity, unit_cost, warehouse_id, note, profiles(full_name)').eq('item_id', iid).order('created_at').order('id');
    if (from) mq = mq.gte('created_at', from);
    if (to) mq = mq.lt('created_at', new Date(new Date(to).getTime() + 864e5).toISOString());
    const [moves, stock] = await Promise.all([q(mq), q(sb.from('stock').select('warehouse_id, quantity').eq('item_id', iid))]);
    const unit = it.unit ?? '';
    const qty = sumBy(lines, (x) => Number(x.l.quantity));
    const rec = sumBy(lines, (x) => Number(x.l.received_qty || 0));
    const val = sumBy(lines, (x) => x.v);
    const prices = lines.map((x) => Number(x.l.unit_price)).filter((p) => p > 0);
    const balance = sumBy(stock, (x) => Number(x.quantity));
    const last = lines.length ? lines[lines.length - 1] : null;

    // by supplier
    const bySup = new Map();
    lines.forEach(({ o, l, v }) => {
      const k = o.supplier_id ?? 0;
      const a = bySup.get(k) ?? { name: o.suppliers?.name ?? '-', qty: 0, val: 0, pos: new Set(), min: Infinity, max: 0, last: null };
      const p = Number(l.unit_price);
      a.qty += Number(l.quantity); a.val += v; a.pos.add(o.id);
      if (p > 0) { a.min = Math.min(a.min, p); a.max = Math.max(a.max, p); }
      a.last = { p, d: o.order_date };
      bySup.set(k, a);
    });
    const sups = [...bySup.values()].sort((x, y) => y.val - x.val);
    const H1 = [t('supplier'), t('quantity'), t('po_count'), t('min_price'), t('max_price'), t('avg_price'), t('last_price'), t('ri_last_date'), t('value')];
    const R1 = sups.map((a) => [a.name, N(a.qty, 3), N(a.pos.size, 0), N(a.min === Infinity ? 0 : a.min), N(a.max), N(a.qty ? a.val / a.qty : 0), N(a.last?.p ?? 0),
      { v: xlDate(a.last?.d), d: a.last?.d ? dt(a.last.d) : '' }, N(a.val)]);
    const H2 = [t('po_doc'), t('date'), t('supplier'), t('delivery_place'), t('quantity'), t('received'), t('unit'), t('unit_price'), t('value')];
    const R2 = lines.map(({ o, l, v }) => [o.number, { v: xlDate(o.order_date), d: dt(o.order_date) }, o.suppliers?.name ?? '', place(o),
      N(l.quantity, 3), N(l.received_qty || 0, 3), l.unit || unit, N(l.unit_price), N(v)]);
    const H3 = [t('warehouse'), t('quantity')];
    const st = stock.filter((x) => Math.abs(Number(x.quantity)) > 0.0005).sort((a, b) => Number(b.quantity) - Number(a.quantity));
    const R3 = st.map((x) => [whName(x.warehouse_id), N(x.quantity, 3)]);
    const H4 = [t('date'), t('type'), t('warehouse'), t('quantity'), t('note'), t('user')];
    const R4 = moves.map((m) => [{ v: xlDate(m.created_at), d: dt(m.created_at, true) }, t(`mv_${m.movement_type}`), whName(m.warehouse_id), N(m.quantity, 3), m.note ?? '', m.profiles?.full_name ?? '']);
    const sec = (title, html) => `<h3 class="rep-h">${esc(title)}</h3>${html}`;
    const t1 = table(H1, R1, [1, 2, 3, 4, 5, 6, 8], [t('total'), num(qty, 3), num(new Set(lines.map((x) => x.o.id)).size, 0), '', '', '', '', '', money(val)]);
    const t2 = table(H2, R2, [4, 5, 7, 8], [t('total'), '', '', '', num(qty, 3), num(rec, 3), '', '', money(val)]);
    const t3 = table(H3, R3, [1], [t('total'), num(balance, 3)]);
    const t4 = table(H4, R4, [3]);
    const titles = [t('ri_by_supplier'), t('orders'), t('ri_stock'), t('movements')];
    titles.forEach((x, i) => { if (pdfTabs[i]) pdfTabs[i].title = x; });
    csvTitle = `${t('rep_item')} — ${it.sku} ${nm(it)}`;
    $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(it.sku)} — ${esc(nm(it))}</strong>${unit ? ` · ${esc(t('unit'))}: ${esc(unit)}` : ''}${period}</div>
      <div class="grid kpis rep-kpis">
        ${kpi(t('ri_balance'), `${num(balance, 3)} ${unit}`)}
        ${kpi(t('ri_qty_bought'), `${num(qty, 3)} ${unit}`)}
        ${kpi(t('received'), `${num(rec, 3)} ${unit}`)}
        ${kpi(t('ri_value'), money(val))}
        ${kpi(t('last_price'), last ? `${money(last.l.unit_price)}` : '—')}
        ${kpi(t('min_price'), prices.length ? money(Math.min(...prices)) : '—')}
        ${kpi(t('max_price'), prices.length ? money(Math.max(...prices)) : '—')}
        ${kpi(t('avg_price'), qty ? money(val / qty) : '—')}
      </div>
      ${sec(titles[0], t1)}${sec(titles[1], t2)}${sec(titles[2], t3)}${sec(titles[3], t4)}`;
    const h3s = $$('#rep h3.rep-h', el);
    h3s.forEach((h, i) => { const w = h.nextElementSibling; if (w?.classList.contains('table-wrap')) w.dataset.sec = String(i); });
    if (R2.length) $$('#rep .table-wrap[data-sec="1"] tbody tr', el).forEach((tr, i) => { tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/orders/${lines[i].o.id}`; }; });
    // Excel: the four sections in one sheet
    const flat = (r) => r.map((c) => (typeof c === 'object' && c ? c.v : c));
    const blank = [''];
    csv = { headers: H1, rows: [
      ...R1.map(flat), [t('total'), qty, '', '', '', '', '', '', val], blank,
      [titles[1]], H2, ...R2.map(flat), [t('total'), '', '', '', qty, rec, '', '', val], blank,
      [titles[2]], H3, ...R3.map(flat), [t('total'), balance], blank,
      [titles[3]], H4, ...R4.map(flat),
    ] };
  }
  // ---- Units report (تقرير الوحدات): per plot, then per unit ----
  async function runUnits(from, to) {
    const b = state.refs.buildings.find((x) => String(x.id) === $('#ubld', el).value);
    if (!b) { csv = { headers: [], rows: [] }; $('#rep', el).innerHTML = `<div class="empty">${esc(t('choose_plot_hint'))}</div>`; return; }
    const units = state.refs.bunits.filter((u) => u.building_id === b.id);
    // 'plot' = the plot itself: requests and orders made for the plot without choosing a unit
    const plotOnly = $('#unit', el).value === 'plot';
    const uid = plotOnly ? 'plot' : $('#unit', el).value ? Number($('#unit', el).value) : null;
    const ids = plotOnly ? [] : uid ? [uid] : units.map((u) => u.id);
    const range = (qry, col, isDate = false) => {
      if (from) qry = qry.gte(col, isDate ? from : `${from}T00:00:00+03:00`);
      if (to) qry = qry.lte(col, isDate ? to : `${to}T23:59:59.999+03:00`);
      return qry;
    };
    // documents of the plot: those of the chosen unit(s), and those without a unit
    const mine = (r) => (r.unit_id ? ids.includes(r.unit_id) : !uid || plotOnly);
    const seePo = canReadPo();
    const poCount = (list) => list.reduce((s2, o) => s2 + (o.n ?? 1), 0);
    const [moves0, prs0, pos0, direct0] = await Promise.all([
      ids.length ? q(range(sb.from('stock_movements').select('movement_type, unit_id, quantity, unit_cost, created_at, note, item_id, items(sku,name_ar,name_en,unit)')
        .eq('movement_type', 'issue').in('unit_id', ids), 'created_at')) : [],
      q(range(sb.from('purchase_requests').select('id, number, status, created_at, unit_id, request_type, purchase_request_lines(quantity,unit_price)')
        .eq('warehouse_id', b.warehouse_id).neq('status', 'draft'), 'created_at').order('created_at')),
      seePo ? q(range(sb.from('purchase_orders').select('id, number, status, order_date, unit_id, request_type, suppliers(name), discount, purchase_order_lines(quantity,unit_price), purchase_returns(discount, purchase_return_lines(quantity,unit_price))')
        .eq('warehouse_id', b.warehouse_id), 'order_date', true).order('order_date'))
        // maintenance orders without the supplier; the other orders as a count and a total per unit
        : q(sb.rpc('report_unit_orders', { p_wh: b.warehouse_id, p_from: from || null, p_to: to || null }))
          .then((rows) => rows.map((o) => ({ ...o, n: Number(o.n), purchase_order_lines: [{ quantity: 1, unit_price: Number(o.total) }] }))),
      directDeliveries(from, to, [b.warehouse_id]),
    ]);
    const direct = direct0.filter(mine);
    const moves = moves0.filter((m) => mine(m) && m.movement_type === 'issue');
    const rt = $('#rtype', el).value;
    const ofType = (r) => !rt || r.request_type === rt;
    const prs = prs0.filter((r) => mine(r) && ofType(r));
    const pos = pos0.filter((r) => mine(r) && ofType(r));
    const poSum = (list, type) => list.filter((o) => o.request_type === type).reduce((s2, o) => s2 + poDue(o), 0);
    const mval = (m) => -Number(m.quantity) * Number(m.unit_cost ?? itemById(m.item_id)?.unit_cost ?? 0);
    const livePo = pos.filter(poCounts);
    const livePr = prs.filter((r) => !['cancelled', 'rejected'].includes(r.status));
    const period = (from || to ? ` · ${esc(from ? dt(from) : '…')} – ${esc(to ? dt(to) : '…')}` : '')
      + (rt ? ` · ${esc(t('req_type'))}: ${rtBadge(rt)}` : '');

    if (!uid) {
      // summary: one line per unit
      const plotDocs = livePr.some((r) => !r.unit_id) || livePo.some((o) => !o.unit_id);
      const lines = [...units, ...(plotDocs ? [{ id: null, unit_no: t('rep_plot_itself'), unit_type: null }] : [])];
      const rows = lines.map((u) => {
        const mv = moves.filter((m) => m.unit_id === u.id);
        const pr = livePr.filter((r) => r.unit_id === u.id);
        const po = livePo.filter((o) => o.unit_id === u.id);
        return [u.unit_no, u.id ? utLabel(u.unit_type) : '', u.floor ?? '', N(mv.reduce((s2, m) => s2 + mval(m), 0) + direct.filter((d) => d.unit_id === u.id).reduce((s2, d) => s2 + d.supVal - d.retVal, 0)),
          N(pr.length, 0), N(pr.reduce((s2, r) => s2 + prTotal(r.purchase_request_lines), 0)),
          N(poCount(po), 0), ...(rt ? [] : [N(poSum(po, 'maintenance')), N(poSum(po, 'contracting'))]),
          N(po.reduce((s2, o) => s2 + poDue(o), 0))];
      });
      const sum = (i, d = 3) => num(rows.reduce((s2, r) => s2 + r[i].v, 0), d);
      const split = rt ? [] : [`${t('po_value')} — ${t('rt_maintenance')}`, `${t('po_value')} — ${t('rt_contracting')}`];
      const last = rt ? 7 : 9;
      csvTitle = `${t('rep_units')} — ${b.code} ${nm(b)}`;
      $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(b.code)} — ${esc(nm(b))}</strong> · ${esc(t('bunits'))}: ${units.length}${period}</div>`
        + (lines.length ? table([t('unit_no'), t('unit_type'), t('floor'), t('consumed_value'), t('pr_count'), t('pr_total'), t('po_count'), ...split, rt ? t('po_value') : t('po_total')],
          rows, rt ? [3, 4, 5, 6, 7] : [3, 4, 5, 6, 7, 8, 9],
          [t('total'), '', '', sum(3), sum(4, 0), sum(5), sum(6, 0), ...(rt ? [] : [sum(7), sum(8)]), sum(last)])
          : `<div class="empty">${esc(t('bunits_empty'))}</div>`);
      $$('#rep tbody tr', el).forEach((tr, i) => {
        tr.style.cursor = 'pointer';
        tr.onclick = () => { $('#unit', el).value = lines[i].id ?? 'plot'; run().catch((e) => toast(errMsg(e), true)); };
      });
      return;
    }

    // one unit: materials, requests, orders
    const u = plotOnly ? { unit_no: t('rep_plot_itself') } : units.find((x) => x.id === uid);
    const matTitle = t(plotOnly ? 'plot_consumed' : 'unit_consumed');
    const uName = plotOnly ? u.unit_no : unitLabel(u);
    const agg = {};
    moves.forEach((m) => {
      const a = agg[m.item_id] ??= { it: m.items, qty: 0, val: 0 };
      a.qty += -Number(m.quantity); a.val += mval(m);
    });
    direct.forEach((d) => {
      const a = agg[d.item_id] ??= { it: itemById(d.item_id), qty: 0, val: 0 };
      a.qty += d.sup - d.ret; a.val += d.supVal - d.retVal;
    });
    const mat = Object.values(agg).sort((x, y) => y.val - x.val);
    const matTotal = mat.reduce((s2, a) => s2 + a.val, 0);
    const H1 = [t('sku'), t('item'), t('unit'), t('qty_consumed'), t('consumed_value')];
    const R1 = mat.map((a) => [a.it?.sku, nm(a.it), a.it?.unit, N(a.qty, 3), N(a.val)]);
    const rtTxt = (v) => (v ? t(`rt_${v}`) : '—');
    const H2 = [t('number'), t('req_type'), t('date'), t('status'), t('total')];
    const R2 = prs.map((r) => [r.number, rtTxt(r.request_type), { v: xlDate(r.created_at), d: dt(r.created_at, true) }, prStatusTxt(r.status, r.request_type), N(prTotal(r.purchase_request_lines))]);
    const poRows = seePo ? pos : pos.filter((o) => o.number);
    const H3 = [t('number'), t('req_type'), t('order_date'), ...(seePo ? [t('supplier')] : []), t('status'), t('total')];
    const R3 = poRows.map((o) => [o.number, rtTxt(o.request_type), o.order_date, ...(seePo ? [o.suppliers?.name ?? ''] : []), t(`st_${o.status}`), N(poDue(o))]);
    const poTitle = seePo ? t('orders') : `${t('orders')} — ${t('rt_maintenance')}`;
    const kpi = (label, value) => `<div class="card kpi"><div class="label">${esc(label)}</div><div class="value">${esc(value)}</div></div>`;
    const sec = (title, html) => `<h3 class="rep-h">${esc(title)}</h3>${html}`;
    const t1 = table(H1, R1, [3, 4], [t('total'), '', '', '', money(matTotal)]);
    const t2 = table(H2, R2, [4], [t('total'), '', '', '', money(livePr.reduce((s2, r) => s2 + prTotal(r.purchase_request_lines), 0))]);
    const t3 = table(H3, R3, [H3.length - 1], [t('total'), ...H3.slice(2).map(() => ''), money(poRows.filter(poCounts).reduce((s2, o) => s2 + poDue(o), 0))]);
    [rt ? `${matTitle} (${t('all_types')})` : matTitle, t('pr_all'), poTitle].forEach((x, i) => { if (pdfTabs[i]) pdfTabs[i].title = x; });
    $('#rep', el).innerHTML = `<div class="rep-sub"><strong>${esc(b.code)} — ${esc(nm(b))}</strong> · ${plotOnly ? '' : `${esc(t('bunit'))}: `}<strong>${esc(uName)}</strong>${period}</div>
      <div class="grid kpis rep-kpis">
        ${kpi(t('consumed_value'), money(matTotal))}
        ${kpi(t('pr_count'), num(livePr.length, 0))}
        ${kpi(t('po_count'), num(poCount(livePo), 0))}
        ${rt ? kpi(t('po_value'), money(livePo.reduce((s2, o) => s2 + poDue(o), 0)))
    : `${kpi(`${t('po_value')} — ${t('rt_maintenance')}`, money(poSum(livePo, 'maintenance')))}${kpi(`${t('po_value')} — ${t('rt_contracting')}`, money(poSum(livePo, 'contracting')))}`}
      </div>
      ${sec(rt ? `${matTitle} (${t('all_types')})` : matTitle, t1)}${sec(t('pr_all'), t2)}${sec(poTitle, t3)}`;
    // links to documents
    const links = (sel, list, path) => $$(`${sel} tbody tr`, el).forEach((tr, i) => { tr.style.cursor = 'pointer'; tr.onclick = () => { location.hash = `#/${path}/${list[i].id}`; }; });
    const h3s = $$('#rep h3.rep-h', el);
    h3s.forEach((h, i) => { const w = h.nextElementSibling; if (w?.classList.contains('table-wrap')) w.dataset.sec = String(i); });
    if (R2.length) links('#rep .table-wrap[data-sec="1"]', prs, 'requests');
    if (R3.length && seePo) links('#rep .table-wrap[data-sec="2"]', pos, 'orders');
    // Excel: the three sections in one sheet
    const flat = (r) => r.map((c) => (typeof c === 'object' && c ? c.v : c));
    const blank = [''];
    csv = { headers: H1, rows: [
      ...R1.map(flat), [t('total'), '', '', '', matTotal], blank,
      [`— ${t('pr_all')} —`], H2, ...R2.map(flat), blank,
      [`— ${poTitle} —`], H3, ...R3.map(flat),
    ] };
    csvTitle = `${t('rep_units')} — ${b.code} ${nm(b)} — ${plotOnly ? '' : `${t('bunit')} `}${u.unit_no}`;
  }
  const fillUnits = (sel = null) => {
    const bid = Number($('#ubld', el).value);
    const us = state.refs.bunits.filter((u) => u.building_id === bid);
    $('#unit', el).innerHTML = `<option value="">${esc(t('all_units'))}</option>${us.map((u) => `<option value="${u.id}" ${u.id === sel ? 'selected' : ''}>${esc(unitLabel(u))}</option>`).join('')}${bid ? `<option value="plot">${esc(t('rep_plot_itself'))}</option>` : ''}`;
    $('#unit', el).disabled = !bid;
  };
  if (tab === 'units') {
    fillUnits(preset.u);
    $('#ubld', el).onchange = () => { fillUnits(); run().catch((e) => toast(errMsg(e), true)); };
    $('#unit', el).onchange = () => run().catch((e) => toast(errMsg(e), true));
  }
  $('#run', el).onclick = () => run().catch((e) => toast(errMsg(e), true));
  // period presets: quarter / half / nine months / year -> fill the dates and run
  const applyPeriod = () => {
    const r = periodRange($('#per', el).value, Number($('#pyear', el).value));
    $('#pyear', el).disabled = !r;
    if (!r) return;
    $('#from', el).value = r[0]; $('#to', el).value = r[1];
    run().catch((e) => toast(errMsg(e), true));
  };
  $('#per', el).onchange = applyPeriod;
  $('#pyear', el).onchange = applyPeriod;
  $('#pyear', el).disabled = true;
  ['#from', '#to'].forEach((id) => $(id, el).addEventListener('change', () => { $('#per', el).value = ''; $('#pyear', el).disabled = true; }));
  $('#bld', el)?.addEventListener('change', () => run().catch((e) => toast(errMsg(e), true)));
  $('#rsup', el)?.addEventListener('change', () => run().catch((e) => toast(errMsg(e), true)));
  if (tab === 'payments') {
    $('#pbld', el).onchange = () => {
      const bid = Number($('#pbld', el).value);
      const us = state.refs.bunits.filter((x) => x.building_id === bid);
      $('#punit', el).innerHTML = `<option value="">${esc(t('all_units'))}</option>${us.map((x) => `<option value="${x.id}">${esc(unitLabel(x))}</option>`).join('')}`;
      $('#punit', el).disabled = !bid;
      run().catch((e) => toast(errMsg(e), true));
    };
    ['#pstat', '#punit', '#psup'].forEach((id) => $(id, el).addEventListener('change', () => run().catch((e) => toast(errMsg(e), true))));
  }
  $('#rtype', el)?.addEventListener('change', () => run().catch((e) => toast(errMsg(e), true)));
  await run();
}

// =====================================================================
//  Users (admin)
// =====================================================================
// ---- Per-account permissions (ضبط الصلاحيات) ----
// صفحتان: قائمة الأقسام، ثم أزرار تشغيل وإيقاف لكل قسم. البنود وشرحها في js/perms.js
const pl = (pair) => pair[state.lang === 'ar' ? 0 : 1];
function permissionsDialog(u, role, save = null) {
  const isAdm = role === 'admin';
  let vals = perms.values(role, u.perms);
  // بدون قائمة محددة = كل القسائم (ومعها ما يُضاف لاحقاً والمخزن الرئيسي): تظهر كلها مشغّلة
  const blds = sortCode([...state.refs.buildings]);
  const plots = new Set(u.building_ids?.length ? u.building_ids.map(Number) : blds.map((b) => b.id));
  const allPlots = () => blds.every((b) => plots.has(b.id));
  // التعديلات تبقى في النافذة عند التنقل بين الأقسام، و«حفظ» في الصفحة الأولى يحفظها كلها مرة واحدة
  const was = { vals: { ...vals }, plots: new Set(plots) };
  const secEdited = (s) => s.items.some(([k]) => !!vals[k] !== !!was.vals[k]);
  const plotsEdited = () => blds.some((b) => plots.has(b.id) !== was.plots.has(b.id));
  const edited = () => PERM_SECTIONS.some(secEdited) || plotsEdited();
  let cur = null; let goHome = null;
  const sw = (key, on, title, desc) => `<button type="button" class="px-item ${on ? 'on' : ''}" role="switch" aria-checked="${on}" data-sw="${esc(key)}">
    <span class="px-txt"><strong>${esc(title)}</strong>${desc ? `<small>${esc(desc)}</small>` : ''}</span><span class="px-sw" aria-hidden="true"><i></i></span></button>`;
  const allSw = (on) => sw('all', on, t('px_all')).replace('px-item', 'px-item px-all');
  const secRow = (id, ico, title, sub, on, ed) => `<button type="button" class="px-sec ${on ? 'on' : ''}" data-sec="${id}">
    <span class="px-ico" aria-hidden="true">${ico}</span><span class="px-txt"><strong>${esc(title)}${ed ? ` <span class="badge info">${esc(t('px_edited'))}</span>` : ''}</strong><small>${esc(sub)}</small></span><span class="px-go" aria-hidden="true">${state.lang === 'ar' ? '‹' : '›'}</span></button>`;
  const summary = (s) => {
    const act = new Set(perms.active(vals));
    const on = s.items.filter(([k]) => act.has(k)).map(([, title]) => pl(title));
    if (!on.length) return '';
    const sep = state.lang === 'ar' ? '، ' : ', ';
    return on.length <= 4 ? on.join(sep) : `${on.slice(0, 3).join(sep)} ${t('px_more').replace('{n}', on.length - 3)}`;
  };
  const plotsText = () => (allPlots() ? t('pp_all_plots') : !plots.size ? t('px_no_plots') : blds.filter((b) => plots.has(b.id)).map((b) => nm(b)).join(state.lang === 'ar' ? '، ' : ', '));
  const home = () => `${PERM_SECTIONS.map((s) => { const x = summary(s); return secRow(s.id, s.ico, pl(s.title), x || t('px_closed'), !!x, secEdited(s)); }).join('')}
    ${secRow('plots', '📍', t('px_plots'), plotsText(), plots.size > 0, plotsEdited())}
    <button type="button" class="btn sm px-reset" data-reset>↺ ${esc(t('perm_reset'))} (${esc(t(`role_${role}`))})</button>`;
  const back = (title) => `<button type="button" class="px-back" data-back><span aria-hidden="true">${state.lang === 'ar' ? '→' : '←'}</span> ${esc(title)}</button>`;
  const section = (s) => back(`${s.ico} ${pl(s.title)}`) + allSw(s.items.every(([k]) => vals[k])) + s.items.map(([k, title, desc]) => sw(k, vals[k], pl(title), pl(desc))).join('');
  const plotsPage = () => `${back(`📍 ${t('px_plots')}`)}<p class="px-note">${esc(t('px_plots_help'))}</p>
    ${allSw(allPlots())}${blds.map((b) => sw(`b${b.id}`, plots.has(b.id), nm(b), b.code)).join('')}`;
  return openModal({
    title: `🔐 ${t('permissions')} — ${u.full_name || showLogin(u.email)}`, submitLabel: t('save'),
    onDismiss: () => { if (cur) { goHome(); return false; } if (!isAdm && edited()) { toast(t('px_unsaved'), true); return false; } return true; },
    body: isAdm ? `<div class="notice">${esc(t('perm_admin_all'))}</div>` : '<div class="px"></div>',
    onOpen: (form) => {
      const box = $('.px', form);
      if (!box) return;
      const show = (html, top = true) => { box.innerHTML = html; if (top) $('.modal-body', form).scrollTop = 0; };
      let at = 0;
      const draw = (top) => {
        // inside a section the button only returns to the list: nothing is saved or closed there
        $('.modal-foot [type=submit]', form).textContent = t(cur ? 'px_done' : 'save');
        $('.modal-foot [data-close]', form).hidden = !!cur;
        show(cur === 'plots' ? plotsPage() : cur ? section(PERM_SECTIONS.find((s) => s.id === cur)) : home(), top);
      };
      goHome = () => { const from = cur; cur = null; draw(false); $('.modal-body', form).scrollTop = at; $(`[data-sec="${from}"]`, box)?.focus({ preventScroll: true }); };
      box.addEventListener('click', (e) => {
        const b = e.target.closest('button');
        if (!b) return;
        if (b.dataset.sec) { at = $('.modal-body', form).scrollTop; cur = b.dataset.sec; draw(true); $('[data-back]', box).focus({ preventScroll: true }); return; }
        if ('back' in b.dataset) { goHome(); return; }
        if ('reset' in b.dataset) { vals = perms.values(role, {}); draw(false); toast(t('px_reset_done')); return; }
        const k = b.dataset.sw;
        if (k === 'all') {
          // «تحديد الكل»: يشغّل كل البنود، أو يوقفها إذا كانت كلها مشغّلة
          const on = b.getAttribute('aria-checked') !== 'true';
          if (cur === 'plots') blds.forEach((x) => (on ? plots.add(x.id) : plots.delete(x.id)));
          else PERM_SECTIONS.find((x) => x.id === cur).items.forEach(([key]) => { vals[key] = on; });
        } else if (/^b\d+$/.test(k)) { const id = Number(k.slice(1)); if (!plots.delete(id)) plots.add(id); } else {
          vals[k] = !vals[k];
          // a button is of no use while what it depends on is closed: open that with it
          const opens = vals[k] ? permOpens(k, vals) : [];
          opens.forEach((x) => { vals[x] = true; });
          if (opens.length) toast(t('px_page_on').replace('{p}', opens.map((x) => pl(permItem(x).title)).join(state.lang === 'ar' ? '، ' : ', ')));
        }
        draw(false);
        $(`[data-sw="${k}"]`, box)?.focus({ preventScroll: true });
      });
      draw(true);
    },
    onSubmit: async () => {
      if (cur) { goHome(); return false; }
      if (isAdm) { if (save) await save({ perms: {}, building_ids: [] }); return true; }
      if (blds.length && !plots.size) { toast(t('px_need_plot'), true); return false; }
      const out = { perms: perms.build(role, vals), building_ids: allPlots() ? [] : blds.filter((b) => plots.has(b.id)).map((b) => b.id) };
      if (save) await save(out);
      else await q(sb.from('profiles').update(out).eq('id', u.id));
      toast(t('saved'));
      return true;
    },
  });
}

// ---- نائب وقت الغياب: من ينوب عن صاحب مرحلة الموافقة، من تاريخ إلى تاريخ ----
const DEP_ICO = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="8" cy="8" r="3.2"/><path d="M2.5 19c.4-3.4 2.6-5.2 5.5-5.2 1.2 0 2.3.3 3.2.9"/><circle cx="17" cy="9.5" r="2.5"/><path d="M12.5 19.5H21M18.5 17l2.5 2.5-2.5 2.5"/></svg>';
const depDay = (v, year = false) => new Date(v).toLocaleDateString(locale(), { weekday: 'long', day: 'numeric', month: 'long', ...(year ? { year: 'numeric' } : {}), timeZone: 'Asia/Kuwait' });
const addDays = (v, n) => { const d = new Date(v); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };
const depSpan = (d) => srFill('dep_span', { a: depDay(d.from_date), b: depDay(d.to_date) });
const sepAr = () => (state.lang === 'ar' ? '، ' : ', ');
const depStepsText = (keys) => PR_KINDS.map((k) => [k, DEP_STEPS[k].filter((x) => keys.includes(x))]).filter(([, l]) => l.length)
  .map(([k, l]) => `${t(`rt_${k}`)}: ${l.map((x) => pl(permItem(x).title)).join(sepAr())}`).join(' — ');
function depCardHtml() {
  const list = (state.deps ?? []);
  if (!list.length) return '';
  return `<div class="card card-pad dep-card"><h3>${esc(t('dep_title'))}</h3>${list.map((d) => `<div class="dep-row">
    <span class="dep-ico" aria-hidden="true">${DEP_ICO}</span>
    <div class="dep-main"><strong>${esc(d.deputy_name)} <span class="muted">${esc(behalfText(''))}</span> ${esc(d.principal_name)}</strong>
      <span class="badge ${depNow(d) ? 'ok' : d.steps.length ? 'info' : 'warn'}">${esc(t(depNow(d) ? 'dep_on' : d.steps.length ? 'dep_soon' : 'dep_stopped'))}</span>
      <small>${esc(depSpan(d))}</small><small>${esc(depStepsText(d.steps) || t('dep_stopped_hint'))}</small></div>
    <button type="button" class="btn sm" data-dep-end="${d.id}">${esc(t(depNow(d) ? 'dep_end' : 'dep_cancel'))}</button></div>`).join('')}</div>`;
}
function deputyDialog(users) {
  const act = users.filter((u) => u.active);
  const own = (u, k) => perms.eff(u.role, u.perms, k);
  const scoped = (u) => u.role !== 'admin' && (u.building_ids ?? []).length > 0;
  const nameOf = (u) => u.full_name || showLogin(u.email);
  const ALL = [...DEP_STEPS.contracting, ...DEP_STEPS.maintenance];
  // the admin can do every step, but only those no employee holds stop when the admin is away
  const held = (k) => act.some((u) => u.role !== 'admin' && own(u, k));
  const stepsOf = (u) => ALL.filter((k) => own(u, k) && (u.role !== 'admin' || !held(k)));
  const bosses = act.filter((u) => !scoped(u) && stepsOf(u).length);
  const REL = { contracting: ['view_requests', 'see_all_pr', ...DEP_STEPS.contracting], maintenance: ['view_mrequests', 'see_all_mpr', ...DEP_STEPS.maintenance] };
  const works = (u, kind) => REL[kind].some((k) => own(u, k));
  let on = new Set();
  const label = (u) => `${nameOf(u)} — ${t(`role_${u.role}`)}`;
  const kindOf = (k) => (DEP_STEPS.contracting.includes(k) ? 'contracting' : 'maintenance');
  const get = (form, n) => act.find((u) => u.id === form[n].value);
  return openModal({
    title: `🤝 ${t('dep_title')}`, submitLabel: t('dep_save'),
    body: `<p class="hint" style="margin-top:0">${esc(t('dep_hint'))}</p>
      <label class="field req"><span>${esc(t('dep_who'))}</span><select name="boss" required>${options(bosses, { label, empty: t('dep_pick') })}</select></label>
      <label class="field req"><span>${esc(t('dep_by'))}</span><select name="dep" required></select></label>
      <div class="form-grid"><label class="field req"><span>${esc(t('dep_from'))}</span><input type="date" name="from" required min="${today()}" value="${today()}"></label>
        <label class="field req"><span>${esc(t('dep_to'))}</span><input type="date" name="to" required min="${today()}"></label></div>
      <div class="dep-back" data-back-note hidden></div>
      <div class="px dep-steps"></div>`,
    onOpen: (form) => {
      const fillDeps = () => {
        const cur = form.dep.value;
        form.dep.innerHTML = options(act.filter((u) => u.id !== form.boss.value && !scoped(u)), { label, empty: t('dep_pick'), selected: cur });
      };
      const span = () => {
        const { from, to } = form; to.min = from.value > today() ? from.value : today();
        const ok = from.value && to.value && to.value >= from.value;
        const box = $('[data-back-note]', form); box.hidden = !ok;
        if (ok) box.innerHTML = `<span aria-hidden="true">↩️</span> ${esc(srFill('dep_back', { n: countText('dep_days', Math.round((new Date(to.value) - new Date(from.value)) / 86400000) + 1), d: depDay(addDays(to.value, 1), true) }))}`;
      };
      const draw = () => {
        const b = get(form, 'boss'); const d = get(form, 'dep');
        $('.dep-steps', form).innerHTML = !b || !d ? '' : PR_KINDS.map((kind) => {
          const list = stepsOf(b).filter((k) => kindOf(k) === kind);
          if (!list.length) return '';
          const picked = list.filter((k) => on.has(k));
          const out = !works(d, kind);
          const also = DEP_STEPS[kind].filter((k) => !list.includes(k) && own(d, k) && d.role !== 'admin');
          const kt = t(`dep_k_${kind}`);
          return `<h4>${esc(t(`rt_${kind}`))}</h4>${list.map((k) => `<button type="button" class="px-item ${on.has(k) ? 'on' : ''}" role="switch" aria-checked="${on.has(k)}" data-sw="${k}">
            <span class="px-txt"><strong>${esc(pl(permItem(k).title))}</strong></span><span class="px-sw" aria-hidden="true"><i></i></span></button>`).join('')}
            ${out ? `<div class="notice ${picked.length ? 'danger' : ''}">${esc(srFill(picked.length ? 'dep_cross_on' : 'dep_cross_off', { d: nameOf(d), k: kt }))}</div>`
              : picked.length && also.length ? `<div class="notice">${esc(srFill('dep_two', { d: nameOf(d), s: also.map((k) => pl(permItem(k).title)).join(sepAr()) }))}</div>` : ''}
            ${picked.length < list.length && !out ? `<p class="px-note">${esc(srFill('dep_rest', { p: nameOf(b) }))}</p>` : ''}`;
        }).join('');
      };
      // every step moves to the deputy, except the side they do not work on: that one the admin turns on by hand
      const pick = () => { const b = get(form, 'boss'); const d = get(form, 'dep'); on = new Set(b && d ? stepsOf(b).filter((k) => works(d, kindOf(k))) : []); draw(); };
      form.boss.addEventListener('change', () => { fillDeps(); pick(); });
      form.dep.addEventListener('change', pick);
      form.from.addEventListener('change', span); form.to.addEventListener('change', span);
      $('.dep-steps', form).addEventListener('click', (e) => {
        const b = e.target.closest('[data-sw]'); if (!b) return;
        const k = b.dataset.sw; if (!on.delete(k)) on.add(k);
        draw(); $(`[data-sw="${k}"]`, form).focus({ preventScroll: true });
      });
      fillDeps();
    },
    onSubmit: async (form) => {
      const b = get(form, 'boss'); const d = get(form, 'dep');
      if (!on.size) { toast(t('err_DEPUTY_KEYS'), true); return false; }
      if (form.to.value < form.from.value) { toast(t('err_DEPUTY_DATES'), true); return false; }
      const cross = PR_KINDS.filter((kind) => !works(d, kind) && [...on].some((k) => kindOf(k) === kind));
      if (cross.length && !await openModal({ stack: true, title: srFill('dep_cross_ask', { d: nameOf(d), k: cross.map((k) => t(`dep_k_${k}`)).join(t('tk_or')) }),
        body: `<p>${esc(srFill('dep_cross_why', { d: nameOf(d) }))}</p>`, submitLabel: t('dep_cross_yes'), onSubmit: async () => true })) return false;
      await q(sb.rpc('set_deputy', { p_principal: b.id, p_deputy: d.id, p_keys: [...on], p_from: form.from.value, p_to: form.to.value, p_cross: cross.length > 0 }));
      toast(srFill('dep_done', { d: nameOf(d), p: nameOf(b) }));
      return true;
    },
  });
}

// ---- الصلاحيات المقترحة (table perm_proposals, supabase/perm_proposals.sql) ----
// A proposal changes nothing until the admin reviews it here and presses «تطبيق»
// own: an account tied to plots — every one of these is limited to its plots by the database
const PLOT_KEYS = ['view_buildings', 'view_stock', 'view_movements', 'view_requests', 'view_mrequests', 'view_orders', 'pr', 'mpr', 'move_in', 'move_out', 'move_transfer', 'move_adjust', 'receive'];
const permFullLabel = (k, own = false) => (own && k.startsWith('see_all_') ? t(`pp_own_${k}`)
  : `${pl(permItem(k).sec.title)}: ${pl(permItem(k).title)}${own && PLOT_KEYS.includes(k) ? ` ${t('pp_own')}` : ''}`);
const permSet = (role, ov) => new Set(perms.active(perms.values(role, ov)));
function permProposalRow(u, p) {
  const now = permSet(u.role, u.perms);
  const next = p ? permSet(p.role, p.perms) : now;
  const add = [...next].filter((k) => !now.has(k));
  // closing the whole reports page is one line, not one line per report
  const stop = [...now].filter((k) => !next.has(k) && !(k.startsWith('view_rep_') && !next.has('view_reports')));
  const from = u.building_ids ?? []; const plots = p?.building_ids ?? from;   // empty = every plot
  const plotsChanged = [...from].sort().join() !== [...plots].sort().join();
  const needPlots = (p ?? u).role === 'property_officer' && !plots.length;   // no plots = sees every plot → can't be applied
  return { u, p, next, add, stop, plots, plotsChanged, needPlots, changed: !!p && (p.role !== u.role || plotsChanged || add.length + stop.length > 0) };
}
async function permProposalsDialog() {
  const [users, props] = await Promise.all([
    q(sb.rpc('profiles_full').select('id, full_name, email, role, perms, building_ids, active').neq('role', 'admin').order('created_at')),
    q(sb.from('perm_proposals').select('user_id, role, perms, building_ids, note, created_at')),
  ]);
  // حساب عدّله المدير بيده بعد إنشاء اقتراحه: لا يُحدَّد تلقائياً، حتى لا يستبدل الاقتراح تعديله
  const edits = props.length ? await q(sb.from('audit_log').select('record_id, created_at, changed').eq('table_name', 'profiles').eq('action', 'update')
    .in('record_id', props.map((p) => p.user_id)).overlaps('changed', ['perms', 'building_ids', 'role'])) : [];
  const byHand = new Set(props.filter((p) => edits.some((e) => e.record_id === p.user_id && new Date(e.created_at) > new Date(p.created_at))).map((p) => p.user_id));
  const by = new Map(props.map((p) => [p.user_id, p]));
  const list = users.map((u) => permProposalRow(u, by.get(u.id))).sort((a, b) => b.changed - a.changed);
  const some = list.some((r) => r.changed);
  const ready = list.some((r) => r.changed && !r.needPlots);
  const chips = (keys, cls, title, own) => (keys.length ? `<div class="pp-diff ${cls}"><b>${esc(t(title))}</b><ul>${keys.map((k) => `<li>${esc(permFullLabel(k, own))}</li>`).join('')}</ul></div>` : '');
  const plotNames = (ids) => (ids.length ? sortCode(state.refs.buildings.filter((b) => ids.includes(b.id))).map((b) => nm(b)).join('، ') : t('pp_all_plots'));
  const card = ({ u, p, next, add, stop, plots, plotsChanged, needPlots, changed }) => {
    const own = plots.length > 0 || needPlots;
    const role = t(`role_${u.role}`);
    return `<div class="pp-card ${changed ? 'changed' : ''}">
      <label class="pp-head">${changed ? `<input type="checkbox" name="pp_${u.id}" ${needPlots ? 'disabled' : byHand.has(u.id) ? '' : 'checked'}>` : ''}
        <span class="pp-name"><b>${esc(u.full_name || showLogin(u.email))}</b>
          <small>${esc(changed && p.role !== u.role ? `${role} ← ${t(`role_${p.role}`)}` : role)}${u.active ? '' : ` · ${esc(t('pp_inactive'))}`}</small></span>
        ${changed && byHand.has(u.id) ? `<span class="badge info">✋ ${esc(t('pp_by_hand'))}</span>` : ''}
        <span class="badge ${changed ? 'warn' : 'ok'}">${esc(t(changed ? 'pp_changes' : 'pp_same'))}</span></label>
      ${changed ? `<div class="pp-diffs">${chips(stop, 'stop', 'pp_stop')}${chips(add, 'add', 'pp_add', own)}</div>${needPlots ? `<div class="pp-plots all">🏢 ${esc(t('pp_need_plots'))}</div>` : plotsChanged ? `<div class="pp-plots">🏢 <b>${esc(t('pp_plots'))}</b> ${esc(plotNames(plots))}</div>` : ''}${byHand.has(u.id) ? `<div class="hint" style="margin-top:8px">${esc(t('pp_by_hand_hint'))}</div>` : ''}${p.note ? `<div class="hint">${esc(p.note)}</div>` : ''}` : ''}
      <details><summary>${esc(t(changed ? 'pp_all_after' : 'pp_all_now'))} (${next.size})</summary>
        ${next.size ? `<ul class="pp-all">${[...next].map((k) => `<li>${esc(permFullLabel(k, own))}</li>`).join('')}</ul>` : `<p class="muted">${esc(t('pp_none'))}</p>`}</details></div>`;
  };
  return openModal({
    title: `✅ ${t('pp_title')}`, wide: true, submitLabel: t('pp_apply'),
    body: `<div class="notice">${esc(t(some ? 'pp_help' : 'pp_empty'))}</div><div class="pp-list">${list.map(card).join('')}</div>`,
    onSubmit: ready ? async (form) => {
      const items = list.filter((r) => r.changed && !r.needPlots && form.elements[`pp_${r.u.id}`].checked)
        .map(({ u, p }) => ({ user_id: u.id, from_role: u.role, from_perms: u.perms, from_buildings: u.building_ids ?? [], role: p.role, perms: p.perms, building_ids: p.building_ids }));
      if (!items.length) { toast(t('pp_pick'), true); return false; }
      const n = await q(sb.rpc('apply_perm_proposals', { p_items: items }));
      toast(t('pp_done').replace('{n}', n));
      return true;
    } : undefined,
  });
}

// Allowed e-mail domains (admin): only these can create an account (enforced in the database)
async function domainsDialog() {
  let list = [];
  await openModal({
    title: t('allowed_domains'),
    body: `<p class="hint">${esc(t('domains_hint'))}</p>
      <div id="dom-list"></div>
      <div class="toolbar" style="margin-top:12px"><input id="dom-new" dir="ltr" placeholder="example.com" style="flex:1">
        <button type="button" class="btn primary" id="dom-add">+ ${esc(t('add'))}</button></div>`,
    onOpen: async (form) => {
      const draw = async () => {
        list = await q(sb.from('allowed_domains').select('domain, created_at').order('domain'));
        $('#dom-list', form).innerHTML = list.length ? `<div class="table-wrap"><table><tbody>${list.map((d) => `<tr>
          <td dir="ltr">@${esc(d.domain)}</td><td>${esc(dt(d.created_at))}</td>
          <td class="act"><button type="button" class="btn sm danger" data-dom="${esc(d.domain)}">✕ ${esc(t('delete'))}</button></td></tr>`).join('')}</tbody></table></div>`
          : `<div class="empty">${esc(t('no_data'))}</div>`;
        $$('[data-dom]', form).forEach((b) => { b.onclick = async () => {
          if (list.length <= 1) { toast(t('domains_last'), true); return; }
          // second click confirms (a confirm box would replace this dialog)
          if (!b.dataset.sure) { b.dataset.sure = '1'; b.textContent = `${t('confirm_delete')}`; return; }
          try { await q(sb.from('allowed_domains').delete().eq('domain', b.dataset.dom)); await draw(); } catch (e) { toast(errMsg(e), true); }
        }; });
      };
      $('#dom-add', form).onclick = async () => {
        const v = $('#dom-new', form).value.trim().toLowerCase().replace(/^.*@/, '');
        if (!/^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/.test(v)) { toast(t('domains_bad'), true); return; }
        try { await q(sb.from('allowed_domains').insert({ domain: v })); $('#dom-new', form).value = ''; toast(t('saved')); await draw(); }
        catch (e) { toast(errMsg(e), true); }
      };
      $('#dom-new', form).onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); $('#dom-add', form).click(); } };
      try { await draw(); } catch (e) { toast(errMsg(e), true); }
    },
  });
}

// an e-mail may wrap only after the @ when the column is narrow
const mailHtml = (v) => `<bdi dir="ltr">${esc(v).replace('@', '@<wbr>')}</bdi>`;
// Users tables: one row per user when every column fits the available width, otherwise a card per user.
// Measured on the real content, so it holds for any screen, sidebar, zoom, font size, language or long name.
function fitUsers(el) {
  $$('.users-wrap', el).forEach((w) => {
    w.classList.remove('users-cards');
    w.classList.toggle('users-cards', w.scrollWidth > w.clientWidth + 1);
  });
}
async function pageUsers(el) {
  if (!can('users')) { location.hash = '#/dashboard'; return; }
  await loadDeps().catch(() => {});
  const [rows, sigRows] = await Promise.all([q(sb.rpc('profiles_full').order('created_at')), q(sb.from('profile_signatures').select('user_id, signature'))]);
  rows.forEach((u) => { u.signature = sigRows.find((x) => x.user_id === u.id)?.signature ?? null; });
  const onlineCount = (list) => list.filter((u) => u.active && (u.id === state.session.user.id || (u.last_seen_at && Date.now() - new Date(u.last_seen_at).getTime() < ONLINE_MS))).length;
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('users'))}</h1><span class="presence on big" id="online-count"><i></i>${esc(t('online_count'))}: ${onlineCount(rows)}</span>
      ${state.profile.role === 'admin' ? `<button class="btn" id="domains">🌐 ${esc(t('allowed_domains'))}</button>
        <button class="btn" id="perm-props">✅ ${esc(t('pp_title'))}</button>
        <button class="btn primary" id="dep-add">🤝 ${esc(t('dep_title'))}</button>` : ''}</div>
    ${state.profile.role === 'admin' ? depCardHtml() : ''}
    <div class="card"><div class="table-wrap users-wrap"><table class="users-tbl users-main"><thead><tr>
      <th>${esc(t('presence'))}</th><th>${esc(t('full_name'))}</th><th>${esc(t('email'))}</th><th>${esc(t('grg_dir'))}</th><th>${esc(t('whatsapp'))}</th><th>${esc(t('role'))}</th><th>${esc(t('active'))}</th><th>${esc(t('permissions'))}</th><th>${esc(t('signature'))}</th><th>${esc(t('date'))}</th><th></th>
    </tr></thead><tbody>
      ${rows.map((u) => `<tr data-id="${u.id}">
        <td class="presence-cell">${lastSeenHtml(u.id === state.session.user.id ? new Date().toISOString() : u.last_seen_at)}</td>
        <td class="u-name"><input name="full_name" value="${esc(u.full_name)}"></td><td class="u-mail">${mailHtml(showLogin(u.email))}</td>
        <td class="grg-cell"><span class="muted">…</span></td>
        <td class="u-wa"><input name="whatsapp" type="tel" dir="ltr" placeholder="9xxxxxxx" value="${esc(u.whatsapp ?? '')}"></td>
        <td class="u-role"><select name="role">${ROLES.map((r) => `<option value="${r}" ${u.role === r ? 'selected' : ''}>${esc(t(`role_${r}`))}</option>`).join('')}</select></td>
        <td class="u-active"><input type="checkbox" name="active" ${u.active ? 'checked' : ''} style="width:auto"></td>
        <td class="u-perms"><button type="button" class="btn sm" data-perms="${u.id}">🔐 ${esc(t('permissions'))}${Object.keys(u.perms || {}).length && u.role !== 'admin' ? ` <span class="badge info">${Object.keys(u.perms).length}</span>` : ''}${(u.building_ids || []).length && u.role !== 'admin' ? ` <span class="badge warn" title="${esc(t('perm_scope'))}">🏢 ${u.building_ids.length}</span>` : ''}</button></td>
        <td><button type="button" class="sig-thumb" data-sig="${u.id}" title="${esc(t('e_signature'))}">${u.signature ? `<img src="${esc(u.signature)}" alt="">` : `<span>✍️ ${esc(t('add_signature'))}</span>`}</button></td>
        <td>${esc(dt(u.created_at))}</td>
        <td><button class="btn sm primary" data-save>${esc(t('save'))}</button></td></tr>`).join('')}
    </tbody></table></div></div>
    <div id="grg-rest"></div>`;
  fitUsers(el);
  pageUsers.fit?.disconnect();
  let fitW = 0;
  pageUsers.fit = new ResizeObserver(([e]) => { if (Math.abs(e.contentRect.width - fitW) >= 1) { fitW = e.contentRect.width; fitUsers(el); } });
  pageUsers.fit.observe($('.users-wrap', el));
  document.fonts?.ready.then(() => fitUsers(el));
  $('.users-main', el).addEventListener('change', () => fitUsers(el));
  // refresh only the presence column every 30 s while this page is open
  clearInterval(pageUsers.timer);
  pageUsers.timer = setInterval(async () => {
    if (!document.body.contains(el) || !location.hash.startsWith('#/users')) { clearInterval(pageUsers.timer); return; }
    try {
      const ps = await q(sb.rpc('profiles_full').select('id, active, last_seen_at'));
      ps.forEach((u) => { if (u.id === state.session.user.id) u.last_seen_at = new Date().toISOString(); const c = $(`tr[data-id="${u.id}"] .presence-cell`, el); if (c) c.innerHTML = lastSeenHtml(u.last_seen_at); });
      fitUsers(el);
      const oc = $('#online-count', el); if (oc) oc.innerHTML = `<i></i>${esc(t('online_count'))}: ${onlineCount(ps)}`;
    } catch { /* ignore */ }
  }, 30_000);
  grgSyncUsers(el, rows, true);
  // keep the GRG column and table in step with the directory while this page is open
  clearInterval(pageUsers.grgTimer);
  pageUsers.grgTimer = setInterval(() => {
    if (!document.body.contains(el) || !location.hash.startsWith('#/users')) { clearInterval(pageUsers.grgTimer); return; }
    if (document.hidden) return;
    grgSyncUsers(el, rows, true);
  }, GRG_REFRESH_MS);
  $('#domains', el)?.addEventListener('click', () => domainsDialog());
  $('#dep-add', el)?.addEventListener('click', async () => { if (await deputyDialog(rows)) depsChanged(); });
  $$('[data-dep-end]', el).forEach((b) => { b.onclick = async () => {
    const d = state.deps.find((x) => String(x.id) === b.dataset.depEnd);
    if (!d || !await confirmBox(srFill(depNow(d) ? 'dep_end_ask' : 'dep_cancel_ask', { d: d.deputy_name, p: d.principal_name }))) return;
    try { await q(sb.rpc('end_deputy', { p_id: d.id })); toast(t('dep_ended')); await depsChanged(); } catch (e) { toast(errMsg(e), true); }
  }; });
  $('#perm-props', el)?.addEventListener('click', async () => {
    try { if (await permProposalsDialog()) route(); } catch (e) { toast(errMsg(e), true); }
  });
  $$('[data-perms]', el).forEach((b) => { b.onclick = async () => {
    const u = rows.find((x) => x.id === b.dataset.perms);
    const tr = b.closest('tr');
    if (await permissionsDialog(u, $('[name=role]', tr).value)) route();
  }; });
  $$('[data-sig]', el).forEach((b) => { b.onclick = async () => {
    const u = rows.find((x) => x.id === b.dataset.sig);
    if (await signatureDialog(u)) route();
  }; });
  $$('[data-save]', el).forEach((b) => { b.onclick = async () => {
    const tr = b.closest('tr');
    try {
      await q(sb.from('profiles').update({
        full_name: $('[name=full_name]', tr).value.trim(), role: $('[name=role]', tr).value, active: $('[name=active]', tr).checked,
        whatsapp: $('[name=whatsapp]', tr).value.trim() || null,
      }).eq('id', tr.dataset.id));
      toast(t('saved'));
    } catch (e) { toast(errMsg(e), true); }
  }; });
}

// ---- Approve a GRG employee before they sign up (table grg_approvals, supabase/grg_approvals.sql) ----
const grgNoPerms = () => perms.build('viewer', Object.fromEntries(PERM_KEYS.map((k) => [k, false])));
const grgIsNoPerms = (a) => a.role === 'viewer' && permSet('viewer', a.perms).size === 0;
const grgLoginKey = (e) => String(e.email ?? '').trim().toLowerCase() || phoneEmail(e.mobile);
function grgApprovalCell(e, approvals) {
  const mail = grgLoginKey(e);
  if (!mail) return `<span class="muted">${esc(t('grg_no_email'))}</span>`;
  const a = approvals.get(mail);
  if (a) {
    return `<span class="badge ok" style="white-space:nowrap">✓ ${esc(grgIsNoPerms(a) ? t('grg_approved_none') : `${t('grg_approved')} · ${t(`role_${a.role}`)}`)}</span>
      <small class="muted" style="display:block;margin-top:2px">${esc(t('grg_wait_signup'))}</small>
      <div style="display:flex;gap:4px;margin-top:4px;flex-wrap:wrap"><button type="button" class="btn sm primary" data-grg-act="activate" data-email="${esc(mail)}">⚡ ${esc(t('grg_activate_now'))}</button><button type="button" class="btn sm" data-grg-act="edit" data-email="${esc(mail)}">🔐 ${esc(t('permissions'))}</button>
      <button type="button" class="btn sm danger" data-grg-act="cancel" data-email="${esc(mail)}">✕ ${esc(t('grg_unapprove'))}</button></div>`;
  }
  return `<div style="display:flex;gap:4px;flex-wrap:wrap"><button type="button" class="btn sm primary" data-grg-act="perms" data-email="${esc(mail)}">✅ ${esc(t('grg_approve_perms'))}</button>
    <button type="button" class="btn sm" data-grg-act="none" data-email="${esc(mail)}">${esc(t('grg_approve_none'))}</button></div>`;
}
async function grgApprovalAction(act, emp, current) {
  const email = grgLoginKey(emp);
  const base = { email, full_name: grgName(emp.name) || null, whatsapp: emp.mobile ? String(emp.mobile).trim() : null };
  if (act === 'cancel') {
    if (!(await confirmBox(`${t('grg_unapprove')}: ${base.full_name || email}؟`))) return false;
    await q(sb.from('grg_approvals').delete().eq('email', email));
    toast(t('saved'));
    return true;
  }
  if (act === 'activate') return grgActivate(email);
  if (act === 'none') {
    await q(sb.from('grg_approvals').upsert({ ...base, role: 'viewer', perms: grgNoPerms(), building_ids: [] }));
    return grgActivate(email);
  }
  // with permissions: pick the role, then fine-tune with the usual permissions dialog
  const role = await openModal({
    title: `✅ ${t('grg_approve_perms')} — ${base.full_name || email}`,
    submitLabel: t('grg_next'),
    body: `<p class="hint">${esc(t('grg_approve_hint'))}</p>
      <label class="field"><span>${esc(t('role'))}</span><select name="role">${ROLES.map((r) => `<option value="${r}" ${(current?.role ?? 'requester') === r ? 'selected' : ''}>${esc(t(`role_${r}`))}</option>`).join('')}</select></label>`,
    onSubmit: async (form) => form.role.value,
  });
  if (!role) return false;
  const draft = { ...base, perms: current && current.role === role ? current.perms : {}, building_ids: current?.building_ids ?? [] };
  const saved = await permissionsDialog(draft, role, async ({ perms, building_ids }) => {
    await q(sb.from('grg_approvals').upsert({ ...base, role, perms: role === 'admin' ? {} : perms, building_ids: role === 'admin' ? [] : building_ids }));
  });
  return saved ? grgActivate(email) : false;
}
// Create the approved employee's account right away (edge function grg-activate) so the permissions apply at once
async function grgActivate(email) {
  const { data, error } = await sb.functions.invoke('grg-activate', { body: { email } });
  if (error || !data?.ok) { toast(t('grg_activate_failed'), true); return true; }
  toast(t('grg_activated'));
  return 'reload';
}

// Fill missing names / WhatsApp numbers of users from the GRG employee directory (matched by e-mail) and save them.
async function grgSyncUsers(el, rows, force = false) {
  const list = grgUnique(await grgDirectory(force));
  let approvals = new Map();
  try { (await q(sb.from('grg_approvals').select('*').is('used_at', null))).forEach((a) => approvals.set(a.email, a)); } catch { /* table not there yet */ }
  // GRG column: show the matched employee's job title / department / company (each employee is linked to one user only)
  const linked = new Set();
  const matchOf = new Map();
  rows.forEach((u) => {
    const emp = list.length ? grgMatch(list.filter((e) => !linked.has(e)), u) : null;
    if (emp) { linked.add(emp); matchOf.set(u.id, emp); }
  });
  rows.forEach((u) => {
    const c = $(`tr[data-id="${u.id}"] .grg-cell`, el);
    if (!c) return;
    const emp = matchOf.get(u.id);
    const warn = u.grg_suspended ? `<span class="badge danger" style="white-space:nowrap;display:inline-block;margin-top:3px">${esc(t('grg_suspended'))}</span>`
      : (emp && emp.account_requested !== true ? `<span class="badge warn" style="white-space:nowrap;display:inline-block;margin-top:3px">${esc(t('grg_not_requested'))}</span>` : '');
    c.innerHTML = emp
      ? `<span class="badge ok" style="white-space:nowrap" title="${esc([emp.job_title, emp.department, emp.company].filter(Boolean).join(' · '))}">✓ ${esc(t('grg_linked'))}</span>${warn}${[emp.job_title, emp.department, emp.company].filter(Boolean).map((v) => `<small style="display:block;margin-top:2px;font-size:11px">${esc(v)}</small>`).join('')}`
      : `<span class="muted">${esc(list.length ? t('grg_not_found') : '—')}</span>${warn}`;
  });
  // waiting for approval: only employees the GRG owner opened this system for (account_requested), with no account here
  const rest = list.filter((e) => !linked.has(e) && e.account_requested === true && e.status !== 'terminated');
  const box = $('#grg-rest', el);
  if (box) {
    box.innerHTML = !rest.length ? '' : `<div class="card" style="margin-top:16px"><div class="card-pad" style="padding-bottom:0"><h3 style="margin:0">${esc(t('grg_no_account'))} <span class="badge info">${rest.length}</span></h3></div>
      <div class="table-wrap users-wrap"><table class="users-tbl users-rest"><thead><tr>
        <th>${esc(t('full_name'))}</th><th>${esc(t('email'))}</th><th>${esc(t('whatsapp'))}</th><th>${esc(t('grg_job'))}</th><th>${esc(t('grg_dept'))}</th><th>${esc(t('grg_company'))}</th><th>${esc(t('grg_approval'))}</th>
      </tr></thead><tbody>
        ${rest.map((e) => `<tr><td><strong>${esc(grgName(e.name))}</strong>${e.name_en ? `<small style="display:block" class="muted">${esc(e.name_en)}</small>` : ''}</td>
          <td class="u-mail">${mailHtml(e.email ?? '—')}</td><td><bdi dir="ltr">${esc(e.mobile ?? '—')}</bdi></td>
          <td>${esc(e.job_title ?? '—')}</td><td>${esc(e.department ?? '—')}</td><td>${esc(e.company ?? '—')}</td>
          <td>${grgApprovalCell(e, approvals)}</td></tr>`).join('')}
      </tbody></table></div></div>`;
    $$('[data-grg-act]', box).forEach((b) => { b.onclick = async () => {
      const emp = rest.find((e) => grgLoginKey(e) === b.dataset.email);
      if (!emp) return;
      try {
        const r = await grgApprovalAction(b.dataset.grgAct, emp, approvals.get(b.dataset.email));
        if (r === 'reload') route(); else if (r) grgSyncUsers(el, rows, true);
      } catch (err) { toast(errMsg(err), true); }
    }; });
  }
  fitUsers(el);
  if (!list.length) return;
  let n = 0;
  for (const u of rows) {
    const emp = grgFind(list, u.email);
    if (!emp) continue;
    const patch = {};
    if (!String(u.full_name ?? '').trim() && emp.name) patch.full_name = emp.name.trim();
    if (!waNumber(u.whatsapp) && waNumber(emp.mobile)) patch.whatsapp = String(emp.mobile).trim();
    if (!Object.keys(patch).length) continue;
    try {
      await q(sb.from('profiles').update(patch).eq('id', u.id));
      Object.assign(u, patch); n++;
      const tr = $(`tr[data-id="${u.id}"]`, el);
      if (tr && patch.full_name) $('[name=full_name]', tr).value = patch.full_name;
      if (tr && patch.whatsapp) $('[name=whatsapp]', tr).value = patch.whatsapp;
    } catch { /* ignore */ }
  }
  if (n) fitUsers(el);
  if (n) toast(`${t('grg_synced')}: ${n}`);
  // server sync (also runs every 5 minutes on its own): the GRG e-mail wins on a phone match,
  // and access follows account_requested / terminated in the directory
  if (Date.now() - (grgSyncUsers.syncAt ?? 0) > 60_000) {
    grgSyncUsers.syncAt = Date.now();
    try {
      const { data } = await sb.functions.invoke('grg-sync', { body: {} });
      const a = data?.access ?? {};
      if (data?.changed?.length) toast(`${t('grg_email_synced')}: ${data.changed.map((c) => c.to).join('، ')}`);
      if (a.stopped?.length) toast(`${t('grg_stopped')}: ${a.stopped.join('، ')}`, true);
      if (a.restored?.length) toast(`${t('grg_restored')}: ${a.restored.join('، ')}`);
      if ((data?.changed?.length || a.stopped?.length || a.restored?.length) && document.body.contains(el)) route();
    } catch { /* ignore */ }
  }
}

// =====================================================================
//  Activity log (سجل النشاط): every add / edit / delete by any user — admin only
//  Rows are written by the database trigger public.audit_row() (supabase/audit_log.sql)
// =====================================================================
const AUDIT_TABLES = ['purchase_requests', 'purchase_request_lines', 'purchase_orders', 'purchase_order_lines', 'purchase_returns', 'purchase_return_lines', 'rfqs', 'rfq_lines', 'rfq_suppliers', 'rfq_quotes',
  'stock_movements', 'items', 'item_cost_store', 'categories', 'warehouses', 'buildings', 'building_budgets', 'building_units', 'unit_warranties', 'unit_items', 'suppliers', 'supplier_items', 'supplier_ledger', 'profiles', 'deputies', 'allowed_domains'];
const auditTable = (k) => t(`au_t_${k}`);
const auditBadge = (a) => `<span class="badge ${{ insert: 'ok', update: 'info', delete: 'danger' }[a] ?? ''}">${esc(t(`au_${a}`))}</span>`;
const auditField = (k) => (dict[state.lang][`au_f_${k}`] ? t(`au_f_${k}`) : t(k));
const auditVal = (v) => (v == null || v === '' ? '—' : typeof v === 'object' ? JSON.stringify(v) : String(v));

function auditDetails(r) {
  const two = r.action === 'update';
  const keys = two ? (r.changed ?? []) : Object.keys(r.new_data ?? r.old_data ?? {});
  return openModal({
    title: `${t(`au_${r.action}`)} · ${auditTable(r.table_name)}${r.label ? ` · ${r.label}` : ''}`,
    wide: true,
    body: `<p class="hint">${esc(r.user_name || t('au_system'))} · ${esc(dt(r.created_at, true))}</p>
      <div class="table-wrap"><table><thead><tr><th>${esc(t('au_field'))}</th>
        ${two ? `<th>${esc(t('au_before'))}</th><th>${esc(t('au_after'))}</th>` : `<th>${esc(t('au_value'))}</th>`}</tr></thead><tbody>
        ${keys.map((k) => `<tr><td>${esc(auditField(k))}</td>
          ${two ? `<td>${esc(auditVal(r.old_data?.[k]))}</td><td><strong>${esc(auditVal(r.new_data?.[k]))}</strong></td>`
            : `<td>${esc(auditVal((r.new_data ?? r.old_data)?.[k]))}</td>`}</tr>`).join('')}
      </tbody></table></div>`,
  });
}

async function pageAudit(el) {
  // same look as the reports page (modern report table)
  if (state.profile.role !== 'admin') { location.hash = '#/dashboard'; return; }
  const users = await q(sb.rpc('profiles_full').select('id, full_name, email').order('full_name'));
  el.innerHTML = `
    <div class="page-head"><h1>${esc(t('audit'))}</h1>
      <p class="hint" style="flex-basis:100%;margin:0">${esc(t('au_hint'))}</p></div>
    <div class="card">
      <div class="toolbar">
        <select id="f-user"><option value="">${esc(t('user'))}: ${esc(t('all'))}</option>
          ${users.map((u) => `<option value="${u.id}">${esc(u.full_name || u.email)}</option>`).join('')}</select>
        <select id="f-act"><option value="">${esc(t('au_action'))}: ${esc(t('all'))}</option>
          ${['insert', 'update', 'delete'].map((a) => `<option value="${a}">${esc(t(`au_${a}`))}</option>`).join('')}</select>
        <select id="f-tbl"><option value="">${esc(t('au_section'))}: ${esc(t('all'))}</option>
          ${AUDIT_TABLES.map((k) => `<option value="${k}">${esc(auditTable(k))}</option>`).join('')}</select>
        <input type="date" id="f-from" title="${esc(t('date_from'))}"><input type="date" id="f-to" title="${esc(t('date_to'))}">
        <input type="search" id="f-q" placeholder="${esc(t('search'))}">
        <button class="btn" id="csv">${'⤓ ' + esc(t('export_excel'))}</button>
        <button class="btn sm danger" id="au-clear">🗑 ${esc(t('au_clear'))}</button>
        <button class="btn sm danger" id="au-del-sel" disabled>🗑 ${esc(t('au_del_sel'))} (<span id="au-sel-n">0</span>)</button>
      </div>
      <div id="list"></div>
    </div>`;
  let rows = [];
  const sel = new Set(); // ids of the ticked entries
  const v = (id) => $(id, el).value;
  const syncSel = () => {
    $('#au-sel-n', el).textContent = sel.size;
    $('#au-del-sel', el).disabled = !sel.size;
    const all = $('#au-all', el);
    if (all) { all.checked = rows.length > 0 && sel.size === rows.length; all.indeterminate = sel.size > 0 && sel.size < rows.length; }
  };
  const load = async () => {
    let qry = sb.from('audit_log').select('id, created_at, user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data')
      .order('created_at', { ascending: false }).limit(500);
    if (v('#f-user')) qry = qry.eq('user_id', v('#f-user'));
    if (v('#f-act')) qry = qry.eq('action', v('#f-act'));
    if (v('#f-tbl')) qry = qry.eq('table_name', v('#f-tbl'));
    if (v('#f-from')) qry = qry.gte('created_at', v('#f-from'));
    if (v('#f-to')) qry = qry.lt('created_at', new Date(new Date(v('#f-to')).getTime() + 864e5).toISOString());
    const term = v('#f-q').trim().replace(/[%_,()]/g, ' ');
    if (term) qry = qry.ilike('label', `%${term}%`);
    rows = await q(qry);
    sel.clear();
    const initial = (s) => (String(s || '').trim()[0] || '؟').toUpperCase();
    $('#list', el).innerHTML = rows.length ? `<div class="table-wrap"><table class="rep-modern"><thead><tr>
        <th style="width:1%"><input type="checkbox" id="au-all" title="${esc(t('au_sel_all'))}" style="width:auto;accent-color:var(--primary)"></th>
        <th>${esc(t('date'))}</th><th>${esc(t('user'))}</th><th>${esc(t('au_action'))}</th><th>${esc(t('au_section'))}</th><th>${esc(t('au_record'))}</th><th>${esc(t('au_changes'))}</th><th></th>
      </tr></thead><tbody>
      ${rows.map((r) => `<tr>
        <td><input type="checkbox" data-au-sel="${r.id}" style="width:auto;accent-color:var(--primary)"></td>
        <td style="white-space:nowrap"><span class="rm-date">${esc(dt(r.created_at, true))}</span></td>
        <td><span class="rm-sup"><span class="rm-av">${esc(initial(r.user_name || t('au_system')))}</span><strong>${esc(r.user_name || t('au_system'))}</strong></span></td>
        <td>${auditBadge(r.action)}</td>
        <td><span class="rm-place">${esc(auditTable(r.table_name))}</span></td>
        <td><strong>${esc(r.label ?? '')}</strong></td>
        <td><small class="muted">${esc((r.changed ?? []).map(auditField).join('، '))}</small></td>
        <td style="white-space:nowrap"><button class="btn sm" data-au="${r.id}">${esc(t('au_details'))}</button>
          <button class="btn sm danger" data-au-del="${r.id}" title="${esc(t('delete'))}">🗑</button></td></tr>`).join('')}
      </tbody></table></div>${rows.length === 500 ? `<p class="hint">${esc(t('au_limit'))}</p>` : ''}` : `<div class="empty">${esc(t('no_data'))}</div>`;
    $$('[data-au-sel]', el).forEach((c) => { c.onchange = () => { if (c.checked) sel.add(c.dataset.auSel); else sel.delete(c.dataset.auSel); syncSel(); }; });
    const all = $('#au-all', el);
    if (all) all.onchange = () => { $$('[data-au-sel]', el).forEach((c) => { c.checked = all.checked; if (all.checked) sel.add(c.dataset.auSel); else sel.delete(c.dataset.auSel); }); syncSel(); };
    syncSel();
    $$('[data-au]', el).forEach((b) => { b.onclick = () => auditDetails(rows.find((r) => String(r.id) === b.dataset.au)); });
    $$('[data-au-del]', el).forEach((b) => { b.onclick = async () => {
      if (!await confirmBox(t('confirm_delete'))) return;
      try { await q(sb.from('audit_log').delete().eq('id', b.dataset.auDel)); toast(t('deleted')); await load(); } catch (e) { toast(errMsg(e), true); }
    }; });
  };
  const reload = () => load().catch((e) => toast(errMsg(e), true));
  // delete every entry currently shown (respects the filters)
  $('#au-clear', el).onclick = async () => {
    if (!rows.length) { toast(t('no_data'), true); return; }
    if (!await confirmBox(t('au_clear_confirm').replace('{n}', rows.length))) return;
    try {
      const ids = rows.map((r) => r.id);
      for (let i = 0; i < ids.length; i += 200) await q(sb.from('audit_log').delete().in('id', ids.slice(i, i + 200)));
      toast(t('deleted')); await load();
    } catch (e) { toast(errMsg(e), true); }
  };
  // delete only the ticked entries
  $('#au-del-sel', el).onclick = async () => {
    if (!sel.size) return;
    if (!await confirmBox(t('au_del_sel_confirm').replace('{n}', sel.size))) return;
    try {
      const ids = [...sel];
      for (let i = 0; i < ids.length; i += 200) await q(sb.from('audit_log').delete().in('id', ids.slice(i, i + 200)));
      toast(t('deleted')); await load();
    } catch (e) { toast(errMsg(e), true); }
  };
  $$('.toolbar select, .toolbar input[type=date]', el).forEach((i) => { i.onchange = reload; });
  let tm;
  $('#f-q', el).oninput = () => { clearTimeout(tm); tm = setTimeout(reload, 350); };
  $('#csv', el).onclick = () => downloadExcel('activity-log',
    [t('date'), t('user'), t('au_action'), t('au_section'), t('au_record'), t('au_changes')],
    rows.map((r) => [xlDate(r.created_at), r.user_name || t('au_system'), t(`au_${r.action}`), auditTable(r.table_name), r.label, (r.changed ?? []).map(auditField).join('، ')]), t('audit'));
  await load();
}


// =====================================================================
//  E-signature (التوقيع الإلكتروني): draw or upload, stored on the profile
// =====================================================================
// Crop to the drawn/visible pixels and export a transparent PNG
function trimCanvas(src) {
  const ctx = src.getContext('2d');
  const { width: w, height: h } = src;
  const d = ctx.getImageData(0, 0, w, h).data;
  let x1 = w; let y1 = h; let x2 = -1; let y2 = -1;
  for (let y = 0; y < h; y += 1) {
    for (let x = 0; x < w; x += 1) {
      if (d[(y * w + x) * 4 + 3] > 10) { if (x < x1) x1 = x; if (x > x2) x2 = x; if (y < y1) y1 = y; if (y > y2) y2 = y; }
    }
  }
  if (x2 < 0) return null;
  const pad = 8;
  x1 = Math.max(0, x1 - pad); y1 = Math.max(0, y1 - pad); x2 = Math.min(w - 1, x2 + pad); y2 = Math.min(h - 1, y2 + pad);
  const out = document.createElement('canvas');
  const scale = Math.min(1, 600 / (x2 - x1 + 1), 220 / (y2 - y1 + 1));
  out.width = Math.round((x2 - x1 + 1) * scale); out.height = Math.round((y2 - y1 + 1) * scale);
  out.getContext('2d').drawImage(src, x1, y1, x2 - x1 + 1, y2 - y1 + 1, 0, 0, out.width, out.height);
  return out.toDataURL('image/png');
}

// Load an uploaded photo/scan, remove the white paper, return a canvas
async function imageToSignatureCanvas(file) {
  const url = URL.createObjectURL(file);
  try {
    const img = await new Promise((res, rej) => { const i = new Image(); i.onload = () => res(i); i.onerror = rej; i.src = url; });
    const scale = Math.min(1, 1200 / img.width, 500 / img.height);
    const c = document.createElement('canvas');
    c.width = Math.max(1, Math.round(img.width * scale)); c.height = Math.max(1, Math.round(img.height * scale));
    const ctx = c.getContext('2d');
    ctx.drawImage(img, 0, 0, c.width, c.height);
    const data = ctx.getImageData(0, 0, c.width, c.height);
    const px = data.data;
    for (let i = 0; i < px.length; i += 4) {
      const lum = 0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2];
      if (px[i + 3] < 10 || lum > 200) px[i + 3] = 0;                       // paper → transparent
      else { px[i + 3] = Math.min(255, Math.round((200 - lum) * 2.2)); }    // ink keeps its strength
    }
    ctx.putImageData(data, 0, 0);
    return c;
  } finally { URL.revokeObjectURL(url); }
}

function signatureDialog(profile) {
  let mode = 'draw';
  let drawn = false;
  let uploaded = null;
  return openModal({
    title: `${t('e_signature')} — ${profile.full_name || profile.email}`,
    body: `
      ${profile.signature ? `<div class="sig-current"><small>${esc(t('current_signature'))}</small><img src="${esc(profile.signature)}" alt=""></div>` : ''}
      <div class="tabs" style="margin-bottom:12px">
        <button type="button" class="active" data-mode="draw">✍️ ${esc(t('draw_signature'))}</button>
        <button type="button" data-mode="upload">⤒ ${esc(t('upload_signature'))}</button>
      </div>
      <div data-pane="draw">
        <p class="hint" style="margin:0 0 8px">${esc(t('sig_hint_draw'))}</p>
        <div class="sig-pad"><canvas id="sig-canvas"></canvas><span class="sig-baseline"></span></div>
        <button type="button" class="btn sm" id="sig-clear" style="margin-top:8px">${esc(t('clear'))}</button>
      </div>
      <div data-pane="upload" hidden>
        <p class="hint" style="margin:0 0 8px">${esc(t('sig_hint_upload'))}</p>
        <label class="imp-drop"><input type="file" id="sig-file" accept="image/png,image/jpeg,image/webp">
          <span class="imp-drop-ico">⤒</span><strong id="sig-file-name">${esc(t('choose_image'))}</strong></label>
        <div class="sig-preview" id="sig-preview" hidden></div>
      </div>
      ${profile.signature ? `<label class="check" style="margin-top:12px"><input type="checkbox" id="sig-remove"> ${esc(t('remove_signature'))}</label>` : ''}`,
    onOpen: (form) => {
      // drawing pad
      const canvas = $('#sig-canvas', form);
      const ratio = Math.max(1, window.devicePixelRatio || 1);
      const fit = () => {
        const w = canvas.parentElement.clientWidth || 520;
        canvas.width = Math.round(w * ratio); canvas.height = Math.round(200 * ratio);
        canvas.style.width = `${w}px`; canvas.style.height = '200px';
        const ctx = canvas.getContext('2d');
        ctx.scale(ratio, ratio); ctx.lineCap = 'round'; ctx.lineJoin = 'round'; ctx.strokeStyle = '#0b2a55'; ctx.lineWidth = 2.6;
        drawn = false;
      };
      requestAnimationFrame(fit);
      let last = null;
      const pos = (e) => { const r = canvas.getBoundingClientRect(); return { x: e.clientX - r.left, y: e.clientY - r.top }; };
      canvas.addEventListener('pointerdown', (e) => { canvas.setPointerCapture(e.pointerId); last = pos(e); const ctx = canvas.getContext('2d'); ctx.beginPath(); ctx.arc(last.x, last.y, 1.2, 0, Math.PI * 2); ctx.fillStyle = '#0b2a55'; ctx.fill(); drawn = true; });
      canvas.addEventListener('pointermove', (e) => {
        if (!last) return;
        const p = pos(e); const ctx = canvas.getContext('2d');
        ctx.beginPath(); ctx.moveTo(last.x, last.y); ctx.lineTo(p.x, p.y); ctx.stroke(); last = p; drawn = true;
      });
      const end = () => { last = null; };
      canvas.addEventListener('pointerup', end); canvas.addEventListener('pointercancel', end); canvas.addEventListener('pointerleave', end);
      $('#sig-clear', form).onclick = fit;
      // tabs
      $$('[data-mode]', form).forEach((b) => { b.onclick = () => {
        mode = b.dataset.mode;
        $$('[data-mode]', form).forEach((x) => x.classList.toggle('active', x === b));
        $$('[data-pane]', form).forEach((p) => { p.hidden = p.dataset.pane !== mode; });
        if (mode === 'draw') requestAnimationFrame(fit);
      }; });
      // upload
      $('#sig-file', form).onchange = async (e) => {
        const file = e.target.files[0];
        if (!file) return;
        $('#sig-file-name', form).textContent = file.name;
        try {
          uploaded = trimCanvas(await imageToSignatureCanvas(file));
          const pv = $('#sig-preview', form);
          pv.hidden = false;
          pv.innerHTML = uploaded ? `<img src="${uploaded}" alt="">` : `<div class="notice danger">${esc(t('sig_empty'))}</div>`;
        } catch { uploaded = null; toast(t('err_NOT_IMAGE'), true); }
      };
    },
    onSubmit: async (form) => {
      let value;
      if ($('#sig-remove', form)?.checked) value = null;
      else if (mode === 'draw') value = drawn ? trimCanvas($('#sig-canvas', form)) : undefined;
      else value = uploaded || undefined;
      if (value === undefined) { toast(t('sig_empty'), true); return false; }
      await q(sb.rpc('set_signature', { p_user: profile.id, p_signature: value }));
      if (state.profile.id === profile.id) state.profile.signature = value;
      toast(t('saved'));
      return true;
    },
  });
}

// =====================================================================
//  Notifications (الإشعارات): bell, live updates, device alerts
// =====================================================================
const notif = { list: [], unread: 0, channel: null, timer: null, open: false };
const NOTIF_ICON = { deputy: '🤝', pr_submitted: '📝', pr_priced: '⏳', pr_approved: '✅', pr_returned: '↩️', pr_rejected: '⛔', po_issued: '🧾', po_received: '📦', po_shortage: '⚠️', rfq_quote: '💰', low_stock: '⚠️', pr_remind: '⏰', budget_near: '💰', budget_over: '⚠️', budget_pr: '⚠️', invoice_due: '💳' };
const nTitle = (n) => (state.lang === 'ar' ? n.title_ar : n.title_en || n.title_ar);
function timeAgo(v) {
  const sec = Math.round((Date.now() - new Date(v).getTime()) / 1000);
  const rtf = new Intl.RelativeTimeFormat(locale(), { numeric: 'auto' });
  if (sec < 60) return rtf.format(-Math.max(sec, 0), 'second');
  if (sec < 3600) return rtf.format(-Math.round(sec / 60), 'minute');
  if (sec < 86400) return rtf.format(-Math.round(sec / 3600), 'hour');
  if (sec < 86400 * 7) return rtf.format(-Math.round(sec / 86400), 'day');
  return dt(v);
}

const NOTIF_READ_TTL = 24 * 3600 * 1000;
const notifVisible = (n) => !n.read_at || Date.now() - new Date(n.read_at).getTime() < NOTIF_READ_TTL;

async function loadNotifications() {
  if (!state.session) return;
  const [list, unread] = await Promise.all([
    // Read notifications disappear automatically 24 hours after they were read
    q(sb.from('notifications').select('*').or(`read_at.is.null,read_at.gt.${new Date(Date.now() - NOTIF_READ_TTL).toISOString()}`)
      .order('created_at', { ascending: false }).limit(40)),
    q(sb.from('notifications').select('id', { count: 'exact', head: true }).is('read_at', null)),
  ]);
  notif.list = list;
  notif.unread = unread || 0;
  updateBell();
}

function updateBell() {
  const c = $('#notif-count');
  if (c) { c.hidden = !notif.unread; c.textContent = notif.unread > 99 ? '99+' : notif.unread; }
  try { if (navigator.setAppBadge) (notif.unread ? navigator.setAppBadge(notif.unread) : navigator.clearAppBadge()); } catch { /* not supported */ }
  if (notif.open) renderNotifPanel();
}

function renderNotifPanel() {
  const panel = $('#notif-panel');
  if (!panel) return;
  const perm = 'Notification' in window ? Notification.permission : 'unsupported';
  // iPhone/iPad: device alerts only work after the site is added to the Home Screen
  const iosTab = perm === 'unsupported' && /iPhone|iPad|Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1;
  panel.innerHTML = `
    <div class="np-head"><strong>${esc(t('notifications'))}</strong>
      ${notif.unread ? `<button class="btn sm" id="np-all">${esc(t('mark_all_read'))}</button>` : ''}</div>
    ${perm === 'default' ? `<button class="np-enable" id="np-enable">🔔 ${esc(t('enable_device_notif'))}<small>${esc(t('enable_device_notif_hint'))}</small></button>` : ''}
    ${perm === 'denied' ? `<div class="np-denied">${esc(t('device_notif_denied'))}</div>` : ''}
    ${iosTab ? `<div class="np-denied">${esc(t('device_notif_ios'))}</div>` : ''}
    <div class="np-list">${notif.list.some(notifVisible) ? notif.list.filter(notifVisible).map((n) => `
      <a class="np-item ${n.read_at ? '' : 'unread'}" href="${esc(n.link || '#/dashboard')}" data-id="${n.id}">
        <span class="np-ico">${NOTIF_ICON[n.kind] || '🔔'}</span>
        <span class="np-text"><strong>${esc(nTitle(n))}</strong>${n.body ? `<span>${esc(n.body)}</span>` : ''}<small>${esc(timeAgo(n.created_at))}</small></span>
      </a>`).join('') : `<div class="empty">${esc(t('no_notifications'))}</div>`}</div>`;
  $('#np-all', panel)?.addEventListener('click', async (e) => {
    e.stopPropagation();
    await q(sb.from('notifications').update({ read_at: new Date().toISOString() }).is('read_at', null).eq('user_id', state.session.user.id));
    notif.list.forEach((n) => { n.read_at = n.read_at || new Date().toISOString(); });
    notif.unread = 0; updateBell();
  });
  $('#np-enable', panel)?.addEventListener('click', async (e) => {
    e.stopPropagation();
    const res = await Notification.requestPermission();
    // the confirmation comes from the server, so it proves the whole path works
    if (res === 'granted' && !(await syncPush(true))) showDeviceNotification({ title_ar: t('device_notif_on'), title_en: t('device_notif_on'), body: COMPANY_NAME[state.lang], link: '#/dashboard', id: 'welcome' });
    renderNotifPanel();
  });
  $$('.np-item', panel).forEach((a) => { a.addEventListener('click', () => markRead(Number(a.dataset.id))); });
}

async function markRead(id) {
  const n = notif.list.find((x) => x.id === id);
  if (!n || n.read_at) return;
  n.read_at = new Date().toISOString();
  notif.unread = Math.max(0, notif.unread - 1);
  updateBell();
  try { await q(sb.from('notifications').update({ read_at: n.read_at }).eq('id', id)); } catch { /* ignore */ }
}

function closeNotifPanel() {
  notif.open = false;
  const panel = $('#notif-panel');
  if (panel) panel.hidden = true;
}

function setupNotifications() {
  const btn = $('#notif-btn');
  const panel = $('#notif-panel');
  if (!btn) return;
  btn.onclick = (e) => {
    e.stopPropagation();
    notif.open = panel.hidden;
    panel.hidden = !notif.open;
    if (notif.open) { renderNotifPanel(); loadNotifications().catch(() => {}); }
  };
  panel.addEventListener('click', (e) => e.stopPropagation());
  updateBell();
}
document.addEventListener('click', () => { if (notif.open) closeNotifPanel(); });

// ---- Web Push: alerts reach this device even when the site is closed ----
// The database sends every new notification to the registered devices (supabase/push_notifications.sql).
const pushSupported = () => 'serviceWorker' in navigator && 'PushManager' in window && 'Notification' in window;
const b64url = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
async function syncPush(test = false) {
  if (!pushSupported() || Notification.permission !== 'granted' || !state.session) return false;
  try {
    const uid = state.session.user.id;
    if (!(await navigator.serviceWorker.getRegistration())) return false;
    const reg = await navigator.serviceWorker.ready;
    const key = await q(sb.rpc('push_public_key'));
    if (!key) return false;
    let sub = await reg.pushManager.getSubscription();
    if (sub?.options.applicationServerKey && b64url(sub.options.applicationServerKey) !== key) { await sub.unsubscribe(); sub = null; }
    sub = sub || await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key });
    if (state.session?.user.id !== uid) return false;  // signed out meanwhile
    await q(sb.rpc('push_subscribe', { p_endpoint: sub.endpoint, p_p256dh: b64url(sub.getKey('p256dh')), p_auth: b64url(sub.getKey('auth')),
      p_lang: state.lang, p_test: test }));
    return true;
  } catch (e) { console.warn('push', e?.name ?? ''); return false; }
}
// Signed out: this device must stop getting the previous user's alerts
async function stopPush() {
  if (!pushSupported()) return;
  try {
    const reg = await navigator.serviceWorker.getRegistration();
    await (await reg?.pushManager.getSubscription())?.unsubscribe();
  } catch { /* ignore */ }
}

async function showDeviceNotification(n) {
  if (!('Notification' in window) || Notification.permission !== 'granted') return;
  const opts = { body: n.body || '', icon: 'assets/icon-192.png', badge: 'assets/icon-192.png', tag: `n${n.id}`,
    data: { link: n.link || '#/dashboard' }, dir: state.lang === 'ar' ? 'rtl' : 'ltr', lang: state.lang };
  try {
    const reg = await navigator.serviceWorker?.getRegistration();
    if (reg) { await reg.showNotification(nTitle(n), opts); return; }
  } catch { /* fall back below */ }
  try {
    const w = new Notification(nTitle(n), opts);
    w.onclick = () => { window.focus(); location.hash = opts.data.link; w.close(); };
  } catch { /* not supported */ }
}

// عرض سعر جديد وصفحة الطلب مفتوحة: تظهر الأسعار فوراً (إذا لم تكن نافذة مفتوحة فوقها)
const rfqLive = (n) => { if (n.kind === 'rfq_quote' && location.hash === n.link && !$('.modal-back')) route(); };
// a deputy was set or ended: the steps this account holds changed, so the menu and the open page are drawn again (unless a window is open)
async function depsChanged() {
  try { await loadDeps(); } catch { return; }
  if ($('.modal-back')) return;
  renderLayout(); route();
}
function onNewNotification(n) {
  if (notif.list.some((x) => x.id === n.id)) return;
  notif.list.unshift(n);
  notif.list = notif.list.slice(0, 40);
  if (!n.read_at) notif.unread += 1;
  updateBell();
  rfqLive(n);
  if (n.kind === 'deputy') depsChanged(); else tasksChanged();
  if (document.hidden) showDeviceNotification(n);
  else toast(`${NOTIF_ICON[n.kind] || '🔔'} ${nTitle(n)}${n.body ? ` — ${n.body}` : ''}`);
}

function startNotifications() {
  const uid = state.session?.user.id;
  if (!uid) return;
  loadNotifications().catch(() => {});
  // live: Supabase Realtime
  try {
    notif.channel = sb.channel(`notifications-${uid}`)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'notifications', filter: `user_id=eq.${uid}` },
        (payload) => onNewNotification(payload.new))
      .subscribe();
  } catch { notif.channel = null; }
  // safety net: check every minute (e.g. if live updates are blocked by the network)
  notif.timer = setInterval(async () => {
    try {
      const unread = await q(sb.from('notifications').select('id', { count: 'exact', head: true }).is('read_at', null));
      if ((unread || 0) !== notif.unread) {
        const before = new Set(notif.list.map((x) => x.id));
        await loadNotifications();
        if (notif.list.some((x) => !before.has(x.id) && x.kind === 'deputy')) await depsChanged();
        notif.list.filter((x) => !before.has(x.id) && !x.read_at).slice(0, 3).reverse()
          .forEach((x) => { rfqLive(x); if (document.hidden) showDeviceNotification(x); });
        tasksChanged();
      }
    } catch { /* offline */ }
  }, 60000);
}

function stopNotifications() {
  if (notif.channel) { try { sb.removeChannel(notif.channel); } catch { /* ignore */ } }
  notif.channel = null;
  clearInterval(notif.timer);
  notif.list = []; notif.unread = 0;
  try { navigator.clearAppBadge?.(); } catch { /* ignore */ }
}

// =====================================================================
//  Mobile: turn data tables into stacked cards on small screens
//  (each cell gets a data-label taken from its column header)
// =====================================================================
function labelTables(root = document) {
  $$('table', root).forEach((table) => {
    const lines = table.classList.contains('lines-table');
    if (!lines) table.classList.add('rt');
    const heads = $$('thead th', table).map((th) => th.textContent.trim());
    $$('tbody tr, tfoot tr', table).forEach((tr) => {
      let col = 0;
      [...tr.children].forEach((td) => {
        if (!td.hasAttribute('data-label')) td.setAttribute('data-label', td.colSpan > 1 ? '' : (heads[col] ?? ''));
        col += td.colSpan || 1;
      });
    });
  });
}

// =====================================================================
//  Every table fits its space, on every page and in every dialog (css/fit.css)
//  Measured on the real content, so it holds for any screen, sidebar, zoom, font size, language or long name:
//  one roomy line → long text wraps → smaller text → a card per row. Phones (≤ 760px) always use cards.
// =====================================================================
const FIT_STEPS = ['', '1', '2', '3', 'cards'];
const fitWidth = new WeakMap();   // table-wrap → width it was last fitted to
// codes, dates and amounts stay in one piece; long text gets a readable minimum width
function markCells(wrap) {
  $$('tbody td', wrap).forEach((td) => {
    if (td.colSpan > 1 || $('input, select', td)) return;
    const s = td.textContent.trim();
    td.classList.toggle('fit-one', !!s && (s.length <= 12 || (s.length <= 24 && !/\s/.test(s))));
    td.classList.toggle('fit-text', s.length > 18);
    td.classList.toggle('fit-long', s.length > 45);
  });
}
const tableSpills = (wrap) => wrap.scrollWidth > wrap.clientWidth + 1
  || $$('.rep-fixed td', wrap).some((td) => td.scrollWidth > td.clientWidth + 1);   // equal columns hide the overflow inside the cell
function fitTable(wrap) {
  const w = wrap.clientWidth;
  if (!w) return;   // hidden tab: fitted when it is shown
  fitWidth.set(wrap, w);
  if (window.innerWidth <= 760) { wrap.removeAttribute('data-fit'); return; }
  markCells(wrap);
  for (const step of FIT_STEPS) {
    if (step) wrap.dataset.fit = step; else wrap.removeAttribute('data-fit');
    if (!tableSpills(wrap)) return;
  }
}
const fitSeen = new WeakSet();
const fitResize = new ResizeObserver((list) => {
  const changed = list.map((e) => e.target).filter((w) => w.isConnected && Math.abs(w.clientWidth - (fitWidth.get(w) ?? 0)) >= 1);
  if (changed.length) requestAnimationFrame(() => changed.forEach(fitTable));
});
const FIT_WRAPS = '.table-wrap:not(.users-wrap)';   // the users page has its own layout (fitUsers)
const fitAll = () => $$(FIT_WRAPS).forEach(fitTable);
document.fonts?.ready.then(fitAll);
document.fonts?.addEventListener?.('loadingdone', fitAll);

let labelQueued = false;
const fitDirty = new Set();
new MutationObserver((records) => {
  records.forEach((r) => { const w = r.target.nodeType === 1 && r.target.closest(FIT_WRAPS); if (w) fitDirty.add(w); });
  if (labelQueued) return;
  labelQueued = true;
  requestAnimationFrame(() => {
    labelQueued = false;
    labelTables();
    $$(FIT_WRAPS).forEach((w) => { if (!fitSeen.has(w)) { fitSeen.add(w); fitDirty.add(w); fitResize.observe(w); } });
    fitDirty.forEach((w) => { if (w.isConnected) fitTable(w); });
    fitDirty.clear();
  });
}).observe(document.body, { childList: true, subtree: true });

// =====================================================================
//  Installable app (PWA)
// =====================================================================
let installPrompt = null;
window.addEventListener('beforeinstallprompt', (e) => { e.preventDefault(); installPrompt = e; setupInstallButton(); });
window.addEventListener('appinstalled', () => { installPrompt = null; setupInstallButton(); });
function setupInstallButton() {
  const btn = $('#install-btn');
  if (!btn) return;
  btn.hidden = !installPrompt;
  btn.onclick = async () => {
    if (!installPrompt) return;
    installPrompt.prompt();
    await installPrompt.userChoice.catch(() => null);
    installPrompt = null; btn.hidden = true;
  };
}
if ('serviceWorker' in navigator && location.protocol === 'https:') {
  window.addEventListener('load', () => navigator.serviceWorker.register('sw.js').catch(() => {}));
}

// =====================================================================
//  Boot
// =====================================================================
applyLang();
if (!configured) render();
else {
  sb.auth.onAuthStateChange((event, session) => {
    if (['SIGNED_IN', 'SIGNED_OUT', 'INITIAL_SESSION', 'USER_UPDATED'].includes(event)) {
      if (event === 'SIGNED_IN' && state.session?.user.id === session?.user.id && state.profile) { state.session = session; return; }
      setTimeout(() => onSession(session), 0);
    } else if (session) state.session = session;
  });
}
