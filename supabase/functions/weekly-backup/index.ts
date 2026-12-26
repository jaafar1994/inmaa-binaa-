// =====================================================================
//  النسخة اليومية: يصدّر كل جداول النظام في ملف Excel (ورقة لكل جدول)
//  مع ملف مضغوط بصور الفواتير وإثباتات الدفع، ويرسلها بالإيميل (Resend)
//  إلى كل مدير نظام فعّال. (بقي اسم الدالة weekly-backup حتى لا يتعطل زر الإعدادات)
//  كل يوم: الملفات الجديدة فقط. الأحد أو "أرسل الآن": كل الملفات.
//  الحجم الكبير يُقسم على عدة رسائل، وكل رسالة تُرسل في استدعاء مستقل.
//  يُشغَّل: تلقائياً كل يوم 8 صباحاً بتوقيت الكويت (pg_cron)،
//           أو يدوياً من زر "أرسل الآن" في الإعدادات (للمدير فقط).
//  مفتاح Resend: من سر الدالة RESEND_API_KEY أو من Vault باسم resend_api_key
//  (سر الجدولة محفوظ في Vault ويُتحقق منه عبر backup_secret_ok)
//  اختياري: BACKUP_FROM (مثال: "النظام <backup@grc2000.com>" بعد توثيق النطاق في Resend)
// =====================================================================
import { createClient } from 'npm:@supabase/supabase-js@2';
import { createHash } from 'node:crypto';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-backup-secret',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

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

