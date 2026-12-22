// =====================================================================
//  مدينة القسائم المجسّمة — بطاقة لوحة المؤشرات
//  كل قسيمة بناية، وارتفاعها حسب قيمة مشترياتها. قيد التنفيذ = هيكل ورافعة.
//  مكتبة Three.js (js/vendor) تُحمَّل عند فتح لوحة المؤشرات فقط.
// =====================================================================
const THREE_URL = './vendor/three-city.min.js';
const MAX_PLOTS = 47;   // أكثر من ذلك: الأعلى مشترياتٍ فقط
let T = null;

// أرقام شبه عشوائية ثابتة (نفس المدينة في كل مرة)
let seed = 7;
const PLOT_W = 6.65, PLOT_D = 6.4;   // مقاس أرض القسيمة
const rnd = () => { seed = (seed * 16807) % 2147483647; return seed / 2147483647; };

// ---------- أدوات الرسم ----------
let mats = new Map();
const mat = (color, o = {}) => {
  const k = color + JSON.stringify(o);
  if (!mats.has(k)) mats.set(k, new T.MeshStandardMaterial({ color, roughness: 0.75, ...o }));
  return mats.get(k);
};
const asMat = (m) => (m?.isMaterial ? m : mat(m));
function put(p, geo, m, x, y, z) {
  const o = new T.Mesh(geo, Array.isArray(m) ? m : asMat(m));
  o.position.set(x, y, z);
  p.add(o);
  return o;
}
const box = (p, w, h, d, x, y, z, m) => put(p, new T.BoxGeometry(w, h, d), m, x, y + h / 2, z);
const cyl = (p, r1, r2, h, x, y, z, m, seg = 14) => put(p, new T.CylinderGeometry(r1, r2, h, seg), m, x, y + h / 2, z);
const ball = (p, r, x, y, z, m, seg = 18) => put(p, new T.SphereGeometry(r, seg, Math.round(seg * 0.7)), m, x, y, z);

// دمج كل القطع التي لها نفس المادة في شكل واحد (رسم أسرع بكثير)
function merged(group) {
  const out = new T.Group();
  group.updateMatrixWorld(true);
  const by = new Map();
  group.traverse((o) => {
    if (!o.isMesh) return;
    const g = (o.geometry.index ? o.geometry.toNonIndexed() : o.geometry.clone()).applyMatrix4(o.matrixWorld);
    const list = Array.isArray(o.material) ? o.geometry.groups.map((r) => [o.material[r.materialIndex], r.start, r.count]) : [[o.material, 0, g.attributes.position.count]];
    list.forEach(([m, s, c]) => { if (!by.has(m)) by.set(m, []); by.get(m).push([g, s, c]); });
    o.geometry.dispose();
  });
  by.forEach((parts, m) => {
    const geo = new T.BufferGeometry();
    for (const [name, size] of [['position', 3], ['normal', 3], ['uv', 2]]) {
      const a = new Float32Array(parts.reduce((s, x) => s + x[2], 0) * size);
      let off = 0;
      parts.forEach(([g, s, c]) => { a.set(g.attributes[name].array.subarray(s * size, (s + c) * size), off); off += c * size; });
      geo.setAttribute(name, new T.BufferAttribute(a, size));
    }
    const mesh = new T.Mesh(geo, m);
    mesh.castShadow = !m.transparent;
    mesh.receiveShadow = true;
    out.add(mesh);
  });
  return out;
}

let glowTex = null;
function glow(p, x, y, z, size, color = 0xffcd82, opacity = 0.7) {
  if (!glowTex) {
    const c = document.createElement('canvas'); c.width = c.height = 64;
    const g = c.getContext('2d'), q = g.createRadialGradient(32, 32, 0, 32, 32, 32);
    q.addColorStop(0, 'rgba(255,255,255,1)'); q.addColorStop(0.3, 'rgba(255,255,255,.3)'); q.addColorStop(1, 'rgba(255,255,255,0)');
    g.fillStyle = q; g.fillRect(0, 0, 64, 64);
    glowTex = new T.CanvasTexture(c);
  }
  const s = new T.Sprite(new T.SpriteMaterial({ map: glowTex, color, opacity, blending: T.AdditiveBlending, depthWrite: false, transparent: true }));
  s.scale.setScalar(size); s.position.set(x, y, z); p.add(s);
}

