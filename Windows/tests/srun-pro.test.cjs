const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { chromium } = require('playwright');

let tmpDir = null;
let scripts;
if (process.argv[2]) {
  scripts = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
} else {
  tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'campus-srun-pro-'));
  const file = path.join(tmpDir, 'scripts.json');
  execFileSync('dotnet', ['run', '--project', path.join(__dirname, 'CampusConnect.Tests.csproj'), '--', '--srun-pro-fixture', file], { stdio: 'pipe' });
  scripts = JSON.parse(fs.readFileSync(file, 'utf8'));
}
const origin = 'http://srun.test';
const login = (withDomain = false, unready = false) => `
  <input type="password" id="other-password">
  <main id="app"><section class="panel-login">
    <input type="text" id="username"><input type="password" id="password">
    ${withDomain ? '<label>运营商<select id="domain"><option value="">校园网</option><option value="@cmcc">中国移动</option></select></label>' : ''}
    <button type="button" id="login-account" class="btn-login">登录</button>
    <button type="button" id="login-otp" class="btn-login">登录</button>
  </section></main>
  <script>
    window.calls = [];
    function installPortal() {
      window.Portal = class { login() {} };
      document.querySelector('#login-account').addEventListener('click', () => {
        calls.push([
          document.querySelector('#username').value,
          document.querySelector('#password').value,
          document.querySelector('#domain')?.value ?? '',
          location.search
        ]);
        location.href = '/srun_portal_success' + location.search;
      });
    }
    document.querySelector('#login-otp').addEventListener('click', () => calls.push('otp'));
    ${unready ? '' : 'installPortal();'}
  </script>`;
const status = value => `
  <main id="app"><section class="panel-login">
    <span class="value" id="username">${value}</span>
    <span class="value" id="used-time">${value === '-' ? '-' : '00:01'}</span>
    <button type="button" id="logout">注销</button>
  </section></main>`;

