// =====================================================================
//  النسخة الأسبوعية: يصدّر كل جداول النظام في ملف Excel (ورقة لكل جدول)
//  ويرسله بالإيميل (Resend) إلى كل مدير نظام فعّال.
//  يُشغَّل: تلقائياً كل أحد 8 صباحاً بتوقيت الكويت (pg_cron)،
//           أو يدوياً من زر "أرسل الآن" في الإعدادات (للمدير فقط).
//  السر المطلوب: RESEND_API_KEY (سر الجدولة محفوظ في Vault ويُتحقق منه عبر backup_secret_ok)
//  اختياري: BACKUP_FROM (مثال: "النظام <backup@grc2000.com>" بعد توثيق النطاق في Resend)
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-backup-secret',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

// الجداول بالترتيب مع اسم الورقة بالعربي
const TABLES: [string, string][] = [
  ['items', 'الأصناف'],
  ['categories', 'التصنيفات'],
  ['warehouses', 'المخازن'],
  ['stock', 'المخزون'],
  ['stock_movements', 'حركات المخزن'],
  ['buildings', 'القسائم'],
  ['building_units', 'الوحدات'],
  ['unit_warranties', 'الكفالات'],
  ['suppliers', 'الموردون'],
  ['supplier_items', 'أصناف الموردين'],
  ['supplier_ledger', 'رصيد الموردين'],
  ['purchase_requests', 'طلبات الشراء'],
  ['purchase_request_lines', 'بنود طلبات الشراء'],
  ['purchase_request_events', 'مراحل طلبات الشراء'],
  ['purchase_orders', 'أوامر الشراء'],
  ['purchase_order_lines', 'بنود أوامر الشراء'],
  ['purchase_returns', 'المرتجعات'],
  ['purchase_return_lines', 'بنود المرتجعات'],
  ['rfqs', 'طلبات عرض السعر'],
  ['rfq_lines', 'بنود عرض السعر'],
  ['rfq_suppliers', 'موردو عرض السعر'],
  ['rfq_quotes', 'عروض الأسعار'],
  ['profiles', 'المستخدمون'],
  ['allowed_domains', 'النطاقات المسموحة'],
  ['notifications', 'الإشعارات'],
  ['audit_log', 'سجل النشاط'],
  ['app_settings', 'إعدادات النظام'],
];
// أعمدة كبيرة (صور مرمّزة) لا فائدة منها في Excel
const SKIP_COLS = new Set(['signature']);
const MAX_CELL = 32000; // حد Excel للخلية 32767 حرفاً

// ---------- Excel writer (multi-sheet, RTL) ----------
const enc = new TextEncoder();
const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; t[n] = c >>> 0; }
  return t;
})();
const crc32 = (b: Uint8Array) => { let c = 0xffffffff; for (let i = 0; i < b.length; i++) c = CRC_TABLE[(c ^ b[i]) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };

async function deflate(data: Uint8Array): Promise<Uint8Array> {
  const cs = new CompressionStream('deflate-raw');
  const out = new Response(new Blob([data]).stream().pipeThrough(cs));
  return new Uint8Array(await out.arrayBuffer());
}

async function zip(files: { name: string; data: string }[]): Promise<Uint8Array> {
  const parts: Uint8Array[] = [];
  const central: Uint8Array[] = [];
  let offset = 0;
  const u16 = (v: number) => [v & 0xff, (v >>> 8) & 0xff];
  const u32 = (v: number) => [v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff];
  for (const f of files) {
    const name = enc.encode(f.name);
    const raw = enc.encode(f.data);
    const comp = await deflate(raw);
    const crc = crc32(raw);
    const local = new Uint8Array([...u32(0x04034b50), ...u16(20), ...u16(0x0800), ...u16(8), ...u16(0), ...u16(0x21),
      ...u32(crc), ...u32(comp.length), ...u32(raw.length), ...u16(name.length), ...u16(0)]);
    parts.push(local, name, comp);
    central.push(new Uint8Array([...u32(0x02014b50), ...u16(20), ...u16(20), ...u16(0x0800), ...u16(8), ...u16(0), ...u16(0x21),
      ...u32(crc), ...u32(comp.length), ...u32(raw.length), ...u16(name.length), ...u16(0), ...u16(0),
      ...u16(0), ...u16(0), ...u32(0), ...u32(offset)]), name);
    offset += local.length + name.length + comp.length;
  }
  const cdSize = central.reduce((s, c) => s + c.length, 0);
  const end = new Uint8Array([...u32(0x06054b50), ...u16(0), ...u16(0), ...u16(files.length), ...u16(files.length),
    ...u32(cdSize), ...u32(offset), ...u16(0)]);
  const all = [...parts, ...central, end];
  const out = new Uint8Array(all.reduce((s, c) => s + c.length, 0));
  let p = 0; for (const c of all) { out.set(c, p); p += c.length; }
  return out;
}

const xml = (v: unknown) => String(v ?? '')
  .replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '')
  .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const colName = (i: number) => { let s = ''; let n = i + 1; while (n > 0) { const m = (n - 1) % 26; s = String.fromCharCode(65 + m) + s; n = Math.floor((n - 1) / 26); } return s; };

