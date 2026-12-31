# الأمان: ترتيب النشر والصيانة

## ترتيب نشر مراجعة 31 ديسمبر 2026
1. دوال الخادم: `grg-login` و`grg-activate` و`grg-account` و`grg-directory` و`grg-sync` و`costing-session` و`weekly-backup` (كلها `verify_jwt = false` كما هي الآن، ومعها `_shared/http.ts`).
2. `security_audit_1.sql`.
3. نشر الموقع (الدمج في `main`).
4. `security_audit_cleanup.sql`.
5. `security_audit_2.sql` بعد أن تصل النسخة الجديدة إلى الموظفين.

## تحديث مكتبة Supabase في الموقع
المكتبة محفوظة في `js/vendor/supabase.js` بنسخة ثابتة. للتحديث:
`npm i @supabase/supabase-js@<النسخة> esbuild`، ثم `npm audit`، ثم
`esbuild` بالخيارات `--bundle --format=esm --minify --target=es2020` على ملف فيه `export { createClient } from '@supabase/supabase-js'`،
ثم رفع رقم `CACHE` في `sw.js`.

## قواعد لا تُكسر
- لا كود داخل صفحات HTML ولا `onclick` داخل القوالب: سياسة CSP تمنعه. استعمل `data-go` و`data-print` أو مستمعاً في `js/app.js`.
- كل نص من المستخدم يمر عبر `esc()` قبل وضعه في `innerHTML`.
- أي حساب ينشئه الخادم لموظف معتمد يمر بعلامة `app_metadata.grg_verified`.
