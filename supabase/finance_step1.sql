-- خطوة المالية (١): القيم الجديدة — تُطبَّق وحدها قبل استخدامها
alter type app_role  add value if not exists 'finance';
alter type pr_status add value if not exists 'fin_approved' after 'gm_approved';