type Cell = string | number | null;
type Sheet = { name: string; headers: string[]; rows: Cell[][] };

function sheetXml({ headers, rows }: Sheet): string {
  const cell = (v: Cell, ref: string, style: number) => {
    if (v === null || v === undefined || v === '') return `<c r="${ref}" s="${style}"/>`;
    if (typeof v === 'number' && Number.isFinite(v)) return `<c r="${ref}" s="${style || 2}"><v>${v}</v></c>`;
    return `<c r="${ref}" t="inlineStr" s="${style}"><is><t xml:space="preserve">${xml(v)}</t></is></c>`;
  };
  const widths = headers.map((h, i) => Math.min(50, Math.max(8, ...[h, ...rows.slice(0, 300).map((r) => r[i])]
    .map((v) => String(v ?? '').length + 2))));
  let body = `<row r="1">${headers.map((h, i) => cell(h, `${colName(i)}1`, 1)).join('')}</row>`;
  rows.forEach((r, ri) => { body += `<row r="${ri + 2}">${headers.map((_, ci) => cell(r[ci], `${colName(ci)}${ri + 2}`, 0)).join('')}</row>`; });
  const last = colName(Math.max(headers.length - 1, 0));
  return `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheetViews><sheetView workbookViewId="0" rightToLeft="1"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>
<sheetFormatPr defaultRowHeight="18"/>
${headers.length ? `<cols>${widths.map((w, i) => `<col min="${i + 1}" max="${i + 1}" width="${w}" customWidth="1"/>`).join('')}</cols>` : ''}
<sheetData>${body}</sheetData>
${rows.length && headers.length ? `<autoFilter ref="A1:${last}${rows.length + 1}"/>` : ''}
</worksheet>`;
}

