const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium } = require('playwright');

const schools = [
  ['北京航空航天大学', 'https://gw.buaa.edu.cn', '登录'],
  ['中国科学院大学', 'https://portal.ucas.ac.cn', '登录'],
  ['清华大学', 'https://login.tsinghua.edu.cn', '连接网络'],
  ['上海电力大学', 'https://xyw.shiep.edu.cn', '登录'],
  ['中国地质大学（武汉）', 'https://nap.cug.edu.cn', '登录'],
];

(async () => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'campus-school-'));
  const browser = await chromium.launch({ executablePath: process.env.CAMPUS_CHROME_PATH });
  try {
    const page = await browser.newPage();
    await page.goto(pathToFileURL(path.join(__dirname, '../source/Desktop.html')).href);
    for (const id of ['portalUrl', 'backupPortalUrl']) {
      const entries = await page.locator('#' + id).evaluate(e =>
        Array.from(e.list.options, o => [o.label.split(' · ')[0], o.value]));
      assert.deepEqual(entries, schools.map(([name, url]) => [name, url]));
    }

    // Intercept every navigation before loading the production script on the mock page.
    const fixture = path.join(temp, 'scripts.json');
    for (const [, origin, label] of [...schools, ['', 'https://auth.tsinghua.edu.cn', '连接网络'],
                                     ['', 'https://unrelated.test', '连接网络']]) {
      execFileSync('dotnet', ['run', '--project', __dirname, '-c', 'Release', '--no-build',
        '--', '--school-portal-fixture', origin, fixture]);
      const scripts = JSON.parse(fs.readFileSync(fixture));
      const tab = await browser.newPage();
      await tab.route('**/*', route => route.fulfill({ contentType: 'text/html; charset=utf-8',
        body: '<form><input name="username"><input type="password"><button type="button">' + label + '</button></form>' }));
      await tab.goto(origin);
      await tab.evaluate(() => {
        window.clicks = 0;
        document.querySelector('button').addEventListener('click', () => window.clicks++);
      });
      if (origin.endsWith('.test')) {
        await tab.evaluate(scripts.fill);
        assert.equal(await tab.evaluate(() => window.clicks), 0);
      } else {
        assert.equal(await tab.evaluate(scripts.manual), 'filled');
        assert.equal(await tab.locator('[name=username]').inputValue(), 'fixture-user');
        assert.equal(await tab.locator('[type=password]').inputValue(), 'fixture-password');
        assert.equal(await tab.evaluate(() => window.clicks), 0);
        assert.equal(await tab.evaluate(scripts.fill), 'submitted', origin);
        assert.equal(await tab.evaluate(() => window.clicks), 1);
      }
      await tab.close();
    }
    console.log('PASS: primary and backup presets, mock school forms, manual mode and host-specific submit.');
  } finally {
    await browser.close();
    fs.rmSync(temp, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
