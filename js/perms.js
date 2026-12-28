// =====================================================================
//  الصلاحيات: لكل شيء في الموقع صلاحية واحدة بشرح بسيط
//  نفس القواعد في قاعدة البيانات: supabase/perm_split.sql (perm_parents / perm_eff)
// =====================================================================

// A permission split out of an older one follows it until the admin sets it on its own
// (same as public.perm_parents in the database)
const PARENTS = {
  units_add: ['buildings'], warranty_add: ['buildings'], units_edit: ['buildings_edit'], warranty_edit: ['buildings_edit'],
  move_in: ['move'], move_out: ['move'], move_transfer: ['move'], move_adjust: ['move'],
  del_items: ['delete'], del_categories: ['delete'], del_warehouses: ['delete'], del_suppliers: ['delete'], del_buildings: ['delete'], del_pr: ['delete'], del_mpr: ['delete'],
  price_final: ['price'], mrfq: ['mprice'], mprice_final: ['mprice'], minvoice: ['mprice'], mpay: ['mprice'],
  invoice: ['price', 'po'], pay: ['price', 'po'], po_del: ['po'], po_return: ['receive', 'po'],
  sup_balance: ['suppliers', 'po', 'finance'], sup_pay: ['sup_balance'],
};
export const permParents = (k) => PARENTS[k] ?? (k.endsWith('_edit') ? [k.slice(0, -5)] : []);

