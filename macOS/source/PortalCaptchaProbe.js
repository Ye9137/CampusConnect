(() => {
  const cfg = /*CONFIG*/;
  if (location.origin !== cfg.origin) return 'wrong-origin';
  const visible = e => e && !e.disabled && e.getClientRects().length > 0;
  const editable = e => e instanceof HTMLInputElement && !e.disabled && !e.readOnly;
  let user, pass, submit;
  try {
    pass = cfg.passwordSelector ? document.querySelector(cfg.passwordSelector) :
      [...document.querySelectorAll('input[type="password"]')].find(e => visible(e) && editable(e));
    const root = pass?.form || document;
    const users = [...root.querySelectorAll('input')].filter(e => editable(e) && visible(e) && /^(text|tel|email)$/.test(e.type));
    user = cfg.userSelector ? document.querySelector(cfg.userSelector) :
      users.find(e => /user|account|student|phone|login|用户名|学号|账号|手机/i.test([e.name,e.id,e.placeholder,e.autocomplete].join(' '))) || users[0];
    const zportalSubmit = pass?.form?.id === 'login_form' && pass.id === 'password' && user?.id === 'user_name'
      ? pass.form.querySelector('button#login_submit[type="button"]') : null;
    const idButtons = [...root.querySelectorAll('[id="submit"]')].filter(e =>
      visible(e) && !e.closest('[hidden],[inert],[aria-disabled="true"]') &&
      !['hidden','collapse'].includes(getComputedStyle(e).visibility) &&
      (!e.form || e.form === pass.form) &&
      e.matches('button:not([type="reset"]),input[type="submit"],input[type="button"],a,[role="button"],[onclick]') && e.type !== 'reset');
    const idSubmit = idButtons.length === 1 ? idButtons[0] : null;
    submit = cfg.submitSelector ? document.querySelector(cfg.submitSelector) : zportalSubmit ||
      (document.querySelector('#ps[name="psNum"]') && document.querySelector('#randomimage') &&
        /checkform\s*\(/.test(document.querySelector('#login_btn')?.getAttribute('onclick') || '') ? document.querySelector('#login_btn') : null) || idSubmit ||
      [...root.querySelectorAll('button,input[type="submit"],input[type="button"],a,[role="button"]')]
      .filter(e => e.getClientRects().length > 0).find(e => e.id !== 'submit' && (e.type === 'submit' ||
        /^(登录|登陆|认证|连接|login|signin|connect)$/i.test((e.innerText || e.value || '').replace(/\s+/g,''))));
  } catch (_) { return 'invalid-selector'; }
  if (!editable(user) || !editable(pass) || !visible(user) || !visible(pass) || !user.value || !pass.value) return 'missing-fields';
  /*CAPTCHA*/
  return 'captcha-not-found';
})()
