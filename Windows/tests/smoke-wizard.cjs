const assert = require('node:assert/strict');
const { setTimeout: delay } = require('node:timers/promises');
const { chromium } = require('playwright');

const [, , port, installDirectory] = process.argv;
const endpoint = 'http://127.0.0.1:' + Number(port);
const origin = 'https://setup.campusconnect.invalid/index.html';

async function openWizard() {
  const deadline = Date.now() + 30_000;
  while (Date.now() < deadline) {
    try {
      const response = await fetch(endpoint + '/json/list', { signal: AbortSignal.timeout(1000) });
      const targets = await response.json();
      if (targets.some(target => target.type === 'page' && target.url === origin)) {
        return await chromium.connectOverCDP(endpoint, { timeout: 5000 });
      }
    } catch (error) {
      if (error.name !== 'TimeoutError' && error.name !== 'TypeError') throw error;
    }
    await delay(250);
  }
  throw new Error('The installer did not open its WebView2 setup page.');
}

(async () => {
  assert.ok(Number(port) > 0 && installDirectory);
  const browser = await openWizard();
  try {
    const page = browser.contexts().flatMap(context => context.pages()).find(tab => tab.url() === origin);
    assert.ok(page, 'The installer page is missing from the WebView2 context.');
    page.setDefaultTimeout(15_000);
    await page.locator('[data-view="welcome"] [data-version]:not(:empty)').waitFor({ state: 'visible' });
    await page.locator('[data-view="welcome"] [data-action="next"]').click();
    await page.locator('#path').fill(installDirectory);
    assert.equal(await page.locator('#path').inputValue(), installDirectory);
    await page.locator('[data-view="location"] [data-action="install"]').click();

    const done = page.locator('[data-view="done"].active');
    const error = page.locator('#error:not([hidden])');
    await done.or(error).waitFor({ state: 'visible', timeout: 90_000 });
    if (await error.isVisible()) throw new Error(await error.innerText());
    assert.equal(await page.locator('#pct').textContent(), '100');
    await done.locator('[data-action="finish"]').click({ noWaitAfter: true });
    console.log('PASS: WebView2 wizard selected the custom directory and completed setup.');
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
