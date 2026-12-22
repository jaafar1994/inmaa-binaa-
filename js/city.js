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
  ball(p, r, x, 0.65 + r * 0.7, z, 0x5d9a55, 12);
  ball(p, r * 0.7, x + r * 0.5, 0.6 + r * 0.5, z + 0.1, 0x6fab60, 10);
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

const FLOOR = 0.86, W = 4.7, D = 4.5;
// لون خاص لكل قسيمة، ثابت حسب ترتيب إضافتها (لا يتغير مع تغيّر المشتريات)
const plotColor = (k) => {
  const h = Math.round((k * 137.508 + 212) % 360), [sat, l] = [[62, 62], [52, 74], [58, 50]][k % 3];
  return { clad: `hsl(${h},${sat}%,${l}%)`, accent: `hsl(${h},72%,${l > 55 ? 34 : 28}%)` };
};

function facade(w, floors, clad, night) {
  const S = 64, bays = Math.round(w / 0.72), c = document.createElement('canvas'), e = night ? document.createElement('canvas') : null;
  c.width = bays * S; c.height = floors * S;
  const q = c.getContext('2d'), u = e?.getContext('2d');
  q.fillStyle = clad; q.fillRect(0, 0, c.width, c.height);
  if (e) { e.width = c.width; e.height = c.height; u.fillStyle = '#000'; u.fillRect(0, 0, c.width, c.height); }
  for (let i = 0; i < bays; i++) for (let j = 0; j < floors; j++) {
    const X = i * S, Y = j * S, wide = i % 3 === 1, a = wide ? 7 : 14, b = wide ? 50 : 36;
    q.fillStyle = 'rgba(40,30,10,.14)'; q.fillRect(X + a - 3, Y + 9, b + 6, 42);
    const gr = q.createLinearGradient(X, Y + 12, X + b, Y + 50);
    gr.addColorStop(0, '#8fbcd9'); gr.addColorStop(0.45, '#3e6d92'); gr.addColorStop(1, '#1f4263');
    q.fillStyle = gr; q.fillRect(X + a, Y + 12, b, 36);
    q.fillStyle = 'rgba(255,255,255,.55)'; q.fillRect(X + a + b / 2 - 1, Y + 12, 2, 36);
    if (u && rnd() < 0.56) {
      u.fillStyle = ['#ffcf87', '#ffdca6', '#ffbe68', '#cfe6ff'][Math.floor(rnd() * 3.4)];
      u.globalAlpha = 0.55 + rnd() * 0.45; u.fillRect(X + a, Y + 12, b, 36); u.globalAlpha = 1;
      u.fillStyle = '#000'; u.fillRect(X + a + b / 2 - 1, Y + 12, 2, 36);
    }
  }
  const tex = (cv) => { const t = new T.CanvasTexture(cv); t.colorSpace = T.SRGBColorSpace; t.anisotropy = 8; return t; };
  return new T.MeshStandardMaterial({ map: tex(c), roughness: 0.6, ...(e ? { emissive: 0xffffff, emissiveMap: tex(e), emissiveIntensity: 1.5 } : {}) });
}