// ---------- عناصر المدينة ----------
function palm(p, x, z, h = 1.6) {
  const g = new T.Group(); g.position.set(x, 0.1, z); g.rotation.y = rnd() * 6; p.add(g);
  cyl(g, 0.05, 0.09, h, 0, 0, 0, 0x8a6a45, 6);
  const leaf = new T.Shape(); leaf.moveTo(0, 0); leaf.quadraticCurveTo(0.4, 0.17, 0.95, 0); leaf.quadraticCurveTo(0.4, -0.17, 0, 0);
  for (let i = 0; i < 11; i++) {
    const lg = new T.ShapeGeometry(leaf, 4), a = lg.attributes.position;
    for (let j = 0; j < a.count; j++) { const X = a.getX(j); a.setZ(j, 0.25 * X - 0.62 * X * X - Math.abs(a.getY(j)) * 0.5); }
    lg.computeVertexNormals();
    const q = new T.Group(); q.rotation.y = (i / 11) * Math.PI * 2; q.position.y = h + (i % 3) * 0.05; q.scale.setScalar(0.8 + (i % 3) * 0.12);
    put(q, lg, mat(i % 2 ? 0x3f7d43 : 0x54934d, { side: T.DoubleSide }), 0, 0, 0).rotation.x = -Math.PI / 2;
    g.add(q);
  }
}
function tree(p, x, z, r = 0.5) {
  cyl(p, 0.05, 0.07, 0.6, x, 0.1, z, 0x7a5c3d, 6);
  for (let i = 0; i < 6; i++) { const q = i * 2.1, k = i ? 0.5 : 0; ball(p, r * (i ? 0.62 : 0.85), x + Math.cos(q) * r * k, 0.65 + r * 0.7 + (i % 3 - 1) * r * 0.32, z + Math.sin(q) * r * k, [0x4c7a3d, 0x5a8a47, 0x41703a][i % 3], 9); }
}
function lamp(p, x, z, night) {
  cyl(p, 0.03, 0.045, 1.6, x, 0, z, 0x4a5668, 6);
  box(p, 0.05, 0.05, 0.45, x, 1.58, z + 0.2, 0x4a5668);
  ball(p, 0.07, x, 1.56, z + 0.42, mat(0xfff0cc, { emissive: 0xffc977, emissiveIntensity: night ? 5 : 0 }), 8);
}
function towers(p, x, z, k, night) {
  const g = new T.Group(); g.position.set(x, 0.1, z); g.scale.setScalar(k); p.add(g);
  const cream = mat(0xf0e8d6, { roughness: 0.5 });
  const c = document.createElement('canvas'); c.width = 512; c.height = 256;
  const q = c.getContext('2d'); q.fillStyle = '#2f86ad'; q.fillRect(0, 0, 512, 256);
  for (let i = 0; i < 32; i++) for (let j = 0; j < 16; j++) {
    q.fillStyle = ['#58c4dd', '#2b6fae', '#7fd9e4', '#3f94c4'][(i * 3 + j * 5) % 4];
    q.beginPath(); q.arc(i * 16 + (j % 2) * 8, j * 16 + 8, 6, 0, 7); q.fill();
  }
  const tx = new T.CanvasTexture(c); tx.colorSpace = T.SRGBColorSpace;
  const disc = new T.MeshStandardMaterial({ map: tx, roughness: 0.3, metalness: 0.2, ...(night ? { emissive: 0x2a8ab8, emissiveIntensity: 0.6, emissiveMap: tx } : {}) });
  cyl(g, 0.06, 0.55, 9.4, 0, 0, 0, cream); cyl(g, 0.01, 0.05, 1.6, 0, 9.4, 0, cream);
  ball(g, 1.25, 0, 4.2, 0, disc, 28); ball(g, 0.66, 0, 6.5, 0, disc, 24);
  cyl(g, 0.05, 0.45, 7.6, 2.3, 0, 0.6, cream); ball(g, 1, 2.3, 3.4, 0.6, disc, 26);
  cyl(g, 0.04, 0.36, 6.2, -1.9, 0, 0.8, cream);
  cyl(g, 2.9, 3.1, 0.25, 0.2, 0, 0.4, 0xd8ccb2, 40);
}
function car(color, night) {
  const g = new T.Group(), paint = mat(color, { roughness: 0.3, metalness: 0.2 });
  box(g, 1.15, 0.24, 0.52, 0, 0.1, 0, paint); box(g, 0.62, 0.2, 0.46, -0.04, 0.33, 0, mat(0x22334a, { roughness: 0.2 })); box(g, 0.5, 0.03, 0.42, -0.04, 0.53, 0, paint);
  for (const a of [-0.36, 0.36]) for (const b of [-0.25, 0.25]) put(g, new T.CylinderGeometry(0.12, 0.12, 0.08, 10), 0x1b1f26, a, 0.12, b).rotation.x = Math.PI / 2;
  for (const b of [-0.17, 0.17]) {
    box(g, 0.03, 0.07, 0.1, 0.58, 0.18, b, mat(0xfff3d6, { emissive: 0xffe2a8, emissiveIntensity: night ? 6 : 0.2 }));
    box(g, 0.03, 0.06, 0.1, -0.58, 0.18, b, mat(0xd01525, { emissive: 0xff1020, emissiveIntensity: night ? 3 : 0.1 }));
  }
  return g;
}
const PARKED = [0xf2f2ef, 0x9a1f2a, 0x24272d, 0xb9bec4, 0x23456f, 0x6b6f75, 0xd9d2c0, 0x3b4a3f];
function truck(night) {
  const g = new T.Group(), navy = mat(0x0b4a9a, { roughness: 0.35 }), glass = mat(0x16304f, { roughness: 0.15 }), white = 0xf6f3ea;
  box(g, 2.9, 0.12, 0.56, -0.07, 0.3, 0, 0x2a3240);
  box(g, 0.8, 0.74, 0.92, 1.05, 0.35, 0, navy); box(g, 0.6, 0.44, 0.86, 1, 1.02, 0, navy); box(g, 0.04, 0.3, 0.72, 1.31, 1.07, 0, glass); box(g, 0.35, 0.26, 0.89, 1.05, 1.09, 0, glass);
  for (const b of [-0.34, 0.34]) box(g, 0.04, 0.11, 0.16, 1.46, 0.66, b, mat(0xfffbe8, { emissive: 0xffe9b0, emissiveIntensity: night ? 6 : 0.6 }));
  box(g, 1.95, 0.08, 1, -0.5, 0.42, 0, white);
  for (const b of [-0.47, 0.47]) { box(g, 1.95, 0.32, 0.05, -0.5, 0.5, b, white); box(g, 1.85, 0.07, 0.02, -0.5, 0.63, b + Math.sign(b) * 0.03, 0xce1126); }
  for (let l = 0; l < 3; l++) for (let i = 0; i < 2; i++) for (let j = 0; j < 2; j++) box(g, 0.4, 0.17, 0.4, -1.15 + i * 0.42, 0.52 + l * 0.17, -0.21 + j * 0.42, (l + i + j) % 2 ? 0xd9cdb4 : 0xcabd9f);
  for (let l = 0; l < 3; l++) for (let j = 0; j < 3; j++) box(g, 0.5, 0.15, 0.26, 0.05, 0.52 + l * 0.15, -0.28 + j * 0.28, (l + j) % 2 ? 0xb5613c : 0xc47148);
  for (const a of [0.95, -0.67, -1.13]) for (const b of [-0.4, 0.4]) put(g, new T.CylinderGeometry(0.23, 0.23, 0.17, 14), 0x1b1f26, a, 0.23, b).rotation.x = Math.PI / 2;
  return g;
}

const W = 4.7, D = 4.5, BAY = 0.62, FLOOR = 0.62, GRID = 8;

// لون واقعي لكل قسيمة (حجر، طابوق، رخام، كلادينج، زجاج…) بدون تكرار، وثابت حسب ترتيب إضافتها
const COLORS = ['#d9c3a0', '#8f3f2e', '#5e7f96', '#f1ece0', '#6f7a52', '#3f4650', '#c98a5a', '#2f5d62', '#a39d92', '#6e4a34', '#a9bccb', '#d6a23e',
  '#553a4a', '#2f8f8a', '#c4654a', '#24406b', '#b98d9c', '#77736f', '#3e6b4b', '#ad8f6a', '#6d2430', '#7fa6a8', '#e8cf8a', '#3a2c25',
  '#d3a79c', '#4f6fa0', '#a3a05f', '#95d189', '#a14f6a', '#5d4a86', '#b5713a', '#9a93b0', '#28402f', '#4e8433', '#66727f', '#c2b04a',
  '#7d93b8', '#8c6a72', '#bfd0b8', '#5b5a3c', '#e0a98a', '#336a8f', '#8fae5a', '#702f1c', '#cfc6e0', '#5f9a78', '#9b62a7', '#101c2c'];
const plotColor = (k) => (k < COLORS.length ? COLORS[k] : `hsl(${Math.round((k * 137.508) % 360)},28%,${48 + (k % 3) * 10}%)`);
const shade = (c, k) => { const q = new T.Color(c); return `#${(k < 0 ? q.lerp(new T.Color(0x000000), -k) : q.lerp(new T.Color(0xffffff), k)).getHexString()}`; };

const canvasOf = (w, h) => { const c = document.createElement('canvas'); c.width = w; c.height = h; return [c, c.getContext('2d')]; };
const texOf = (c) => { const t = new T.CanvasTexture(c); t.colorSpace = T.SRGBColorSpace; t.wrapS = t.wrapT = T.RepeatWrapping; t.anisotropy = 8; return t; };
// حبيبات خفيفة تعطي ملمس الحجر والأسفلت
function grain(q, w, h, n, a) {
  for (let i = 0; i < n; i++) { q.fillStyle = rnd() < 0.5 ? `rgba(0,0,0,${a * rnd()})` : `rgba(255,255,255,${a * rnd()})`; const z = 1 + rnd() * 2.2; q.fillRect(rnd() * w, rnd() * h, z, z); }
}
const textured = new Map();
function ground3d(kind, color) {   // مادة أرض: أسفلت أو رصيف أو رمل أو سطح
  const key = kind + color;
  if (textured.has(key)) return textured.get(key);
  const [c, q] = canvasOf(256, 256);
  q.fillStyle = color; q.fillRect(0, 0, 256, 256);
  if (kind === 'pave') { q.strokeStyle = 'rgba(60,45,25,.2)'; q.lineWidth = 1.5; for (let i = 0; i <= 256; i += 32) { q.beginPath(); q.moveTo(i, 0); q.lineTo(i, 256); q.moveTo(0, i); q.lineTo(256, i); q.stroke(); } }
  if (kind === 'road') for (let i = 0; i < 5; i++) { q.fillStyle = `rgba(0,0,0,${0.03 + rnd() * 0.05})`; q.beginPath(); q.ellipse(rnd() * 256, rnd() * 256, 20 + rnd() * 50, 8 + rnd() * 18, rnd() * 3, 0, 7); q.fill(); }
  grain(q, 256, 256, 2600, kind === 'road' ? 0.13 : 0.08);
  const m = new T.MeshStandardMaterial({ map: texOf(c), roughness: 0.95 });
  textured.set(key, m);
  return m;
}
// صندوق تتكرر خامته حسب مقاسه الحقيقي
function slab(p, w, h, d, x, y, z, m, tile = 4) {
  const o = box(p, w, h, d, x, y, z, m), n = o.geometry.attributes.normal, u = o.geometry.attributes.uv;
  for (let i = 0; i < u.count; i++) { const ax = Math.abs(n.getX(i)), ay = Math.abs(n.getY(i)); u.setXY(i, (u.getX(i) * (ax > 0.5 ? d : w)) / tile, (u.getY(i) * (ay > 0.5 ? d : h)) / tile); }
  return o;
}