(async () => {
  const browser = await chromium.launch({ headless: true, executablePath: process.env.CAMPUS_CHROME_PATH });
  try {
    const page = await browser.newPage();
    let online = false;
    let withDomain = false;
    let unready = false;
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      const isStatus = url.pathname.includes('/srun_portal_success');
      const body = isStatus ? status(online ? 'fixture-user' : '-') :
        url.pathname === '/lookalike' ? status('fixture-user') : login(withDomain, unready);
      return route.fulfill({ contentType: 'text/html; charset=utf-8', body });
    });
    await page.goto(origin + '/srun_portal_success?ac_id=live');
    assert.equal(await page.evaluate(scripts.status), 'not-submitted');
    assert.equal(await page.evaluate(scripts.fill), 'waiting-ready');
    assert.equal(await page.evaluate(scripts.probe), false);

    unready = true;
    await page.goto(origin + '/srun_portal_pc?ac_id=live');
    assert.equal(await page.evaluate(scripts.probe), true);
    assert.equal(await page.evaluate(scripts.fill), 'waiting-ready');
    await page.evaluate(() => installPortal());
    assert.equal(await page.evaluate(scripts.manual), 'filled');
    assert.equal(await page.locator('#other-password').inputValue(), '');
    assert.deepEqual(await page.evaluate(() => calls), []);
    await page.evaluate(() => {
      window.addEventListener('pagehide', () => sessionStorage.setItem('calls', JSON.stringify(calls)));
    });
    online = true;
    assert.equal(await page.evaluate(scripts.fill), 'submitted');
    await page.waitForURL('**/srun_portal_success?ac_id=live');
    assert.deepEqual(await page.evaluate(() => JSON.parse(sessionStorage.getItem('calls'))),
      [['fixture-user', 'fixture-secret', '', '?ac_id=live']]);
    assert.equal(await page.evaluate(scripts.afterRedirect), 'authenticated');

    unready = false;
    withDomain = true;
    await page.goto(origin + '/srun_portal_phone?ac_id=mobile');
    await page.evaluate(() => {
      window.addEventListener('pagehide', () => sessionStorage.setItem('calls', JSON.stringify(calls)));
    });
    assert.equal(await page.evaluate(scripts.carrier), 'submitted');
    await page.waitForURL('**/srun_portal_success?ac_id=mobile');
    assert.deepEqual(await page.evaluate(() => JSON.parse(sessionStorage.getItem('calls'))),
      [['fixture-user', 'fixture-secret', '@cmcc', '?ac_id=mobile']]);
    await page.goto(origin + '/srun_portal_success_mobile');
    assert.equal(await page.evaluate(scripts.status), 'authenticated');
    await page.goto(origin + '/lookalike');
    assert.equal(await page.evaluate(scripts.status), 'not-submitted');
    await page.goto('http://foreign.test/srun_portal_success');
    assert.equal(await page.evaluate(scripts.status), 'wrong-origin');

    // ZZNU SRun Pro variant: index_1.html refresh, #change-lang, #remember, hidden .panel-captcha, no #domain, confirm rejection/captcha modals
    const zznuIndex = `<!DOCTYPE html><html><head><meta http-equiv="refresh" content="0;url=/srun_portal_pc?ac_id=1&amp;theme=pro"></head><body></body></html>`;
    const zznuLogin = `
      <header class="header">
        <div class="change-lang"><select id="change-lang" value="default"><option value="default" style="display:none"></option><option value="zh-CN">中文 (简体)</option><option value="en-US">English</option></select></div>
      </header>
      <main id="app"><section class="section"><div class="panel panel-login">
        <div class="panel-row title-container"><h3 class="title">网络准入认证</h3></div>
        <div class="panel-row"><input type="text" id="username" class="input-box" placeholder="请输入账号"></div>
        <div class="panel-row"><input type="password" id="password" class="input-box" placeholder="请输入密码"></div>
        <div class="panel-row panel-captcha" style="display:none">
          <input type="text" id="captcha" class="input-box input-captcha" placeholder="请输入验证码">
          <div class="captcha-img" id="captchaImg"></div>
        </div>
        <div class="panel-row"><div class="remember"><input type="checkbox" id="remember"><label for="remember">记住密码</label></div></div>
        <div class="panel-row"><button type="button" class="btn-login" id="login-account">登录</button></div>
      </div></section></main>
      <div class="component dialog confirm active" id="notice-modal"><div class="content"><div class="section">校园网公告</div></div></div>
      <script>
        window.Portal = class { login() {} };
        window.zznuCalls = [];
        document.querySelector('#login-account').addEventListener('click', () => {
          window.zznuCalls.push([document.querySelector('#username').value, document.querySelector('#password').value, location.search]);
        });
      </script>`;
    await page.unroute('**/*');
    await page.route('**/*', route => {
      const url = new URL(route.request().url());
      if (url.pathname === '/index_1.html') return route.fulfill({ contentType: 'text/html; charset=utf-8', body: zznuIndex });
      if (url.pathname.includes('/srun_portal_success')) return route.fulfill({ contentType: 'text/html; charset=utf-8', body: `
        <main id="app"><section class="panel-login">
          <span class="value" id="username">fixture-user</span>
          <span class="value" id="used-flow">1.20 GB</span>
          <span class="value" id="used-time">00:05</span>
          <button type="button" id="logout">注销</button>
        </section></main>` });
      return route.fulfill({ contentType: 'text/html; charset=utf-8', body: zznuLogin });
    });

    await page.goto(origin + '/index_1.html');
    await page.waitForURL('**/srun_portal_pc?ac_id=1&theme=pro');
    assert.equal(await page.evaluate(scripts.probe), true);
    assert.equal(await page.evaluate(scripts.fill), 'submitted');
    assert.equal(await page.locator('#remember').isChecked(), false);
    assert.deepEqual(await page.evaluate(() => window.zznuCalls), [['fixture-user', 'fixture-secret', '?ac_id=1&theme=pro']]);
    // Pre-existing notice dialog before submit must not trigger rejection
    assert.equal(await page.evaluate(scripts.status), 'awaiting-authentication');
    const confirm = page.locator('#notice-modal');
    await confirm.locator('.section').evaluate(section => { section.textContent = '校园网维护公告，请稍后查看'; });
    assert.equal(await page.evaluate(scripts.status), 'awaiting-authentication');
    await confirm.evaluate(dialog => {
      dialog.style.visibility = 'hidden';
      dialog.querySelector('.section').textContent = 'E2553: Password is error.';
    });
    assert.equal(await page.evaluate(scripts.status), 'awaiting-authentication');
    await confirm.evaluate(dialog => { dialog.style.visibility = ''; });
    // Post-submit error code dialog triggers authentication-rejected:E2553
    assert.equal(await page.evaluate(scripts.status), 'authentication-rejected:E2553');
    assert.equal(await page.evaluate(scripts.fill), 'authentication-rejected:E2553');
    assert.equal(await page.evaluate(() => window.zznuCalls.length), 1);
    // Post-submit Chinese rejection without error code returns authentication-rejected without leaking text
    await page.evaluate(() => {
      document.querySelector('#notice-modal .section').textContent = '密码错误';
    });
    assert.equal(await page.evaluate(scripts.status), 'authentication-rejected');
    // Post-submit captcha prompt keeps status at awaiting-authentication
    await page.evaluate(() => {
      document.querySelector('#notice-modal .section').textContent = '请输入验证码';
      document.querySelector('.panel-captcha').style.display = 'block';
      document.querySelector('#captchaImg').innerHTML = '<img src="data:image/png;base64,iVBORw0KGgo=">';
    });
    assert.equal(await page.evaluate(scripts.status), 'awaiting-authentication');
    await page.goto(origin + '/srun_portal_success?ac_id=1&theme=pro');
    assert.equal(await page.evaluate(scripts.afterRedirect), 'authenticated');
  } finally {
    await browser.close();
    if (tmpDir) fs.rmSync(tmpDir, { recursive: true, force: true });
  }
  console.log('PASS: SRun Pro readiness, optional domain, manual mode, one native click, query preservation, rejection dialog detection and verified online status.');
})().catch(error => { console.error(error); process.exitCode = 1; });
