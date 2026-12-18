// Invoked by TestRuntimeBrowserContract. Only non-runtime shell reads are stubbed.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { chromium } from "../../browser-transport/node_modules/playwright/index.mjs";

const { url, name, value, ticket, key, admin } = JSON.parse(await new Promise(resolve => {
  let input = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", chunk => { input += chunk; });
  process.stdin.on("end", () => resolve(input));
}));
assert.match(url, /^http:\/\/127\.0\.0\.1:\d+$/);
const browser = await chromium.launch({ headless: true, ...(process.env.CHROME_BIN ? { executablePath: process.env.CHROME_BIN } : {}) });
const context = await browser.newContext({ viewport: { width: 1360, height: 960 }, locale: "zh-CN" });
await context.addCookies([{ url, name, value, httpOnly: true, sameSite: "Lax" }]);
const page = await context.newPage();
page.setDefaultTimeout(6000);
const errors = [];
page.on("pageerror", e => errors.push(e.message));
const button = name => page.getByRole("button", { name, exact: true });
const shot = async name => {
  await page.evaluate(() => document.fonts.ready);
  if (process.env.TOKENMAN_SCREENSHOTS) await page.screenshot({ path: process.env.TOKENMAN_SCREENSHOTS + "/" + name + ".png" });
  const fits = await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth &&
    [...document.querySelectorAll('[role="dialog"]')].every(el => el.scrollWidth <= el.clientWidth + 1));
  assert.ok(fits, name + " fits without horizontal scrolling");
};
await page.route("**/*", async route => {
  const u = new URL(route.request().url());
  if (u.origin !== url) return route.abort();
  if (u.pathname === "/v1/fleet/runtime-demand" || u.pathname === "/v1/schedules" || u.pathname.startsWith("/v1/me/runtime")) return route.continue();
  if (/^\/(app|admin)\//.test(u.pathname)) {
    const root = u.pathname.split("/")[1];
    const rel = u.pathname.replace(/^\/(app|admin)\/?/, "");
    const file = rel.startsWith("assets/") || rel === "manifest.webmanifest" ? rel : "index.html";
    const body = await readFile(new URL("../dist/" + root + "/" + file, import.meta.url));
    return route.fulfill({ body, contentType: file.endsWith(".js") ? "application/javascript" : file.endsWith(".css") ? "text/css" : file.endsWith(".woff2") ? "font/woff2" : "text/html" });
  }
  const data = {
    "/v1/me": { role: "user", person: "alice", name: "Alice", pages: ["app"] },
    "/v1/chat/home": { unified: true },
    "/v1/fleet/tasks": { tasks: [] },
    "/v1/fleet/sessions": { sessions: [], board: { rows: [], count: 0, groups: {} } },
  };
  return route.fulfill({ json: data[u.pathname] || {} });
});
try {
  await page.goto(url + "/app/me/agents?lang=zh");
  await button("用 Tokenman 免注册开通").waitFor();
  await shot("runtime-desktop");
  await button("用 Tokenman 免注册开通").click();
  assert.equal(await button("同意并开通").isEnabled(), false);
  await page.getByRole("dialog").getByRole("checkbox").check();
  await button("同意并开通").click();
  await page.getByText(/已开通.*livepage@1/).waitFor();
  const saved = await page.evaluate(async () => {
    const response = await fetch("/v1/me/runtime", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action: "livepage_save", profile: "livepage@1", title: "Private", html: "<h1>Saved</h1>", idempotency_key: "browser-direct" }),
    });
    return response.json();
  });
  assert.equal(saved.status, "published");
  await page.reload();
  await page.getByText(/最近的私密活页/).click();
  const recent = page.getByRole("link", { name: /连接器 ·/ });
  assert.equal(await recent.getAttribute("href"), saved.url);
  assert.match(saved.url, /\/v1\/me\/runtime\/open\/lp-[a-f0-9]{32}$/);
  await shot("runtime-recent");
  await button("新建 Agent").click();
  await page.getByPlaceholder("daily-brief").fill("daily");
  await page.getByLabel("工作说明").fill("保留本次调研的来源");
  await page.getByText("save_private_page", { exact: true }).click();
  await page.getByText("page_status", { exact: true }).click();
  await shot("runtime-editor");
  await button("保存版本 1").click();
  await page.getByText("已保存 daily@1").waitFor();
  const daily = page.locator('[data-slot="card"]').filter({ has: page.getByRole("heading", { name: "daily", exact: true }) });
  await daily.getByText("运行一次").click();
  await page.getByLabel("任务内容").fill("请整理今日摘要");
  await button("预览本次运行").click();
  await button("确认派发").waitFor();
  await shot("runtime-preview");
  await button("确认派发").click();
  await page.getByText("任务已提交", { exact: false }).waitFor();
  await page.keyboard.press("Escape");
  await daily.getByText("编辑").click();
  await page.getByLabel("工作说明").fill("新版");
  await button("保存版本 2").click();
  await page.getByText("已保存 daily@2").waitFor();
  await page.getByLabel("daily 版本").selectOption("daily@1");
  await daily.getByText("新建定时").click();
  await page.getByText("云端 Agent 版本", { exact: true }).waitFor();
  assert.equal(await page.getByLabel("云端 Agent 版本").inputValue(), "daily@1");
  await page.getByLabel("名称", { exact: true }).fill("行业简报");
  await page.getByLabel("要做什么", { exact: true }).fill("整理新闻");
  await page.getByText("发到私密活页", { exact: true }).click();
  await page.getByText("保存后先暂停", { exact: true }).click();
  await shot("runtime-schedule");
  await button("保存任务").click();
  await page.getByText("daily@1", { exact: true }).first().waitFor();
  await page.setViewportSize({ width: 375, height: 812 });
  await page.goto(url + "/app/me/agents?view=plugins");
  await button("自定义服务").waitFor();
  const builtin = page.getByRole("region", { name: "平台内置" });
  const market = page.getByRole("region", { name: "官方预设" });
  assert.equal(await builtin.getByRole("button").count(), 2);
  assert.match(await builtin.innerText(), /Exa/);
  assert.match(await builtin.innerText(), /Firecrawl/);
  assert.ok(await market.getByRole("button").count() >= 31);
  await shot("runtime-mobile");
  await page.getByLabel("搜索插件").fill("Gmail");
  assert.equal(await builtin.count(), 0);
  assert.equal(await market.getByRole("button").count(), 1);
  const gmail = page.getByRole("button", { name: /Gmail/ });
  assert.equal(await gmail.isEnabled(), false);
  assert.match(await gmail.innerText(), /需管理员配置 OAuth/);
  await page.getByLabel("搜索插件").fill("GitHub");
  await page.getByRole("button", { name: /GitHub/ }).first().click();
  await page.getByRole("dialog").getByText("密钥", { exact: true }).waitFor();
  await shot("runtime-github");
  await button("取消").click();
  await button("自定义服务").click();
  await page.getByPlaceholder("my-source").fill("my-source");
  await page.getByPlaceholder("https://example.com/mcp").fill("https://localhost/mcp");
  await button("测试并选择工具").click();
  await page.getByRole("dialog").getByRole("alert").waitFor();
  await button("取消").click();
  await page.getByRole("link", { name: "云端 Agent", exact: true }).click();
  await daily.waitFor();
  await shot("runtime-mobile-profiles");
  await page.getByRole("heading", { name: "from-mcp", exact: true }).waitFor();
  async function allowFind(id) {
    const dialog = page.getByRole("dialog");
    await dialog.getByLabel("密钥", { exact: true }).fill(key);
    await button("测试并选择工具").click();
    await button("允许所选工具 · 0").waitFor();
    assert.equal(await button("允许所选工具 · 0").isEnabled(), false);
    await dialog.getByText("find", { exact: true }).click();
    assert.equal(await dialog.getByRole("checkbox", { checked: true }).count(), 1);
    await shot("runtime-review-" + id);
    await button("允许所选工具 · 1").click();
    await page.getByText("已连接 " + id, { exact: true }).waitFor();
    assert.ok(!(await page.content()).includes(key));
  }
  await page.goto(url + "/app/me/agents#runtime=" + ticket);
  await page.getByText("https://tools.example.org/mcp", { exact: true }).waitFor();
  await allowFind("source");
  await button("自定义服务").click();
  await page.getByPlaceholder("my-source").fill("browser");
  await page.getByPlaceholder("https://example.com/mcp").fill("https://tools.example.org/mcp");
  await page.getByLabel("授权方式").selectOption("bearer");
  await allowFind("browser");
  await page.getByRole("button", { name: "重新连接", exact: true }).last().click();
  const endpoint = page.getByPlaceholder("https://example.com/mcp");
  assert.equal(await endpoint.inputValue(), "https://tools.example.org/mcp");
  assert.equal(await endpoint.isEditable(), false);
  await button("取消").click();
  await page.setViewportSize({ width: 1360, height: 960 });
  await context.addCookies([{ url, name, value: admin, httpOnly: true, sameSite: "Lax" }]);
  await page.goto(url + "/admin/usage?tab=runtime&lang=zh");
  const group = page.getByRole("row").filter({ hasText: "调研与资讯" });
  await group.waitFor();
  assert.equal(await group.getByRole("cell").nth(2).innerText(), "6");
  assert.equal(await group.getByRole("cell").last().innerText(), "—");
  assert.equal(await page.getByText("财经与行情").count(), 0);
  assert.doesNotMatch(await page.locator("body").innerText(), /新闻周报|private-fixture|anonymous-test-input/);
  await shot("runtime-stats");
  await button("最近 7 天").click();
  await group.getByRole("cell", { name: "5", exact: true }).first().waitFor();
  assert.equal(await group.getByRole("cell").nth(2).innerText(), "5");
  assert.deepEqual(errors, []);
  console.log("PASS desktop and mobile, consent, run preview, active revision, scheduled pin, presets, public URL guard, custom connections from MCP and web, private aggregate views");
} catch (e) {
  console.error(errors, (await page.locator("body").innerText()).slice(-800));
  await shot("runtime-error");
  throw e;
} finally { await browser.close(); }