// ---------- الواجهات ----------
// كل نوع يرسم 8×8 وحدات (نافذة لكل وحدة) ثم تتكرر على البناية
const STYLES = ['flats', 'glass', 'brick', 'bands', 'fins', 'stone', 'mixed'];
function facade(style, color, night, S) {
  const N = GRID * S, [c, q] = canvasOf(N, N), [e, u] = night ? canvasOf(N, N) : [null, null];
  const k = S / 64;
  q.fillStyle = color; q.fillRect(0, 0, N, N);
  if (style === 'brick') {
    for (let y = 0, j = 0; y < N; y += 4 * k, j++) {
      q.fillStyle = 'rgba(255,240,220,.2)'; q.fillRect(0, y, N, k * 0.8);
      for (let x = (j % 2) * 5 * k; x < N; x += 10 * k) { q.fillRect(x, y, k * 0.8, 4 * k); if (rnd() < 0.3) { q.fillStyle = `rgba(0,0,0,${rnd() * 0.16})`; q.fillRect(x, y, 10 * k, 4 * k); q.fillStyle = 'rgba(255,240,220,.2)'; } }
    }
  } else if (style === 'stone') {
    q.strokeStyle = 'rgba(0,0,0,.16)'; q.lineWidth = k;
    for (let y = 0, j = 0; y < N; y += 16 * k, j++) { q.beginPath(); q.moveTo(0, y); q.lineTo(N, y); q.stroke(); for (let x = (j % 2) * 16 * k; x < N; x += 32 * k) { q.beginPath(); q.moveTo(x, y); q.lineTo(x, y + 16 * k); q.stroke(); if (rnd() < 0.35) { q.fillStyle = `rgba(${rnd() < 0.5 ? '0,0,0' : '255,255,255'},${rnd() * 0.1})`; q.fillRect(x, y, 32 * k, 16 * k); } } }
  } else if (style === 'mixed') {
    q.strokeStyle = 'rgba(0,0,0,.22)'; q.lineWidth = k; for (let i = 0; i <= GRID; i++) { q.beginPath(); q.moveTo(i * S, 0); q.lineTo(i * S, N); q.moveTo(0, i * S); q.lineTo(N, i * S); q.stroke(); }
  }
  grain(q, N, N, 2200, 0.07);
  if (u) { u.fillStyle = '#000'; u.fillRect(0, 0, N, N); }
  const pane = (x, y, w, h, { frame = 'rgba(30,34,40,.9)', split = true, tint = 0, arch = false } = {}) => {
    x *= k; y *= k; w *= k; h *= k;
    const path = (g, o) => { const r = w / 2 + o; g.beginPath(); if (arch) { g.moveTo(x - o, y + h + o); g.lineTo(x - o, y + r - o); g.arc(x + w / 2, y + w / 2, r, Math.PI, 0); g.lineTo(x + w + o, y + h + o); } else g.rect(x - o, y - o, w + 2 * o, h + 2 * o); g.closePath(); };
    q.fillStyle = frame; path(q, 2 * k); q.fill();
    const t = rnd(), gr = q.createLinearGradient(x, y, x + w * 0.5, y + h);
    const deep = 26 + t * 26, sky = 118 + t * 60;
    gr.addColorStop(0, `rgb(${sky - 20 + tint},${sky + 14},${sky + 36})`); gr.addColorStop(0.5, `rgb(${deep + 30},${deep + 52},${deep + 72})`); gr.addColorStop(1, `rgb(${deep - 6},${deep + 8},${deep + 22})`);
    q.save(); path(q, 0); q.clip(); q.fillStyle = gr; q.fillRect(x, y, w, h);
    if (rnd() < 0.3) { q.fillStyle = `rgba(236,226,206,${0.35 + rnd() * 0.35})`; const s = 0.25 + rnd() * 0.4; if (rnd() < 0.5) q.fillRect(x, y, w, h * s); else { q.fillRect(x, y, w * s * 0.6, h); q.fillRect(x + w * (1 - s * 0.6), y, w * s * 0.6, h); } }
    if (split) { q.fillStyle = frame; q.fillRect(x + w / 2 - k * 0.7, y, 1.4 * k, h); }
    q.fillStyle = 'rgba(0,0,0,.35)'; q.fillRect(x, y, w, 2.5 * k);
    q.restore();
    if (u && rnd() < 0.42) { u.save(); path(u, 0); u.clip(); u.fillStyle = ['#ffcf87', '#ffdca6', '#ffbe68', '#dbe8ff'][Math.floor(rnd() * 3.3)]; u.globalAlpha = 0.35 + rnd() * 0.6; u.fillRect(x, y, w, h); u.restore(); }
  };
  const trim = shade(color, new T.Color(color).getHSL({}).l > 0.55 ? -0.45 : 0.62);
  for (let i = 0; i < GRID; i++) for (let j = 0; j < GRID; j++) {
    const X = i * 64, Y = j * 64;
    if (style === 'flats') {
      pane(X + (i % 3 === 1 ? 8 : 16), Y + 12, i % 3 === 1 ? 48 : 32, i % 3 === 1 ? 44 : 34);
      q.fillStyle = 'rgba(255,255,255,.4)'; q.fillRect((X + 12) * k, (Y + (i % 3 === 1 ? 58 : 49)) * k, 40 * k, 3 * k);
    } else if (style === 'glass') {
      pane(X + 2, Y + 14, 60, 48, { frame: shade(color, -0.3), split: true, tint: 6 });
      q.fillStyle = color; q.fillRect(X * k, Y * k, 64 * k, 13 * k); q.fillStyle = 'rgba(255,255,255,.18)'; q.fillRect(X * k, Y * k, 64 * k, 2 * k);
    } else if (style === 'brick') {
      pane(X + 19, Y + 9, 26, 44, { frame: trim, arch: true });
      q.fillStyle = trim; q.fillRect((X + 14) * k, (Y + 54) * k, 36 * k, 4 * k);
    } else if (style === 'bands') {
      pane(X, Y + 20, 64, 28, { split: true }); q.fillStyle = 'rgba(0,0,0,.18)'; q.fillRect(X * k, (Y + 50) * k, 64 * k, 2 * k);
    } else if (style === 'fins') {
      pane(X + 13, Y + 3, 38, 56, { split: false, frame: shade(color, -0.45) });
    } else if (style === 'stone') {
      if (i % 4 === 3) {   // مشربية
        q.fillStyle = shade(color, -0.5); q.fillRect((X + 14) * k, (Y + 6) * k, 36 * k, 50 * k); q.strokeStyle = shade(color, 0.1); q.lineWidth = 2 * k;
        q.save(); q.beginPath(); q.rect((X + 14) * k, (Y + 6) * k, 36 * k, 50 * k); q.clip(); for (let d = -60; d < 100; d += 9) { q.beginPath(); q.moveTo((X + d) * k, Y * k); q.lineTo((X + d + 60) * k, (Y + 60) * k); q.moveTo((X + d + 60) * k, Y * k); q.lineTo((X + d) * k, (Y + 60) * k); q.stroke(); } q.restore();
      } else { q.fillStyle = 'rgba(0,0,0,.25)'; q.fillRect((X + 15) * k, (Y + 9) * k, 34 * k, 42 * k); pane(X + 19, Y + 14, 28, 36); }
    } else if ((i * 3 + j * 5) % 7 < 5) pane(X + 5, Y + 6, (i + j) % 3 ? 54 : 26, 52, { split: (i + j) % 2 === 0 });
    else { q.fillStyle = shade(color, -0.22); q.fillRect((X + 2) * k, (Y + 2) * k, 60 * k, 60 * k); }
  }
  const glassy = style === 'glass';
  return new T.MeshStandardMaterial({ map: texOf(c), roughness: glassy ? 0.22 : 0.72, metalness: glassy ? 0.35 : 0.02, ...(e ? { emissive: 0xffffff, emissiveMap: texOf(e), emissiveIntensity: 1.4 } : {}) });
}
// كتلة بناء بواجهة: عدد النوافذ يناسب المقاس
function volume(p, w, h, d, x, y, z, face, roof) {
  const n = Math.max(1, Math.round(h / FLOOR)), o = put(p, new T.BoxGeometry(w, h, d), [face, face, roof, roof, face, face], x, y + h / 2, z);
  const nr = o.geometry.attributes.normal, uv = o.geometry.attributes.uv;
  for (let i = 0; i < uv.count; i++) if (Math.abs(nr.getY(i)) < 0.5) uv.setXY(i, (uv.getX(i) * Math.max(1, Math.round((Math.abs(nr.getX(i)) > 0.5 ? d : w) / BAY))) / GRID, (uv.getY(i) * n) / GRID);
  return n;
}
function roofTop(g, w, d, x, y, z, clad, k) {
  for (const [a, b, dx, dz] of [[w + 0.06, 0.1, 0, d / 2], [w + 0.06, 0.1, 0, -d / 2], [0.1, d, w / 2, 0], [0.1, d, -w / 2, 0]]) box(g, a, 0.26, b, x + dx, y, z + dz, clad);
  const s = k % 2 ? 1 : -1;
  box(g, w * 0.3, 0.5, d * 0.3, x - s * w * 0.2, y, z - d * 0.18, 0xd8d3c8);
  box(g, 0.24, 0.36, 0.03, x - s * w * 0.2, y, z - d * 0.18 + d * 0.15 + 0.01, 0x5a5f66);
  for (let i = 0; i < 2 + (k % 2); i++) cyl(g, 0.17, 0.17, 0.34, x + s * (w * 0.12 + i * 0.4), y + 0.08, z - d * 0.27, 0xf2f3f1, 12);
  for (let i = 0; i < 4; i++) { const ax = x + s * w * 0.28 - i * s * 0.42; box(g, 0.3, 0.2, 0.26, ax, y + 0.05, z + d * 0.18, 0xc9ced2); cyl(g, 0.09, 0.09, 0.02, ax, y + 0.25, z + d * 0.18, 0x4b5157, 10); }
  if (k % 3 === 0) { cyl(g, 0.012, 0.018, 1.1, x + s * w * 0.36, y, z - d * 0.36, 0x9aa1a8, 5); put(g, new T.SphereGeometry(0.2, 12, 6, 0, Math.PI * 2, 0, Math.PI / 2.6), 0xe6e8ea, x + s * w * 0.05, y + 0.28, z + d * 0.34).rotation.x = 1; }
}

