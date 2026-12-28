// Local prototype checks. No device, BLE, external website or treatment access.
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { createHash } = require('node:crypto');
const modulePath = process.env.WALNUT_PLAYWRIGHT_MODULE || 'playwright';
const { chromium } = require(modulePath);
const playwrightVersion = require(path.join(path.dirname(require.resolve(modulePath)), 'package.json')).version;
const artifacts = process.env.WALNUT_DESIGN_ARTIFACTS || path.join(__dirname, 'screenshots');
(async () => {
 await fs.mkdir(artifacts, { recursive: true });
 const browser = await chromium.launch({ headless: true, ...(process.env.WALNUT_BROWSER_EXECUTABLE ? { executablePath: process.env.WALNUT_BROWSER_EXECUTABLE } : {}) });
 const page = await browser.newPage({ viewport: { width: 1440, height: 1080 }, deviceScaleFactor: 1 });
 const errors = [], requests = [], checks = [];
 page.on('pageerror', e => errors.push(e.message));
 page.on('request', r => { if (/^https?:/.test(r.url())) requests.push(r.url()); });
 const text = () => page.locator('#screen').innerText();
 const check = async (name, work) => { await work(); checks.push(name); };
 const screen = key => page.locator('[data-screen="' + key + '"]').click();
 const scenario = async (key, value) => { await screen(key); await page.locator('#scenario').selectOption(value); };
 const act = action => page.locator('.phone [data-action="' + action + '"]').click();
 const reply = name => page.locator('[data-outcome="' + name + '"]').click();
 const confirm = () => page.locator('#dialog-confirm').click();
 const shot = name => page.screenshot({ path: path.join(artifacts, name + '.png'), fullPage: true });
 const eventText = () => page.locator('.event').first().innerText();
 try {
  await page.goto(pathToFileURL(path.join(__dirname, 'index.html')).href);
  await check('Complete module is visible without build stages or read-only switches', async () => {
   assert.match(await page.locator('body').innerText(), /Макет · демонстрационные данные/);
   assert.equal(await page.locator('[data-screen]').count(), 9);
   const html = await fs.readFile(path.join(__dirname, 'index.html'), 'utf8');
   assert.doesNotMatch(html, /buildStage|readOnly|build-stage|bench-approved|сборка только для чтения|будущая стендовая/);
   assert.equal(await page.locator('[data-action="stop"]').isEnabled(), true);
   await shot('overview-desktop');
  });
  await check('All 43 declared scenarios render', async () => {
   let count = 0;
   for (const key of ['overview','bolus','tbr','profile','history','settings','connect','recovery','diagnostics']) {
    await screen(key);
    const values = await page.locator('#scenario option').evaluateAll(nodes => nodes.map(n => n.value).filter(v => v !== 'current'));
    for (const value of values) { await page.locator('#scenario').selectOption(value); assert.equal(await page.locator('#screen h2').count(), 1); count++; }
   }
   assert.equal(count, 43);
  });
  await check('In-phone connection supports optional password and finishes without inventing history', async () => {
   await scenario('connect','waiting'); await act('find'); await act('pair');
   assert.match(await text(), /Подключаемся/);
   await reply('password'); assert.match(await text(), /Посмотрите пароль в меню помпы/);
   assert.equal(await page.locator('#screen input, #screen [contenteditable]').count(), 0);
   await reply('wrong'); assert.match(await text(), /Пароль не подошёл/);
   await reply('connected'); await act('goOverview');
   assert.match(await text(), /Сведения ещё не получены/); assert.match(await text(), /Не сверена/);
   await act('goRecovery'); await act('readHistory'); await reply('history');
   assert.match(await text(), /История принята Trio/);
  });
  await check('Bolus request and intermediate counter do not create a completed dose', async () => {
   await scenario('bolus','idle'); await page.locator('#bolus-amount').fill('2'); await act('submitBolus');
   assert.match(await page.locator('#dialog-title').innerText(), /2 ЕД/); await confirm();
   assert.match(await text(), /Количество ещё не подтверждено/);
   await screen('history'); assert.match(await eventText(), /Не подтверждено/);
   await screen('bolus'); await page.locator('#actual-amount').fill('0.6'); await reply('progress');
   assert.match(await text(), /Последний счётчик помпы: 0,6 ЕД/);
   await screen('history'); assert.match(await eventText(), /Не подтверждено/);
  });
  await check('Bolus cancellation preserves actual partial quantity in the original event', async () => {
   const before = await page.locator('.event').count();
   await screen('bolus'); await act('cancelBolus'); await confirm();
   assert.match(await text(), /Запрос отмены отправлен/);
   await page.locator('#actual-amount').fill('0.65'); await reply('verified');
   assert.match(await text(), /Фактически введено 0,65 ЕД/);
   await screen('history'); assert.equal(await page.locator('.event').count(), before);
   assert.match(await eventText(), /Запрошено\s+2 ЕД/); assert.match(await eventText(), /Фактически введено\s+0,65 ЕД/);
   await shot('history-partial');
  });
  await check('Lost bolus response reconciles without replay or duplicate history', async () => {
   await scenario('bolus','pending'); await reply('lost'); assert.match(await text(), /Ответ потерян/);
   assert.equal(await page.locator('[data-action="cancelBolus"]').isEnabled(), true);
   await act('readHistory'); assert.equal(await page.locator('[data-action="stop"]').isEnabled(), true);
   await page.locator('#actual-amount').fill('1.2'); await reply('history');
   await screen('history'); assert.match(await eventText(), /Фактически введено\s+1,2 ЕД/);
   const count = await page.locator('.event').count();
   await act('readHistory'); await reply('history'); await screen('history');
   assert.equal(await page.locator('.event').count(), count);
  });
  await check('Temporary basal requires confirmation and cancellation uses pump quantity', async () => {
   await scenario('tbr','idle'); await page.locator('#tbr-rate').fill('0.8'); await page.locator('#tbr-duration').selectOption('30');
   await act('submitTbr'); await confirm(); assert.match(await text(), /Ожидаем ответ/);
   await reply('verified'); assert.match(await text(), /Подача продолжается/);
   await screen('history'); assert.match(await eventText(), /Не подтверждено/);
   await screen('tbr'); await act('cancelTbr'); await confirm();
   await page.locator('#actual-amount').fill('0.17'); await reply('verified');
   await screen('history'); assert.match(await eventText(), /Фактически введено\s+0,17 ЕД/);
   assert.doesNotMatch(await eventText(), /Фактически введено\s+0,4 ЕД/);
  });
  await check('Confirmed stop persists through navigation and resume waits for confirmation', async () => {
   await scenario('overview','ready'); await act('stop'); await confirm();
   assert.match(await text(), /Остановка ещё не подтверждена/);
   assert.doesNotMatch(await text(), /Подача остановлена/);
   await reply('verified'); assert.match(await text(), /Подача остановлена/);
   await screen('profile'); await page.locator('#phone-back').click(); assert.match(await text(), /Подача остановлена/);
   await act('resume'); await confirm(); assert.match(await text(), /Подача остановлена/);
   await reply('verified'); assert.match(await text(), /Подача по профилю/);
  });
  await check('Lost temporary-basal response reconciles actual quantity without replay', async () => {
   await scenario('tbr','pending'); await reply('lost'); assert.match(await text(), /Ответ потерян/);
   await act('readHistory'); await page.locator('#actual-amount').fill('0.11'); await reply('history');
   assert.match(await text(), /История принята Trio/);
   await screen('history'); assert.match(await eventText(), /Фактически введено\s+0,11 ЕД/);
   const count = await page.locator('.event').count();
   await act('readHistory'); await reply('history'); await screen('history');
   assert.equal(await page.locator('.event').count(), count);
  });
  await check('Stopping an uncertain bolus does not invent its quantity or resume delivery', async () => {
   await scenario('recovery','unknown'); await act('stop'); await confirm(); await reply('verified');
   assert.match(await text(), /Подача остановлена/); assert.match(await text(), /Подтверждённый итог\s+Неизвестен/);
   await page.locator('#phone-back').click(); assert.equal(await page.locator('[data-action="resume"]').isDisabled(), true);
   await act('goRecovery'); await act('readHistory'); await page.locator('#actual-amount').fill('0.5'); await reply('history');
   await page.locator('#phone-back').click(); assert.match(await text(), /Подача остановлена/);
   assert.equal(await page.locator('[data-action="resume"]').isEnabled(), true); await shot('suspended-after-reconciliation');
  });
  await check('Profile write replaces the selected slot and selection is separately confirmed', async () => {
   await scenario('profile','match'); await page.locator('#profile-choice').selectOption('Выходной');
   await act('writeProfile'); assert.match(await page.locator('#dialog-copy').innerText(), /Расписание в профиле «Выходной» будет заменено/);
   await shot('profile-write-confirmation'); await confirm();
   assert.match(await text(), /Читаем его обратно/); assert.match(await text(), /Активен: Основной/);
   await reply('verified'); assert.match(await text(), /Расписание совпадает/);
   await act('selectProfile'); await confirm(); assert.match(await text(), /Активен: Основной/);
   await reply('verified'); assert.match(await text(), /Активен: Выходной/);
  });
  await check('Unknown profile write can be read back without automatic second write', async () => {
   await scenario('profile','writing'); await reply('lost'); assert.match(await text(), /Результат неизвестен/);
   await act('readProfile'); assert.match(await text(), /Настройки не меняются/);
   await reply('profileRead'); assert.match(await text(), /Расписание совпадает/);
  });
  await check('Clock change waits for readback and lost response remains visible', async () => {
   await scenario('settings','clockDifference'); await act('clock'); await confirm();
   assert.match(await text(), /09:36/); assert.match(await text(), /Читаем часы обратно/);
   await reply('lost'); assert.match(await text(), /Результат установки неизвестен/);
   await reply('verified'); assert.match(await text(), /Часы помпы прочитаны повторно/); assert.doesNotMatch(await text(), /09:36/);
  });
  await check('Local Trio limits validate dose and basal inputs without claiming pump writes', async () => {
   await scenario('settings','ready'); await act('limits'); await page.locator('#max-bolus').fill('1.25'); await page.locator('#max-basal').fill('0.5'); await confirm();
   assert.match(await text(), /Аппаратные настройки помпы не менялись/);
   assert.equal(await page.locator('[data-outcome="verified"]').count(), 0);
   await screen('bolus'); await page.locator('#bolus-amount').fill('2'); assert.equal(await page.locator('[data-action="submitBolus"]').isDisabled(), true);
   await page.locator('#bolus-amount').fill('-1'); assert.equal(await page.locator('[data-action="submitBolus"]').isDisabled(), true);
   await page.locator('#bolus-amount').fill('1'); assert.equal(await page.locator('[data-action="submitBolus"]').isEnabled(), true);
   await screen('tbr'); await page.locator('#tbr-rate').fill('0.8'); assert.equal(await page.locator('[data-action="submitTbr"]').isDisabled(), true);
   await page.locator('#tbr-rate').fill('0'); assert.equal(await page.locator('[data-action="submitTbr"]').isEnabled(), true);
  });
  await check('Insulin selection is a local setting without a pump command', async () => {
   await screen('settings'); await act('insulin'); await page.locator('#insulin-choice').selectOption('Фиасп'); await confirm();
   assert.match(await text(), /Инсулин сохранён в Trio/); assert.match(await text(), /Фиасп/);
   assert.equal(await page.locator('[data-outcome="verified"]').count(), 0);
  });
  await check('Keyboard dismissal and mobile themes retain accessible controls without overflow', async () => {
   await act('limits'); await page.keyboard.press('Escape'); assert.equal(await page.locator('#confirmation').evaluate(n => n.open), false);
   await page.setViewportSize({ width: 390, height: 844 }); await scenario('overview','ready');
   assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true); await shot('mobile-light');
   await page.locator('#theme').click(); assert.equal(await page.locator('#theme').getAttribute('aria-pressed'), 'true'); await shot('mobile-dark');
   await page.setViewportSize({ width: 320, height: 740 });
   for (const key of ['bolus','tbr','profile','history','settings','connect','recovery','diagnostics']) {
    await screen(key); assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
   }
  });
  await check('No HTTP requests, JavaScript errors or browser storage', async () => {
   assert.deepEqual(requests, []); assert.deepEqual(errors, []);
   const html = await fs.readFile(path.join(__dirname, 'index.html'), 'utf8');
   assert.doesNotMatch(html, /localStorage|sessionStorage|indexedDB|navigator\.bluetooth|fetch\(|XMLHttpRequest|WebSocket/);
  });
  const sha = async name => createHash('sha256').update(await fs.readFile(path.join(__dirname,name))).digest('hex');
  const report = { checkedAt:new Date().toISOString(), browser:await browser.version(), playwrightVersion, sourceSha256:await sha('index.html'), testSha256:await sha('check.cjs'), scenarios:43, checks, networkRequests:requests.length, pageErrors:errors.length, artifacts, scope:'HTML full-control prototype only; no pump, Swift, BLE or dose-delivery tests' };
  await fs.writeFile(path.join(__dirname,'walnut-check-results.json'), JSON.stringify(report,null,2)+'\n'); console.log(JSON.stringify(report,null,2));
 } finally { await browser.close(); }
})().catch(e => { console.error(e); process.exitCode=1; });