// Sections: [icon, titles, page permission, items]; item: [key, [ar, en] title, [ar, en] explanation]
export const PERM_SECTIONS = [
  { id: 'mrequests', ico: '🔧', title: ['طلبات شراء الصيانة', 'Maintenance requests'], page: 'view_mrequests', items: [
    ['view_mrequests', ['يرى طلبات الصيانة', 'Sees maintenance requests'], ['تظهر له الصفحة، ويرى فيها الطلبات التي قدّمها هو.', 'The page opens for them, with the requests they submitted.']],
    ['see_all_mpr', ['يرى طلبات كل الموظفين', 'Sees everyone’s requests'], ['يرى أيضاً ما قدّمه غيره. إذا أوقفتها يرى طلباته فقط.', 'Also sees what others submitted. When off, only their own.']],
    ['view_mprices', ['يرى السعر والمورد', 'Sees price and supplier'], ['يظهر له سعر كل مادة واسم المورد داخل الطلب. من يسعّر أو يوافق يراهما دائماً.', 'Item prices and the supplier show inside the request. Whoever prices or approves always sees them.']],
    ['mpr', ['يقدّم طلب صيانة', 'Submits a maintenance request'], ['يكتب طلباً جديداً ويرسله للموافقة.', 'Writes a new request and sends it for approval.']],
    ['mrfq', ['يطلب عروض أسعار', 'Asks for quotations'], ['يرسل الطلب إلى الموردين ليعطوا أسعارهم.', 'Sends the request to suppliers for their prices.']],
    ['mprice', ['يسعّر الطلب ويختار المورد', 'Prices the request and picks the supplier'], ['يكتب سعر كل مادة، ويحدد من سنشتري منه.', 'Types each price and chooses who we buy from.']],
    ['mprop', ['يوافق كمسؤول قسم العقار', 'Approves as property manager'], ['يوافق أو يرفض أو يرجّع الطلب، بعد التسعير.', 'Approves, rejects or returns, after pricing.']],
    ['mgm', ['يوافق كمدير عام', 'Approves as general manager'], ['يوافق أو يرفض أو يرجّع الطلب، بعد مسؤول قسم العقار.', 'Approves, rejects or returns, after the property manager.']],
    ['mfinance', ['يوافق كمالية', 'Approves as finance'], ['يوافق أو يرفض أو يرجّع الطلب، بعد المدير العام.', 'Approves, rejects or returns, after the general manager.']],
    ['mprice_final', ['يعتمد نهائياً', 'Gives the final approval'], ['آخر خطوة: يصدر أمر الشراء للمورد.', 'Last step: issues the purchase order.']],
    ['minvoice', ['يرفع الفاتورة', 'Uploads the invoice'], ['يضيف رقم فاتورة المورد وصورتها.', 'Adds the supplier invoice number and file.']],
    ['mpay', ['يسجّل الدفع', 'Records the payment'], ['يكتب أننا دفعنا للمورد، ويرفق إثبات الدفع.', 'Records that we paid the supplier and attaches the proof.']],
    ['del_mpr', ['يلغي أو يحذف طلبات غيره', 'Cancels or deletes others’ requests'], ['قبل تسعيرها فقط. كل موظف يقدر أن يلغي طلبه هو.', 'Only before pricing. Everyone can cancel their own request.']],
  ] },
  { id: 'requests', ico: '🏗️', title: ['طلبات شراء المقاولات', 'Contracting requests'], page: 'view_requests', items: [
    ['view_requests', ['يرى طلبات المقاولات', 'Sees contracting requests'], ['تظهر له الصفحة، ويرى فيها الطلبات التي قدّمها هو.', 'The page opens for them, with the requests they submitted.']],
    ['see_all_pr', ['يرى طلبات كل الموظفين', 'Sees everyone’s requests'], ['يرى أيضاً ما قدّمه غيره. إذا أوقفتها يرى طلباته فقط.', 'Also sees what others submitted. When off, only their own.']],
    ['pr', ['يقدّم طلب مقاولات', 'Submits a contracting request'], ['يكتب طلباً جديداً لقسيمة ويرسله للموافقة.', 'Writes a new request for a plot and sends it for approval.']],
    ['pr_store', ['يقدّم طلباً للمخزن', 'Requests for the store'], ['يطلب مواد للتخزين في المخزن.', 'Requests materials to keep in stock.']],
    ['rfq', ['يطلب عروض أسعار', 'Asks for quotations'], ['يرسل الطلب إلى الموردين ليعطوا أسعارهم.', 'Sends the request to suppliers for their prices.']],
    ['price', ['يسعّر الطلب ويختار المورد', 'Prices the request and picks the supplier'], ['يكتب سعر كل مادة، ويحدد من سنشتري منه.', 'Types each price and chooses who we buy from.']],
    ['gm', ['يوافق كمدير عام', 'Approves as general manager'], ['يوافق أو يرفض أو يرجّع الطلب، بعد التسعير.', 'Approves, rejects or returns, after pricing.']],
    ['finance', ['يوافق كمالية', 'Approves as finance'], ['يوافق أو يرفض أو يرجّع الطلب، بعد المدير العام.', 'Approves, rejects or returns, after the general manager.']],
    ['price_final', ['يعتمد نهائياً', 'Gives the final approval'], ['آخر خطوة: يصدر أمر الشراء للمورد.', 'Last step: issues the purchase order.']],
    ['del_pr', ['يلغي أو يحذف طلبات غيره', 'Cancels or deletes others’ requests'], ['قبل تسعيرها فقط. كل موظف يقدر أن يلغي طلبه هو.', 'Only before pricing. Everyone can cancel their own request.']],
  ] },
  { id: 'orders', ico: '🧾', title: ['أوامر الشراء', 'Purchase orders'], page: 'view_orders', items: [
    ['view_orders', ['يرى أوامر الشراء', 'Sees purchase orders'], ['تظهر له الصفحة وفيها الأوامر ومبالغها.', 'The page opens for them, with orders and amounts.']],
    ['po', ['ينشئ أمر شراء مباشر', 'Creates a direct order'], ['يكتب أمراً للمورد بدون طلب شراء قبله، ويرسله له.', 'Writes an order without a request before it, and sends it.']],
    ['po_edit', ['يعدّل أمر الشراء', 'Edits an order'], ['يغيّر المواد والأسعار قبل الاعتماد، والخصم في أي وقت.', 'Changes items and prices before approval, and the discount any time.']],
    ['approve', ['يعتمد الأمر المباشر', 'Approves a direct order'], ['يوافق على الأمر قبل إرساله إلى المورد.', 'Approves the order before it goes to the supplier.']],
    ['receive', ['يستلم البضاعة', 'Receives goods'], ['يسجّل أن المواد وصلت، وكم وصل منها.', 'Records what arrived and how much.']],
    ['po_return', ['يرجّع بضاعة للمورد', 'Returns goods'], ['يسجّل مواد رجعت إلى المورد.', 'Records materials sent back to the supplier.']],
    ['invoice', ['يرفع الفاتورة', 'Uploads the invoice'], ['يضيف رقم فاتورة المورد وصورتها.', 'Adds the supplier invoice number and file.']],
    ['pay', ['يسجّل الدفع', 'Records the payment'], ['يكتب أننا دفعنا للمورد، ويرفق إثبات الدفع.', 'Records that we paid the supplier and attaches the proof.']],
    ['po_del', ['يلغي أو يحذف أمر شراء', 'Cancels or deletes an order'], ['يوقف الأمر قبل استلامه، أو يمسحه قبل اعتماده.', 'Stops an order before it is received, or removes it before approval.']],
  ] },
  { id: 'buildings', ico: '🏢', title: ['القسائم', 'Plots'], page: 'view_buildings', items: [
    ['view_buildings', ['يرى القسائم', 'Sees plots'], ['تظهر له الصفحة وفيها القسائم ووحداتها.', 'The page opens for them, with plots and units.']],
    ['buildings', ['يضيف قسيمة', 'Adds a plot'], ['يدخل قسيمة جديدة في النظام.', 'Enters a new plot.']],
    ['buildings_edit', ['يعدّل بيانات القسيمة', 'Edits plot details'], ['يغيّر العنوان والمالك والحارس.', 'Changes the address, owner and guard.']],
    ['units_add', ['يضيف وحدات', 'Adds units'], ['يدخل شققاً ووحدات وأجهزتها داخل القسيمة.', 'Enters new units and their equipment.']],
    ['units_edit', ['يعدّل الوحدات ويحذفها', 'Edits and deletes units'], ['يغيّر بيانات وحدة موجودة أو أجهزتها، أو يمسحها.', 'Changes or removes existing units and their equipment.']],
    ['warranty_add', ['يضيف كفالات', 'Adds warranties'], ['يسجّل كفالة جهاز أو عمل لوحدة.', 'Records a warranty for a unit.']],
    ['warranty_edit', ['يعدّل الكفالات ويحذفها', 'Edits and deletes warranties'], ['يغيّر كفالة موجودة أو يمسحها.', 'Changes or removes an existing warranty.']],
    ['del_buildings', ['يحذف قسيمة', 'Deletes a plot'], ['يمسح القسيمة نهائياً من النظام.', 'Removes the plot for good.']],
  ] },
  { id: 'stock', ico: '📦', title: ['المخزون', 'Stock'], page: 'view_stock', items: [
    ['view_stock', ['يرى المخزون', 'Sees stock'], ['يعرف كم بقي من كل مادة في كل مخزن.', 'Knows how much is left of each item.']],
    ['view_movements', ['يرى حركات المخزون', 'Sees stock movements'], ['يعرف ماذا دخل وماذا خرج، ومتى.', 'Knows what came in and went out, and when.']],
    ['move_in', ['يُدخل مواد', 'Adds materials'], ['يسجّل مواد دخلت إلى المخزن.', 'Records materials coming in.']],
    ['move_out', ['يصرف مواد', 'Issues materials'], ['يسجّل مواد خرجت لقسيمة أو وحدة.', 'Records materials going to a plot or unit.']],
    ['move_transfer', ['ينقل بين المخازن', 'Moves between stores'], ['ينقل مواد من مخزن إلى مخزن آخر.', 'Moves materials from one store to another.']],
    ['move_adjust', ['يصحّح الكمية', 'Corrects quantities'], ['يعدّل الرصيد بعد الجرد.', 'Fixes the balance after a count.']],
  ] },
  { id: 'suppliers', ico: '🚚', title: ['الموردون', 'Suppliers'], page: 'view_suppliers', items: [
    ['view_suppliers', ['يرى الموردين', 'Sees suppliers'], ['تظهر له الصفحة وفيها أسماء الموردين وأرقامهم.', 'The page opens for them, with names and numbers.']],
    ['suppliers', ['يضيف مورداً', 'Adds a supplier'], ['يدخل مورداً جديداً.', 'Enters a new supplier.']],
    ['suppliers_edit', ['يعدّل بيانات المورد', 'Edits a supplier'], ['يغيّر الاسم أو الهاتف أو المواد.', 'Changes the name, phone or items.']],
    ['sup_balance', ['يرى حساب المورد', 'Sees the supplier account'], ['يعرف كم دفعنا له مقدماً وكم بقي منه.', 'Knows what we prepaid and what is left.']],
    ['sup_pay', ['يسجّل دفعات حساب المورد', 'Records supplier account payments'], ['يكتب مبلغاً دفعناه مقدماً للمورد أو سحبناه منه.', 'Records money paid in advance or withdrawn.']],
    ['del_suppliers', ['يحذف مورداً', 'Deletes a supplier'], ['يمسح المورد نهائياً من النظام.', 'Removes the supplier for good.']],
  ] },
  { id: 'catalog', ico: '🏷️', title: ['الأصناف والتصنيفات والمخازن', 'Items, categories and stores'], items: [
    ['view_items', ['يرى الأصناف', 'Sees items'], ['تظهر له قائمة المواد.', 'The list of materials opens for them.']],
    ['items', ['يضيف صنفاً', 'Adds an item'], ['يدخل مادة جديدة.', 'Enters a new material.'], 'view_items'],
    ['items_edit', ['يعدّل صنفاً', 'Edits an item'], ['يغيّر اسم المادة أو وحدتها.', 'Changes the name or unit.'], 'view_items'],
    ['del_items', ['يحذف صنفاً', 'Deletes an item'], ['يمسح المادة نهائياً.', 'Removes the material for good.'], 'view_items'],
    ['view_categories', ['يرى التصنيفات', 'Sees categories'], ['تظهر له أنواع المواد، مثل كهرباء وسباكة.', 'Types of materials, like electrical and plumbing.']],
    ['categories', ['يضيف تصنيفاً', 'Adds a category'], ['يدخل نوعاً جديداً.', 'Enters a new type.'], 'view_categories'],
    ['categories_edit', ['يعدّل تصنيفاً', 'Edits a category'], ['يغيّر اسم النوع.', 'Changes the type name.'], 'view_categories'],
    ['del_categories', ['يحذف تصنيفاً', 'Deletes a category'], ['يمسح النوع نهائياً.', 'Removes the type for good.'], 'view_categories'],
    ['view_warehouses', ['يرى المخازن', 'Sees stores'], ['تظهر له قائمة المخازن.', 'The list of stores opens for them.']],
    ['warehouses', ['يضيف مخزناً', 'Adds a store'], ['يدخل مخزناً جديداً.', 'Enters a new store.'], 'view_warehouses'],
    ['warehouses_edit', ['يعدّل مخزناً', 'Edits a store'], ['يغيّر اسم المخزن أو بياناته.', 'Changes the store details.'], 'view_warehouses'],
    ['del_warehouses', ['يحذف مخزناً', 'Deletes a store'], ['يمسح المخزن نهائياً.', 'Removes the store for good.'], 'view_warehouses'],
  ] },
  { id: 'reports', ico: '📊', title: ['لوحة المؤشرات والتقارير', 'Dashboard and reports'], items: [
    ['view_dashboard', ['يرى لوحة المؤشرات', 'Sees the dashboard'], ['ملخص الأرقام والتنبيهات عند فتح الموقع.', 'A summary of numbers and alerts.']],
    ['view_rep_plots', ['تقرير مصروف القسائم', 'Plot spending report'], ['كم صرفنا على كل قسيمة، صيانة ومقاولات.', 'What we spent on each plot.']],
    ['view_rep_consumption', ['تقرير الاستهلاك حسب القسيمة', 'Consumption by plot report'], ['المواد التي استُهلكت في كل قسيمة وقيمتها.', 'Materials used in each plot and their value.']],
    ['view_rep_units', ['تقرير الوحدات', 'Units report'], ['ما صُرف على كل شقة أو وحدة.', 'What was spent on each unit.']],
    ['view_po_details', ['يرى المورد وأوامر المقاولات', 'Sees supplier and contracting orders'], ['يظهران له داخل التقارير وصفحة القسيمة. من يرى أوامر الشراء يراهما دائماً.', 'They show inside reports and the plot page. Whoever sees purchase orders always sees them.']],
    ['view_rep_monthly', ['تقرير الملخص الشهري', 'Monthly summary report'], ['مصروف الشهر مقارنة بالشهر السابق.', 'This month compared with the last.']],
    ['view_rep_valuation', ['تقرير تقييم المخزون', 'Stock value report'], ['قيمة المواد الموجودة في المخازن.', 'The value of materials in the stores.']],
    ['view_rep_low', ['تقرير المواد الناقصة', 'Low stock report'], ['المواد التي قاربت على الانتهاء.', 'Materials about to run out.']],
    ['view_rep_item', ['تقرير الصنف', 'Item report'], ['كل ما اشتريناه من مادة معيّنة وأسعارها.', 'Everything bought of one item and its prices.']],
    ['view_rep_movements', ['تقرير حركات المخزن', 'Stock movements report'], ['ما دخل وخرج خلال فترة تختارها.', 'What came in and out in a period.']],
    ['view_rep_purchases', ['تقرير المشتريات حسب المورد', 'Purchases by supplier report'], ['ما اشتريناه من كل مورد وقيمته.', 'What we bought from each supplier.']],
    ['view_rep_payments', ['تقرير الفواتير المدفوعة وغير المدفوعة', 'Paid and unpaid invoices report'], ['ما دفعناه وما بقي علينا.', 'What we paid and what we still owe.']],
    ['view_rep_returns', ['تقرير المرتجعات', 'Returns report'], ['المواد التي رجعت إلى الموردين.', 'Materials sent back to suppliers.']],
    ['view_rep_suppliers', ['تقرير كشف حساب الموردين', 'Supplier statement report'], ['حساب كل مورد: لنا وعلينا. يحتاج «يرى حساب المورد».', 'Each supplier’s account. Needs “Sees the supplier account”.']],
    ['view_rep_transport', ['تقرير تكلفة النقل', 'Transport cost report'], ['ما دفعناه للنقل في كل قسيمة.', 'What we paid for transport per plot.']],
    ['view_rep_speed', ['تقرير تقييم الأداء', 'Performance evaluation report'], ['سرعة الشراء وكم وفّرنا، للمقاولات وللصيانة كل واحد وحده.', 'How fast we buy and what we saved, for contracting and maintenance separately.']],
  ] },
];
const ITEMS = PERM_SECTIONS.flatMap((s) => s.items.map(([key, title, desc, page]) => ({ key, title, desc, sec: s, page: page ?? s.page })));
const ITEM = new Map(ITEMS.map((i) => [i.key, i]));
export const PERM_KEYS = ITEMS.map((i) => i.key);
export const permItem = (k) => ITEM.get(k);

