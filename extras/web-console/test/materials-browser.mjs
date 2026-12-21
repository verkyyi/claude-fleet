// 快速物料台 in the real app: the page draws from the hub's tables, a
// piece is asked for once, read until it ends, composed on a canvas at the
// pack's size, its missing sections named, and re-drawn by another model on
// the same copy; it starts on the hub's default driver (the subscription one,
// marked 订阅) and says when it had to fall back. With no fact book the page says 事实库未配置 and asks for
// nothing. A person the hub does not open it to sees no page.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { chromium } from '../../browser-transport/node_modules/playwright/index.mjs';

const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==', 'base64');
const fact = (value) => ({ value, source: 'test' });
const config = {
  facts_configured: true, brand: '示例品牌', facts_version: 'example-1',
  fact_words: { positioning: '一句话定位', selling_points: '卖点', prices: '价格', cases: '案例', url: '官网链接' },
  packs: [
    { key: 'group', label: '社群', hint: '长图 + 群消息', platform: '微信社群', width: 1080, height: 1920, layout: 'poster', qr: true,
      sections: [{ key: 'messages', label: '群消息', needs: ['positioning'] }, { key: 'price', label: '价格', needs: ['prices'] }] },
    { key: 'moments', label: '朋友圈', hint: '方图 + 文案', platform: '微信朋友圈', width: 1080, height: 1080, layout: 'square', qr: false,
      sections: [{ key: 'post', label: '朋友圈文案', needs: ['positioning'] }, { key: 'case', label: '案例', needs: ['cases'] }] },
  ],
  products: [
    { id: 'sample-a', name: '示例产品 A', positioning: fact('一个链接送到'), selling_points: [], prices: [fact('¥39/月')], cases: [], url: fact('https://example.com/'),
      has: { positioning: true, selling_points: false, prices: true, cases: false, url: true } },
    { id: 'empty', name: '无定位', positioning: null, selling_points: [], prices: [], cases: [], url: null,
      has: { positioning: false, selling_points: false, prices: false, cases: false, url: false } },
  ],
  drivers: [{ name: 'gpt-image', label: 'GPT Image', model: 'openai/gpt-image-2', ready: true },
    { name: 'gemini-image', label: 'Gemini', model: 'google/gemini-3.1-flash-image', ready: true },
    { name: 'seedream', label: 'Seedream', model: 'doubao-seedream-5-5-261028', ready: false }],
  limits: { image: { limit: 20, used: 3, reset: '2026-12-22T16:00:00Z' }, video: { limit: 0, used: 0, reset: '2026-12-22T16:00:00Z' } },
  text: { engine: 'claude', model: 'claude-sonnet-5-5', ready: true },
};
const copy = { title: '新年用活页，一个链接送到', subtitle: '谁看了都知道', sections: { post: '这个新年，用一个链接把成果送到。' }, hashtags: ['示例'] };

async function run(materials, cfg = config) {
  const browser = await chromium.launch({ headless: true });
  const posts = [];
  let reads = 0;
  const items = {};
  try {
    const page = await (await browser.newContext({ viewport: { width: 1400, height: 1000 } })).newPage();
    await page.route('**/*', async (route) => {
      const req = route.request(), u = new URL(req.url());
      if (!u.pathname.startsWith('/v1/')) {
        const rel = u.pathname.replace(/^\/app\/?/, '');
        const file = new URL(`../dist/app/${rel.startsWith('assets/') ? rel : 'index.html'}`, import.meta.url);
        return route.fulfill({ body: await readFile(file), contentType: file.pathname.endsWith('.js') ? 'application/javascript' : file.pathname.endsWith('.css') ? 'text/css' : 'text/html' });
      }
      const json = (body, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) });
      if (u.pathname === '/v1/me') return json({ person: 'gh:1', name: 'alice', role: 'user', pages: ['app'], materials });
      if (!u.pathname.startsWith('/v1/materials/')) return json({});
      if (!materials) return json({ code: 'materials_off', error: '物料台未对你开放' }, 403);
      const name = u.pathname.slice('/v1/materials/'.length);
      if (name === 'config') return json(cfg);
      if (name === 'history') return json({ items: Object.values(items).reverse() });
      if (name === 'generate') {
        assert.equal(req.headers()['x-fleet-webchat'], '1');
        const body = JSON.parse(req.postData());
        posts.push(body);
        const id = `mg_${posts.length}`;
        const from = body.from ? items[body.from] : null;
        items[id] = { id, pack: from?.pack || body.pack, product: from?.product || body.product, topic: from?.topic || body.topic, driver: body.driver,
          model: 'm', state: 'running', width: 1080, height: 1080, cost_usd: 0, created: new Date().toISOString(),
          missing: [{ section: 'case', label: '案例', needs: ['cases'] }] };
        return json(items[id], 202);
      }
      if (name.startsWith('item/')) {
        const it = items[name.slice(5)];
        if (++reads >= 1) Object.assign(it, { state: 'done', copy, asset: `/v1/materials/asset/${it.id}`, cost_usd: 0.04 });
        return json(it);
      }
      if (name.startsWith('asset/')) return route.fulfill({ status: 200, contentType: 'image/png', body: PNG });
      return json({}, 404);
    });
    await page.goto('http://hub.test/app/materials');
    return { page, posts, browser };
  } catch (e) {
    await browser.close();
    throw e;
  }
}