// بناية مكتملة: 7 طرز معمارية، وارتفاعها حسب المشتريات
function building(h, k, night, S) {
  const g = new T.Group(), color = plotColor(k), style = STYLES[k % STYLES.length], face = facade(style, color, night, S), roof = ground3d('roof', '#cfc8ba');
  const dark = shade(color, -0.4), light = shade(color, 0.45), base = 0.72, H = h - base, Y0 = base;
  const w = W - [0, 0.5, 0.2, 0, 0.4, 0, 0][k % 7], d = D - [0.1, 0.4, 0.3, 0.2, 0.3, 0, 0.2][k % 7];
  const lobby = mat(0x1d2c3a, { roughness: 0.15, metalness: 0.4, emissive: night ? 0xffc980 : 0, emissiveIntensity: night ? 0.55 : 0 });
  // الدور الأرضي: محلات ومدخل
  box(g, w - 0.16, base, d - 0.16, 0, 0, 0, lobby);
  for (let i = 0; i <= 5; i++) for (const s of [-1, 1]) { box(g, 0.13, base, 0.13, (i / 5 - 0.5) * (w - 0.12), 0, s * (d / 2 - 0.06), dark); box(g, 0.13, base, 0.13, s * (w / 2 - 0.06), 0, (i / 5 - 0.5) * (d - 0.12), dark); }
  box(g, w + 0.08, 0.12, d + 0.08, 0, base - 0.1, 0, light);
  box(g, 1.1, 0.06, 0.6, 0, 0.56, d / 2 + 0.26, dark); box(g, 0.5, 0.5, 0.04, 0, 0, d / 2 - 0.05, 0x8c9aa6);
  const top = (vw, vd, x, y, z) => roofTop(g, vw, vd, x, y, z, shade(color, 0.12), k);
  if (style === 'stone' && H > 3) {   // متدرّجة
    const h1 = Math.round((H * 0.62) / FLOOR) * FLOOR, w2 = w * 0.74, d2 = d * 0.74;
    volume(g, w, h1, d, 0, Y0, 0, face, roof); box(g, w + 0.16, 0.14, d + 0.16, 0, Y0 + h1 - 0.05, 0, light);
    volume(g, w2, H - h1, d2, 0, Y0 + h1, -0.1, face, roof); box(g, w2 + 0.14, 0.12, d2 + 0.14, 0, Y0 + H - 0.05, -0.1, light); top(w2, d2, 0, Y0 + H, -0.1);
  } else if (style === 'mixed') {   // كتلتان بارتفاعين
    const wa = w * 0.56, wb = w - wa, hb = Math.max(FLOOR * 2, Math.round((H * 0.76) / FLOOR) * FLOOR);
    volume(g, wa, H, d, -w / 2 + wa / 2, Y0, 0, face, roof); volume(g, wb, Math.min(hb, H - 0.2), d - 0.5, w / 2 - wb / 2, Y0, -0.2, face, roof);
    box(g, 0.14, H + 0.35, d + 0.12, -w / 2 + wa, Y0, 0, light); top(wa, d, -w / 2 + wa / 2, Y0 + H, 0);
  } else {
    const n = volume(g, w, H, d, 0, Y0, 0, face, roof), fh = H / n;
    if (style === 'flats') {   // شرفات بزجاج
      const rail = mat(0xa9c6d4, { transparent: true, opacity: 0.5, roughness: 0.1 });
      for (let j = 1; j < n; j++) for (const s of [-1, 1]) {
        const y = Y0 + j * fh - 0.03;
        box(g, 1.15, 0.06, 0.42, s * w * 0.29, y, d / 2 + 0.2, light); box(g, 1.15, 0.2, 0.025, s * w * 0.29, y + 0.06, d / 2 + 0.4, rail);
        if (j % 2 === 0) { box(g, 0.4, 0.06, 1.1, s * (w / 2 + 0.19), y, 0.2, light); box(g, 0.025, 0.2, 1.1, s * (w / 2 + 0.38), y + 0.06, 0.2, rail); }
      }
      box(g, 0.5, H + 0.7, 0.1, 0, Y0, d / 2 + 0.03, dark);
    } else if (style === 'glass') {   // واجهة زجاجية بزوايا معدنية
      const steel = mat(light, { roughness: 0.3, metalness: 0.5 });
      for (const a of [-1, 1]) for (const b of [-1, 1]) box(g, 0.12, H + 0.3, 0.12, a * w / 2, Y0, b * d / 2, steel);
      if (H > 5) { volume(g, w * 0.72, 0.7, d * 0.72, 0, Y0 + H, 0, face, roof); box(g, w * 0.72 + 0.1, 0.06, d * 0.72 + 0.1, 0, Y0 + H + 0.68, 0, light); cyl(g, 0.02, 0.05, 1.5, 0, Y0 + H + 0.7, 0, steel, 6); }
    } else if (style === 'brick') { box(g, w + 0.22, 0.16, d + 0.22, 0, Y0 + H - 0.08, 0, light); box(g, w + 0.1, 0.08, d + 0.1, 0, Y0 + fh, 0, light); }
    else if (style === 'bands') {   // زاوية دائرية زجاجية
      const gl = mat(0x35566f, { roughness: 0.12, metalness: 0.5, emissive: night ? 0xffc27a : 0, emissiveIntensity: night ? 0.25 : 0 });
      cyl(g, 0.72, 0.72, H, w / 2 - 0.28, Y0, d / 2 - 0.28, gl, 24);
      for (let j = 0; j <= n; j++) { cyl(g, 0.76, 0.76, 0.16, w / 2 - 0.28, Y0 + Math.min(H - 0.1, j * fh), d / 2 - 0.28, light, 24); }
    } else if (style === 'fins') {
      const c = Math.round(w / BAY), c2 = Math.round(d / BAY);
      for (let i = 0; i <= c; i++) for (const s of [-1, 1]) box(g, 0.07, H + 0.25, 0.16, (i / c - 0.5) * w, Y0, s * (d / 2 + 0.06), light);
      for (let i = 0; i <= c2; i++) for (const s of [-1, 1]) box(g, 0.16, H + 0.25, 0.07, s * (w / 2 + 0.06), Y0, (i / c2 - 0.5) * d, light);
    }
    if (style !== 'glass' || H <= 5) top(w, d, 0, Y0 + H, 0);
  }
  return g;
}

