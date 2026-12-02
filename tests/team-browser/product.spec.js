import { mkdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { expect, test } from '@playwright/test';
import { buildExportFile } from '../../src/storage/backupFormat.js';
import { addDays, today, toISODate } from '../../src/utils/format.js';
import { realisticSnapshot } from '../fixtures/realistic.js';
import { interfaceMatrix } from '../support/interface-layout.js';

const solo = 'http://localhost:4397/';
test.beforeEach(async ({ page }, info) => {
  if (info.project.name !== 'team-iphone-webkit') await page.setViewportSize({ width: 1280, height: 900 });
});

function productFixture() {
  const fixture = realisticSnapshot();
  const state = fixture.indexedDB.state[0].value;
  const date = new Date(today() + 'T12:00:00');
  const current = offset => toISODate(addDays(date, offset));
  for (const phone of state.phones) {
    phone.purchaseDate = current(-12);
    phone.color = 'Графит';
    phone.storage = '128 ГБ';
  }
  state.phones.find(phone => phone.status === 'in_stock').status = 'repair';
  for (const name of ['sales', 'accessorySales', 'accessoryBatches', 'expenses', 'transfers', 'cashOps']) {
    state[name].forEach((operation, index) => {
      operation.date = current(Math.min(0, Math.max(1 - date.getDate(), -2 + index)));
    });
  }
  state.settings.businessName = 'Учебный магазин';
  return { ...fixture, localStorage: [], indexedDB: { ...fixture.indexedDB, backups: [] } };
}

async function seedSolo(page, fixture) {
  await page.goto(solo);
  await expect(page.locator('h1')).toBeVisible();
  await page.evaluate(state => new Promise((resolve, reject) => {
    localStorage.setItem('phonebooks.theme', 'light');
    const open = indexedDB.open('phonebooks', 1);
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const database = open.result;
      const transaction = database.transaction('state', 'readwrite');
      transaction.objectStore('state').put(state, 'current');
      transaction.oncomplete = () => { database.close(); resolve(); };
      transaction.onerror = () => { database.close(); reject(transaction.error); };
    };
  }), fixture.indexedDB.state[0].value);
  await page.reload();
}

async function checkLayout(page) {
  await expect(page.locator('h1')).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(await page.evaluate(() => innerWidth));
}

async function capture(page, testInfo, title, dir = process.env.PHONEBOOKS_STAGE7_SCREENSHOTS) {
  if (!dir || testInfo.project.name === 'team-firefox') return;
  const suffix = testInfo.project.name === 'team-iphone-webkit' ? 'iphone' : 'desktop';
  await mkdir(dir, { recursive: true });
  await page.screenshot({ path: resolve(dir, title + '-' + suffix + '.png'), animations: 'disabled', fullPage: suffix === 'desktop' });
}

async function checkFinanceDisclosure(page) {
  const disclosure = page.locator('details').filter({ has: page.getByText('Динамика', { exact: true }) });
  const chart = disclosure.getByRole('img', { name: 'Выручка и Чистая прибыль за выбранный период' });
  const period = page.getByRole('combobox', { name: 'Период', exact: true });
  await expect(disclosure).toHaveJSProperty('open', false);
  await expect(chart).toBeHidden();
  await disclosure.locator('summary').first().click();
  await expect(chart).toBeVisible();
  const original = await chart.locator('.pb-chart-series-0').count();
  await period.selectOption('all');
  await expect(disclosure).toHaveJSProperty('open', true);
  await expect(chart).toBeVisible();
  await expect(chart.locator('.pb-chart-series-0')).not.toHaveCount(original);
  await period.selectOption('month');
  await expect(disclosure).toHaveJSProperty('open', true);
  await expect(chart.locator('.pb-chart-series-0')).toHaveCount(original);
  await disclosure.locator('summary').first().click();
  await expect(chart).toBeHidden();
}

