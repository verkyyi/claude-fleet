// 快速物料台 in the real app: the page draws from the hub's tables, a
// piece is asked for once, read until it ends, composed on a canvas at the
// pack's size, its missing sections named, and re-drawn by another model on
// the same copy; it starts on the hub's default driver (the subscription one,
// marked 订阅) and says when it had to fall back. With no fact book the page says 事实库未配置 and asks for
// nothing. A person the hub does not open it to sees no page.
import assert from 'node:assert/strict';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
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
  text: { engine: 'codex', model: 'gpt-6.3-astra', label: 'Astra 6.3 · 高推理', ready: true, effort: 'high',
    note: '首选的 Fable 5.2 现在用不了（Claude 订阅只接 Claude Code 自己的调用，物料台（hub）上没有这条路），文案和排版改用 Astra 6.3',
    wait: { new_code: '约 3–5 分钟', new: '约 2 分钟', revise: '约 1.5–2 分钟', note: '高推理写得慢：纯代码一件约 3–5 分钟，其他出法约 2 分钟，改一句约 1.5–2 分钟；体检不过要再修一轮时再多 2 分钟左右' } },
};
const copy = { title: '新年用活页，一个链接送到', subtitle: '谁看了都知道', sections: { post: '这个新年，用一个链接把成果送到。' }, hashtags: ['示例'] };

