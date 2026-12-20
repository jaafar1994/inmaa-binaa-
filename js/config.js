// ضع هنا بيانات مشروعك في Supabase
// Supabase Dashboard -> Project Settings -> API
// (الـ anon key مفتاح عام ومصمم ليوضع في الموقع؛ الحماية تأتي من سياسات RLS في قاعدة البيانات)
export const SUPABASE_URL = 'https://kbmqlzoedtzqybbltery.supabase.co';
export const SUPABASE_ANON_KEY = 'sb_publishable_AZVbeYzxocDq09LV_RvjkA_2jTyNBwb';

// اسم الشركة
export const COMPANY_NAME = { ar: 'الإنماء والبناء', en: 'Al-Inmaa & Al-Binaa' };
// اسم النظام
export const SYSTEM_NAME = { ar: 'نظام المشتريات والمخازن', en: 'Procurement & Inventory' };
// ملفات الشعار (في مجلد assets)
export const LOGO = { light: 'assets/logo-light.svg', dark: 'assets/logo.svg', mark: 'assets/logo-mark.svg' };
// الدينار الكويتي (3 خانات عشرية = فلس)
export const CURRENCY = { ar: 'د.ك', en: 'KWD' };

// دليل موظفين GRG (قراءة فقط): يُعبّأ منه اسم المستخدم وجواله تلقائياً حسب البريد.
// الرمز السري للدليل محفوظ في الخادم (دالة grg-directory و Vault)، وليس هنا.