// النصوص تُضغط، والصور تُحفظ كما هي (مضغوطة أصلاً)
async function zip(files: { name: string; data: string | Uint8Array }[]): Promise<Uint8Array> {
  const parts: Uint8Array[] = [];
  const central: Uint8Array[] = [];
  let offset = 0;
  const u16 = (v: number) => [v & 0xff, (v >>> 8) & 0xff];
  const u32 = (v: number) => [v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff];
  for (const f of files) {
    const name = enc.encode(f.name);
    const stored = typeof f.data !== 'string';
    const raw = typeof f.data === 'string' ? enc.encode(f.data) : f.data;
    const comp = stored ? raw : await deflate(raw);
    const method = stored ? 0 : 8;
    const crc = crc32(raw);
    const local = new Uint8Array([...u32(0x04034b50), ...u16(20), ...u16(0x0800), ...u16(method), ...u16(0), ...u16(0x21),
      ...u32(crc), ...u32(comp.length), ...u32(raw.length), ...u16(name.length), ...u16(0)]);
    parts.push(local, name, comp);
    central.push(new Uint8Array([...u32(0x02014b50), ...u16(20), ...u16(20), ...u16(0x0800), ...u16(method), ...u16(0), ...u16(0x21),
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

const b64 = (bytes: Uint8Array) => {
  let s = ''; const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) s += String.fromCharCode(...bytes.subarray(i, i + chunk));
  return btoa(s);
};

// ---------- ملفات الفواتير ----------
type DocFile = { path: string; etag: string | null; size: number; kind: string; doc: string; date: string; file: string; sent_at: string | null };
// حالة النسخة بين الأجزاء (تُقبل من الجدولة الداخلية فقط)
type Run = { started: string; full: boolean; trigger: string; part: number; sent: number; skipped: string[] };
const PART_BYTES = 10 * 1024 * 1024; // حجم الصور في الرسالة الواحدة
const MAX_PARTS = 40;

function nextPart(pending: DocFile[]): DocFile[] {
  const out: DocFile[] = [];
  let bytes = 0;
  for (const f of pending) {
    if (out.length && bytes + f.size > PART_BYTES) break;
    out.push(f);
    bytes += f.size;
  }
  return out;
}

// eTag في التخزين هو md5 المحتوى، فنتأكد أن الملف نزل سليماً
function intact(bytes: Uint8Array, f: DocFile): boolean {
  const tag = (f.etag ?? '').replace(/"/g, '');
  if (/^[0-9a-f]{32}$/.test(tag)) return createHash('md5').update(bytes).digest('hex') === tag;
  return bytes.length === f.size;
}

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
    // حساب مفعّل عليه رمز التحقق: كلمة السر وحدها لا تكفي هنا أيضاً (supabase/mfa_login.sql)
    const mfa = await fetch(`${Deno.env.get('SUPABASE_URL')}/rest/v1/rpc/mfa_status`, {
      method: 'POST', headers: { apikey: Deno.env.get('SUPABASE_ANON_KEY')!, Authorization: `Bearer ${jwt}`, 'Content-Type': 'application/json' }, body: '{}',
    }).then((r) => r.json()).catch(() => null);
    if (mfa?.ok !== true) return json({ ok: false, error: 'MFA_REQUIRED' }, 403);
    const { data: isAdmin } = await admin.rpc('backup_is_admin', { p_uid: u.user.id });
    if (!isAdmin) return json({ ok: false, error: 'NOT_ALLOWED' }, 403);
    trigger = 'manual';
  }

  const now = new Date();
  const kw = new Date(now.getTime() + 3 * 3600 * 1000); // توقيت الكويت
  const day = kw.toISOString().slice(0, 10);
  const cont = cronOk ? (await req.json().catch(() => ({})))?.run : null;
  const run: Run = cont ?? { started: now.toISOString(), full: trigger === 'manual' || kw.getUTCDay() === 0, trigger, part: 1, sent: 0, skipped: [] };
  const status: Record<string, unknown> = { at: now.toISOString(), trigger: run.trigger, full: run.full, part: run.part };
  let next: Run | null = null;
  try {
    let apiKey = Deno.env.get('RESEND_API_KEY');
    if (!apiKey) apiKey = (await admin.rpc('backup_resend_key')).data ?? undefined;
    if (!apiKey) throw new Error('RESEND_API_KEY_MISSING');

    const { data: admins, error: aErr } = await admin.rpc('backup_admin_emails');
    if (aErr) throw new Error(aErr.message);
    const to: string[] = (admins ?? []).filter(Boolean);
    if (!to.length) throw new Error('NO_ADMIN_EMAIL');

    const { data: list, error: lErr } = await admin.rpc('backup_file_list');
    if (lErr) throw new Error(lErr.message);
    const all = list as DocFile[];
    const started = Date.parse(run.started);
    const pending = all.filter((f) => !run.skipped.includes(f.path)
      && (!f.sent_at || (run.full && Date.parse(f.sent_at) < started)));
    const part = nextPart(pending);

    const packed: DocFile[] = [];
    const entries: { name: string; data: Uint8Array }[] = [];
    for (const f of part) {
      const { data: blob } = await admin.storage.from('invoices').download(f.path);
      const bytes = blob ? new Uint8Array(await blob.arrayBuffer()) : null;
      if (!bytes || !intact(bytes, f)) { run.skipped.push(f.path); continue; }
      entries.push({ name: f.file, data: bytes });
      packed.push(f);
    }
    const left = pending.length - part.length;
    const attachments: { filename: string; content: string }[] = [];
    const suffix = run.part > 1 || left ? `-${run.part}` : '';
    if (entries.length) attachments.push({ filename: `invoices-${day}${suffix}.zip`, content: b64(await zip(entries)) });

    // ملف البيانات مع الجزء الأول فقط
    let dataHtml = '';
    if (run.part === 1) {
      // كل الأوراق جاهزة بعناوين عربية وأسماء بدل الأرقام (backup_sheets في قاعدة البيانات)
      const { data: raw, error: sErr } = await admin.rpc('backup_sheets');
      if (sErr) throw new Error(sErr.message);
      const sheets: Sheet[] = (raw as { name: string; headers: string[]; rows: unknown[][] }[])
        .map((x) => ({ name: x.name, headers: x.headers, rows: x.rows.map((r) => r.map(toCell)) }));
      // فهرس الملفات: يربط كل صورة بالمستند وبمكانها الأصلي في النظام
      sheets.push({ name: 'ملفات الفواتير', headers: ['النوع', 'المستند', 'التاريخ', 'اسم الملف في النسخة', 'المسار في النظام', 'الحجم (بايت)'],
        rows: all.map((f) => [f.kind, f.doc, f.date, f.file, f.path, f.size]) });
      const summary: Cell[][] = sheets.map((x) => [x.name, x.rows.length]);
      sheets.unshift({ name: 'الملخص', headers: ['الورقة', 'عدد السجلات'], rows: [['تاريخ النسخة', day], ...summary] });
      const file = await buildWorkbook(sheets);
      const filename = `backup-${day}.xlsx`;
      const total = summary.reduce((s, r) => s + (typeof r[1] === 'number' ? r[1] : 0), 0);
      attachments.unshift({ filename, content: b64(file) });
      Object.assign(status, { file: filename, bytes: file.length, records: total });
      dataHtml = `<p>مرفق ملف Excel بجميع بيانات النظام بتاريخ <b>${day}</b> (${sheets.length - 1} جدولاً، ${total} سجلاً).</p>
<table style="border-collapse:collapse;font-size:13px">${summary.map((r) => `<tr><td style="border:1px solid #D9CBB0;padding:4px 10px">${xml(r[0])}</td><td style="border:1px solid #D9CBB0;padding:4px 10px;text-align:center">${xml(r[1])}</td></tr>`).join('')}</table>`;
    }

    const filesHtml = `<p>${entries.length
      ? `مرفق ملف مضغوط فيه <b>${entries.length}</b> من صور الفواتير وإثباتات الدفع والملفات (${run.full ? 'نسخة كاملة من كل الملفات' : 'الجديدة منذ آخر نسخة، والنسخة الكاملة تصل كل أحد'}).`
      : 'لا توجد صور فواتير جديدة منذ آخر نسخة.'}${left ? ` بقي ${left} ملفاً تصل في رسالة تالية.` : ''}</p>${run.skipped.length
      ? `<p style="color:#c0392b"><b>تعذّر نسخ ${run.skipped.length} ملفاً:</b><br><span dir="ltr">${run.skipped.map(xml).join('<br>')}</span></p>` : ''}`;

    if (attachments.length) {
      const res = await fetch('https://api.resend.com/emails', {
        method: 'POST',
        headers: { Authorization: `Bearer ${apiKey}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          from: Deno.env.get('BACKUP_FROM') || 'نظام المشتريات والمخازن <onboarding@resend.dev>',
          to,
          subject: `النسخة اليومية من البيانات وصور الفواتير — ${day}${suffix ? ` (جزء ${run.part})` : ''}`,
          html: `<div dir="rtl" style="font-family:Tahoma,Arial,sans-serif;font-size:14px;color:#03234A">
<h2 style="color:#0B3A75;margin:0 0 8px">النسخة اليومية من نظام المشتريات والمخازن</h2>
${filesHtml}${dataHtml}
<p style="color:#777;font-size:12px">رسالة تلقائية — الإنماء والبناء</p></div>`,
          attachments,
        }),
      });
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(`RESEND ${res.status}: ${body?.message ?? JSON.stringify(body)}`);
      status.id = body?.id;
      if (packed.length) {
        const { error: mErr } = await admin.rpc('backup_mark_files', { p_files: packed.map(({ path, etag }) => ({ path, etag })) });
        if (mErr) throw new Error(mErr.message);
      }
    }
    run.sent += packed.length;
    Object.assign(status, { ok: true, to, files: run.sent, files_left: left });
    if (left) {
      if (run.part >= MAX_PARTS) throw new Error('TOO_MANY_PARTS');
      next = { ...run, part: run.part + 1 };
    } else if (run.skipped.length) {
      throw new Error(`FILES_SKIPPED: ${run.skipped.length}`);
    }
  } catch (e) {
    Object.assign(status, { ok: false, error: (e as Error).message });
  }
  // الحالة تُحفظ قبل طلب الجزء التالي حتى لا تُكتب فوق حالته
  await admin.rpc('backup_save_status', { p_value: status });
  if (next) {
    const { error } = await admin.rpc('run_daily_backup', { p_body: { run: next } });
    if (error) {
      Object.assign(status, { ok: false, error: error.message });
      await admin.rpc('backup_save_status', { p_value: status });
    }
  }
  return json(status, status.ok ? 200 : 500);
});