// قسيمة تحت الإنشاء: هيكل خرساني وطابوق وسقالات، وشبك الحماية والسور بلون القسيمة
function site(h, crane, k) {
  const g = new T.Group(), color = plotColor(k), w = W - 0.5, d = D - 0.6, n = Math.max(3, Math.round(h / 0.78)), fh = h / n;
  const con = ground3d('roof', '#a9a59c'), block = ground3d('pave', '#b9b2a4'), pole = mat(0x8d949b, { metalness: 0.5, roughness: 0.4 }), wood = 0xa8824f;
  for (let i = 0; i <= n; i++) slab(g, w, 0.13, d, 0, i * fh, 0, con);
  for (let i = 0; i < n; i++) for (const a of [-0.46, -0.15, 0.15, 0.46]) for (const b of [-0.45, 0, 0.45]) box(g, 0.17, fh, 0.17, a * w, i * fh, b * d, con);
  box(g, 0.9, h + 0.7, 0.9, -w * 0.15, 0, -d * 0.1, con);   // بيت الدرج
  for (let i = 0; i < n - 1; i++) {   // جدران طابوق غير مكتملة
    slab(g, w * 0.29, fh - 0.13, 0.1, -w * 0.3, i * fh + 0.13, d * 0.45, block, 1.6);
    if (i < n - 2) slab(g, w * 0.28, (fh - 0.13) * (i % 2 ? 0.55 : 1), 0.1, 0, i * fh + 0.13, d * 0.45, block, 1.6);
    slab(g, 0.1, fh - 0.13, d * 0.42, -w * 0.46, i * fh + 0.13, -d * 0.22, block, 1.6);
  }
  for (const a of [-0.46, -0.15, 0.15, 0.46]) for (const b of [-0.45, 0, 0.45]) for (let q = 0; q < 3; q++) cyl(g, 0.012, 0.012, 0.5, a * w + (q - 1) * 0.05, h + 0.1, b * d + (q % 2) * 0.05, 0x6e4634, 4);
  // سقالات في الأمام
  const sz = d / 2 + 0.3;
  for (let i = 0; i <= 5; i++) for (const z of [sz, sz - 0.24]) cyl(g, 0.016, 0.016, h + 0.4, (i / 5 - 0.5) * w, 0, z, pole, 4);
  for (let j = 1; j <= n; j++) { box(g, w, 0.03, 0.26, 0, j * fh - 0.1, sz - 0.12, wood); box(g, w, 0.02, 0.02, 0, j * fh + 0.18, sz, pole); }
  // شبك الحماية
  const net = mat(color, { transparent: true, opacity: 0.82, side: T.DoubleSide, roughness: 0.95 });
  box(g, 0.03, h * 0.92, d + 0.1, w / 2 + 0.12, h * 0.06, 0, net); box(g, w * 0.36, h * 0.62, 0.02, w * 0.31, h * 0.3, sz + 0.04, net);
  // السور ومواد البناء
  const fw = PLOT_W - 0.7, fd = PLOT_D - 0.5;
  for (const [a, b, x, z] of [[fw * 0.36, 0.06, -fw * 0.32, fd / 2], [fw * 0.36, 0.06, fw * 0.32, fd / 2], [fw, 0.06, 0, -fd / 2], [0.06, fd, fw / 2, 0], [0.06, fd, -fw / 2, 0]]) { box(g, a, 0.5, b, x, 0, z + 0.3, color); box(g, a + 0.02, 0.05, b + 0.02, x, 0.48, z + 0.3, 0xf2f2ee); }
  cyl(g, 0.02, 0.62, 0.45, -2.5, 0, 2.6, 0xd9bd85, 14); cyl(g, 0.02, 0.45, 0.34, -1.7, 0, 2.85, 0x9c978d, 12);
  for (let i = 0; i < 3; i++) for (let j = 0; j < 2; j++) box(g, 0.42, 0.17, 0.3, 2.1 + j * 0.45, i * 0.18, 2.75, i % 2 ? 0xb9b2a4 : 0xaaa396);
  if (crane) {
    const x = -w / 2 - 0.35, ch = h + 3, Y = 0xd99a1c, z = -0.6;
    for (const a of [-0.11, 0.11]) for (const b of [-0.11, 0.11]) box(g, 0.04, ch, 0.04, x + a, 0, z + b, Y);
    for (let i = 0; i < ch / 0.34; i++) { box(g, 0.32, 0.024, 0.024, x, i * 0.34, z + 0.11, Y).rotation.z = i % 2 ? 0.75 : -0.75; box(g, 0.024, 0.024, 0.32, x + 0.11, i * 0.34, z, Y).rotation.x = i % 2 ? 0.75 : -0.75; }
    box(g, 0.32, 0.36, 0.34, x + 0.05, ch, z + 0.2, 0xf1f0ea); box(g, 0.05, 0.9, 0.05, x, ch, z, Y);
    for (const b of [-0.08, 0.08]) box(g, 5.2, 0.035, 0.035, x + 1.5, ch + 0.36, z + b, Y);
    box(g, 5.2, 0.035, 0.035, x + 1.5, ch + 0.62, z, Y);
    for (let i = 0; i < 17; i++) box(g, 0.024, 0.33, 0.024, x - 1 + i * 0.3, ch + 0.33, z, Y).rotation.z = i % 2 ? 0.55 : -0.55;
    box(g, 0.5, 0.42, 0.34, x - 0.95, ch + 0.06, z, 0x83878c);
    box(g, 0.018, 1.7, 0.018, x + 3.1, ch - 1.33, z, 0x2d2d2d); box(g, 0.6, 0.12, 0.4, x + 3.1, ch - 1.42, z, wood);
  }
  return g;
}