// بناية مكتملة
function building(h, { clad, accent }, night) {
  const g = new T.Group(), base = 0.75;
  const n = Math.max(2, Math.round((h - base) / FLOOR)), H = h - base, fh = H / n, Y0 = base + 0.1, rail = mat(0x9cc7de, { transparent: true, opacity: 0.55, roughness: 0.2 });
  box(g, W + 0.5, 0.14, D + 0.5, 0, 0, 0, 0xd9ccb0);
  box(g, W - 0.25, base, D - 0.25, 0, 0.1, 0, mat(0x27435f, { roughness: 0.3, emissive: night ? 0xffc980 : 0, emissiveIntensity: night ? 0.7 : 0 }));
  for (const a of [-0.46, -0.15, 0.15, 0.46]) box(g, 0.16, base, 0.16, a * W, 0.1, D * 0.47, clad);
  const fA = facade(W, n, clad, night), fB = facade(D, n, clad, night), roof = mat(0xe6dcc6);
  put(g, new T.BoxGeometry(W, H, D), [fB, fB, roof, roof, fA, fA], 0, Y0 + H / 2, 0);
  box(g, 0.55, H + 0.7, 0.5, -W / 2 + 0.15, Y0, D / 2 - 0.1, mat(accent, { roughness: 0.4, emissive: night ? accent : 0, emissiveIntensity: night ? 0.35 : 0 }));
  for (let j = 1; j < n; j++) {
    const y = Y0 + j * fh;
    box(g, W * 0.42, 0.07, 0.5, W * 0.2, y, D / 2 + 0.24, 0xf7f1e2); box(g, W * 0.42, 0.24, 0.03, W * 0.2, y + 0.06, D / 2 + 0.47, rail);
    if (j % 2) for (const s of [-1, 1]) { box(g, 0.42, 0.07, D * 0.4, s * (W / 2 + 0.2), y, 0, 0xf7f1e2); box(g, 0.03, 0.24, D * 0.4, s * (W / 2 + 0.4), y + 0.06, 0, rail); }
  }
  const R = Y0 + H;
  for (const [a, b, x, z] of [[W, 0.09, 0, D / 2], [W, 0.09, 0, -D / 2], [0.09, D, W / 2, 0], [0.09, D, -W / 2, 0]]) box(g, a, 0.3, b, x, R, z, clad);
  box(g, W * 0.34, 0.6, D * 0.36, -W * 0.18, R, -D * 0.15, clad);
  cyl(g, 0.26, 0.26, 0.5, W * 0.25, R + 0.1, -D * 0.22, 0xf7f7f4); cyl(g, 0.26, 0.26, 0.5, W * 0.08, R + 0.1, -D * 0.28, 0xf7f7f4);
  for (let k = 0; k < 3; k++) box(g, 0.34, 0.24, 0.26, W * 0.05 + k * 0.45, R + 0.05, D * 0.2, 0xcfd4d8);
  return g;
}
// قسيمة تحت البناء: هيكل خرساني، ومع الرافعة إذا كان العمل جارياً
function site(h, crane, { clad, accent }) {
  const g = new T.Group(), n = Math.max(2, Math.round(h / FLOOR)), fh = h / n;
  for (let i = 0; i <= n; i++) box(g, W, 0.16, D, 0, i * fh, 0, clad);
  for (let i = 0; i < n; i++) for (const a of [-0.44, 0, 0.44]) for (const b of [-0.42, 0.42]) box(g, 0.18, fh, 0.18, a * W, i * fh, b * D, 0xb3ac9f);
  for (let i = 0; i < n - 1; i++) { box(g, W * 0.42, fh - 0.12, 0.08, -W * 0.22, i * fh + 0.12, D * 0.42, accent); for (const s of [-1, 1]) box(g, 0.08, fh - 0.12, D * 0.4, s * W * 0.44, i * fh + 0.12, -D * 0.2, accent); }
  for (const a of [-0.44, 0, 0.44]) for (const b of [-0.42, 0.42]) for (let q = 0; q < 3; q++) cyl(g, 0.014, 0.014, 0.6, a * W + (q - 1) * 0.05, n * fh + 0.1, b * D, 0x7a4a35, 4);
  if (crane) {
    const x = -W / 2 - 0.45, ch = h + 3.4, Y = 0xe7a823, z = -0.4;
    for (const a of [-0.13, 0.13]) for (const b of [-0.13, 0.13]) box(g, 0.05, ch, 0.05, x + a, 0, z + b, Y);
    for (let i = 0; i < ch / 0.42; i++) { box(g, 0.4, 0.03, 0.03, x, i * 0.42, z + 0.13, Y).rotation.z = i % 2 ? 0.7 : -0.7; box(g, 0.03, 0.03, 0.4, x + 0.13, i * 0.42, z, Y).rotation.x = i % 2 ? 0.7 : -0.7; }
    box(g, 0.42, 0.42, 0.42, x, ch, z, 0xf4f1e8);
    for (const b of [-0.1, 0.1]) box(g, 5.4, 0.05, 0.05, x + 1.5, ch + 0.45, z + b, Y);
    box(g, 5.4, 0.05, 0.05, x + 1.5, ch + 0.78, z, Y);
    for (let i = 0; i < 13; i++) box(g, 0.03, 0.42, 0.03, x - 1.05 + i * 0.42, ch + 0.42, z + 0.05, Y).rotation.z = i % 2 ? 0.55 : -0.55;
    box(g, 0.6, 0.45, 0.4, x - 1, ch + 0.12, z, 0x8c8f94);
    box(g, 0.025, 1.9, 0.025, x + 3.2, ch - 1.45, z, 0x333333); box(g, 0.7, 0.14, 0.45, x + 3.2, ch - 1.55, z, 0xc47a50);
  }
  return g;
}

