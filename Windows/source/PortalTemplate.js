(() => {
  const cfg = /*CAMPUS_CONFIG*/;
  if (location.origin !== cfg.origin) return 'wrong-origin';
  // Dr.COM's PC login opens an independent status window before posting the
  // main form. Match its rendered control and live URL variables together;
  // a title, a logout URL in source, or an unexecuted Msg=15 branch is not proof.
  const drcomStatus = (() => {
    if ((document.title || '').trim().toLowerCase() !== 'logout' ||
        document.querySelector('input[type="password"]')) return false;
    const logout = [...document.querySelectorAll('a[href]')].some(a =>
      a.getClientRects().length && /^javascript:\s*wc\s*\(\s*\)\s*;?$/i.test(a.getAttribute('href') || '') &&
      (a.textContent || '').replace(/\s+/g, '') === '注销');
    if (!logout || typeof window.url2 !== 'string') return false;
    try {
      const url = new URL(window.url2, location.href);
      return url.hostname === new URL(cfg.origin).hostname && /^https?:$/.test(url.protocol) &&
        !url.username && !url.password && /^\/F\.htm$/i.test(url.pathname);
    } catch (_) { return false; }
  })();
  const drcomResult = /^信息返回(?:窗|窗口)?$/.test((document.title || '').trim()) &&
    /^(?:0|[1-9]\d{0,2})$/.test(String(window.Msg)) &&
    !document.querySelector('input[type="password"]');
  if (drcomStatus || (drcomResult && Number(window.Msg) === 15)) return 'authenticated';
  if (drcomResult && Number(window.Msg) !== 0 && Number(window.Msg) !== 14)
    return 'authentication-rejected:DRCOM_' + Number(window.Msg);
  if (cfg.drcomOnly) return 'not-authenticated';
  // A cached a79 document is not proof of a live session on a later reconnect.
  const gatewayAccountStatus = (() => {
    if (!/^\/a79\.htm$/i.test(location.pathname) || document.querySelector('input[type="password"]')) return false;
    const form = document.querySelector('form[name="f1"]');
    const button = form?.querySelector('input[type="button"][name="logout"]');
    const usage = form?.querySelector('[name="PageTips"]')?.innerText || '';
    return !!button?.getClientRects().length && !button.disabled &&
      /^注销(?:\(logout\))?$/i.test(button.value.replace(/\s+/g, '')) &&
      /^(?:javascript:\s*)?wc\s*\(\s*\)\s*;?$/i.test((button.getAttribute('onclick') || '').trim()) &&
      usage.includes('已使用时间') && usage.includes('已使用流量');
  })();
  if (gatewayAccountStatus) return 'authenticated';
  // SRun renders these usage fields only after its live online check succeeds.
  const srunAccountRoute = /^\/srun_portal_(?:pc|phone)\/?$/.test(location.pathname);
  const srunStatusRoute = /^\/srun_portal_success(?:_mobile)?\/?$/.test(location.pathname);
  const srunSuccess = srunStatusRoute && (() => {
    const panel = document.querySelector('#app .panel-login');
    if (!panel || panel.querySelector('input[type="password"]')) return false;
    const logout = panel.querySelector('button#logout');
    const account = panel.querySelector('span#username.value');
    const usage = panel.querySelector('span#used-time.value,span#used-flow.value');
    const populated = field => {
      const value = field?.textContent.trim();
      return !!field?.getClientRects().length && !!value && value !== '-';
    };
    return !!logout?.getClientRects().length && populated(account) && populated(usage);
  })();
  const srunVisible = element => element?.getClientRects().length &&
    !element.closest('[hidden],[inert],[aria-hidden="true"]') &&
    !['hidden', 'collapse'].includes(getComputedStyle(element).visibility);
  const srunConfirmText = () => {
    const section = document.querySelector('.component.dialog.confirm.active .section');
    return srunVisible(section) ? section.textContent.trim() : null;
  };
  // A new, visible SRun Pro rejection after the account button was clicked.
  const srunRejected = srunAccountRoute && window.__campusSubmitted &&
    window.__campusSrunConfirmBefore !== undefined ? (() => {
    const captcha = document.querySelector('#captcha');
    if (srunVisible(captcha) && !captcha.disabled) return null;
    const text = srunConfirmText();
    if (!text || text === window.__campusSrunConfirmBefore || /验证码|captcha|vcode/i.test(text)) return null;
    const code = text.match(/^E\d{4,8}(?![\w])/)?.[0];
    const rejected = /(?:用户名|账号|密码|认证|登录|登陆).{0,12}(?:错误|不正确|失败|无效|停用|拒绝|不存在|欠费|超限)|(?:并发|在线设备|终端数量).{0,12}(?:超限|上限|限制)|(?:login|authentication)\s+(?:failed|denied)|(?:incorrect|invalid)\s+(?:account|username|password)/i.test(text);
    return code || (rejected ? '' : null);
  })() : null;
  const outcome = window.__campusSubmitAttempt?.result;
  const successPage = location.pathname === '/eportal/success.jsp' &&
    !!new URLSearchParams(location.search).get('userIndex');
  const zportalSuccess = /^\/zportal\/goToAuthResult\/?$/.test(location.pathname || '') && (() => {
    const form = document.querySelector('form#hidden_form[method="post"]');
    const logout = document.querySelector('#logout_submit');
    if (!form || !logout || !logout.getClientRects().length || document.querySelector('#login_submit')) return false;
    const action = new URL(form.action, location.href);
    return action.origin === cfg.origin && action.pathname === '/zportal/logout' &&
      ['userName','userIp','deviceIp'].every(name => form.querySelector('input[type="hidden"][name="'+name+'"]'));
  })();
  if (successPage || zportalSuccess || srunSuccess || outcome === 'success') return 'authenticated';
  if (outcome === 'fail') return 'authentication-rejected' + (window.__campusSubmitAttempt?.failureCode ? ':' + window.__campusSubmitAttempt.failureCode : '');
  if (srunRejected !== null) return 'authentication-rejected' + (srunRejected ? ':' + srunRejected : '');
  if (outcome === 'request-error') return 'authentication-request-failed';
  if (cfg.statusOnly) return window.__campusSubmitted ? 'awaiting-authentication' : 'not-submitted';
  if (srunStatusRoute) return 'waiting-ready';
  const pending = cfg.confirmSubmit && window.__campusSubmitAttempt;
  if (pending && pending.failed) return 'submission-unconfirmed';
  if (window.__campusSubmitted) return 'already-submitted';
  if (pending && pending.handlerStarted) {
    if (pending.failed || Date.now() - pending.startedAt >= 8000) return 'submission-unconfirmed';
    return 'waiting-submit';
  }
  if (document.readyState === 'loading') return 'waiting-ready';
  const ready = window.__campusReady;
  if (ready && (ready.failed || !ready.pageInfo || !ready.getServices)) return 'waiting-ready';
  const visible = e => e && !e.disabled && e.getClientRects().length > 0;
  const editable = e => e instanceof HTMLInputElement && !e.disabled && !e.readOnly;
  let user, pass, submit, portalUser, portalPass, portalButton, zportalUser, zportalPass, zportalButton, accountButton, srunButton, domainAccountButton, gportalForm, gportalUser, gportalPass, gportalButton;
  const tipFor = input => input === portalUser ? document.querySelector('#username_tip') :
    input === portalPass ? document.querySelector('#pwd_tip') || document.querySelector('#passwordIn_1') : input === zportalPass ? input.form?.querySelector('input#tx[type="text"]') : null;
  const available = input => editable(input) && (visible(input) ||
    ((portalButton || zportalButton) && visible(tipFor(input))));
  const lfForm = location.pathname.startsWith('/lfradius/libs/portal/unify/portal.php/login/') ?
    document.querySelector('form#_wifi_login[name="_wifi_login"]') : null;
  try {
    // The LFRadius "用户登录" button submits its named form through an inline handler.
    const lfUser = lfForm?.querySelector('input[type="text"][name="usrname"]');
    const lfPass = lfForm?.querySelector('input[type="password"][name="passwd"]');
    const lfButton = lfForm?.querySelector('button#_wifi_btn_login[type="button"]');
    if (lfForm) {
      const action = new URL(lfForm.action, location.href);
      if (lfForm.method !== 'post' || action.origin !== location.origin ||
          action.pathname.replace(/\/$/, '') !== '/lfradius/libs/portal/unify/portal.php/login/cmcc_login' ||
          lfUser?.form !== lfForm || lfPass?.form !== lfForm || cfg.requireNormalAccount) return 'missing-fields';
      if (lfButton?.form !== lfForm || !/^\s*document\.forms\[(['"])_wifi_login\1\]\.submit\(\)\s*;?\s*$/.test(lfButton.getAttribute('onclick') || ''))
        return 'missing-submit';
    }
    // Ruijie ePortal displays readonly tips over hidden real inputs. Its login
    // control is an image-only anchor, so text/button heuristics cannot find it.
    portalUser = document.querySelector('#username');
    portalPass = document.querySelector('#pwd');
    portalButton = document.querySelector('#loginLink');
    if (!editable(portalUser) || portalUser.type !== 'text' ||
        !editable(portalPass) || portalPass.type !== 'password' || !portalButton) {
      portalUser = portalPass = portalButton = null;
    }
    // Inspected CMCC union page: use its original prompt and checkform handler.
    if (!portalButton) {
      const button = document.querySelector('#login_btn');
      const prompt = document.querySelector('#passwordIn_1');
      const account = document.querySelector('#username');
      const secret = document.querySelector('#pwd');
      if (editable(account) && account.type === 'text' && editable(secret) && secret.type === 'password' &&
          editable(prompt) && prompt.type === 'text' && /checkform\s*\(/.test(button?.getAttribute('onclick') || '') &&
          typeof window.checkform === 'function' && typeof window.hidePassword === 'function') {
        portalUser = account; portalPass = secret; portalButton = button;
      }
    }
    // Unknown ePortal variants retain full-load behavior; only inspected initialization is accelerated.
    if (portalButton && !ready && document.readyState !== 'complete') return 'waiting-ready';
    // Inspected zPortal uses #tx as a visible password prompt over #password.
    // Match the complete form so the separate QR-code login button is not chosen.
    const zform = document.querySelector('form#login_form');
    zportalUser = zform?.querySelector('input#user_name[name="username"]');
    zportalPass = zform?.querySelector('input#password[name="pwd"][type="password"]');
    zportalButton = zform?.querySelector('button#login_submit[type="button"]');
    if (!editable(zportalUser) || !editable(zportalPass) || !zportalButton ||
        zportalUser.form !== zform || zportalPass.form !== zform || zportalButton.form !== zform) {
      zportalUser = zportalPass = zportalButton = null;
    }
    // Inspected Gportal page contains login, registration, reset and binding
    // forms together. Never let another password form receive login credentials.
    gportalForm = /^\/gportal(?:\/|$)/.test(location.pathname) ? document.querySelector('form#frmLogin') : null;
    if (gportalForm) {
      gportalUser = gportalForm.querySelector('input#first_name[type="text"]');
      gportalPass = gportalForm.querySelector('input#first_password[type="password"]');
      if (!editable(gportalUser) || !editable(gportalPass) || gportalUser.form !== gportalForm || gportalPass.form !== gportalForm)
        return 'missing-fields';
      const button = gportalForm.querySelector('input#first_button[type="button"]');
      gportalButton = button && /^\s*(?:javascript\s*:\s*)?login\s*\(\s*\)\s*;?\s*$/.test(button.getAttribute('onclick') || '') ? button : null;
    }
    // The gateway renderer uses f1 for normal accounts; other panels may contain their own passwords.
    const normalForm = document.querySelector('form[name="f1"]');
    const namedUser = normalForm?.querySelector('input[name="DDDDD"]');
    const namedPass = normalForm?.querySelector('input[type="password"][name="upass"]');
    const namedSubmit = normalForm?.querySelector('input[name="0MKKey"][type="button"],input[name="0MKKey"][type="submit"],input[name="0MKKey"][type="image"],button[name="0MKKey"]:not([type="reset"])');
    const normalAccount = normalForm && namedUser?.form === normalForm && namedPass?.form === normalForm &&
      namedSubmit?.form === normalForm && ['text','tel','email'].includes(namedUser.type) &&
      (visible(namedPass) || !!document.querySelector('script[src*="/eportal/extern/nanjingtiedao/"]'));
    if (cfg.requireNormalAccount && (!normalAccount || gportalForm)) return 'missing-fields';
    if (normalAccount && (!available(namedUser) || !available(namedPass))) return 'missing-fields';
    if (normalAccount && document.readyState !== 'complete') return 'waiting-ready';
    // The Pro theme shares its password field across several sign-in methods.
    // Scope the account fields to the panel containing the school's account button.
    srunButton = srunAccountRoute ? document.querySelector('.panel-login button#login-account[type="button"]') : null;
    const srunPanel = srunButton?.closest('.panel-login');
    const srunUser = srunPanel?.querySelector('input#username[type="text"]');
    const srunPass = srunPanel?.querySelector('input#password[type="password"]');
    if (srunPanel && (!editable(srunUser) || !editable(srunPass) || srunUser.form !== srunPass.form ||
        (srunButton.form && srunButton.form !== srunPass.form))) return 'missing-fields';
    pass = cfg.passwordSelector ? document.querySelector(cfg.passwordSelector) :
      lfForm ? lfPass : gportalForm ? gportalPass : normalAccount ? namedPass : portalPass || zportalPass || srunPass || [...document.querySelectorAll('input[type="password"]')].find(e => editable(e) && visible(e));
    const root = pass && pass.form ? pass.form : document;
    user = cfg.userSelector ? document.querySelector(cfg.userSelector) : lfForm ? lfUser : gportalForm ? gportalUser : normalAccount ? namedUser : portalUser || zportalUser || srunUser ||
      [...root.querySelectorAll('input:not([type="password"]):not([type="hidden"]):not([type="checkbox"]):not([type="radio"]):not([type="submit"]):not([type="button"])')]
      .filter(e => editable(e) && visible(e)).find(e => /user|account|student|phone|login|学号|账号|手机/i.test([e.name,e.id,e.placeholder,e.autocomplete].join(' ')));
    if (!user && !cfg.userSelector) user = [...root.querySelectorAll('input[type="text"],input[type="tel"],input[type="email"],input:not([type])')].find(e => editable(e) && visible(e));
    // User-inspected HAUST account button; preserve its own checkForm handler.
    const accountCandidate = root.querySelector('button#login-account[type="button"]');
    accountButton = accountCandidate &&
      /^\s*checkForm\s*\(\s*\)\s*;?\s*$/.test(accountCandidate.getAttribute('onclick') || '') &&
      (accountCandidate.textContent || '').trim() === '立即登录' ? accountCandidate : null;
    // Inspected SRun pro account page binds its login handler from main.js.
    // On the SRun Pro account route, main.js reads the optional #domain field.
    // Keep the existing stricter match on other routes.
    const proCandidate = srunButton || accountCandidate;
    const domainPanel = proCandidate?.closest('.panel-login');
    domainAccountButton = proCandidate && !proCandidate.hasAttribute('onclick') &&
      !proCandidate.closest('[hidden],[inert],[aria-disabled="true"]') &&
      !['hidden','collapse'].includes(getComputedStyle(proCandidate).visibility) &&
      domainPanel?.querySelector('input#username[type="text"]') === user &&
      domainPanel?.querySelector('input#password[type="password"]') === pass &&
      (srunButton || (proCandidate.classList.contains('btn-login') &&
        (proCandidate.textContent || '').trim() === '登录' && domainPanel.querySelector('select#domain'))) ? proCandidate : null;
    if (srunButton && !domainAccountButton) return 'missing-submit';
    if (domainAccountButton && (document.readyState !== 'complete' ||
        (srunButton && typeof window.Portal?.prototype?.login !== 'function'))) return 'waiting-ready';
    // User-confirmed 陕西国防工业职业技术学院 login control. Keep the
    // original click handler, scoped to the selected credential form.
    const idButtons = [...root.querySelectorAll('[id="submit"]')].filter(e =>
      visible(e) && !e.closest('[hidden],[inert],[aria-disabled="true"]') &&
      !['hidden','collapse'].includes(getComputedStyle(e).visibility) &&
      (!e.form || e.form === pass.form) &&
      e.matches('button:not([type="reset"]),input[type="submit"],input[type="button"],a,[role="button"],[onclick]') && e.type !== 'reset');
    const idSubmit = idButtons.length === 1 ? idButtons[0] : null;
    // A rejected known account button must not bypass its handler check via generic text matching.
    submit = cfg.submitSelector ? document.querySelector(cfg.submitSelector) : lfForm ? lfButton : gportalForm ? gportalButton : normalAccount ? namedSubmit : portalButton || zportalButton || accountButton || domainAccountButton || idSubmit ||
      [...root.querySelectorAll('button,input[type="submit"],input[type="button"],a,[role="button"]')].filter(e => e.getClientRects().length > 0)
        .find(e => e !== accountCandidate && e !== srunButton && e.id !== 'submit' && (e.type === 'submit' ||
          (['https://login.tsinghua.edu.cn', 'https://auth.tsinghua.edu.cn'].includes(location.origin) &&
           (e.innerText || e.value || '').trim() === '连接网络') || /^(立即登录|立即登陆|登录|登陆|认证|连接|login|signin|connect)(login|登录|登陆)?$/i.test((e.innerText || e.value || '').replace(/\s+/g, ''))));
  } catch (_) { return 'invalid-selector'; }
  if (!available(user) || !available(pass)) return 'missing-fields';
  /*CAMPUS_ACCOUNT*/
  /*CAMPUS_GPORTAL*/
  const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set;
  for (const [input, value] of [[user,cfg.username],[pass,cfg.password]]) {
    if (input === portalPass && portalButton?.id === 'login_btn' && visible(tipFor(input))) tipFor(input).click();
    if (!visible(input)) {
      const tip = tipFor(input);
      if (visible(tip)) {
        tip.focus();
        // Background WebViews may not deliver native focus. Invoke the school's
        // own reveal handlers without taking OS focus or changing its DOM styles.
        if (!visible(input) && visible(tip)) tip.dispatchEvent(new FocusEvent('focus'));
        if (!visible(input) && visible(tip)) tip.dispatchEvent(new FocusEvent('focusin', {bubbles:true}));
        if (!visible(input) && visible(tip)) tip.click();
      }
    }
    if (!editable(input) || !visible(input)) return 'missing-fields';
    if (!cfg.confirmSubmit || input.value !== value) {
      setter.call(input, value);
      input.dispatchEvent(new Event('input', {bubbles:true}));
      input.dispatchEvent(new Event('change', {bubbles:true}));
      // Some ePortal pages update their login model from keyup rather than
      // input/change. Let those original handlers observe the completed value.
      if (input === portalUser || input === portalPass)
        input.dispatchEvent(new KeyboardEvent('keyup', {bubbles:true, key:'a'}));
    }
  }
  // A service mismatch pauses submission, but must not skip the independent
  // network pledge. Keep the school's service handlers before agreement checks.
  const serviceStatus = (() => {
    window.__campusServiceFailure = null;
          const serviceMissing = reason => { window.__campusServiceFailure = reason; return 'missing-service'; };
          const serviceName = (cfg.serviceOption || '').trim();
    // Some portals place the operator dropdown outside the credentials form.
    // Include unassociated controls, but never select a service in another form.
    const serviceSelects = [...document.querySelectorAll('select')]
      .filter(select => visible(select) && !select.multiple && (!select.form || select.form === pass.form));
    const servicePlaceholder = text => /^(请)?选择((运营商|服务)(选项)?|出口线路|选项)[：:….。]*$/.test((text || '').replace(/\s/g, ''));
    const serviceText = control => (control instanceof HTMLInputElement ? control.value || control.placeholder : control.textContent || '').trim();
    const serviceDescriptor = control => [control.id, control.getAttribute('name'), control.getAttribute('aria-label'),
      control.getAttribute('aria-controls'), ...(control.getAttribute('aria-labelledby') || '').split(/\s+/)
        .map(id => document.getElementById(id)?.textContent || '')].join(' ');
    const serviceOpeners = [...document.querySelectorAll('[role="combobox"],[aria-haspopup],[aria-controls],button,[role="button"]')]
      .filter(control => !(control instanceof HTMLSelectElement) && visible(control) &&
        control.getAttribute('aria-disabled') !== 'true' && (!control.closest('form') || control.closest('form') === pass.form) &&
        (servicePlaceholder(serviceText(control)) || window.__campusCustomServiceMenus?.has(control) ||
          (control.matches('[role="combobox"],[aria-haspopup]') &&
            (serviceText(control) === serviceName || /运营商|服务|operator|carrier|service/i.test(serviceDescriptor(control))))));
    for (const opener of serviceOpeners) window.__campusRegisterServiceMenu?.(opener);
    const eportalOpener = document.querySelector('#serviceShowHideTop');
    window.__campusRegisterServiceMenu?.(eportalOpener);
    if (!serviceName && pass.name === 'upass' && user.name === 'DDDDD' &&
        serviceSelects.some(select => select.name === 'ISP_select' && select.value === '-1')) return 'service-required';
    if (!serviceName && (serviceSelects.some(select => servicePlaceholder(select.selectedOptions[0]?.textContent)) ||
        serviceOpeners.some(control => servicePlaceholder(serviceText(control))))) {
      return 'service-required';
    }
    if (serviceName) {
      const normalized = text => (text || '').trim();
      const serviceValue = document.querySelector('#net_access_type');
      const serviceLabel = document.querySelector('#selectDisname');
      if (portalButton && serviceValue && serviceLabel && !(serviceValue instanceof HTMLSelectElement)) {
        // Use the school's existing menu click handlers, including domain/operator updates.
        // Opening the menu can lazily fetch services for the account just filled above.
        if (normalized(serviceLabel.textContent) !== serviceName || !serviceValue.value) {
          const opener = document.querySelector('#serviceShowHideTop');
          const opened = window.__campusServiceMenus ||= new WeakMap();
          if (visible(opener) && opened.get(opener) !== cfg.username) {
            opened.set(opener, cfg.username);
            opener.click();
          }
          const choices = [...document.querySelectorAll('#serviceShowHide [id^="bch_service_"]')]
            .filter(row => visible(row) && row.getAttribute('aria-disabled') !== 'true' &&
              normalized((row.querySelector('[id^="_service_"]') || row).textContent) === serviceName);
          if (choices.length !== 1) return serviceMissing(choices.length === 0 ? 'service-option-missing' : 'service-selection-failed');
          choices[0].click();
          if (normalized(serviceLabel.textContent) !== serviceName || !serviceValue.value) return serviceMissing('service-selection-failed');
        }
        window.__campusCollapseServiceMenu?.(eportalOpener);
      } else {
        // Operator choices can also be horizontal native or accessible radios,
        // including controls placed above and outside the credentials form.
        const radios = [...document.querySelectorAll('input[type="radio"],[role="radio"]')];
        const radioChoices = radios.filter(control => {
          if (!(control instanceof HTMLInputElement) && control.querySelector('input[type="radio"]')) return false;
          const form = control.form || control.closest('form');
          if (form && form !== pass.form) return false;
          if (control.matches(':disabled') || control.closest('[aria-disabled="true"]')) return false;
          const labels = [...(control.labels || [])];
          const wrapper = control.closest('label,[role="radio"]');
          if (wrapper && !labels.includes(wrapper)) labels.push(wrapper);
          for (const id of (control.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean)) {
            const label = document.getElementById(id);
            if (label) labels.push(label);
          }
          if (!visible(control) && !labels.some(visible)) return false;
          const names = [control.getAttribute('aria-label'), ...labels.map(label => label.textContent)];
          if (control.getAttribute('role') === 'radio') names.push(control.textContent);
          // Older pages use bare text or FONT/SPAN text after each input.
          // Localization comments and indentation can sit between the two.
          let sibling = control.nextSibling;
          while (sibling && (sibling.nodeType === 8 ||
              (sibling.nodeType === 3 && !normalized(sibling.textContent)))) sibling = sibling.nextSibling;
          if (sibling?.nodeType === 3) names.push(sibling.textContent);
          if (sibling?.nodeType === 1 && sibling.matches('font,span,label') &&
              !sibling.querySelector('input,button,[role="radio"]')) names.push(sibling.textContent);
          // Inspected HTU skin renders empty labels with CSS carrier icons.
          // Match its account panel, radio value AND icon; short values alone
          // are not carrier names on unrelated portals.
          const carrier = {yd:['yidong','移动','中国移动'], lt:['liantong','联通','中国联通'],
            dx:['dianxin','电信','中国电信']}[control.value];
          const panel = control.closest('#account-login');
          if (carrier && control instanceof HTMLInputElement && control.name === 'operator' &&
              panel?.querySelector('input#userName[name="userName"]') === user &&
              panel.querySelector('input#password[type="password"]') === pass &&
              control.closest('.loginWay') && wrapper?.querySelector('i.' + carrier[0]) &&
              !control.closest('[hidden],[inert]') &&
              !['hidden','collapse'].includes(getComputedStyle(wrapper).visibility)) {
            names.push(...carrier.slice(1));
          }
          return names.some(name => normalized(name) === serviceName);
        });
        const choices = serviceSelects
          .flatMap(select => [...select.options].filter(option => !option.disabled &&
            !(option.parentElement instanceof HTMLOptGroupElement && option.parentElement.disabled) &&
            normalized(option.textContent) === serviceName).map(option => ({select, option})));
        if (choices.length + radioChoices.length > 1) return serviceMissing('service-selection-failed');
        if (radioChoices.length === 1) {
          const radio = radioChoices[0];
          const checked = () => radio instanceof HTMLInputElement ? radio.checked : radio.getAttribute('aria-checked') === 'true';
          if (!checked()) {
            const previous = window.__campusServiceRadioAttempt;
            if (!previous || previous.control !== radio || previous.username !== cfg.username || previous.serviceName !== serviceName) {
              window.__campusServiceRadioAttempt = {control:radio, username:cfg.username, serviceName};
              // Click through the school's handler; setting checked alone skips
              // account-domain updates and other operator-specific page logic.
              radio.click();
            }
          }
          if (!radio.isConnected || !checked() || radio.matches(':disabled') ||
              radio.closest('[aria-disabled="true"]')) return serviceMissing('service-selection-failed');
        } else if (choices.length === 1) {
          const {select, option} = choices[0];
          if (select.selectedIndex !== option.index) {
            select.selectedIndex = option.index;
            select.dispatchEvent(new Event('input', {bubbles:true}));
            select.dispatchEvent(new Event('change', {bubbles:true}));
          }
          if (select.selectedOptions[0] !== option || select.disabled) return serviceMissing('service-selection-failed');
          select.blur();
        } else {
          // Custom portals may create their choices only after opening the menu.
          // Match the configured visible name, without a fixed carrier/value list.
          if (serviceOpeners.length !== 1) {
                  const visibleRadios = radios.some(control => (!control.form || control.form === pass.form) &&
                    (visible(control) || [...(control.labels || [])].some(visible)));
                  return serviceMissing(serviceOpeners.length > 1 ? 'service-selection-failed' :
                    serviceSelects.length || visibleRadios ? 'service-option-missing' : 'service-control-missing');
                }
          const opener = serviceOpeners[0];
          if (serviceText(opener) !== serviceName) {
            const opened = window.__campusCustomServiceMenus ||= new WeakMap();
            const previous = opened.get(opener);
            if ((!previous || previous.username !== cfg.username || previous.serviceName !== serviceName) &&
                opener.getAttribute('aria-expanded') !== 'true') {
              opened.set(opener, {username:cfg.username, serviceName});
              opener.click();
            }
            const popupIds = (opener.getAttribute('aria-controls') || opener.getAttribute('aria-owns') || '').split(/\s+/).filter(Boolean);
            const popups = popupIds.length ? popupIds.map(id => document.getElementById(id)).filter(Boolean) :
              [...document.querySelectorAll('[role="listbox"],[role="menu"]')];
            const options = [...new Set(popups.filter(visible).flatMap(popup =>
              [...popup.querySelectorAll('[role="option"],[role="menuitem"],[role="menuitemradio"],li,button')]))]
              .filter(option => visible(option) && !option.closest('[aria-disabled="true"],[disabled]') &&
                normalized(option.textContent) === serviceName);
            if (options.length !== 1) return serviceMissing(options.length === 0 ? 'service-option-missing' : 'service-selection-failed');
            options[0].click();
            if (serviceText(opener) !== serviceName && options[0].getAttribute('aria-selected') !== 'true' &&
                options[0].getAttribute('aria-checked') !== 'true') return serviceMissing('service-selection-failed');
          }
          window.__campusCollapseServiceMenu?.(opener);
        }
      }
    }
    return null;
  })();
  // Keep the school’s current disclaimer choice. An unchecked box needs a user decision.
  if (lfForm && !lfForm.querySelector('input[type="checkbox"][name="treaty"]')?.checked)
    return cfg.submit ? 'agreement-required' : 'filled';
  /*CAMPUS_AGREEMENTS*/
  if (serviceStatus) return serviceStatus;
  // School handlers can reject/reset a value; never report success or submit it.
  if (!editable(user) || !editable(pass) || !visible(user) || !visible(pass) ||
      user.value !== cfg.username || pass.value !== cfg.password) return 'missing-fields';
  /*CAMPUS_CAPTCHA*/
  if (!cfg.submit) return 'filled';
  if (gportalForm) {
    const agreement = document.querySelector('#serverAgreement');
    const protocol = document.querySelector('#login-protocol');
    if (protocol && typeof window.jQuery !== 'function') return 'waiting-ready';
    if ((agreement && !agreement.checked) || (protocol && window.jQuery(protocol).data('selected') != 2))
      return 'agreement-required';
  }
  if (!visible(submit)) return 'missing-submit';
  if (submit === accountButton && typeof window.checkForm !== 'function') return 'waiting-ready';
  if (portalButton && /doauthen/.test(submit.getAttribute('onclick') || '') &&
      typeof window.doauthen !== 'function') return 'waiting-ready';
  // Captchas and extra operator fields need the user's input; don't burn a login attempt.
  if (portalButton && ['#validCode','#operatorUserId','#operatorPwd'].some(selector => {
    const input = document.querySelector(selector);
    return visible(input) && !input.value.trim();
  })) return 'manual-required';
  // WKWebView can finish filling before the page handles its first activation.
  // Observe only the known school's own login flow; never call its API ourselves.
  if (cfg.confirmSubmit && submit === portalButton && /doauthen/.test(submit.getAttribute('onclick') || '') &&
      typeof window.AuthInterFace?.login === 'function') {
    const state = window.__campusSubmitAttempt ||= {clicks:0, prepared:false, handlerStarted:false, failed:false};
    const observe = (owner, key, flag) => {
      if (owner[key] === state[key]) return;
      const original = owner[key];
      const wrapped = function(...args) {
        if (flag === 'login') {
          window.__campusSubmitted = true;
          // Observe the school's response without replacing its request or callback.
          const last = args.length - 1;
          if (typeof args[last] === 'function') {
            const callback = args[last];
            args[last] = function(result, ...rest) {
              if (result?.result === 'success') state.result = 'success';
              else if (result?.result === 'fail') state.result = 'fail';
              return callback.call(this, result, ...rest);
            };
          }
        }
        else { state.handlerStarted = true; state.startedAt = Date.now(); }
        try { return original.apply(this, args); }
        catch (error) { state.failed = true; throw error; }
      };
      state[key] = wrapped; owner[key] = wrapped;
    };
    observe(window, 'doauthen', 'handler');
    observe(window.AuthInterFace, 'login', 'login');
    if (!state.prepared || state.button !== submit || state.user !== user || state.pass !== pass) {
      state.prepared = true; state.button = submit; state.user = user; state.pass = pass;
      if (document.activeElement === user || document.activeElement === pass) document.activeElement.blur();
      submit.focus();
      // Let blur/change handlers and layout finish before rechecking the values.
      return 'waiting-submit';
    }
    if (state.clicks >= 2) {
      // Both click events were lost: invoke the same page handler once. All
      // school validation/encryption/service logic remains in that handler.
      try { window.doauthen.call(submit); } catch (_) { state.failed = true; }
      if (state.failed) return 'submission-unconfirmed';
      return window.__campusSubmitted ? 'submitted' : 'waiting-submit';
    }
    state.clicks++;
    try {
      if (state.clicks === 1) submit.click();
      else submit.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true, view:window}));
    } catch (_) { state.failed = true; }
    if (state.failed) return 'submission-unconfirmed';
    if (window.__campusSubmitted) return 'submitted';
    // A second activation is allowed only if the school's handler never ran.
    return 'waiting-submit';
  }
  // Other ePortal builds use doauthen with a different request implementation.
  // Their original click handler remains the submit entry; only the inspected
  // AuthInterFace variant above needs that API-specific response observer.
  if (srunButton && submit === domainAccountButton) window.__campusSrunConfirmBefore = srunConfirmText();
  window.__campusSubmitted = true;
  submit.click();
  if (gportalForm && window.__campusSubmitAttempt?.gportalObserved && !window.__campusSubmitAttempt.gportalRequestStarted) {
    window.__campusSubmitAttempt.failed = true;
    return 'submission-unconfirmed';
  }
  if (submit === accountButton && window.__campusSubmitAttempt?.accountObserved && !window.__campusSubmitAttempt.accountRequestStarted) {
    window.__campusSubmitAttempt.failed = true;
    return 'submission-unconfirmed';
  }
  return 'submitted';
})()