const STYLES = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<numFmts count="1"><numFmt numFmtId="164" formatCode="#,##0.###"/></numFmts>
<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font></fonts>
<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF0B3A75"/><bgColor indexed="64"/></patternFill></fill></fills>
<borders count="2"><border/><border><left style="thin"><color rgb="FFD9CBB0"/></left><right style="thin"><color rgb="FFD9CBB0"/></right><top style="thin"><color rgb="FFD9CBB0"/></top><bottom style="thin"><color rgb="FFD9CBB0"/></bottom></border></borders>
<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
<cellXfs count="3">
<xf numFmtId="0" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1"><alignment vertical="center"/></xf>
<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"><alignment horizontal="center" vertical="center" wrapText="1"/></xf>
<xf numFmtId="164" fontId="0" fillId="0" borderId="1" xfId="0" applyNumberFormat="1" applyBorder="1"/>
</cellXfs>
<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
</styleSheet>`;

async function buildWorkbook(sheets: Sheet[]): Promise<Uint8Array> {
  const names = sheets.map((s) => xml(s.name.replace(/[\\/?*[\]:]/g, ' ').slice(0, 31)));
  const files = [
    { name: '[Content_Types].xml', data: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>${sheets.map((_, i) => `<Override PartName="/xl/worksheets/sheet${i + 1}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`).join('')}<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>` },
    { name: '_rels/.rels', data: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>` },
    { name: 'xl/workbook.xml', data: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><workbookPr/><bookViews><workbookView/></bookViews><sheets>${names.map((n, i) => `<sheet name="${n}" sheetId="${i + 1}" r:id="rId${i + 1}"/>`).join('')}</sheets></workbook>` },
    { name: 'xl/_rels/workbook.xml.rels', data: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">${sheets.map((_, i) => `<Relationship Id="rId${i + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${i + 1}.xml"/>`).join('')}<Relationship Id="rId${sheets.length + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>` },
    ...sheets.map((s, i) => ({ name: `xl/worksheets/sheet${i + 1}.xml`, data: sheetXml(s) })),
    { name: 'xl/styles.xml', data: STYLES },
  ];
  return await zip(files);
}

// ---------- data ----------
function toCell(v: unknown): Cell {
  if (v === null || v === undefined) return null;
  if (typeof v === 'number') return v;
  if (typeof v === 'boolean') return v ? 'نعم' : 'لا';
  if (typeof v === 'string') return v.length > MAX_CELL ? v.slice(0, MAX_CELL) + '…' : v;
  const s = JSON.stringify(v);
  return s.length > MAX_CELL ? s.slice(0, MAX_CELL) + '…' : s;
}

// deno-lint-ignore no-explicit-any
async function fetchAll(admin: any, table: string): Promise<Record<string, unknown>[]> {
  const out: Record<string, unknown>[] = [];
  const page = 1000;
  for (let from = 0; ; from += page) {
    const { data, error } = await admin.from(table).select('*').range(from, from + page - 1);
    if (error) throw new Error(`${table}: ${error.message}`);
    out.push(...(data ?? []));
    if (!data || data.length < page) break;
  }
  return out;
}

const b64 = (bytes: Uint8Array) => {
  let s = ''; const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) s += String.fromCharCode(...bytes.subarray(i, i + chunk));
  return btoa(s);
};

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  const url = Deno.env.get('SUPABASE_URL')!;
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } });

  // ---- من يحق له التشغيل: الجدولة (سر مشترك) أو مدير النظام ----
  let trigger = 'cron';
  const given = req.headers.get('x-backup-secret');
  const { data: cronOk } = given ? await admin.rpc('backup_secret_ok', { p: given }) : { data: false };
  if (!cronOk) {
    const jwt = (req.headers.get('Authorization') ?? '').replace(/^Bearer\s+/i, '');
    const { data: u } = jwt ? await admin.auth.getUser(jwt) : { data: { user: null } };
    if (!u?.user) return json({ ok: false, error: 'UNAUTHORIZED' }, 401);
    const { data: me } = await admin.from('profiles').select('role, active').eq('id', u.user.id).maybeSingle();
    if (!me || me.role !== 'admin' || !me.active) return json({ ok: false, error: 'NOT_ALLOWED' }, 403);
    trigger = 'manual';
  }

  const now = new Date();
  const kw = new Date(now.getTime() + 3 * 3600 * 1000); // توقيت الكويت
  const day = kw.toISOString().slice(0, 10);
  const status: Record<string, unknown> = { at: now.toISOString(), trigger };
  try {
    const apiKey = Deno.env.get('RESEND_API_KEY');
    if (!apiKey) throw new Error('RESEND_API_KEY_MISSING');

    const { data: admins, error: aErr } = await admin.from('profiles').select('email').eq('role', 'admin').eq('active', true);
    if (aErr) throw new Error(aErr.message);
    const to = [...new Set((admins ?? []).map((a: { email: string }) => a.email).filter(Boolean))];
    if (!to.length) throw new Error('NO_ADMIN_EMAIL');

    const sheets: Sheet[] = [];
    const summary: Cell[][] = [];
    for (const [table, title] of TABLES) {
      let rows: Record<string, unknown>[] = [];
      try { rows = await fetchAll(admin, table); } catch (e) { summary.push([title, table, `خطأ: ${(e as Error).message}`]); continue; }
      const headers = [...new Set(rows.flatMap((r) => Object.keys(r)))].filter((h) => !SKIP_COLS.has(h));
      sheets.push({ name: title, headers, rows: rows.map((r) => headers.map((h) => toCell(r[h]))) });
      summary.push([title, table, rows.length]);
    }
    sheets.unshift({ name: 'الملخص', headers: ['الورقة', 'الجدول', 'عدد السجلات'], rows: [['تاريخ النسخة', day, null], ...summary] });

    const file = await buildWorkbook(sheets);
    const filename = `backup-${day}.xlsx`;
    const total = summary.reduce((s, r) => s + (typeof r[2] === 'number' ? r[2] : 0), 0);
    const html = `<div dir="rtl" style="font-family:Tahoma,Arial,sans-serif;font-size:14px;color:#03234A">
<h2 style="color:#0B3A75;margin:0 0 8px">النسخة الأسبوعية من بيانات نظام المشتريات والمخازن</h2>
<p>مرفق ملف Excel بجميع بيانات النظام بتاريخ <b>${day}</b> (${sheets.length - 1} جدولاً، ${total} سجلاً).</p>
<table style="border-collapse:collapse;font-size:13px">${summary.map((r) => `<tr><td style="border:1px solid #D9CBB0;padding:4px 10px">${xml(r[0])}</td><td style="border:1px solid #D9CBB0;padding:4px 10px;text-align:center">${xml(r[2])}</td></tr>`).join('')}</table>
<p style="color:#777;font-size:12px">رسالة تلقائية — الإنماء والبناء</p></div>`;

    const res = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        from: Deno.env.get('BACKUP_FROM') || 'نظام المشتريات والمخازن <onboarding@resend.dev>',
        to,
        subject: `النسخة الأسبوعية من البيانات — ${day}`,
        html,
        attachments: [{ filename, content: b64(file) }],
      }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(`RESEND ${res.status}: ${body?.message ?? JSON.stringify(body)}`);
    Object.assign(status, { ok: true, to, file: filename, bytes: file.length, records: total, id: body?.id });
  } catch (e) {
    Object.assign(status, { ok: false, error: (e as Error).message });
  }
  await admin.from('app_settings').upsert({ key: 'weekly_backup', value: status, updated_at: now.toISOString() });
  return json(status, status.ok ? 200 : 500);
});
