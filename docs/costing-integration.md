# ربط نظام التكاليف بنظام المشتريات والمخازن

هذا الدليل لمبرمج نظام التكاليف. الهدف أن يستخدم الموظف كل شاشات نظام المشتريات والمخازن من داخل نظام التكاليف، بصلاحياته هو فقط، بدون ما يفتح نظام المخازن.

## ما تحتاجه

| الاسم | القيمة |
|---|---|
| Project URL | `https://kbmqlzoedtzqybbltery.supabase.co` |
| Publishable key | `sb_publishable_AZVbeYzxocDq09LV_RvjkA_2jTyNBwb` |
| الرمز السري | يسلّمه لك صاحب نظام المخازن بشكل خاص. **يبقى على خادمكم فقط** ولا يوصل للمتصفح أبداً. |

## 1) أخذ جلسة باسم المستخدم

من **الخادم** عندكم:

```http
POST https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/costing-session
Content-Type: application/json
apikey: <publishable key>

{ "token": "<الرمز السري>", "email": "user@company.com" }
```

بدل `email` تقدر ترسل `"mobile": "99887766"` للموظف اللي ما عنده إيميل (يُقبل بأي شكل: 8 أرقام، أو مع 965، أو بالأرقام العربية).

الرد:

```json
{ "access_token": "...", "refresh_token": "...", "expires_at": 1766000000, "user_id": "uuid", "email": "user@company.com" }
```

الأخطاء: `401 invalid token` · `403 NO_ACCOUNT` (ما فيه حساب فعّال بهذا الإيميل/الجوال) · `403 NOT_LINKED` (قائمة المسموح لهم مفعّلة والشخص مو فيها) · `403 MOBILE_NOT_UNIQUE`.

الجلسة صالحة ساعة. جدّدها بـ `refresh_token` أو اطلب جلسة جديدة.
تقدرون تمرّرون `access_token` و`refresh_token` للمتصفح: هذي جلسة الموظف نفسه وصلاحياتها صلاحياته فقط، أما الرمز السري فلا.

## 2) استخدام الجلسة

```js
import { createClient } from '@supabase/supabase-js';
const sb = createClient(URL, PUBLISHABLE_KEY);
await sb.auth.setSession({ access_token, refresh_token });
// من هنا كل الطلبات باسم الموظف، وقواعد نظام المخازن (RLS) تطبّق عليه كاملة
```

كل عملية أدناه هي نفسها اللي يسويها نظام المخازن. إذا ما عند الموظف الصلاحية، قاعدة البيانات ترفض (`NOT_ALLOWED` أو خطأ RLS)، فما يحتاج تكررون منطق الصلاحيات، بس استخدموه لإخفاء الأزرار.

## 3) الصلاحيات (لإظهار وإخفاء الشاشات)

```js
const { data: me } = await sb.from('profiles').select('id, full_name, email, role, perms, building_ids, active').eq('id', user_id).single();
```

أو بدون جلسة: `rpc('costing_whoami', { p_token, p_email, p_mobile })` ترجع `perms` بكل الصلاحيات الفعلية (true/false) و`building_ids` (القسائم المسموحة، فاضية = الكل).

مفاتيح الصلاحيات:

| المفتاح | المعنى |
|---|---|
| `view_dashboard` `view_stock` `view_movements` `view_buildings` `view_items` `view_categories` `view_warehouses` `view_requests` `view_orders` `view_suppliers` `view_reports` | الصفحات اللي تظهر له |
| `view_rep_valuation` `view_rep_low` `view_rep_consumption` `view_rep_units` `view_rep_movements` `view_rep_purchases` `view_rep_payments` `view_rep_returns` `view_rep_suppliers` | كل تقرير على حدة |
| `pr` | تقديم طلبات الشراء |
| `pr_store` | طلب شراء للمخزن |
| `see_all_pr` | رؤية طلبات كل المستخدمين |
| `rfq` | طلبات عروض الأسعار |
| `price` | تسعير الطلبات، الاعتماد النهائي، الفواتير والدفع |
| `gm` | موافقة المدير العام |
| `finance` | موافقة المالية |
| `po` | إنشاء وإدارة أوامر الشراء |
| `approve` | اعتماد أوامر الشراء المباشرة |
| `receive` | استلام أوامر الشراء |
| `move` | حركات المخزون (توريد / صرف / تحويل / تسوية) |
| `warehouses` `buildings` `items` `categories` `suppliers` | إدارة البيانات |
| `delete` | الحذف |