// ---------- التركيب ----------
// plots: [{ id, name, v, status, amount }] — التسمية والمبلغ جاهزان للعرض
export async function mountCity(host, { plots, night = false, rtl = true, label = '', onPick = () => {} }) {
  T = await import(THREE_URL);
  if (!host.isConnected) return () => {};
  mats = new Map(); glowTex = null; seed = 7;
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

  s.add(new T.HemisphereLight(night ? 0x3f66b0 : 0xdcecff, night ? 0x0a1730 : 0xe8d3a8, night ? 0.8 : 0.9));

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
  const ground = new T.Group(), road = mat(night ? 0x26344c : 0x59616d, { roughness: 0.95 }), line = 0xf7efd8, lot = night ? 0x3a5478 : 0xdfd3b8;
  box(ground, width + 1.6, 1, depth + 1.2, 0, -1.02, 0, night ? 0x24406a : 0xe9dcc0);
  box(ground, width + 2.2, 0.55, depth + 1.8, 0, -1.62, 0, night ? 0x0e2a52 : 0x0b3a75);
  hRoads.forEach((z) => {
    box(ground, width + 1.6, 0.03, RD, 0, -0.02, z - cz, road);
    for (let x = -width / 2; x < width / 2 - 0.6; x += 1.4) if (!vRoads.some((v) => Math.abs(x + 0.35 - (v.x - cx) * sx) < v.w / 2 + 0.7)) box(ground, 0.7, 0.012, 0.08, x + 0.35, 0.012, z - cz, line);
  });
  vRoads.forEach((v) => {
    const x = (v.x - cx) * sx, bars = Math.floor((v.w - 0.7) / 0.6);
    box(ground, v.w - 0.4, 0.032, depth + 1.2, x, -0.021, 0, road);
    for (let z = -depth / 2; z < depth / 2 - 0.6; z += 1.4) if (!hRoads.some((h) => Math.abs(z + 0.35 - (h - cz)) < RD / 2 + 0.7)) box(ground, 0.07, 0.012, 0.65, x, 0.013, z + 0.35, line);
    hRoads.forEach((h) => { for (let i = -bars; i <= bars; i++) for (const q of [-1, 1]) if (h - cz + q * 1.65 < depth / 2) box(ground, 0.17, 0.012, 0.5, x + i * 0.3, 0.015, h - cz + q * 1.65, 0xffffff); });
  });
  const glows = new T.Group(); s.add(glows);
  slots.forEach((p) => {
    const x = X(p.x), z = Z(p.z);
    box(ground, PX - 0.35, 0.12, PZ - 0.2, x, -0.02, z, lot);
    if ((p.x + p.z) % 2 === 0) palm(ground, x + 2.7, z + 2.75); else palm(ground, x - 2.8, z + 2.75, 1.45);
    if (p.x % 2 === 0) { lamp(ground, x + 0.6, z + 2.95, night); if (night) glow(glows, x + 0.6, 1.55, z + 3.4, 1.9); }
  });
  const kx = X(park.x), kz = Z(park.z);
  box(ground, PX - 0.35, 0.12, PZ - 0.2, kx, -0.02, kz, night ? 0x24564a : 0x9cc089);
  towers(ground, kx, kz - 0.3, 0.58, night);
  [[-2.7, -2.4], [2.6, -2.5], [-2.7, 2.4], [2.7, 2.3], [0.2, 2.6]].forEach(([a, b]) => tree(ground, kx + a, kz + b, 0.42));
  s.add(merged(ground));

  // البنايات: الجذر التربيعي يبقي الفروق واضحة حتى لو كانت قسيمة أكبر بكثير من غيرها
  const max = Math.max(...list.map((p) => p.v), 0), hOf = (v) => 2.5 + (max > 0 && v > 0 ? 1 + 10.5 * Math.sqrt(v / max) : 0);
  const order = [...plots].sort((a, b) => a.id - b.id).map((p) => p.id);
  const hits = [], items = list.map((p, i) => {
    const color = plotColor(order.indexOf(p.id));
    const h = hOf(p.v), building3d = done(p) ? building(h, color, night) : site(h, p.status === 'active', color);
    const g = merged(building3d), x = X(p.slot.x), z = Z(p.slot.z) - 0.3;
    g.position.set(x, 0.1, z); s.add(g);
    const hit = new T.Mesh(new T.BoxGeometry(W + 0.6, h + 0.6, D + 0.6), new T.MeshBasicMaterial());
    hit.position.set(x, h / 2 + 0.3, z); hit.updateMatrixWorld(); hit.userData.i = i; hits.push(hit);
    if (night) glow(glows, x, 0.7, z + D * 0.62, 3, 0xffc882, 0.4);
    return { ...p, color, g, x, z, h, top: h + (done(p) ? 1 : 0.8) };
  });

  const sun = new T.DirectionalLight(night ? 0x8fb4ff : 0xffe9c4, night ? 0.9 : 3), R = Math.hypot(width, depth) / 2 + 3;
  sun.position.set(-20 * sx, 34, 24).normalize().multiplyScalar(R + 45); sun.castShadow = true;
  sun.shadow.mapSize.setScalar(desktop ? 4096 : 2048);
  Object.assign(sun.shadow.camera, { left: -R, right: R, top: R, bottom: -R, near: 1, far: R * 2 + 90 });
  sun.shadow.bias = -0.0004; sun.shadow.normalBias = 0.04; s.add(sun);

  // السيارات والشاحنة
  const COLORS = [0xce1126, 0xf5f5f2, 0x1a7fd6, 0x2b2f38, 0xb8903f, 0x2c7a4b], cars = [];
  hRoads.forEach((h, k) => { for (const dir of [1, -1]) {
    const isTruck = dir > 0 && k === hRoads.length - 1, g = merged(isTruck ? truck(night) : car(COLORS[(k * 2 + (dir > 0 ? 0 : 1)) % COLORS.length], night));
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
    b.style.setProperty('--plot', p.color.clad); b.append(nmEl, am); b.onclick = (e) => { e.stopPropagation(); pick(i); };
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
