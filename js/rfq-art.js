// رسومات صغيرة للأصناف (تُختار من اسم الصنف)، تستعملها صفحة عرض السعر وصفحة المورد
const S = (x) => `<svg class="item-art" viewBox="0 0 48 48" aria-hidden="true">${x}</svg>`;
const ART = [
  [/[اأإ]سمن?ت|cement/i, S('<path d="M10 8h28l-2 6 3 26H9l3-26z" fill="#d9c7a0"/><path d="M10 8h28l-2 6H12z" fill="#b99f6c"/><rect x="14" y="21" width="20" height="11" rx="2" fill="#0b3a75"/><path d="M17 26.5h14" stroke="#fff" stroke-width="2.5" stroke-linecap="round"/>')],
  [/حديد|steel|rebar/i, S('<g stroke-linecap="round" stroke-width="5"><path d="M8 34 34 8" stroke="#5d7288"/><path d="M13 39 39 13" stroke="#7f95ab"/><path d="M19 43 43 19" stroke="#48596b"/></g><path d="M20 15l13 13" stroke="#ce1126" stroke-width="3.5" stroke-linecap="round"/>')],
  [/رمل|صلبوخ|sand|gravel/i, S('<path d="M3 39C12 36 17 13 25 13s12 23 20 26z" fill="#e0b964"/><path d="M25 13c8 0 12 23 20 26H27c4-8 3-18-2-26z" fill="#c4983f"/>')],
  [/بلوك|طابوق|block|brick/i, S('<path d="M5 18 28 11l15 6-23 8z" fill="#cfd6dd"/><path d="M5 18v15l15 7V25z" fill="#98a4b0"/><path d="M20 25v15l23-8V17z" fill="#b4bfc9"/><path d="m15 17.5 6-1.800 4 1.700-6 2zM27 14l5-1.600 4 1.700-5.5 1.800z" fill="#6c7986"/>')],
  [/صبغ|دهان|paint/i, S('<path d="M10 17h28v22a4 4 0 0 1-4 4H14a4 4 0 0 1-4-4z" fill="#dfe6ee"/><rect x="10" y="24" width="28" height="11" fill="#0071d9"/><ellipse cx="24" cy="17" rx="14" ry="4" fill="#59b7ff"/><path d="M10 17C10 3 38 3 38 17" fill="none" stroke="#7f95ab" stroke-width="2.5"/>')],
  [/سلك|أسلاك|واير|كيبل|كابل|wire|cable/i, S('<circle cx="24" cy="24" r="15" fill="none" stroke="#ce1126" stroke-width="7"/><circle cx="24" cy="24" r="15" fill="none" stroke="#fff" stroke-opacity=".35" stroke-width="1.5"/><path d="M36 33c4 3 5 6 8 6" fill="none" stroke="#b8903f" stroke-width="4" stroke-linecap="round"/>')],
  [/ماسور|مواسير|أنبوب|انبوب|أنابيب|بايب|pipe/i, S('<path d="M12 9v16a11 11 0 0 0 11 11h16" fill="none" stroke="#98a4b0" stroke-width="10"/><path d="M10 9v16a13 13 0 0 0 13 13h16" fill="none" stroke="#cfd6dd" stroke-width="3"/><path d="M5 8h14M40 29v14" stroke="#6c7986" stroke-width="5"/>')],
];
const BOX = S('<path d="M24 6 42 14v20l-18 8-18-8V14z" fill="#c99b5c"/><path d="M24 22v20l18-8V14z" fill="#a97b3f"/><path d="M24 6 42 14l-18 8-18-8z" fill="#e2bd86"/><path d="m15 10 18 8v7l-4 1.800V20l-18-8z" fill="#fff" fill-opacity=".45"/>');
export const itemArt = (...names) => ART.find(([re]) => names.some((n) => re.test(n ?? '')))?.[1] ?? BOX;
