// يعمل قبل ظهور الصفحة (ملف مستقل حتى تمنع سياسة الحماية CSP أي كود مكتوب داخل الصفحة نفسها)
try {
  // لا يُعرض الموقع داخل صفحة موقع آخر (حماية من خداع النقر). التنسيق في آخر css/styles.css
  if (window.self !== window.top) document.documentElement.classList.add('framed');
} catch (e) { document.documentElement.classList.add('framed'); }
// تطبيق الثيم وحجم الخط المحفوظين
if (!document.currentScript || !document.currentScript.hasAttribute('data-plain')) try {
  var th = localStorage.getItem('theme'), fs = parseFloat(localStorage.getItem('fontScale'));
  if (fs > 0) document.documentElement.style.setProperty('--fs', fs);
  if (th === 'green') th = 'default';
  if (th && th !== 'default') document.documentElement.dataset.theme = th;
  var tv = JSON.parse(localStorage.getItem('themeVars') || 'null');
  if (tv) { document.documentElement.setAttribute('data-accent', ''); for (var k in tv) document.documentElement.style.setProperty(k, tv[k]); }
} catch (e) {}