// ---------- التركيب ----------
// plots: [{ id, name, v, status, amount }] — التسمية والمبلغ جاهزان للعرض
export async function mountCity(host, { plots, night = false, rtl = true, label = '', onPick = () => {} }) {
  T = await import(THREE_URL);
  if (!host.isConnected) return () => {};
  mats = new Map(); textured.clear(); glowTex = null; seed = 7;
  const calm = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const desktop = matchMedia('(hover: hover) and (pointer: fine)').matches;
  const sx = rtl ? 1 : -1;   // في الإنجليزية تنعكس زاوية النظر لأن الترحيب على اليسار

  const canvas = document.createElement('canvas');
  canvas.className = 'city-canvas'; canvas.setAttribute('role', 'img'); canvas.setAttribute('aria-label', label);
  const r = new T.WebGLRenderer({ canvas, antialias: true, alpha: true });
  r.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  r.shadowMap.enabled = true; r.shadowMap.type = T.PCFShadowMap; r.shadowMap.autoUpdate = false;
  r.toneMapping = T.ACESFilmicToneMapping; r.toneMappingExposure = night ? 1.15 : 1.05;
  const s = new T.Scene(), cam = new T.PerspectiveCamera(22, 1, 1, 900);

  // انعكاس سماء بسيط على الزجاج والجدران
  const env = new T.Scene(), eg = new T.SphereGeometry(50, 24, 16), ec = [];
  for (let i = 0; i < eg.attributes.position.count; i++) { const k = eg.attributes.position.getY(i) / 50; ec.push(...(k > 0 ? [0.75 + k * 0.5, 0.9 + k * 0.5, 1.1 + k * 0.5] : [0.75, 0.66, 0.5])); }
  eg.setAttribute('color', new T.Float32BufferAttribute(ec, 3));
  env.add(new T.Mesh(eg, new T.MeshBasicMaterial({ vertexColors: true, side: T.BackSide })));
  const pm = new T.PMREMGenerator(r), envRT = pm.fromScene(env, 0.04);
  s.environment = envRT.texture; s.environmentIntensity = night ? 0.12 : 0.4; pm.dispose(); eg.dispose();

  s.add(new T.HemisphereLight(night ? 0x3f66b0 : 0xdcecff, night ? 0x0a1730 : 0xcdb68e, night ? 0.8 : 0.75));

  // طرفان بينهما شارع عريض: القسائم تحت الإنشاء في طرف، والمكتملة (ومعها الحديقة) في الطرف الآخر.
  // داخل كل طرف: الأعلى مشترياتٍ في الصف الخلفي، والحديقة في الزاوية الأمامية
  const top = [...plots].sort((a, b) => b.v - a.v).slice(0, MAX_PLOTS), done = (p) => p.status === 'completed';
  const work = top.filter((p) => !done(p)), full = top.filter(done);
  const aspect = host.clientWidth / Math.max(1, host.clientHeight), want = Math.min(1.7, Math.max(0.7, aspect * 1.1));
  let rows = 1, cW = 0, cF = 1, best = Infinity;
  for (let n = 1; n <= 9; n++) {
    const w1 = Math.ceil(work.length / n), f1 = Math.ceil((full.length + 1) / n), c = w1 + f1;
    const score = Math.abs(Math.log(c / n / want)) + ((c * n - top.length - 1) / (c * n)) * 0.8;   // شكل مناسب للشاشة وأقل أراضٍ فارغة
    if (score < best) { best = score; rows = n; cW = w1; cF = f1; }
  }
  const cols = cW + cF, PX = 7, PZ = 6.6, RD = 2.7, WIDE = 5;
  const xs = [], zs = [], vRoads = [];
  let at = 0;
  for (let i = 0; i < cols; i++) {
    xs.push(at + PX / 2); at += PX;
    if (i === cols - 1) break;
    const split = i === cW - 1, local = i < cW ? i : i - cW, rw = split ? WIDE : local % 2 === 1 ? RD : 0;
    if (rw) { vRoads.push({ x: at + rw / 2, w: rw }); at += rw; }
  }
  const width = at; at = 0;
  const hRoads = [];
  for (let i = 0; i < rows; i++) { zs.push(at + PZ / 2); at += PZ; hRoads.push(at + RD / 2); at += RD; }
  const depth = at, cx = width / 2, cz = depth / 2;
  const X = (i) => (xs[i] - cx) * sx, Z = (i) => zs[i] - cz;
  const side = (from, n) => {
    const mid = from + (n - 1) / 2 - 0.4, out = [];
    for (let z = 0; z < rows; z++) for (let x = from; x < from + n; x++) out.push({ x, z });
    return { out, sort: () => out.sort((a, b) => a.z - b.z || Math.abs(a.x - mid) - Math.abs(b.x - mid)) };
  };
  const sW = side(0, cW), sF = side(cW, cF), park = sF.out.pop();
  sW.sort(); sF.sort();
  const list = [...work, ...full].map((p) => ({ ...p, slot: (done(p) ? sF : sW).out.shift() })).sort((a, b) => b.v - a.v);
  const slots = [...list.map((p) => p.slot), ...sW.out, ...sF.out];

  // الأرض والشوارع
  const ground = new T.Group(), road = ground3d('road', night ? '#26344c' : '#53565b'), line = 0xe9e4d4, lot = ground3d('pave', night ? '#3a5478' : '#cdc3ae'), dirt = ground3d('sand', night ? '#4a4a55' : '#cbb283'), curb = night ? 0x5a6f90 : 0xe6e1d5;
  slab(ground, width + 1.6, 1, depth + 1.2, 0, -1.02, 0, ground3d('sand', night ? '#24406a' : '#d8c39a'), 5);
  box(ground, width + 2.2, 0.55, depth + 1.8, 0, -1.62, 0, night ? 0x0e2a52 : 0x0b3a75);
  hRoads.forEach((z) => {
    slab(ground, width + 1.6, 0.03, RD, 0, -0.02, z - cz, road, 5);
    for (let x = -width / 2; x < width / 2 - 0.6; x += 1.4) if (!vRoads.some((v) => Math.abs(x + 0.35 - (v.x - cx) * sx) < v.w / 2 + 0.7)) box(ground, 0.7, 0.012, 0.08, x + 0.35, 0.012, z - cz, line);
  });
  vRoads.forEach((v) => {
    const x = (v.x - cx) * sx, bars = Math.floor((v.w - 0.7) / 0.6);
    slab(ground, v.w - 0.4, 0.032, depth + 1.2, x, -0.021, 0, road, 5);
    for (let z = -depth / 2; z < depth / 2 - 0.6; z += 1.4) if (!hRoads.some((h) => Math.abs(z + 0.35 - (h - cz)) < RD / 2 + 0.7)) box(ground, 0.07, 0.012, 0.65, x, 0.013, z + 0.35, line);
    hRoads.forEach((h) => { for (let i = -bars; i <= bars; i++) for (const q of [-1, 1]) if (h - cz + q * 1.65 < depth / 2) box(ground, 0.17, 0.012, 0.5, x + i * 0.3, 0.015, h - cz + q * 1.65, 0xffffff); });
  });
  const glows = new T.Group(); s.add(glows);
  const grass = ground3d('sand', night ? '#24564a' : '#7f9a5c');
  slots.forEach((p, i) => {
    const x = X(p.x), z = Z(p.z), plot = list[i], built = plot && done(plot);
    box(ground, PLOT_W, 0.1, PLOT_D, x, -0.02, z, curb); slab(ground, PLOT_W - 0.16, 0.12, PLOT_D - 0.16, x, -0.02, z, built ? lot : dirt, 3);
    if (built) {   // شريط أخضر وموقف سيارة أمام البناية
      for (const s of [-1, 1]) { slab(ground, 1.5, 0.05, 0.5, x + s * 1.75, 0.1, z + 2.7, grass, 2); for (let j = 0; j < 3; j++) ball(ground, 0.17, x + s * (1.3 + j * 0.42), 0.22, z + 2.7, 0x55803f, 8); }
      if (i % 3 !== 1) { const c = car(PARKED[i % PARKED.length], false); c.position.set(x + PLOT_W / 2 - 0.42, 0.1, z - 0.6 + (i % 4) * 0.35); c.rotation.y = Math.PI / 2; ground.add(c); }
    } else if (plot) return;   // موقع إنشاء: له سوره ومواده
    if ((p.x + p.z) % 2 === 0) palm(ground, x + 2.7, z + 2.75); else palm(ground, x - 2.8, z + 2.75, 1.45);
    if (p.x % 2 === 0) { lamp(ground, x + 0.6, z + 2.95, night); if (night) glow(glows, x + 0.6, 1.55, z + 3.4, 1.9); }
  });
  const kx = X(park.x), kz = Z(park.z);
  box(ground, PLOT_W, 0.1, PLOT_D, kx, -0.02, kz, curb); slab(ground, PLOT_W - 0.16, 0.12, PLOT_D - 0.16, kx, -0.02, kz, grass, 3);
  towers(ground, kx, kz - 0.3, 0.58, night);
  [[-2.7, -2.4], [2.6, -2.5], [-2.7, 2.4], [2.7, 2.3], [0.2, 2.6]].forEach(([a, b]) => tree(ground, kx + a, kz + b, 0.42));
  s.add(merged(ground));

  // البنايات: الجذر التربيعي يبقي الفروق واضحة حتى لو كانت قسيمة أكبر بكثير من غيرها
  const max = Math.max(...list.map((p) => p.v), 0), hOf = (v) => 2.5 + (max > 0 && v > 0 ? 1 + 10.5 * Math.sqrt(v / max) : 0);
  const order = [...plots].sort((a, b) => a.id - b.id).map((p) => p.id);
  // ظل ناعم حول قاعدة كل بناية
  const [sc, sq] = canvasOf(128, 128); sq.filter = 'blur(9px)'; sq.fillStyle = 'rgba(20,16,10,.62)'; sq.fillRect(23, 23, 82, 82);
  const softMat = new T.MeshBasicMaterial({ map: new T.CanvasTexture(sc), transparent: true, depthWrite: false });
  const hits = [], items = list.map((p, i) => {
    const k = order.indexOf(p.id), color = plotColor(k);
    const h = hOf(p.v), building3d = done(p) ? building(h, k, night, desktop ? 96 : 64) : site(h, p.status === 'active', k);
    const g = merged(building3d), x = X(p.slot.x), z = Z(p.slot.z) - 0.3;
    g.position.set(x, 0.1, z); s.add(g);
    const hit = new T.Mesh(new T.BoxGeometry(W + 0.6, h + 0.6, D + 0.6), new T.MeshBasicMaterial());
    hit.position.set(x, h / 2 + 0.3, z); hit.updateMatrixWorld(); hit.userData.i = i; hits.push(hit);
    const soft = new T.Mesh(new T.PlaneGeometry(W + 2.6, D + 2.6), softMat); soft.rotation.x = -Math.PI / 2; soft.position.set(x, 0.13, z); s.add(soft);
    if (night) glow(glows, x, 0.7, z + D * 0.62, 3, 0xffc882, 0.4);
    return { ...p, color, g, x, z, h, top: h + (done(p) ? 1 : 0.8) };
  });

  const sun = new T.DirectionalLight(night ? 0x8fb4ff : 0xffe2b8, night ? 0.9 : 3.3), R = Math.hypot(width, depth) / 2 + 3;
  sun.position.set(-20 * sx, 34, 24).normalize().multiplyScalar(R + 45); sun.castShadow = true;
  sun.shadow.mapSize.setScalar(desktop ? 4096 : 2048);
  Object.assign(sun.shadow.camera, { left: -R, right: R, top: R, bottom: -R, near: 1, far: R * 2 + 90 });
  sun.shadow.bias = -0.0004; sun.shadow.normalBias = 0.04; s.add(sun);

  // السيارات والشاحنة
  const cars = [];
  hRoads.forEach((h, k) => { for (const dir of [1, -1]) {
    const isTruck = dir > 0 && k === hRoads.length - 1, g = merged(isTruck ? truck(night) : car(PARKED[(k * 2 + (dir > 0 ? 0 : 1)) % PARKED.length], night));
    g.children.forEach((m) => { m.castShadow = false; });
    g.position.z = h - cz + dir * 0.68; g.rotation.y = dir > 0 ? 0 : Math.PI; s.add(g);
    cars.push({ g, dir, x: (rnd() - 0.5) * width * 0.9, sp: isTruck ? 1.5 : 1.9 + rnd() * 1.3 });
  } });
  const E = width / 2 + 0.2;
  const drive = (dt) => cars.forEach((c) => {
    c.x += c.dir * c.sp * dt;
    if (Math.abs(c.x) > E) c.x = -c.dir * E;
    c.g.position.x = c.x;
    c.g.scale.setScalar(Math.max(0.001, Math.min(1, (E - Math.abs(c.x)) / 1.6)));   // يظهر ويختفي بهدوء عند الحافة
  });
  drive(0);

  const ring = new T.Mesh(new T.TorusGeometry(3.6, 0.1, 8, 64), new T.MeshBasicMaterial({ color: 0x1a8cff }));
  ring.rotation.x = Math.PI / 2; ring.visible = false; s.add(ring);

  // ---------- الكاميرا: تُضبط تلقائياً لتظهر المدينة كاملة ----------
  let az = 0, w = 0, h = 0, dist = 90, shift = [0, 0];
  const pts = [];
  for (const a of [-1, 1]) for (const b of [-1, 1]) for (const y of [-1.6, 0]) pts.push(new T.Vector3(a * (width / 2 + 1.1), y, b * (depth / 2 + 0.9)));
  items.forEach((p) => pts.push(new T.Vector3(p.x, p.top + (p.v > 0 ? 0.6 : 0), p.z)));
  const v3 = new T.Vector3();
  const aim = () => {
    const a = 0.5 * sx + az, e = 0.52;
    cam.position.set(Math.sin(a) * Math.cos(e) * dist, Math.sin(e) * dist, Math.cos(a) * Math.cos(e) * dist);
    cam.lookAt(0, 0, 0); cam.updateMatrixWorld(); cam.updateProjectionMatrix();
    cam.projectionMatrix.elements[8] = shift[0]; cam.projectionMatrix.elements[9] = shift[1];
    cam.projectionMatrixInverse.copy(cam.projectionMatrix).invert();
  };
  const fit = () => {
    const keep = az; az = 0; shift = [0, 0]; dist = 90; cam.aspect = w / h;
    const headroom = w < 620 ? 150 : 78, L = -1 + 28 / w, Rr = 1 - 28 / w, B = -1 + 36 / h, Tp = 1 - (2 * headroom) / h;
    for (let i = 0; i < 7; i++) {
      aim();
      let x0 = 9, x1 = -9, y0 = 9, y1 = -9;
      pts.forEach((p) => { v3.copy(p).project(cam); x0 = Math.min(x0, v3.x); x1 = Math.max(x1, v3.x); y0 = Math.min(y0, v3.y); y1 = Math.max(y1, v3.y); });
      const k = Math.max((x1 - x0) / (Rr - L), (y1 - y0) / (Tp - B));
      if (i < 6) dist *= k;
      else shift = [(x0 + x1) / 2 - (L + Rr) / 2, (y0 + y1) / 2 - (B + Tp) / 2];
    }
    az = keep; aim();
  };

  // ---------- البطاقات فوق البنايات ----------
  const pinBox = document.createElement('div'); pinBox.className = 'city-pins';
  let hover = -1, picked = -1;
  items.forEach((p, i) => {
    const b = document.createElement('button');
    b.type = 'button'; b.className = 'city-pin' + (p.v > 0 ? '' : ' zero');
    const nmEl = document.createElement('span'), am = document.createElement('b');
    nmEl.textContent = p.name; am.textContent = p.amount;
    b.style.setProperty('--plot', p.color); b.append(nmEl, am); b.onclick = (e) => { e.stopPropagation(); pick(i); };
    pinBox.append(b); p.pin = b;
  });
  const placePins = () => {
    const hb = host.getBoundingClientRect();
    // لا تغطّي البطاقات نص الترحيب ولا عبارة الشرح
    const used = [...host.querySelectorAll('.city-hello, .city-key')].map((e) => { const q = e.getBoundingClientRect(); return [q.left - hb.left, q.top - hb.top, q.right - hb.left, q.bottom - hb.top]; });
    // المختارة أولاً، ثم التي تحت الماوس، ثم الأعلى مشتريات؛ والتي تتداخل مع غيرها تُخفى
    const order = items.map((_, i) => i).sort((a, b) => (b === picked) - (a === picked) || (b === hover) - (a === hover) || a - b);
    order.forEach((i) => {
      const p = items[i], strong = i === picked || i === hover;
      let show = strong || p.v > 0;
      if (show) {
        v3.set(p.x, p.top, p.z).project(cam);
        const pw = p.pin.offsetWidth, ph = p.pin.offsetHeight;
        const x = Math.min(w - pw / 2 - 6, Math.max(pw / 2 + 6, ((v3.x + 1) / 2) * w)), y = Math.max(ph + 8, ((1 - v3.y) / 2) * h - 6);
        const at = ([dx, dy]) => [x - pw / 2 + dx * pw, y - ph + dy * ph, x + pw / 2 + dx * pw, y + dy * ph];
        const free = (c) => c[0] >= 4 && c[2] <= w - 4 && c[1] >= 4 && !used.some((u) => c[0] < u[2] && c[2] > u[0] && c[1] < u[3] && c[3] > u[1]);
        // إذا تداخلت البطاقة مع غيرها تُزاح قليلاً، وإن لم تجد مكاناً تُخفى
        const spots = [[0, 0], [0.3, 0], [-0.3, 0], [0.55, 0], [-0.55, 0], [0, 0.4], [0.3, 0.4], [-0.3, 0.4], [0, -0.6], [0, -1.05]].map(at);
        const q = strong ? spots[0] : spots.find(free);
        show = !!q;
        if (show) { used.push(q); p.pin.style.transform = `translate(${q[0].toFixed(1)}px, ${q[1].toFixed(1)}px)`; }
      }
      p.pin.classList.toggle('show', show); p.pin.classList.toggle('on', i === picked); p.pin.tabIndex = show ? 0 : -1;
      p.pin.style.zIndex = strong ? 3 : 1;
    });
  };
  const mark = () => {
    const i = hover >= 0 ? hover : picked;
    ring.visible = i >= 0;
    if (i >= 0) ring.position.set(items[i].x, 0.16, items[i].z);
  };
  function pick(i) { picked = i; mark(); placePins(); draw(); onPick(i >= 0 ? items[i] : null); }

  // ---------- الرسم: عند الحاجة فقط، والحركة المستمرة للكمبيوتر وحين تكون المدينة ظاهرة ----------
  let raf = 0, dead = false, seen = true, live = desktop && !calm, last = 0, slow = 0, grow = calm ? 1 : 0, dirty = true;
  const draw = () => { dirty = true; if (!raf && !dead) raf = requestAnimationFrame(tick); };
  const rise = (dt) => {
    grow = Math.min(1, grow + dt / 1.3);
    items.forEach((p, i) => { const k = Math.min(1, Math.max(0, grow * 1.7 - (i / items.length) * 0.7)); p.g.scale.y = Math.max(0.01, 1 - (1 - k) ** 3); });
    r.shadowMap.needsUpdate = true;
  };
  function tick(now) {
    raf = 0;
    if (dead) return;
    if (!host.isConnected) return dispose();
    const gap = last ? now - last : 16;
    if (!dirty && gap < 30) { raf = requestAnimationFrame(tick); return; }   // نحو 30 صورة في الثانية تكفي
    last = now;
    const dt = Math.min(0.06, gap / 1000), growing = grow < 1;
    if (growing) rise(Math.min(0.5, gap / 1000));   // بالوقت الفعلي، حتى لا يطول الظهور على الأجهزة البطيئة
    if (live) {
      drive(dt);
      slow = gap > 70 && gap < 1000 ? slow + 1 : Math.max(0, slow - 1);
      if (slow > 15) live = false;   // جهاز بطيء: تبقى المدينة ثابتة
    }
    dirty = false;
    r.render(s, cam);
    if (growing && grow >= 1) host.classList.add('ready');
    if (seen && !document.hidden && (live || grow < 1)) raf = requestAnimationFrame(tick);
  }

  const resize = () => {
    const nw = host.clientWidth, nh = host.clientHeight;
    if (!nw || !nh || (nw === w && nh === h)) return;
    w = nw; h = nh; r.setSize(w, h, false); fit(); placePins(); draw();
  };

  // ---------- الماوس واللمس: سحب أفقي للدوران، وضغطة لفتح التفاصيل ----------
  const ray = new T.Raycaster(), pt = new T.Vector2();
  const find = (e) => {
    const b = canvas.getBoundingClientRect();
    pt.set(((e.clientX - b.left) / b.width) * 2 - 1, 1 - ((e.clientY - b.top) / b.height) * 2);
    ray.setFromCamera(pt, cam);
    return ray.intersectObjects(hits)[0]?.object.userData.i ?? -1;
  };
  let drag = null;
  canvas.addEventListener('pointerdown', (e) => { drag = { x: e.clientX, y: e.clientY, az, moved: false }; canvas.setPointerCapture?.(e.pointerId); });
  canvas.addEventListener('pointermove', (e) => {
    if (drag) {
      if (Math.abs(e.clientX - drag.x) > 6) drag.moved = true;
      if (drag.moved) { az = Math.max(-0.55, Math.min(0.55, drag.az - (e.clientX - drag.x) * 0.004)); aim(); placePins(); draw(); }
      return;
    }
    if (e.pointerType !== 'mouse') return;
    const i = find(e);
    if (i !== hover) { hover = i; canvas.style.cursor = i >= 0 ? 'pointer' : 'grab'; mark(); placePins(); draw(); }
  });
  canvas.addEventListener('pointerup', (e) => { const d = drag; drag = null; if (d && !d.moved && Math.abs(e.clientY - d.y) < 8) pick(find(e)); });
  canvas.addEventListener('pointercancel', () => { drag = null; });
  canvas.addEventListener('pointerleave', () => { if (hover >= 0) { hover = -1; mark(); placePins(); draw(); } });

  const ro = new ResizeObserver(resize), io = new IntersectionObserver(([en]) => { seen = en.isIntersecting; if (seen) draw(); });
  const vis = () => { if (!document.hidden) draw(); };
  document.addEventListener('visibilitychange', vis);
  function dispose() {
    if (dead) return;
    dead = true; cancelAnimationFrame(raf); ro.disconnect(); io.disconnect();
    document.removeEventListener('visibilitychange', vis); window.removeEventListener('hashchange', gone);
    s.traverse((o) => { o.geometry?.dispose(); [o.material].flat().forEach((m) => { if (m) { m.map?.dispose(); m.emissiveMap?.dispose(); m.dispose(); } }); });
    envRT.dispose(); sun.shadow.map?.dispose(); r.dispose(); r.forceContextLoss();
  }
  const gone = () => setTimeout(() => { if (!host.isConnected) dispose(); }, 0);
  window.addEventListener('hashchange', gone);

  host.prepend(canvas); canvas.after(pinBox);
  if (grow >= 1) host.classList.add('ready');
  r.shadowMap.needsUpdate = true;
  resize(); ro.observe(host); io.observe(host);
  // الأسماء تُقاس من جديد بعد تحميل الخط
  document.fonts?.ready.then(() => { if (!dead) { placePins(); draw(); } });
  return { dispose, clear: () => pick(-1) };
}