// the person it is open to
{
  const { page, posts, browser } = await run(true);
  try {
    await page.getByText('今日图片 3/20 张').waitFor();
    // the page draws the packs from the hub's table
    await page.getByRole('button', { name: /朋友圈/ }).click();
    // a fact the product lacks is said before anything is asked for
    await page.getByText(/事实库缺 案例，不生成「案例」/).waitFor();
    await page.getByLabel('主题').fill('新年活动');
    await page.getByRole('button', { name: '生成一件成品' }).click();
    await page.getByRole('button', { name: '下载成品' }).waitFor();
    assert.deepEqual(posts[0], { pack: 'moments', product: 'sample-a', topic: '新年活动', driver: 'gpt-image' });
    await page.waitForFunction(() => [...document.querySelectorAll('button')].some((b) => b.textContent.includes('下载成品') && !b.disabled));
    const size = await page.locator('canvas[aria-label="成品预览"]').evaluate((c) => [c.width, c.height]);
    assert.deepEqual(size, [1080, 1080], 'composed at the pack size');
    await page.getByText('这个新年，用一个链接把成果送到。').waitFor();
    await page.getByText('「案例」：事实库缺 案例').waitFor();
    // the same copy, another model: only a driver and the piece it came from
    await page.getByRole('button', { name: '换模型重出' }).click();
    await page.waitForFunction(() => document.querySelectorAll('canvas[aria-label="成品预览"]').length === 1);
    await page.getByText('gemini-image').first().waitFor();
    assert.deepEqual(posts[1], { from: 'mg_1', driver: 'gemini-image' });
    if (process.env.MATERIALS_SHOT) await page.screenshot({ path: process.env.MATERIALS_SHOT, fullPage: true });
  } finally {
    await browser.close();
  }
}

// the subscription driver: the page starts on the hub's default, says it is
// on the subscription, and the result wears 订阅 instead of a price
const codex = { name: 'codex-image', label: 'GPT Image（Codex 订阅）', model: 'gpt-6-luna', ready: true, sub: true };
{
  const { page, posts, browser } = await run(true, { ...config, drivers: [...config.drivers, codex], default_driver: 'codex-image', default_note: '' });
  try {
    await page.getByText('今日图片 3/20 张').waitFor();
    await page.getByTestId('mat-sub').waitFor();
    await page.getByRole('button', { name: /朋友圈/ }).click();
    await page.getByLabel('主题').fill('新年活动');
    await page.getByRole('button', { name: '生成一件成品' }).click();
    await page.getByRole('button', { name: '下载成品' }).waitFor();
    assert.deepEqual(posts[0], { pack: 'moments', product: 'sample-a', topic: '新年活动', driver: 'codex-image' });
    await page.getByText('订阅', { exact: true }).waitFor();
  } finally {
    await browser.close();
  }
}

// the subscription cannot run for this person: the hub's fallback is used and said
{
  const off = { ...codex, ready: false, why: '没有可用的 Codex 订阅：no codex subscription this person may use' };
  const note = '默认的GPT Image（Codex 订阅）现在用不了（没有可用的 Codex 订阅），已改用GPT Image';
  const { page, posts, browser } = await run(true, { ...config, drivers: [...config.drivers, off], default_driver: 'gpt-image', default_note: note });
  try {
    await page.getByText(note).waitFor();
    assert.equal(await page.getByTestId('mat-sub').count(), 0);
    await page.getByRole('button', { name: /朋友圈/ }).click();
    await page.getByLabel('主题').fill('新年活动');
    await page.getByRole('button', { name: '生成一件成品' }).click();
    await page.getByRole('button', { name: '下载成品' }).waitFor();
    assert.equal(posts[0].driver, 'gpt-image');
  } finally {
    await browser.close();
  }
}

// no fact book on the hub: said, and nothing can be asked for
{
  const { page, posts, browser } = await run(true, { ...config, facts_configured: false, brand: '', products: [] });
  try {
    await page.getByText('事实库未配置').waitFor();
    await page.getByLabel('主题').fill('新年活动');
    assert.equal(await page.getByRole('button', { name: '生成一件成品' }).isDisabled(), true);
    assert.equal(posts.length, 0);
  } finally {
    await browser.close();
  }
}

// anyone else: no page, nothing asked
{
  const { page, posts, browser } = await run(false);
  try {
    await page.getByText('404 · 页面不存在').waitFor();
    assert.equal(posts.length, 0);
  } finally {
    await browser.close();
  }
}
console.log('materials-browser: ok');
