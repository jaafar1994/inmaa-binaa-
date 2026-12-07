// =====================================================================
//  Read the first sheet of an Excel (.xlsx) or CSV file into rows of cells.
//  No external library: unzips with the browser's DecompressionStream.
// =====================================================================

async function inflateRaw(bytes) {
  const ds = new DecompressionStream('deflate-raw');
  const stream = new Blob([bytes]).stream().pipeThrough(ds);
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

// Minimal ZIP reader (central directory based)
async function unzip(buffer) {
  const bytes = new Uint8Array(buffer);
  const dv = new DataView(buffer);
  let eocd = -1;
  for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 65557); i -= 1) {
    if (dv.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error('NOT_XLSX');
  const count = dv.getUint16(eocd + 10, true);
  let p = dv.getUint32(eocd + 16, true);
  const entries = {};
  const dec = new TextDecoder();
  for (let n = 0; n < count; n += 1) {
    if (dv.getUint32(p, true) !== 0x02014b50) break;
    const method = dv.getUint16(p + 10, true);
    const csize = dv.getUint32(p + 20, true);
    const nameLen = dv.getUint16(p + 28, true);
    const extraLen = dv.getUint16(p + 30, true);
    const commentLen = dv.getUint16(p + 32, true);
    const lho = dv.getUint32(p + 42, true);
    const name = dec.decode(bytes.subarray(p + 46, p + 46 + nameLen)).replace(/\\/g, '/');
    entries[name] = { method, csize, lho };
    p += 46 + nameLen + extraLen + commentLen;
  }
  return async (name) => {
    const e = entries[name] ?? entries[Object.keys(entries).find((k) => k.toLowerCase() === name.toLowerCase())];
    if (!e) return null;
    const start = e.lho + 30 + dv.getUint16(e.lho + 26, true) + dv.getUint16(e.lho + 28, true);
    const data = bytes.subarray(start, start + e.csize);
    const out = e.method === 0 ? data : await inflateRaw(data);
    return dec.decode(out);
  };
}

const parseXml = (text) => new DOMParser().parseFromString(text, 'application/xml');
const byTag = (node, tag) => [...node.getElementsByTagNameNS('*', tag)];
const colIndex = (ref) => {
  const letters = (ref.match(/^[A-Z]+/i) || [''])[0].toUpperCase();
  let n = 0;
  for (const ch of letters) n = n * 26 + (ch.charCodeAt(0) - 64);
  return n - 1;
};

async function readXlsx(buffer) {
  const get = await unzip(buffer);
  // locate the first worksheet through the workbook relationships
  let sheetPath = 'xl/worksheets/sheet1.xml';
  const wb = await get('xl/workbook.xml');
  const rels = await get('xl/_rels/workbook.xml.rels');
  if (wb && rels) {
    const first = byTag(parseXml(wb), 'sheet')[0];
    const rid = first?.getAttribute('r:id') || first?.getAttributeNS('http://schemas.openxmlformats.org/officeDocument/2006/relationships', 'id');
    const rel = byTag(parseXml(rels), 'Relationship').find((r) => r.getAttribute('Id') === rid);
    if (rel) {
      const target = rel.getAttribute('Target');
      sheetPath = target.startsWith('/') ? target.slice(1) : `xl/${target.replace(/^\.\//, '')}`;
    }
  }
  const sheetXml = await get(sheetPath);
  if (!sheetXml) throw new Error('NOT_XLSX');

  const ssXml = await get('xl/sharedStrings.xml');
  const shared = ssXml ? byTag(parseXml(ssXml), 'si').map((si) => byTag(si, 't').map((t) => t.textContent).join('')) : [];

  const rows = [];
  byTag(parseXml(sheetXml), 'row').forEach((rowEl, ri) => {
    const rIdx = Number(rowEl.getAttribute('r') || ri + 1) - 1;
    const row = [];
    let next = 0;
    byTag(rowEl, 'c').forEach((c) => {
      const ref = c.getAttribute('r');
      const ci = ref ? colIndex(ref) : next;
      next = ci + 1;
      const type = c.getAttribute('t');
      const v = byTag(c, 'v')[0]?.textContent;
      let val = null;
      if (type === 's') val = shared[Number(v)] ?? null;
      else if (type === 'inlineStr') val = byTag(c, 't').map((t) => t.textContent).join('');
      else if (type === 'str') val = v ?? null;
      else if (type === 'b') val = v === '1';
      else if (type === 'e') val = null;
      else if (v !== undefined && v !== '') val = Number(v);
      row[ci] = val;
    });
    rows[rIdx] = row;
  });
  return rows.map((r) => (r ? Array.from(r, (v) => (v === undefined ? null : v)) : []));
}

function readCsv(text) {
  text = text.replace(/^﻿/, '');
  const sep = (text.split('\n')[0].match(/;/g) || []).length > (text.split('\n')[0].match(/,/g) || []).length ? ';' : ',';
  const rows = [];
  let row = []; let cell = ''; let q = false;
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (q) {
      if (ch === '"' && text[i + 1] === '"') { cell += '"'; i += 1; } else if (ch === '"') q = false; else cell += ch;
    } else if (ch === '"') q = true;
    else if (ch === sep) { row.push(cell); cell = ''; }
    else if (ch === '\n' || ch === '\r') {
      if (ch === '\r' && text[i + 1] === '\n') i += 1;
      row.push(cell); rows.push(row); row = []; cell = '';
    } else cell += ch;
  }
  if (cell !== '' || row.length) { row.push(cell); rows.push(row); }
  return rows.map((r) => r.map((v) => {
    const s = v.trim();
    return s !== '' && /^-?\d+(\.\d+)?$/.test(s) && !/^0\d/.test(s) ? Number(s) : (s === '' ? null : s);
  }));
}

/** Read the first sheet of a File (.xlsx or .csv) into an array of rows. */
export async function readSpreadsheet(file) {
  const name = file.name.toLowerCase();
  if (name.endsWith('.csv') || name.endsWith('.txt')) return readCsv(await file.text());
  if (name.endsWith('.xls')) throw new Error('OLD_XLS');
  return readXlsx(await file.arrayBuffer());
}

// ---------- header matching ----------
export const normalizeHeader = (s) => String(s ?? '')
  .toLowerCase()
  .replace(/[ً-ْـ]/g, '')          // Arabic diacritics & tatweel
  .replace(/[أإآ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي')
  .replace(/[()\[\]{}:*#._\-\/\\]/g, ' ')
  .replace(/\s+/g, ' ')
  .trim();

/**
 * Find the header row (within the first 15 rows) and map each wanted field to a column.
 * @param rows   rows from readSpreadsheet
 * @param fields { key: [aliases...] }
 * @param required list of keys that must be found to accept a row as the header
 */
export function mapColumns(rows, fields, required) {
  const aliases = Object.fromEntries(Object.entries(fields).map(([k, list]) => [k, list.map(normalizeHeader)]));
  for (let r = 0; r < Math.min(rows.length, 15); r += 1) {
    const heads = (rows[r] || []).map(normalizeHeader);
    const map = {};
    for (const [key, list] of Object.entries(aliases)) {
      const idx = heads.findIndex((h, i) => h && list.includes(h) && !Object.values(map).includes(i));
      if (idx >= 0) map[key] = idx;
    }
    if (required.every((k) => k in map)) return { headerRow: r, map };
  }
  return null;
}