async function checkAnalytics(page, info, mode) {
  const dir = process.env.PHONEBOOKS_ANALYTICS_SCREENSHOTS;
  await page.getByRole('button', { name: 'Расширенная аналитика' }).click();
  await expect(page.getByRole('heading', { name: 'Расширенная аналитика' })).toBeVisible();
  await expect(page.getByText('Текущая стоимость остатков')).toBeVisible();
  await expect(page.getByRole('img', { name: 'Выручка за выбранный период' })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, mode + '-finance', dir);
  await page.getByLabel('Показатель', { exact: true }).selectOption({ label: 'Расходы' });
  await expect(page.getByRole('img', { name: 'Расходы за выбранный период' })).toBeVisible();
  for (const format of ['Excel', 'CSV']) {
    const [download] = await Promise.all([page.waitForEvent('download'), page.getByRole('button', { name: 'Скачать ' + format }).click()]);
    expect(download.suggestedFilename()).toBe('phonebooks-analytics.' + (format === 'Excel' ? 'xlsx' : 'csv'));
  }
  await page.getByRole('button', { name: 'Категории', exact: true }).click();
  await expect(page.getByRole('region', { name: 'Продажи и запасы по категориям' })).toContainText('Смартфоны');
  await capture(page, info, mode + '-categories', dir);
  await page.getByRole('button', { name: 'Залежавшиеся товары' }).click();
  await page.getByLabel('Порог, дней').fill('7');
  await expect(page.getByText('Заморожено в товарах')).toBeVisible();
  await expect(page.getByRole('heading', { name: '8–14 дней' })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, mode + '-aging', dir);
  await page.getByLabel('Поиск товара').fill('iPhone');
  await expect(page.getByRole('button', { name: 'Кабель', exact: true })).toHaveCount(0);
  const item = page.getByRole('region', { name: '8–14 дней' }).getByRole('button', { name: /iPhone/ }).first();
  const name = await item.innerText();
  await item.click();
  await expect(page.getByRole('heading', { name, exact: true })).toBeVisible();
}

test('Solo advanced analytics and file export work offline', async ({ page, context }, info) => {
  await seedSolo(page, productFixture());
  await page.waitForFunction(() => Boolean(navigator.serviceWorker.controller));
  await page.getByRole('navigation', { name: 'Основная навигация' }).getByRole('button', { name: 'Финансы', exact: true }).click();
  await context.setOffline(true);
  await checkAnalytics(page, info, 'solo');
});

test('Solo interface and contrast at six widths in both themes', async ({ page }) => {
  test.slow();
  await seedSolo(page, productFixture());
  await interfaceMatrix(page, { url: solo, solo: true });
});

