// =====================================================================
//  رمز التحقق الثاني عند الدخول: شاشة الرمز، والتفعيل، ورموز الاسترجاع
//  الحماية نفسها في قاعدة البيانات: supabase/mfa_login.sql
// =====================================================================

// "١٢٣ ٤٥٦" → "123456"
const digits = (v) => String(v ?? '').replace(/[٠-٩]/g, (d) => String(d.charCodeAt(0) - 0x660)).replace(/[۰-۹]/g, (d) => String(d.charCodeAt(0) - 0x6f0)).replace(/\D/g, '').slice(0, 6);

export function makeMfa({ sb, state, $, $$, t, esc, toast, errMsg, openModal, confirmBox, frame }) {
  const SENSITIVE = ['admin', 'general_manager'];
  const rpc = async (name, args) => {
    const { data, error } = await sb.rpc(name, args);
    if (error) throw error;
    return data;
  };
  const codeInput = (name = 'code') => `<input class="mfa-code" name="${name}" dir="ltr" inputmode="numeric" autocomplete="one-time-code" maxlength="7" placeholder="••••••" aria-label="${esc(t('mfa_code'))}">`;
  // digits only while typing; done() runs by itself at the sixth digit
  const bindCode = (input, done) => input.addEventListener('input', () => {
    const v = digits(input.value);
    if (input.value !== v) input.value = v;
    if (v.length === 6) done();
  });
  const verifyErr = (e) => (/invalid totp|verification_failed/i.test(`${e?.code} ${e?.message}`) ? new Error(t('mfa_bad')) : e);
  const totpFactors = async () => {
    const { data, error } = await sb.auth.mfa.listFactors();
    if (error) throw error;
    return data.all.filter((f) => f.factor_type === 'totp');
  };

  // signed in with the password only, on an account that has the code on?
  async function needed() {
    const { data } = await sb.auth.mfa.getAuthenticatorAssuranceLevel();
    if (data?.currentLevel !== 'aal1' || data?.nextLevel !== 'aal2') return false;
    const { data: st } = await sb.rpc('mfa_status');
    return st?.ok === false;   // ok: a recovery code was already used in this session
  }

  // ---- شاشة الرمز بعد كلمة السر ----
  function renderChallenge(onDone, byRecovery = false) {
    frame(`
      <div class="mfa-ico" aria-hidden="true">${byRecovery ? '🗝️' : '🔐'}</div>
      <h2>${esc(t(byRecovery ? 'mfa_rec_title' : 'mfa_title'))}</h2>
      <p class="sub">${esc(t(byRecovery ? 'mfa_rec_sub' : 'mfa_sub'))}</p>
      ${byRecovery ? `<input class="mfa-code rec" name="code" dir="ltr" autocomplete="off" autocapitalize="characters" spellcheck="false" maxlength="12" placeholder="XXXX-XXXX" aria-label="${esc(t('mfa_rec_title'))}">` : codeInput()}
      <p class="mfa-err" role="alert"></p>
      <button class="btn primary" style="width:100%;justify-content:center" type="submit">${esc(t('login'))}</button>
      <div class="switch"><a href="#" id="mfa-switch">${esc(t(byRecovery ? 'mfa_use_app' : 'mfa_lost'))}</a></div>
      <div class="switch"><a href="#" id="mfa-out">${esc(t('logout'))}</a></div>`);
    const form = $('#auth-form');
    const input = form.code;
    const err = $('.mfa-err', form);
    let busy = false;
    const submit = async () => {
      if (busy) return;
      busy = true;
      err.textContent = '';
      const btn = $('button[type=submit]', form);
      btn.disabled = true;
      try {
        if (byRecovery) {
          const r = await rpc('mfa_use_code', { p_code: input.value });
          if (!r?.ok) throw new Error(t(r?.locked ? 'mfa_locked' : 'mfa_rec_bad'));
          toast(`${t('mfa_left')}: ${r.left}`);
          await onDone();
        } else {
          if (digits(input.value).length < 6) throw new Error(t('mfa_six'));
          const factor = (await totpFactors()).find((f) => f.status === 'verified');
          if (!factor) return void await onDone();   // switched off meanwhile by the administrator
          const { error } = await sb.auth.mfa.challengeAndVerify({ factorId: factor.id, code: digits(input.value) });
          if (error) throw verifyErr(error);
          // the MFA_CHALLENGE_VERIFIED event opens the site, here and in the other open tabs
        }
      } catch (e) {
        err.textContent = errMsg(e);
        input.value = '';
        input.focus();
      } finally { busy = false; btn.disabled = false; }
    };
    form.onsubmit = (e) => { e.preventDefault(); submit(); };
    if (!byRecovery) bindCode(input, submit);
    $('#mfa-switch').onclick = (e) => { e.preventDefault(); renderChallenge(onDone, !byRecovery); };
    $('#mfa-out').onclick = (e) => { e.preventDefault(); sb.auth.signOut({ scope: 'local' }); };
    input.focus();
  }

  // ---- رموز الاسترجاع: عرض ونسخ وتنزيل ----
  const codesHtml = (codes) => `
    <p class="mfa-lead">${esc(t('mfa_codes_lead'))}</p>
    <div class="mfa-codes" dir="ltr">${codes.map((c) => `<code>${esc(c)}</code>`).join('')}</div>
    <div class="mfa-tools"><button type="button" class="btn sm" data-copy>⧉ ${esc(t('mfa_copy'))}</button>
      <button type="button" class="btn sm" data-dl>⤓ ${esc(t('mfa_download'))}</button></div>
    <label class="check mfa-saved"><input type="checkbox" name="saved"> ${esc(t('mfa_saved'))}</label>`;
  const copy = async (text) => {
    try { await navigator.clipboard.writeText(text); toast(t('mfa_copied')); } catch { toast(t('mfa_copy_fail'), true); }
  };
  const bindCodes = (root, codes) => {
    $('[data-copy]', root).onclick = () => copy(codes.join('\n'));
    $('[data-dl]', root).onclick = () => {
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob([`${t('mfa_file_head')}\n${state.profile.email ?? ''}\n\n${codes.join('\n')}\n`], { type: 'text/plain;charset=utf-8' }));
      a.download = `${t('mfa_file')}.txt`;
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    };
  };
  const mustSave = (form) => { if (!form.saved.checked) throw new Error(t('mfa_save_first')); };

  async function newCodes() {
    const codes = await rpc('mfa_new_codes');
    return openModal({ title: t('mfa_codes'), body: codesHtml(codes), submitLabel: t('mfa_done'), onOpen: (f) => bindCodes(f, codes),
      onDismiss: () => false, onSubmit: async (f) => { mustSave(f); return true; } });
  }

  // ---- التفعيل: ١) حفظ رموز الاسترجاع ٢) ربط الجوال. لا يصير الرمز إلزامياً قبل نجاح الخطوتين ----
  async function enroll() {
    // leftovers of a set-up that was closed half way
    for (const f of await totpFactors()) if (f.status !== 'verified') await sb.auth.mfa.unenroll({ factorId: f.id });
    const codes = await rpc('mfa_new_codes');
    let factor = null;
    const steps = (n) => `<ol class="mfa-steps">${['mfa_step1', 'mfa_step2'].map((k, i) => `<li class="${i + 1 < n ? 'done' : i + 1 === n ? 'on' : ''}"><i>${i + 1 < n ? '✓' : i + 1}</i>${esc(t(k))}</li>`).join('')}</ol>`;
    const ok = await openModal({
      title: t('mfa_setup'), submitLabel: t('mfa_next'), body: steps(1) + codesHtml(codes), onOpen: (f) => bindCodes(f, codes), onDismiss: () => false,
      onSubmit: async (form) => {
        if (!factor) {
          mustSave(form);
          const { data, error } = await sb.auth.mfa.enroll({ factorType: 'totp', issuer: 'Al-Inmaa Al-Binaa', friendlyName: `app-${Date.now()}` });
          if (error) throw error;
          factor = data;
          $('.modal-body', form).innerHTML = `${steps(2)}
            <p class="mfa-lead">${esc(t('mfa_scan'))}</p>
            <div class="mfa-qr"><img alt="QR" src="${esc(data.totp.qr_code)}"></div>
            <div class="mfa-tools"><a class="btn sm mfa-open" href="${esc(data.totp.uri)}">📱 ${esc(t('mfa_open'))}</a>
              <button type="button" class="btn sm" data-key>⧉ ${esc(t('mfa_key'))}</button></div>
            <p class="mfa-lead">${esc(t('mfa_enter'))}</p>${codeInput()}`;
          $('[data-key]', form).onclick = () => copy(data.totp.secret);
          const btn = $('button[type=submit]', form);
          btn.textContent = t('mfa_activate');
          bindCode(form.code, () => { if (!btn.disabled) form.requestSubmit(); });
          form.code.focus();
          return false;
        }
        if (digits(form.code.value).length < 6) throw new Error(t('mfa_six'));
        const { error } = await sb.auth.mfa.challengeAndVerify({ factorId: factor.id, code: digits(form.code.value) });
        if (error) { form.code.value = ''; form.code.focus(); throw verifyErr(error); }
        return true;
      },
    });
    if (ok) toast(t('mfa_on_ok'));
    else if (factor) await sb.auth.mfa.unenroll({ factorId: factor.id });
    return !!ok;
  }

  async function turnOff() {
    await rpc('mfa_reset');
    await sb.auth.refreshSession();
  }

  // ---- صفحة الإعدادات ----
  async function settings(box) {
    const draw = async () => {
      let st; let people = [];
      try {
        st = await rpc('mfa_status');
        if (state.profile.role === 'admin') people = (await rpc('mfa_people')).filter((p) => p.id !== state.profile.id);
      } catch { box.hidden = true; return; }
      if (!st.on && !SENSITIVE.includes(state.profile.role)) { box.hidden = true; return; }
      const badge = (on) => `<span class="badge ${on ? 'ok' : 'warn'}">${esc(t(on ? 'mfa_is_on' : 'mfa_is_off'))}</span>`;
      box.hidden = false;
      box.innerHTML = `
        <div class="set-row">
          <div class="set-label"><b>🔐 ${esc(t('mfa_name'))} ${badge(st.on)}</b><small>${esc(t('mfa_hint'))}</small>
            ${st.on ? `<small${st.left < 3 ? ' class="mfa-low"' : ''}>${esc(t('mfa_left'))}: ${st.left}</small>` : ''}</div>
          <div class="mfa-btns">${st.on ? `
            <button type="button" class="btn" data-a="codes">${esc(t('mfa_new_codes'))}</button>
            <button type="button" class="btn" data-a="move">${esc(t('mfa_move'))}</button>
            <button type="button" class="btn danger" data-a="off">${esc(t('mfa_off'))}</button>`
            : `<button type="button" class="btn primary" data-a="on">${esc(t('mfa_turn_on'))}</button>`}</div>
        </div>
        ${people.map((p) => `<div class="set-row">
          <div class="set-label"><b>${esc(p.full_name)} ${badge(p.enabled)}</b><small>${esc(t(`role_${p.role}`))}</small></div>
          ${p.enabled ? `<button type="button" class="btn" data-reset="${esc(p.id)}">${esc(t('mfa_reset_other'))}</button>` : ''}</div>`).join('')}`;
      const run = (b, fn) => { b.onclick = async () => {
        b.disabled = true;
        try { await fn(); } catch (e) { toast(errMsg(e), true); }
        await draw();
      }; };
      const acts = {
        on: enroll, codes: newCodes,
        move: async () => { if (await confirmBox(t('mfa_move_ask'))) { await turnOff(); await enroll(); } },
        off: async () => { if (await confirmBox(t('mfa_off_ask'))) { await turnOff(); toast(t('mfa_off_ok')); } },
      };
      $$('[data-a]', box).forEach((b) => run(b, acts[b.dataset.a]));
      $$('[data-reset]', box).forEach((b) => run(b, async () => {
        if (await confirmBox(t('mfa_reset_ask'))) { await rpc('mfa_reset', { p_user: b.dataset.reset }); toast(t('mfa_off_ok')); }
      }));
    };
    await draw();
  }

  // ---- تذكير في لوحة المؤشرات لمدير النظام والمدير العام حتى يفعّلاه ----
  async function nudge(el) {
    const snooze = `mfaLater:${state.profile.id}`;
    if (!SENSITIVE.includes(state.profile.role) || Number(localStorage.getItem(snooze)) > Date.now()) return;
    const { data: st } = await sb.rpc('mfa_status');
    if (!st || st.on || !el.isConnected || !$('.hero', el)) return;
    const box = document.createElement('div');
    box.className = 'mfa-nudge';
    box.innerHTML = `<span class="mfa-nudge-ico" aria-hidden="true">🔐</span><div><b>${esc(t('mfa_nudge'))}</b><small>${esc(t('mfa_nudge_sub'))}</small></div>
      <button type="button" class="btn primary" data-go>${esc(t('mfa_turn_on'))}</button><button type="button" class="btn" data-later>${esc(t('mfa_later'))}</button>`;
    $('.hero', el).after(box);
    $('[data-later]', box).onclick = () => { localStorage.setItem(snooze, String(Date.now() + 7 * 864e5)); box.remove(); };
    $('[data-go]', box).onclick = async (e) => {
      e.currentTarget.disabled = true;
      try { if (await enroll()) box.remove(); } catch (err) { toast(errMsg(err), true); }
      if (box.isConnected) $('[data-go]', box).disabled = false;
    };
  }

  return { needed, renderChallenge, settings, nudge };
}
