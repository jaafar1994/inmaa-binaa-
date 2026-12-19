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

// دليل موظفين GRG (قراءة فقط): يُعبّأ منه اسم المستخدم وجواله تلقائياً حسب البريد
export const GRG_DIRECTORY = {
  url: 'https://vmobwzfbjloznctecmbr.supabase.co/rest/v1/rpc/employee_directory',
  key: 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZtb2J3emZiamxvem5jdGVjbWJyIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTcxNDgxNzEsImV4cCI6MjExMjcyNDE3MX0.Aad4RFpsP68Vq-acQfM2T8OMYr0gan83cF_NxtQcMFM',
  token: 'grgdir_f563a844402895127cc2972edb5467c9a4c2592c1e6368d7',
};