// Not shown: true when one of their parts is on (the reports page itself, and the older combined permissions)
const GROUP = {
  view_reports: PERM_KEYS.filter((k) => k.startsWith('view_rep_')),
  move: ['move_in', 'move_out', 'move_transfer', 'move_adjust'],
  delete: PERM_KEYS.filter((k) => k.startsWith('del_')),
};
// Approval steps work from the approvals inbox: the page may stay hidden for the account
const INBOX = ['mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'price', 'gm', 'finance', 'price_final'];
// The page a permission needs so its buttons can be reached (null: none, or it works from the inbox)
export const permNeeds = (k) => {
  if (INBOX.includes(k)) return null;
  if (k.startsWith('move_')) return 'view_movements';
  const p = ITEM.get(k)?.page;
  return p && p !== k && !k.startsWith('view_rep_') && k !== 'view_movements' ? p : null;
};
// Acting on others' requests is impossible without seeing them
const SEE_ALL = {
  see_all_mpr: ['mprice', 'mprop', 'mgm', 'mfinance', 'mprice_final', 'minvoice', 'mpay', 'del_mpr'],
  see_all_pr: ['price', 'gm', 'finance', 'price_final', 'del_pr'],
};
// Reports made of purchase orders: they need the orders page or «يرى المورد وأوامر المقاولات»
export const PO_REPORTS = ['item', 'purchases', 'payments', 'returns', 'transport', 'monthly', 'speed'];
// Every other switch to turn on together with k, so that k works (vals: the switches as they are now)
export const permOpens = (k, vals) => {
  const need = [permNeeds(k), ...Object.keys(SEE_ALL).filter((s) => SEE_ALL[s].includes(k))];
  if (k === 'sup_pay' || k === 'view_rep_suppliers') need.push('sup_balance');
  if (k.startsWith('view_rep_') && PO_REPORTS.includes(k.slice(9)) && !vals.view_orders) need.push('view_po_details');
  return need.filter((x) => x && !vals[x]);
};
// Shown as on only while the page that carries it is open
const carrier = (k) => (k.startsWith('view_rep_') || k === 'view_po_details' ? 'view_reports' : ['see_all_pr', 'see_all_mpr', 'view_mprices'].includes(k) ? permNeeds(k) : null);

export function makePerms(roleDefault) {
  // Effective value for a role + the account's stored permissions (same as public.perm_eff in the database)
  const eff = (role, ov, k) => {
    if (role === 'admin') return true;
    if (typeof ov?.[k] === 'boolean') return ov[k];
    const ps = permParents(k);
    return ps.length ? ps.some((p) => eff(role, ov, p)) : roleDefault(role, k);
  };
  // What the account can really do, as the switches show it
  const values = (role, ov) => Object.fromEntries(PERM_KEYS.map((k) => [k, eff(role, ov, k)
    && (!(k.startsWith('view_rep_') || k === 'view_po_details') || eff(role, ov, 'view_reports'))]));
  const active = (vals) => PERM_KEYS.filter((k) => {
    const c = carrier(k);
    return vals[k] && (!c || (c === 'view_reports' ? GROUP.view_reports.some((r) => vals[r]) : vals[c]));
  });
  // Stored permissions for a set of switches: only what differs from the role, parents before their parts
  const build = (role, vals) => {
    const out = {};
    const all = { ...vals };
    Object.entries(GROUP).forEach(([g, ks]) => { all[g] = ks.some((k) => vals[k]); });
    const done = new Set();
    const put = (k) => {
      if (done.has(k) || !(k in all)) return;
      done.add(k);
      permParents(k).forEach(put);
      if (eff(role, out, k) !== all[k]) out[k] = all[k];
    };
    Object.keys(all).forEach(put);
    return out;
  };
  return { eff, values, active, build };
}
