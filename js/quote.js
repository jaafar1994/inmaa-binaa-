// صفحة المورد: يفتح الرابط الخاص به ويكتب أسعاره بدون حساب.
// الرمز السري بعد # في الرابط فلا يصل إلى سجلات الخادم. كل المنع والتحقق في قاعدة البيانات (supabase/rfq_link.sql).
import { SUPABASE_URL, SUPABASE_ANON_KEY, COMPANY_NAME, LOGO, CURRENCY } from './config.js';
import { itemArt } from './rfq-art.js';
import { ico } from './icons.js';

const TXT = {
  ar: { hello: 'أهلاً، {s}', sub: 'طلب عرض سعر: اكتب سعر الوحدة لكل صنف', until: 'آخر موعد للرد: {d}', total: 'المجموع', days: 'التوصيل خلال', d1: 'يوم', d2: 'يومان', d3: '3 أيام', d7: 'أسبوع', other: 'عدد الأيام',
    note: 'ملاحظة (اختياري)', send: 'أرسل السعر', sending: 'جارٍ الإرسال…', lock: 'سعرك سري، لا يراه مورد آخر', done: 'وصل سعرك، شكراً لك', doneSub: 'يمكنك تعديله من الرابط نفسه قبل إغلاق الطلب', edit: 'تعديل السعر', lang: 'English',
    none: 'اكتب سعر صنف واحد على الأقل', bad: 'راجع السعر المكتوب في الخانة الحمراء', missing: 'أصناف بدون سعر: {n}. إذا كانت غير متوفرة عندك اضغط «أرسل السعر» مرة أخرى.',
    closed: 'انتهى هذا الطلب', closedSub: 'لم يعد يستقبل أسعاراً. شكراً لاهتمامك.', expired: 'انتهى موعد الرد', expiredSub: 'تواصل مع قسم المشتريات إذا أردت إرسال سعرك.', invalid: 'الرابط غير صحيح', invalidSub: 'افتح الرابط كما وصلك في الواتساب.', net: 'لم يصل السعر. تأكد من الإنترنت وحاول مرة أخرى.', retry: 'حاول مرة أخرى', offline: 'لا يوجد اتصال', offlineSub: 'تأكد من الإنترنت وحاول مرة أخرى.' },
  en: { hello: 'Hello, {s}', sub: 'Quotation request: type the unit price of each item', until: 'Reply by: {d}', total: 'Total', days: 'Delivery within', d1: '1 day', d2: '2 days', d3: '3 days', d7: '1 week', other: 'Days',
    note: 'Note (optional)', send: 'Send prices', sending: 'Sending…', lock: 'Your prices are private; no other supplier sees them', done: 'We received your prices, thank you', doneSub: 'You can change them from the same link until the request closes', edit: 'Change prices', lang: 'العربية',
    none: 'Type the price of at least one item', bad: 'Check the price in the red box', missing: 'Items with no price: {n}. If you do not have them, press “Send prices” again.',
    closed: 'This request has ended', closedSub: 'It no longer takes prices. Thank you for your interest.', expired: 'The reply date has passed', expiredSub: 'Contact the purchasing department if you want to send your prices.', invalid: 'The link is not correct', invalidSub: 'Open the link exactly as you received it.', net: 'Your prices were not sent. Check your connection and try again.', retry: 'Try again', offline: 'No connection', offlineSub: 'Check your connection and try again.' },
};
const root = document.getElementById('quote');
const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const store = { get(k) { try { return localStorage.getItem(k); } catch { return null; } }, set(k, v) { try { v == null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch { /* private mode */ } } };
let lang = store.get('quoteLang') === 'en' ? 'en' : 'ar';
let token = ''; let data = null; let view = ''; let form = null;
const t = (k, v = {}) => Object.entries(v).reduce((s, [a, b]) => s.replace(`{${a}}`, b), TXT[lang][k]);
const loc = () => (lang === 'ar' ? 'ar-KW-u-nu-latn' : 'en-US');
const money = (v) => `${new Intl.NumberFormat(loc(), { minimumFractionDigits: 3, maximumFractionDigits: 3 }).format(v)} ${CURRENCY[lang]}`;
const qty = (v) => new Intl.NumberFormat(loc(), { maximumFractionDigits: 3 }).format(Number(v));
// "١٫٢٥" أو "1,25" أو "1,250.5" → رقم؛ الفارغ null، وغير الصحيح NaN
function parse(v) {
  let s = String(v ?? '').trim().replace(/[٠-٩]/g, (d) => '٠١٢٣٤٥٦٧٨٩'.indexOf(d)).replace(/[۰-۹]/g, (d) => '۰۱۲۳۴۵۶۷۸۹'.indexOf(d)).replace(/٫/g, '.').replace(/[\s٬]/g, '');
  if (!s) return null;
  if (s.includes('.')) s = s.replace(/,/g, ''); else s = s.replace(',', '.');
  const n = /^\d+(\.\d*)?$|^\.\d+$/.test(s) ? Number(s) : NaN;
  return n >= 0.001 && n <= 9999999 ? Math.round(n * 1000) / 1000 : NaN;
}

async function rpc(fn, body) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, { method: 'POST', headers: { apikey: SUPABASE_ANON_KEY, 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
  const out = await res.json().catch(() => null);
  if (!res.ok) throw new Error(out?.message || `HTTP ${res.status}`);
  return out;
}

const head = (title, sub) => `<header class="q-head"><button type="button" class="q-lang">${esc(t('lang'))}</button>
  <img src="${LOGO.light}" alt="${esc(COMPANY_NAME[lang])}"><h1>${esc(title)}</h1>${sub.map((x) => `<p>${esc(x)}</p>`).join('')}<div class="sadu" aria-hidden="true"></div></header>`;

function draw() {
  document.documentElement.lang = lang; document.documentElement.dir = lang === 'ar' ? 'rtl' : 'ltr';
  if (view === 'form') drawForm();
  else if (view === 'done') {
    root.innerHTML = `${head(t('hello', { s: data.supplier }), [data.number])}<div class="q-body"><div class="q-done"><i>${ico('check')}</i><h2>${esc(t('done'))}</h2><p>${esc(t('doneSub'))}</p><strong>${esc(money(form.total))}</strong></div>
      <button type="button" class="q-send alt" id="q-edit">${esc(t('edit'))}</button></div>`;
    root.querySelector('#q-edit').onclick = () => { view = 'form'; draw(); };
  } else {
    root.innerHTML = `${head(COMPANY_NAME[lang], [])}<div class="q-body"><div class="q-done"><i class="off">!</i><h2>${esc(t(view))}</h2><p>${esc(t(`${view}Sub`))}</p></div>
      ${view === 'offline' ? `<button type="button" class="q-send alt" id="q-retry">${esc(t('retry'))}</button>` : ''}</div>`;
    const b = root.querySelector('#q-retry'); if (b) b.onclick = start;
  }
  root.querySelector('.q-lang').onclick = () => { lang = lang === 'ar' ? 'en' : 'ar'; store.set('quoteLang', lang); draw(); };
}

const draftKey = () => `quote_${token.slice(0, 16)}`;
const saveDraft = () => store.set(draftKey(), JSON.stringify({ prices: form.prices, days: form.days, notes: form.notes }));

function drawForm() {
  const name = (l) => (lang === 'en' && l.name_en) || l.name_ar;
  const preset = [1, 2, 3, 7];
  const until = data.reply_by ? new Date(`${data.reply_by}T00:00:00Z`).toLocaleDateString(loc(), { weekday: 'long', day: 'numeric', month: 'long', timeZone: 'UTC' }) : '';
  root.innerHTML = `${head(t('hello', { s: data.supplier }), [t('sub'), until ? t('until', { d: until }) : ''].filter(Boolean))}
    <form class="q-body" novalidate>
      ${data.lines.map((l) => `<label class="q-item">${itemArt(l.name_ar, l.name_en)}<div><h2>${esc(name(l))}</h2><small>${esc(`${qty(l.qty)} ${l.unit ?? ''}`)}</small></div>
        <input inputmode="decimal" autocomplete="off" enterkeyhint="next" dir="ltr" data-id="${l.id}" placeholder="0.000" value="${esc(form.prices[l.id] ?? '')}"></label>`).join('')}
      <div class="q-total"><span>${esc(t('total'))}</span><strong></strong></div>
      <p class="q-label">${esc(t('days'))}</p>
      <div class="q-days">${preset.map((d) => `<button type="button" data-d="${d}">${esc(t(`d${d}`))}</button>`).join('')}
        <input inputmode="numeric" autocomplete="off" aria-label="${esc(t('other'))}" placeholder="${esc(t('other'))}" value="${esc(form.days != null && !preset.includes(form.days) ? form.days : '')}"></div>
      <textarea class="q-field" rows="2" maxlength="500" placeholder="${esc(t('note'))}">${esc(form.notes)}</textarea>
      <div class="q-msg" role="alert" hidden></div>
      <button class="q-send">${esc(t('send'))}</button>
      <p class="q-lock">${esc(t('lock'))}</p>
    </form>`;
  const f = root.querySelector('form'); const inputs = [...f.querySelectorAll('[data-id]')]; const other = f.querySelector('.q-days input');
  const msgEl = f.querySelector('.q-msg'); const btn = f.querySelector('.q-send');
  let warned = false;
  const msg = (text, err) => { msgEl.hidden = !text; msgEl.textContent = text; msgEl.classList.toggle('err', !!err); if (text) msgEl.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); };
  const calc = () => {
    form.total = data.lines.reduce((s, l) => s + (parse(form.prices[l.id]) || 0) * Number(l.qty), 0);
    f.querySelector('.q-total strong').textContent = money(form.total);
    f.querySelectorAll('[data-d]').forEach((b) => b.classList.toggle('on', Number(b.dataset.d) === form.days));
  };
  f.oninput = (e) => {
    if (e.target.dataset.id) { form.prices[e.target.dataset.id] = e.target.value; e.target.closest('.q-item').classList.remove('bad'); }
    else if (e.target === other) { const n = parse(other.value); form.days = n >= 1 && n <= 365 ? Math.round(n) : null; }
    else form.notes = e.target.value;
    warned = false; msg(''); calc(); saveDraft();
  };
  f.querySelectorAll('[data-d]').forEach((b) => { b.onclick = () => { form.days = form.days === Number(b.dataset.d) ? null : Number(b.dataset.d); other.value = ''; calc(); saveDraft(); }; });
  // «التالي» في لوحة المفاتيح ينتقل للصنف التالي ولا يرسل
  inputs.forEach((x, i) => { x.onkeydown = (e) => { if (e.key === 'Enter') { e.preventDefault(); (inputs[i + 1] ?? x).focus(); if (!inputs[i + 1]) x.blur(); } }; });
  f.onsubmit = async (e) => {
    e.preventDefault();
    const vals = data.lines.map((l) => [l.id, parse(form.prices[l.id])]);
    const bad = vals.filter(([, v]) => Number.isNaN(v)).map(([id]) => String(id));
    inputs.forEach((x) => x.closest('.q-item').classList.toggle('bad', bad.includes(x.dataset.id)));
    if (bad.length) { msg(t('bad'), true); inputs.find((x) => x.dataset.id === bad[0]).focus(); return; }
    const filled = vals.filter(([, v]) => v != null);
    if (!filled.length) { msg(t('none'), true); inputs[0]?.focus(); return; }
    if (filled.length < vals.length && !warned) { warned = true; msg(t('missing', { n: vals.length - filled.length })); return; }
    btn.disabled = true; btn.textContent = t('sending'); msg('');
    try {
      const res = await rpc('rfq_quote_submit', { p_token: token, p_prices: Object.fromEntries(filled), p_days: form.days, p_notes: form.notes });
      form.total = Number(res.total); store.set(draftKey(), null);
      view = 'done'; draw(); scrollTo(0, 0);
    } catch (err) {
      const m = err.message;
      // أُغلق الطلب أو تغيّرت أصنافه أثناء الكتابة: تُقرأ حالته من جديد
      if (/RFQ_(CLOSED|LINK_EXPIRED|LINK_INVALID|BAD_PRICES)/.test(m)) { start(); return; }
      btn.disabled = false; btn.textContent = t('send'); msg(t('net'), true);
    }
  };
  calc();
}

async function start() {
  token = location.hash.slice(1).trim();
  try { data = await rpc('rfq_quote_open', { p_token: token }); } catch { view = 'offline'; draw(); return; }
  if (data.state !== 'open') { view = ['closed', 'expired'].includes(data.state) ? data.state : 'invalid'; draw(); return; }
  data.lines ??= [];
  const sent = Object.fromEntries(data.lines.filter((l) => l.price != null).map((l) => [l.id, String(l.price)]));
  let draft = null; try { draft = JSON.parse(store.get(draftKey())); } catch { /* ignore */ }
  form = { prices: { ...sent, ...draft?.prices }, days: draft ? draft.days : data.days, notes: (draft ? draft.notes : data.notes) ?? '', total: 0 };
  view = 'form';
  if (Object.keys(sent).length && !draft) {
    form.total = data.lines.reduce((s, l) => s + Number(l.price ?? 0) * Number(l.qty), 0); view = 'done';
  }
  draw();
}
addEventListener('hashchange', start);
start();