test('Solo product navigation, device details and finance', async ({ page }, info) => {
  const browserErrors = [];
  page.on('pageerror', error => browserErrors.push(error.message));
  await seedSolo(page, productFixture());
  await expect(page.getByText('Выручка', { exact: true })).toBeVisible();
  await expect(page.getByText('Последние операции', { exact: true })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, 'solo-overview');
  const navigation = page.getByRole('navigation', { name: 'Основная навигация' });
  await navigation.getByRole('button', { name: 'Скупка', exact: true }).click();
  await expect(page.getByRole('button', { name: /Samsung S23/ })).toBeVisible();
  await capture(page, info, 'solo-stock');
  await page.getByRole('button', { name: /Samsung S23/ }).click();
  await expect(page.getByRole('heading', { name: 'Samsung S23', exact: true })).toBeVisible();
  await capture(page, info, 'solo-device');
  await page.getByRole('button', { name: 'Операции', exact: true }).click();
  await expect(page.getByText('Продажа · Samsung S23')).toBeVisible();
  await page.getByRole('button', { name: 'Закрыть', exact: true }).click();
  await page.getByRole('button', { name: 'Добавить устройство', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Сканировать IMEI' })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, 'solo-add');
  await navigation.getByRole('button', { name: 'Финансы', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Движение денежных средств' })).toBeVisible();
  await checkFinanceDisclosure(page);
  await checkLayout(page);
  await capture(page, info, 'solo-finance');
  await navigation.getByRole('button', { name: 'Скупка', exact: true }).click();
  await page.getByRole('button', { name: 'Другие товары', exact: true }).click();
  await page.getByText('Инструменты склада', { exact: true }).click();
  await page.getByRole('button', { name: 'Экспорт склада' }).click();
  const exportDialog = page.getByRole('dialog', { name: 'Таблицы склада' });
  await expect(exportDialog).toBeVisible();
  await exportDialog.getByRole('button', { name: 'Закрыть' }).click();
  await page.getByRole('button', { name: 'Новая категория', exact: true }).click();
  await page.getByRole('textbox', { name: 'Название', exact: true }).fill('Мониторы');
  await page.getByRole('button', { name: 'Добавить характеристику' }).click();
  await page.getByRole('textbox', { name: 'Характеристика 1' }).fill('Диагональ');
  await page.getByRole('combobox', { name: 'Тип', exact: true }).selectOption('number');
  await page.getByRole('button', { name: 'Сохранить категорию' }).click();
  await page.getByRole('button', { name: 'Добавить товар', exact: true }).click();
  await page.getByRole('combobox', { name: 'Категория', exact: true }).selectOption({ label: 'Мониторы' });
  await page.getByRole('textbox', { name: 'Название', exact: true }).fill('Учебный монитор');
  await page.getByLabel('Диагональ', { exact: true }).fill('27');
  await page.getByRole('button', { name: 'Сохранить товар' }).click();
  await expect(page.getByRole('button', { name: /Учебный монитор/ })).toBeVisible();
  await page.reload();
  await page.getByRole('button', { name: /Учебный монитор/ }).click();
  await page.getByRole('button', { name: 'Изменить', exact: true }).click();
  await expect(page.getByLabel('Диагональ', { exact: true })).toHaveValue('27');
  expect(browserErrors).toEqual([]);
});

test('Team product navigation, repair, transaction history and period cash flow', async ({ page }, info) => {
  test.slow();
  const browserErrors = [];
  page.on('pageerror', error => browserErrors.push(error.message));
  const address = crypto.randomUUID() + '@phonebooks.test';
  await page.goto('/');
  await expect(page.getByRole('heading', { name: 'Вход', exact: true })).toBeVisible();
  await capture(page, info, 'team-account');
  await page.getByRole('button', { name: 'Создать аккаунт', exact: true }).click();
  await page.getByLabel('Электронная почта').fill(address);
  await page.getByLabel('Пароль', { exact: true }).fill('Product-stage7-test!');
  await page.getByRole('button', { name: 'Создать аккаунт', exact: true }).click();
  await expect(page.getByRole('status')).toContainText('подтвердите адрес');
  const mail = await page.request.get('/__test/mail?email=' + encodeURIComponent(address) + '&kind=email');
  const { token } = await mail.json();
  await page.goto('/?view=confirm#' + token);
  await page.getByRole('button', { name: 'Подтвердить адрес' }).click();
  await page.getByLabel('Название нового пространства').fill('Учебный магазин');
  await page.getByRole('button', { name: 'Создать пространство' }).click();
  await expect(page).toHaveURL(/#\/dashboard$/);
  await page.getByRole('button', { name: 'Аккаунт', exact: true }).click();
  await expect(page.getByText('Подключено', { exact: true })).toBeVisible();
  await page.getByText('Перенос из Solo', { exact: true }).click();
  const backup = Buffer.from(JSON.stringify(buildExportFile(productFixture())));
  await page.getByLabel('Резервная копия Solo').setInputFiles({ name: 'training.json', mimeType: 'application/json', buffer: backup });
  await page.getByRole('button', { name: 'Подтвердить перенос' }).click();
  await expect(page.getByText('Сервер подтвердил перенос и сверку данных.')).toBeVisible();
  const nav = page.getByRole('navigation', { name: 'Основная навигация' });
  await nav.getByRole('button', { name: 'Обзор', exact: true }).click();
  await expect(page.getByText('Выручка', { exact: true })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, 'team-overview');
  await page.locator('main').getByRole('button', { name: 'Оформить продажу', exact: true }).click();
  await expect(page.getByRole('group', { name: 'Оформить продажу' })).toBeVisible();
  await nav.getByRole('button', { name: 'Обзор', exact: true }).click();
  await page.locator('main').getByRole('button', { name: 'Добавить товар', exact: true }).click();
  await expect(page.getByRole('group', { name: 'Добавить товар' })).toBeVisible();
  await page.getByRole('button', { name: 'Вернуться' }).click();
  await nav.getByRole('button', { name: 'Скупка', exact: true }).click();
  await expect(page.getByRole('button', { name: /Samsung S23/ })).toBeVisible();
  await capture(page, info, 'team-stock');
  await page.getByRole('button', { name: 'Добавить товар', exact: true }).click();
  await expect(page.getByText('IMEI', { exact: true })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, 'team-add');
  await page.getByRole('button', { name: 'Вернуться' }).click();
  await page.getByRole('button', { name: /Samsung S23/ }).click();
  await expect(page.getByRole('heading', { name: 'Samsung S23' })).toBeVisible();
  await capture(page, info, 'team-device');
  await page.getByRole('button', { name: 'Операции', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Операции с товаром' })).toBeVisible();
  await expect(page.getByText(/Продажа ·/)).toBeVisible();
  await page.getByRole('button', { name: 'К товарам' }).click();
  await page.getByRole('button', { name: /^Кабель Остаток/ }).click();
  await expect(page.getByRole('button', { name: 'Передать в ремонт' })).toHaveCount(0);
  await page.getByRole('button', { name: 'К товарам' }).click();
  const stockPhone = page.getByRole('button', { name: /iPhone (13|14).*На складе/ });
  await stockPhone.click();
  await page.getByRole('button', { name: 'Передать в ремонт' }).click();
  await page.getByRole('button', { name: 'Провести операцию' }).click();
  await expect(page.getByText('Операция подтверждена сервером.')).toBeVisible();
  const repairedItem = page.getByRole('region', { name: 'Устройства в ремонте' }).getByRole('button', { name: /iPhone/ }).first();
  await expect(repairedItem).toBeVisible();
  await nav.getByRole('button', { name: 'Финансы', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Движение денежных средств' })).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Касса и счета' })).toBeVisible();
  await checkLayout(page);
  await capture(page, info, 'team-finance');
  await checkAnalytics(page, info, 'team');
  await nav.getByRole('button', { name: 'Финансы', exact: true }).click();
  await checkFinanceDisclosure(page);
  await page.reload();
  await expect(page.getByRole('heading', { name: 'Касса и счета' })).toBeVisible();
  const chart = page.getByRole('img', { name: 'Выручка и Чистая прибыль за выбранный период' });
  await expect(chart).toBeHidden();
  await page.getByText('Динамика', { exact: true }).click();
  await expect(chart).toBeVisible();
  await page.getByRole('button', { name: 'Рабочие пространства', exact: true }).click();
  await expect(page.getByRole('heading', { name: 'Приглашения сотрудников' })).toBeVisible();
  await capture(page, info, 'team-management');
  expect(browserErrors).toEqual([]);
  const theme = page.getByRole('button', { name: 'Как в системе. Переключить' });
  await theme.click();
  await page.getByRole('button', { name: 'Светлая тема. Переключить' }).click();
  await page.reload();
  await expect(page.getByRole('button', { name: 'Тёмная тема. Переключить' })).toBeVisible();
  await expect(page.locator('html')).toHaveCSS('color-scheme', 'dark');
  await interfaceMatrix(page, { url: new URL('/', page.url()).href, solo: false });
});
