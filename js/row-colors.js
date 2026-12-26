// =====================================================================
//  ألوان بنود التقارير — لون لكل سطر، ونفس اللون على الشاشة والطباعة و PDF و Excel
//  الترتيب مقصود: كل لون بعيد عن الذي قبله، فلا يتشابه سطران متتاليان
// =====================================================================
const ROW_COLORS = ['#2f6fd0', '#e07b1a', '#12938a', '#d0407f', '#7d9a1e', '#7b4fc9', '#d3a106', '#1c9cc9', '#c9472f', '#2f9a4f', '#b13fb5', '#94683c'];

export const ROW_COLOR_COUNT = ROW_COLORS.length;
export const rowColor = (i) => ROW_COLORS[i % ROW_COLORS.length];

// hex colour mixed with another one: part 1 = all of the first
const mix = (hex, other, part) => `#${[1, 3, 5].map((k) => Math.round(parseInt(hex.slice(k, k + 2), 16) * part + parseInt(other.slice(k, k + 2), 16) * (1 - part)).toString(16).padStart(2, '0')).join('')}`;
export const rowTint = (i) => mix(rowColor(i), '#ffffff', 0.17);   // paper background
export const rowInk = (i) => mix(rowColor(i), '#10203a', 0.55);    // text of the first column

/**
 * Look of each Excel row of a report. Sections in one sheet are written as: blank row, one-cell title, headers, data, total.
 * @returns {Array<number|'title'|'head'|'total'|null>} a number is the colour index; it restarts in every section
 */
export function reportRowLooks(rows, totalLabel) {
  let n = 0; let part = 'data';
  return rows.map((r, i) => {
    if (r.length === 1 && r[0] === '') { part = rows[i + 1]?.length === 1 && rows[i + 2]?.length > 1 ? 'title' : 'notes'; return null; }
    if (part === 'title') { part = 'head'; return 'title'; }
    if (part === 'head') { part = 'data'; n = 0; return 'head'; }
    if (part === 'notes') return null;
    if (r[0] === totalLabel) return 'total';
    n += 1;
    return n - 1;
  });
}