`role = 'admin'` = كل الصلاحيات دائماً.

## 4) العمليات

### طلبات الشراء (`purchase_requests`, `purchase_request_lines`)
- إنشاء: `insert` في `purchase_requests` (`warehouse_id, unit_id, direct_unit, request_type ('maintenance'|'contracting'), needed_by, notes`) ثم الأسطر (`request_id, item_id, quantity, unit, note`). رقم الطلب يتولد تلقائياً.
- التسعير (`price`): تعديل `supplier_id` في الطلب و`unit_price` في الأسطر، ثم `rpc('pr_action', { p_id, p_action: 'price', p_comment })`.
- الاعتمادات: `rpc('pr_action', { p_id, p_action, p_comment })` بـ `gm_approve | gm_return | gm_reject | fin_approve | fin_return | fin_reject | final_approve | cancel`. الإرجاع والرفض يحتاجون تعليق. `final_approve` يطلّع أمر الشراء ويرجّع رقمه.
- تذكير المعتمد: `rpc('pr_remind', { p_id, p_note })`.
- تعديل/حذف (مدير): `rpc('admin_update_pr', { p_id, p_head, p_lines })`, `rpc('admin_delete_pr', { p_id })`.
- السجل: جدول `purchase_request_events`.

### عروض الأسعار (`rfqs`, `rfq_lines`, `rfq_suppliers`, `rfq_quotes`)
- حفظ: `rpc('save_rfq', { p_id, p_head, p_lines, p_sups })`، والأسعار في `rfq_quotes`.

### أوامر الشراء (`purchase_orders`, `purchase_order_lines`)
- أمر مباشر (`po`): `insert` في `purchase_orders` ثم الأسطر.
- تغيير الحالة / الاعتماد (`approve`): `rpc('set_po_status', { p_id, p_status })`.
- الفاتورة: رفع الملف إلى التخزين `invoices` ثم `update` لـ `invoice_no`، أو للمدير `rpc('admin_set_invoice', { p_kind: 'po', p_id, p_no, p_path, p_name })`.
- الدفع (`price`): `rpc('set_payment', { p_kind: 'po', p_id, p_method, p_cheque, p_paid })`، والإثبات `rpc('set_payment_proof', { p_kind, p_id, p_path, p_name })`.
- الاستلام (`receive`): `rpc('receive_po_batch', { p_order_id, p_lines: [{ line_id, qty }], p_note })`.
- المرتجعات: `rpc('create_purchase_return', { p_order, p_date, p_notes, p_lines })`.
- تعديل/حذف (مدير): `admin_update_po`, `admin_delete_po`.

### المخزون (`stock`, `stock_movements`)
- الرصيد: `select` من `stock` (مع `items`, `warehouses`).
- توريد / صرف / تسوية (`move`): `insert` في `stock_movements` (`movement_type: 'receipt'|'issue'|'adjustment', item_id, warehouse_id, quantity, unit_cost, unit_id, note`).
- تحويل: `rpc('transfer_stock', { p_item, p_from, p_to, p_qty, p_note })`.
- تعديل/حذف حركة (مدير): `admin_update_movement`, `admin_delete_movement`.

### البيانات الأساسية
- `items` (`quick_add_item`), `categories`, `warehouses`, `buildings`, `building_units`, `unit_items`, `unit_warranties`, `suppliers`, `supplier_items`: `select / insert / update / delete` عادي، والصلاحية تطبّق من قاعدة البيانات.
- رصيد المورد: `supplier_ledger_add`, `supplier_ledger_update`, `supplier_ledger_delete`, `supplier_ledger_set_proof`.
- وحدات القياس: `add_measure_unit`.

### التنبيهات
- `notifications` (للمستخدم نفسه فقط): `select`، وتعليمها كمقروءة `update read_at`.

### الملفات
- التخزين `invoices` (خاص): `upload` ثم `createSignedUrl` للعرض.

## 5) القراءة فقط بدون جلسة (موجودة من قبل)
`export_expenses_for_costing(p_token)`: أوامر الشراء المدفوعة كمصروفات.

## الأمان
- الرمز السري = دخول أي حساب فعّال. خلّوه على الخادم فقط.
- صاحب نظام المخازن يقدر يحصر الدخول بقائمة إيميلات أو جوالات من الإعدادات، ويغيّر الرمز متى شاء.
- كل عملية تنسجّل في سجل النشاط باسم الموظف نفسه.