async function run(materials, cfg = config, pieceCopy = copy, v2 = null) {
  const browser = await chromium.launch({ headless: true, ...(process.env.CHROME_BIN ? { executablePath: process.env.CHROME_BIN } : {}) });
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
      const json = (body, status = 200) => route.fulfill({ status, contentType: 'application/json', body: JSON.stringify(body) }).then(() => true);
      if (u.pathname === '/v1/me') return json({ person: 'gh:1', name: 'alice', role: 'user', pages: ['app'], materials });
      if (!u.pathname.startsWith('/v1/materials/')) return json({});
      if (!materials) return json({ code: 'materials_off', error: '物料台未对你开放' }, 403);
      const name = u.pathname.slice('/v1/materials/'.length);
      if (name === 'config') return json(cfg);
      if (name === 'history') return json({ items: Object.values(items).reverse() });
      if (v2) {
        const r = await v2(name, req, json);
        if (r !== undefined) return r;
      }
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
        if (++reads >= 1) Object.assign(it, { state: 'done', copy: pieceCopy, asset: `/v1/materials/asset/${it.id}`, cost_usd: 0.04 });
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

// the five packs' layout: on every pack the title and subtitle keep clear of
// the QR code and its margin, every text element is at least its minimum size
// (a share of the canvas height, an absolute floor), a long title steps down
// then wraps to at most 2 lines and is cut with …. Each composed piece is
// saved (MATERIALS_ARTIFACTS, CI uploads it) for a person to look at.
const allPacks = [
  { key: 'group', label: '社群', width: 1080, height: 1920, layout: 'poster', qr: true },
  { key: 'moments', label: '朋友圈', width: 1080, height: 1080, layout: 'square', qr: false },
  { key: 'xhs', label: '小红书', width: 1080, height: 1440, layout: 'card', qr: false },
  { key: 'mp', label: '公众号', width: 900, height: 383, layout: 'cover', qr: false },
  { key: 'tietu', label: '贴图号', width: 1080, height: 1440, layout: 'card', qr: true },
].map((p) => ({ ...p, hint: p.label, platform: p.label, sections: [{ key: 'post', label: '正文', needs: ['positioning'] }] }));
const longCopy = { ...copy, title: '新年用活页一个链接把成果送到每一位客户手里不用再发文件', subtitle: '谁看了都知道你做了什么，手机上也看得清清楚楚' };
const mins = (H) => ({ title: Math.max(44, Math.round(H * 0.04)), subtitle: Math.max(30, Math.round(H * 0.022)), brand: Math.max(24, Math.round(H * 0.016)) });
const meets = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
for (const c of [copy, longCopy]) {
  const { page, browser } = await run(true, { ...config, packs: allPacks }, c);
  const out = process.env.MATERIALS_ARTIFACTS;
  if (out) await mkdir(out, { recursive: true });
  try {
    await page.getByText('今日图片 3/20 张').waitFor();
    for (const p of allPacks) {
      await page.getByRole('button', { name: new RegExp(p.label) }).first().click();
      await page.getByLabel('主题').fill('新年活动');
      await page.getByRole('button', { name: '生成一件成品' }).click();
      await page.waitForFunction((size) => {
        const cv = document.querySelector('canvas[aria-label="成品预览"]');
        return cv && cv.dataset.layout && JSON.parse(cv.dataset.layout).W === size[0] && JSON.parse(cv.dataset.layout).H === size[1];
      }, [p.width, p.height]);
      const cv = page.locator('canvas[aria-label="成品预览"]');
      const L = JSON.parse(await cv.getAttribute('data-layout'));
      const tag = `${p.key}${c === longCopy ? ' (long title)' : ''}`;
      assert.deepEqual(L.mins, mins(p.height), `${tag}: minimum sizes`);
      const title = L.texts.find((t) => t.role === 'title'), sub = L.texts.find((t) => t.role === 'subtitle');
      assert.ok(title && sub && L.texts.some((t) => t.role === 'brand'), `${tag}: title, subtitle and mark drawn`);
      for (const t of L.texts) {
        assert.ok(t.size >= L.mins[t.role], `${tag}: ${t.role} ${t.size}px < ${L.mins[t.role]}px`);
        assert.ok(t.box.x >= 0 && t.box.x + t.box.w <= p.width && t.box.y >= 0 && t.box.y + t.box.h <= p.height, `${tag}: ${t.role} off the canvas`);
      }
      assert.ok(title.lines.length <= 2 && sub.lines.length <= 2, `${tag}: at most 2 lines`);
      if (c === longCopy && p.key === 'mp') assert.ok(title.lines[1].endsWith('…') && title.size === L.mins.title, `${tag}: shrunk to its minimum, then cut`);
      assert.equal(!!L.qr, p.qr, `${tag}: QR code`);
      if (L.qr) for (const t of [title, sub]) assert.ok(!meets(t.box, L.qr), `${tag}: ${t.role} ${JSON.stringify(t.box)} under the QR code ${JSON.stringify(L.qr)}`);
      if (out) {
        const png = await cv.evaluate((el) => el.toDataURL('image/png'));
        await writeFile(`${out}/${p.key}${c === longCopy ? '-long' : ''}.png`, Buffer.from(png.split(',')[1], 'base64'));
      }
    }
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
    // the copy / design model and why it is not the chain's first
    assert.match(await page.getByTestId('mat-text-model').innerText(), /文案与排版：Astra 6\.3 · 高推理。首选的 Fable 5\.2 现在用不了/);
    // and what to expect: high effort is slow, said as measured
    assert.match(await page.getByTestId('mat-text-wait').innerText(), /纯代码一件约 3–5 分钟/);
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
// phase 2: the hub renders the piece; the page shows that PNG as is, picks a
// way (出法), and keeps a conversation per piece — every round a version on a
// bar, compared side by side and gone back to.
{
  const v2cfg = { ...config, render: true, packs: allPacks, default_driver: 'gpt-image',
    modes: [{ key: 'auto', label: '自动' }, { key: 'mix', label: '代码 + 图' }, { key: 'code', label: '纯代码' }, { key: 'image', label: '纯图' }] };
  const thread = [];
  const posts = [];
  let reads = 0;
  const base = { pack: 'tietu', product: 'sample-a', topic: '新年活动', driver: 'gpt-image', model: 'm', width: 1080, height: 1440,
    cost_usd: 0, created: new Date().toISOString(), copy, rendered: true, thread: 'mg_t', images: 0 };
  const handler = async (name, req, json) => {
    if (req.method() === 'POST') {
      assert.equal(req.headers()['x-fleet-webchat'], '1');
      const body = JSON.parse(req.postData());
      posts.push({ name, body });
      if (name === 'generate') {
        thread.push({ ...base, id: 'mg_t', version: 1, change: 'new', mode: 'code', state: 'running' });
        return json(thread[0], 202);
      }
      if (name === 'revise') {
        const it = { ...base, id: `mg_v${thread.length + 1}`, version: thread.length + 1, parent: body.id, ask: body.message, change: 'revise', mode: 'code', state: 'running' };
        thread.push(it);
        return json(it, 202);
      }
      if (name === 'revert') {
        const from = thread.find((t) => t.id === body.id);
        const it = { ...from, id: `mg_v${thread.length + 1}`, version: thread.length + 1, change: 'revert', ask: `退回到 v${from.version}`, reply: `已退回到 v${from.version} 的样子`, state: 'done' };
        thread.push(it);
        return json(it);
      }
    }
    if (name === 'thread/mg_t') {
      if (++reads > 1) for (const t of thread) if (t.state === 'running') {
        if (t.ask === '背景换成雪景') { Object.assign(t, { state: 'failed', error: '今天的图片额度用完了；这一轮只能改字、配色、版式和尺寸' }); continue; }
        Object.assign(t, { state: 'done', asset: `/v1/materials/asset/${t.id}` },
          t.version === 1 ? { reply: '', checks: [] } : { change: 'style', reply: '标题加大，换成深蓝配金', checks: [{ code: 'font_small', role: 'text', msg: '正文「小字」字号 24px，低于本场景下限 30px' }] });
      }
      return json({ thread: 'mg_t', items: thread });
    }
    if (name === 'history') return json({ items: [...thread].reverse() });
    return undefined;
  };
  const { page, browser } = await run(true, v2cfg, copy, handler);
  try {
    await page.getByText('今日图片 3/20 张').waitFor();
    await page.getByRole('button', { name: /贴图号/ }).first().click();
    // the ways: 自动 is where it starts; 纯代码 picked
    assert.equal(await page.getByRole('radio', { name: '自动' }).getAttribute('aria-checked'), 'true');
    await page.getByRole('radio', { name: '纯代码' }).click();
    await page.getByLabel('主题').fill('新年活动');
    await page.getByRole('button', { name: '生成一件成品' }).click();
    // the hub's PNG, as is — no canvas
    await page.locator('img[aria-label="成品预览"]').waitFor();
    assert.equal(await page.locator('canvas[aria-label="成品预览"]').count(), 0);
    assert.deepEqual(posts[0], { name: 'generate', body: { pack: 'tietu', product: 'sample-a', topic: '新年活动', driver: 'gpt-image', mode: 'code' } });
    await page.getByTestId('mat-checks-ok').waitFor();
    assert.equal(await page.getByRole('link', { name: '下载成品' }).getAttribute('href'), '/v1/materials/asset/mg_t?download=1');
    // one round: the words go to the hub with the version on screen
    await page.getByLabel('接着改').fill('标题再大一点，换成深蓝配金');
    await page.getByRole('button', { name: '发送' }).click();
    await page.getByText('标题加大，换成深蓝配金').waitFor();
    assert.deepEqual(posts[1], { name: 'revise', body: { id: 'mg_t', message: '标题再大一点，换成深蓝配金', driver: 'gpt-image' } });
    await page.getByRole('tab', { name: 'v2' }).waitFor();
    assert.equal(await page.getByRole('tab', { name: 'v2' }).getAttribute('aria-selected'), 'true');
    // what the check still found is said beside the piece
    await page.getByTestId('mat-checks').getByText('低于本场景下限 30px').waitFor();
    // side by side with v1
    await page.getByRole('combobox', { name: '对比' }).click();
    await page.getByRole('option', { name: '对比 v1' }).click();
    await page.getByTestId('mat-compare').waitFor();
    assert.equal(await page.getByTestId('mat-compare').locator('img').count(), 2);
    if (process.env.MATERIALS_SHOT) await page.screenshot({ path: process.env.MATERIALS_SHOT.replace(/\.png$/, '-thread.png'), fullPage: true });
    // back to v1: a new version that is v1 again
    await page.getByRole('tab', { name: 'v1' }).click();
    await page.getByRole('button', { name: '退回到这一版' }).click();
    await page.getByRole('tab', { name: 'v3' }).waitFor();
    assert.deepEqual(posts[2], { name: 'revert', body: { id: 'mg_t' } });
    await page.getByText('已退回到 v1 的样子').waitFor();
    // a round that fails (the image quota) is not what the page shows: it stays
    // on the last good version, and a compare has both sides (production: v5
    // failed, «对比 v1» showed nothing)
    await page.getByLabel('接着改').fill('背景换成雪景');
    await page.getByRole('button', { name: '发送' }).click();
    await page.getByRole('tab', { name: 'v4', exact: true }).waitFor();
    await page.waitForFunction(() => document.querySelector('[role="tab"][aria-selected="true"]')?.textContent === 'v3');
    await page.locator('img[aria-label="成品预览"]').waitFor();
    await page.getByRole('combobox', { name: '对比' }).click();
    await page.getByRole('option', { name: '对比 v1' }).click();
    assert.equal(await page.getByTestId('mat-compare').locator('img').count(), 2);
    // the failed tab itself: its error, and the last good version beside it
    await page.getByRole('tab', { name: 'v4', exact: true }).click();
    await page.getByRole('alert').filter({ hasText: 'v4 没做成' }).getByText('下面是 v3').waitFor();
    assert.equal(await page.getByTestId('mat-compare').locator('img').count(), 2);
    assert.equal(await page.getByRole('button', { name: '退回到这一版' }).count(), 0);
    await page.getByLabel('接着改').fill('标题再短一点');
    await page.getByRole('button', { name: '发送' }).click();
    await page.getByRole('tab', { name: 'v5', exact: true }).waitFor();
    assert.deepEqual(posts[4], { name: 'revise', body: { id: 'mg_v3', message: '标题再短一点', driver: 'gpt-image' } });
  } finally {
    await browser.close();
  }
}
console.log('materials-browser: ok');
