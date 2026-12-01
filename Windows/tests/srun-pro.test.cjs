const assert = require('node:assert/strict');
const fs = require('node:fs');
const { chromium } = require('playwright');

const scripts = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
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
  } finally {
    await browser.close();
  }
  console.log('PASS: SRun Pro readiness, optional domain, manual mode, one native click, query preservation and verified online status.');
})().catch(error => { console.error(error); process.exitCode = 1; });
