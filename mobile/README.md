# تطبيق الآيفون — الإنماء والبناء

هذا المجلد يحوّل الموقع إلى تطبيق آيفون رسمي عبر **Capacitor**.

## كيف يعمل
- التطبيق يفتح الموقع المنشور مباشرة: https://jaafar1994.github.io/inmaa-binaa-/
- لذلك **أي تعديل على الموقع يظهر في التطبيق فوراً** بدون إعادة رفع التطبيق إلى أبل.
- إذا لم يكن هناك إنترنت تظهر صفحة "لا يوجد اتصال" (`www/index.html`).
- ملفات الآيفون في `ios/App` (مشروع Xcode).
- رقم التطبيق (Bundle ID): `com.inmaabinaa.procurement`
- سياسة الخصوصية (تطلبها أبل): https://jaafar1994.github.io/inmaa-binaa-/mobile/privacy.html

## المطلوب منك (بحسابك أنت)
1. **حساب مطوّر أبل** باسم الشركة: https://developer.apple.com/programs/enroll/
   - الرسوم 99 دولاراً سنوياً.
   - يحتاج رقم **D-U-N-S** للشركة (مجاني، ويأخذ عدة أيام).
2. **جهاز Mac** عليه Xcode (أو خدمة بناء سحابية مثل Codemagic).
3. في **App Store Connect** أنشئ التطبيق بنفس الـ Bundle ID أعلاه، واكتب:
   - رابط سياسة الخصوصية أعلاه.
   - صور الشاشة (Screenshots).
   - **حساب تجريبي** لفريق مراجعة أبل (مستخدم بدور "مشاهد") لأن التطبيق يحتاج تسجيل دخول.

## البناء على الـ Mac
```bash
cd mobile
npm ci
npx cap sync ios      # يحتاج Node 24 أو أحدث
npx cap open ios      # يفتح Xcode
```
في Xcode: اختر فريقك (Team) من Signing & Capabilities، ثم
Product ← Archive ← Distribute App ← App Store Connect.

## فحص تلقائي
ملف `.github/workflows/ios-build.yml` يبني المشروع على GitHub (بدون توقيع) للتأكد من عدم وجود أخطاء.
