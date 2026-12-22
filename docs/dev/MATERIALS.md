# 快速物料台（一期 · 二期）

团队内部用的物料生成页：选一个**场景包**（社群 · 朋友圈 · 小红书 · 公众号 · 贴图号）、一个
**产品**、写一句**主题**，出**一件成品** —— 一张不带字的主视觉 + 配套文案 + 该平台的尺寸。
署名用事实库里的 `brand`（没有就不署名）。它是 Tokenman 控制台里的一页（`/app/materials`），不是独立应用，
后端全在 hub 上跑，不依赖任何人的电脑在线。

代码：`tokenledger/hub/api/materials*.go`、`tokenledger/hub/store/materials.go`、
`extras/web-console/src/app/pages/materials.tsx`。

## 门禁：一条规则，三处读

规则：请求是**本人登录**（不是 operator 的门、不是管理员的「以他视角看」、不是只读票据、
不是接入的 Agent、不是试用者），且本人所在组织（`hub_users.org_id`，`PersonOrg`）等于设置项
`fleet.materials.org`。设置项默认空 = 对所有人关；`platform` / `trial` 两个内置组织不能填。

| 位置 | 不放行时 |
|---|---|
| `/v1/me` 的 `materials` 布尔位（菜单入口、「我的」里的链接） | 不出现 |
| 页面 `/app/materials`（`appSide`） | 404 |
| 接口 `/v1/materials/*`（`handleMaterials`） | 404 `materials_off`（与页面一样藏起来） |

## 接口

| 路由 | 作用 |
|---|---|
| `GET /v1/materials/config` | 场景包登记表、`facts_configured` · `brand` · 产品事实库（每条带出处）、驱动（`ready` · 不能用时的 `why` · 走订阅的 `sub`）、`default_driver` 与回落时的 `default_note`、今日额度 |
| `POST /v1/materials/generate` | `{pack, product, topic, driver}` 新出一件；`{from, driver}` 用同一份文案换模型重出。202 + 一条 running 记录；要 `X-Fleet-Webchat: 1` |
| `GET /v1/materials/item/<id>` | 读一件（页面每 2 秒读一次直到结束） |
| `GET /v1/materials/history` | 本人的历史，新的在前 |
| `GET /v1/materials/asset/<id>` | 图片字节（同源，画布可读）；`?download=1` 下载 |

拒绝都带 `code`：`unknown_pack` · `unknown_product` · `invalid_topic` · `unknown_driver`（认不出的驱动名
明着报错，不回落）· `driver_off`（该驱动现在用不了：上游 key 没配，或订阅驱动对这个人没有可用的 Codex 订阅；说明原因）· `text_off` · `facts_missing`（422）·
`facts_unset`（503，事实库未配置）· `daily_limit`（429，说清今天用了几张、几点恢复）。

## 一件成品怎么出来

1. **事实**（事实库，每条带出处 —— 见下「事实库」）。场景包的每一段声明它需要哪类事实
   （定位 · 卖点 · 价格 · 案例 · 官网链接）；缺事实的那一段**不生成**，并在结果里写明缺什么。
   连「一句话定位」都没有的产品整件不生成。
2. **文案**：hub 给本人签一张模型通行证（与共享任务执行器同一台「机器」，订阅策略一致），经集群
   凭据代理（`fleet.materials.credproxy_url`）调文案模型，按人记账（`pool_usage`，worker `materials/<id>`），
   用完即吊销。文案、HTML 排版、修一轮、对话改都是这一步，用哪个模型见下「文案模型」。
   稿子里出现事实表和主题里都没有的数字 → 打回重写一次，再出现就拒绝。
3. **出图**：一个模型一个驱动（`materials_drivers.go`、`materials_codex_image.go`），统一「提示词 +
   尺寸 → 图片」。四个：
   | 驱动 | 型号（设置项） | 走哪 | 成本 |
   |---|---|---|---|
   | `codex-image`（**默认**） | `gpt-image-2-codex`，宿主 `fleet.materials.codex_image_model` = `gpt-6-luna` | 平台 Codex（ChatGPT）订阅，经凭据代理 | 记 0，标「订阅」；token 进 `pool_usage` |
   | `gpt-image` | `fleet.materials.gpt_image_model` = `openai/gpt-image-2.6-flare` | OpenRouter `POST /api/v1/images` | OpenRouter 回的 `usage.cost` |
   | `gemini-image` | `google/gemini-3.1-flash-image` | 同上 | 同上 |
   | `seedream` | `fleet.materials.seedream_model` = `doubao-seedream-5-0-pro-260628` | 方舟 `POST /api/v3/images/generations`，`watermark:false` 必带 | `fleet.materials.seedream_usd`；0 时用量页写「未计价」 |

   方舟的型号**要先在方舟控制台开通**，没开通回 404 `ModelNotOpen`（原默认 `doubao-seedream-5-5-261028`
   就是这样），失败提示里直说并点名设置项。出图提示词是无字版；标题区只要求「低对比、简洁」，不要求
   留白 —— 要求「下三分之一留白」时，有的模型会直接切出半张纯色。

   页面起始驱动是 `fleet.materials.default_driver`（默认 `codex-image`）；它对这个人用不了（没配、
   或网关不会给他 Codex 账号 —— 见下「订阅出图」），就用表里第一个能用的，并在选择框下写明
  「默认的…现在用不了（原因），已改用…」。
4. **转码**：每个驱动的结果入库前走同一步（`materialNormalize`，`materials_image.go`）：解码 → 按场景包
   画布缩小（长边不超过 2048，也不超过画布长边的 2 倍，取小者；从不放大）→ JPEG q88（太花的图逐级降到
   q60，压到 3 MB 以内为止）。透明部分垫白底。厂商回的 2048² PNG 约 6 MB，没桶时存不进数据库 —— 同一驱动
   时成时败，这一步之后都存得下。不为此打开存储桶：`fleet.task_runner.bucket` 是任务执行器的。
   **「原图」下载给的就是这张转码后的 JPEG**，不保留厂商原始字节。
5. **回存**：图片放 hub 的存储桶（`fleet.task_runner.bucket`，键 `materials/<id>.jpg`），没桶时
   ≤ 6 MB 的存在数据库里；厂商直链会过期，从不保存直链。
6. **排版**：标题、副标题、品牌署名（事实库的 `brand`）、二维码（需要的包，用产品官网链接）由页面在画布上合成，
   下载成品是合成后的 PNG；原图另有下载。五个包同一套规则（`compose`，`materials.tsx`）：
   - 每个文字元素有最小字号：标题 `max(44, 0.04H)`、副标题 `max(30, 0.022H)`、署名 `max(24, 0.016H)`
     （H = 画布高，单位 px）—— 900×383 的公众号封面在手机上也看得清；
   - 标题放不下时先逐级缩字号到下限，再折行，最多 2 行，超出截断加「…」；副标题同理；
   - 二维码和标题区同高时（贴图号），标题和副标题的右边界停在二维码外边距左侧，不会压字；
   - 画好的版式（各元素外接框、字号、二维码框）留在画布的 `data-layout` 上，浏览器测试
     （`test/materials-browser.mjs`）按它断言，并把每个包的合成图存为 CI 产物（`MATERIALS_ARTIFACTS`）。

## 文案模型：一条订阅模型链，高推理

文案、排版代码、修一轮、对话改用同一条模型链（`materials_text.go`），**只走订阅，从不落到按量付费**：

| 设置项 | 默认 | 说明 |
|---|---|---|
| `fleet.materials.text_models` | `claude:claude-fable-5-2,codex:gpt-6.3-astra,codex:gpt-6-sol` | `engine:model,…` 依次试（1–5 个，`engine` 只认 `claude` · `codex`）。第一个能用的答；用不了或这次失败（型号不在目录、上游报错、超时）就换下一个；全失败则这一件失败，错误里逐个写原因 |
| `fleet.materials.text_effort` | `high` | 每个模型都按这个推理强度请求（`low` · `medium` · `high` · `xhigh` · `max`）。不接这个档的模型会失败，交给下一个 |

页面在生成按钮上方写「文案与排版：Astra 6.3 · 高推理」，首选用不了时接着写原因；每一版的标题旁标出实际
写它的模型（记录的 `text_model`）。旧设置项 `fleet.materials.text_engine` · `claude_model` · `codex_model`
已退役（PUT 回 400 指向新的两项，库里旧行不再读）。

**Fable 5.2（`claude:`）现在跳过，不发请求。** Claude 订阅只接 Claude Code 自己的流量：裸 `POST /v1/messages`
一律 429（2026-12-21 生产实测，同账号 Claude Code 同时 200），hub 不跑 Claude Code，所以 `claude:` 条目
在 hub 上「用不了」并写明原因，从不伪装成 Claude Code、从不裸调。另外，2026-12-21 用**真 Claude Code**
（`claude -p`，经本登录凭据代理，三个平台 Claude 订阅账号各试一次）请求 `claude-fable-5-2`（以及 `fable`
别名、`claude-fable-5-1`）都是 429 `rate_limit_error`，同一时刻同账号 `claude-opus-5-5` 200 —— 即
**这些订阅本身没有 Fable 的额度**，就算 hub 有一条 Claude Code 的路也出不来。哪天订阅有了 Fable，要补的是一条
订阅认可的 Claude 路（任务执行器的 light 引擎就是 Agent SDK 跑在 aws 池里，`docs/dev/TASK-RUNNER.md`
«Engines»），链不用改。

**Astra 6.3 的确切名字是 `gpt-6.3-astra`**（ChatGPT 账号的 Codex 目录 `GET /codex/models`，2026-12-21：
推理档 `low` … `max`、`ultra`、`persistent`，默认 `medium`），`reasoning.effort = high` 实测 200。目录里的名字
才算数：原默认 `gpt-5.5` 不在目录，回 400 `model_not_found … not supported when using Codex with a ChatGPT account`。
最后一个 `gpt-6-sol` 是之前的默认，留作兜底。

**耗时实测**（2026-12-21，`materials_live_test.go`，真 Codex 订阅 + 真 Chromium，小红书 · 自动 → 代码+图，同一主题，
再说两句话）。订阅上记 0 美元，token 进 `pool_usage`；「按目录价折算」只是给个量级，不是花出去的钱：

| | 新出一件 | 改字/配色 | 改尺寸 | 三次文案 token（入 / 出） | 按目录价折算 |
|---|---|---|---|---|---|
| `gpt-6.3-astra` · `high`（新默认） | 109 s | 109 s | 93 s | 11.4k / 14.0k | ≈ $0.65 |
| `gpt-6-sol` · `medium`（原默认） | 70 s | 25 s | 25 s | 7.7k / 6.1k | ≈ $0.08 |

**纯代码更慢，单次调用上限因此是 9 分钟**（2026-12-22）：Astra · high 手写整页纯代码 HTML 一次要 7–12k 输出
token、**150–250 秒**；原来每次调用 3 分钟封顶，上线后生产 e2e 手选「纯代码」的 5 件里 4 件超时退到 GPT-6 Sol
（每件 280–315 秒 = 3 分钟白等 + Sol 重写）。现在 `materialsTextWait` = 9 分钟（最慢实测的两倍多），整件的期限
`materialsStale` 30 分钟（减 1 分钟 = 文案 + 排版 + 修一轮各按上限也跑得完）。修后同一套五件全是 Astra：
163 / 175 / 183 / 270 秒，要修一轮的那件 370 秒；对话改 107、126 秒。页面按出法如实写等多久
（`text.wait`：纯代码约 3–5 分钟，其他出法约 2 分钟，改一句约 1.5–2 分钟）。每次文案调用在 hub 日志里一行
`materials: <id>: text <model>/<effort>: <秒> <入> in / <出> out err=…`，退链的原因看这一行。

改稿从约 25 秒变成约 100 秒：高推理 + Astra 每次重写整页 HTML 时想得更多、写得更长（每轮约 4–5k 输出
token，其中多半是推理）。这是要最好的模型、最高档的代价，没为速度降档；要快就一条设置
`fleet.materials.text_effort = medium`（或把 `gpt-6-sol` 排到前面），不用重发。

## 订阅出图（codex-image）：实测记录

**结论：通。** 平台的 Codex（ChatGPT）订阅经凭据代理的 Codex 路（`/v1/proxy/codex/responses`）能出图，
用的是 Responses 的内置工具 `image_generation` —— 也就是 Codex CLI 自己的 `image_generation` 功能
（Codex CLI 0.177.4：`codex features list` 里 `image_generation  stable  true`）发的那一种。

**怎么测的**（2026-12-21，一台托管登录、真实订阅、本登录凭据代理的 central 路由；5 次）：一个流式 Responses 请求，
`tools: [{"type":"image_generation","size":…,"quality":…,"output_format":"jpeg"}]`，
`tool_choice: {"type":"image_generation"}`，`store:false`。

| 观察 | 结果 |
|---|---|
| 能不能出 | 5/5 出图：`response.output_item.done` 的 `image_generation_call`（`status: completed`），`result` 是整张图的 base64（JPEG，160–210 KB），一个 SSE 事件 |
| 用的图像模型 | `response.completed` 里 `tools[0]` 被上游改写成 `{"model":"gpt-image-2-codex","size":"auto","quality":"auto",…}` |
| 尺寸可控吗 | **工具参数不算数**：要 `1024x1536` 却出 1536×1024。**写进提示词才算**：「竖版 2:3」→ 1024×1536；「9:16」→ 941×1672。驱动因此把画布的方向和比例写进提示词（`codexImagePrompt`），工具的 `size` 只给最近的标准档 |
| 质量 | 工具的 `quality` 也不算数，`auto` 时多为 `low`（5 次里 4 次 low、1 次 medium），要 `high` 也是 low |
| 耗时 | 19–25 秒一张（含宿主模型一轮） |
| 宿主模型 | `gpt-6.3-astra`、`gpt-6-luna` 都行；驱动默认轻的 `gpt-6-luna`。宿主一轮约 2.3k 输入 / 120–200 输出 token；图像部分在 `tool_usage.image_gen`（约 140 输入 / 600 图像输出 token） |
| 计入订阅额度吗 | 计（这是 Codex 的用量，代理按人记进 `pool_usage`）。5 张后 `X-Codex-Primary-Used-Percent`（周窗口）没动 —— 该账号档位下单张不到 1%，头里的百分比是整数 |
| 失败的样子 | 型号不在 ChatGPT 目录 → 400 `{"error":{"code":"model_not_found",…,"subreason":"model_not_in_accessible_catalog"}}`；生成失败 → `response.failed` 带 `response.error`。驱动都原话转给页面 |

**凭据代理**：`tokenledger/shared/credproxy` 的 Codex 请求分类器原先不认 `image_generation` 工具
—— 请求照样放行（#6037 之后只在冲突时拒），但每张图都会记一条 `codex_shape_gap` 审计并告警。现在
`codexToolsIndependent` 认它（只认设置类字段；带 `input_image_mask` 的编辑请求可能指向供应商文件，仍算
未知），Python 版（`bin/fleet-cred-proxy.py`）同步，共享向量 `testdata/codex_native_context.json` 两边都测。

**可用性**：`codex-image` 能不能用，是网关的 Codex 预检（`credgate.Preflight`，与 `fleet-session-cred`
同一个）对**这个人**、任务执行器这台「机器」的回答：没被吊销、机器策略允许、有他能用的 Codex 订阅。
不写任何东西。用不了时页面说原因并回落（见上）。

## OpenRouter 的 GPT Image：默认换成 2.6 Flare

2026-12-21 实查 OpenRouter（`GET /api/v1/images/models`、各型号的 `/endpoints`、Images API 文档）：

| 型号 | 上架 | 定位（OpenRouter 的说明） | quality | 单价（输入文字 / 输入图 / 输出图，每 token） |
|---|---|---|---|---|
| `openai/gpt-image-2` | 2026-06 | 原默认 | auto · low · medium · high | $5 / $8 / $30 每百万 |
| `openai/gpt-image-2.5-flare` | 2026-09 | 2.5 的速度档 | 再加 xhigh · max | 同上 |
| `openai/gpt-image-2.5-sunburst` | 2026-09 | 2.5 的精细档 | 同上 | 同上 |
| `openai/gpt-image-2.6-flare` | 2026-11 | 速度档，比 2.5 快约 50%，可出 gif | 同上 | 同上 |
| `openai/gpt-image-2.6-sunburst` | 2026-11 | 细节档：密集构图、字多的版式、多轮编辑保持一致 | 同上 | 同上 |

五个的 token 单价一样，`size` 规则一样（OpenRouter 文档把 gpt-image-2 / 2.5-* / 2.6-* 列在同一行：显式
`WxH`，两边是 16 的倍数，长短边 ≤ 3:1），驱动送的 `size` / `quality` / `output_format` 都在新型号的取值里。
Sunburst 强在「图里的字」和编辑一致性 —— 物料台的图不带字（字在画布上合成）、一期没有编辑，用不上。
所以默认换成 **`openai/gpt-image-2.6-flare`**：同价、更新、更快。每张实际多少钱取决于图像输出 token 数，
这次没有 OpenRouter key 没实测；上线后看用量页的 `usage.cost`。不合适就一条设置改回
`fleet.materials.gpt_image_model = openai/gpt-image-2`，不用重发。

## 事实库：不在这个仓里

claude-fleet 是开源仓，具体业务的事实（产品定位、价格、案例、出处里的内部路径）**不进仓**。hub 读：

1. 设置项 `fleet.materials.facts` —— 整本事实库的 JSON（≤ 48 KB，存入时校验）；空则
2. 环境变量 `CCQUOTA_MATERIALS_FACTS_FILE` 指向的文件（k8s 挂载）；
3. 都没有，或读不出 → 页面显示「事实库未配置」、生成按钮不可用，接口 `facts_unset`。

每次请求现读，改了立即生效（不用重发 hub）。仓里只有占位示例
`tokenledger/hub/api/testdata/materials_facts.example.json`（测试用，去品牌）。格式：

```json
{
  "version": "2026-12-21",
  "brand": "署名，可空",
  "products": [
    {
      "id": "唯一 id", "name": "显示名",
      "positioning":    {"value": "一句话定位", "source": "出处"},
      "selling_points": [{"value": "…", "source": "…"}],
      "prices":         [{"value": "…", "source": "…"}],
      "cases":          [{"value": "…", "source": "…"}],
      "url":            {"value": "https://…", "source": "…"}
    }
  ]
}
```

每条事实都要 `value` + `source`；拿不准的不写（缺了的段落自然不生成）。产品必须有不重复的
`id` 和 `name`，否则整本拒收。

## 记账与限额

`materials_generations` 每次生成一行：人、组织、包、产品、驱动、型号、类型（image / video）、
状态、成本（美元；OpenRouter 回的 `usage.cost`，Seedream 用 `fleet.materials.seedream_usd`）、
文案的 token。每人每天（北京时间）图片 `fleet.materials.daily_images`、视频
`fleet.materials.daily_videos` 分开限；进行中和完成的计数，失败的不计。「我的 · 用量」多一张
「快速物料台」卡片（按模型的件数与成本；走订阅的写「订阅」，没定价的写「未计价」），文案和订阅出图的
token 也计入本人的用量。

## 打开它（需要人做）

1. 建组织：`POST /v1/fleet/orgs`（管理员）`{"org_id":"<org>","name":"<名字>","kind":"customer"}`，
   再把成员放进去（`POST /v1/fleet/orgs/members` `{"principal":…,"org_id":"<org>","org_role":"member"}`，或管理后台
   的组织页）。`allow_platform_pool` 保持默认 true，成员照旧能用平台订阅池；注意换组织后，组织级预算按新组织算。
2. hub 要能连到集群凭据代理（文案和 `codex-image` 都走它）：`fleet-workers` 的 NetworkPolicy `ops-in`
   要放行 `fleet-hub` 命名空间的 hub pod（`app: ccquota-hub`）到 8788（aws-k3s overlay 与
   `deploy/k8s/fleet-workers` 都已写上；k3s 的 kube-router 真执行策略，ACK 的 flannel 不执行）。策略上线之前
   的退路：把 `fleet.materials.credproxy_url` 设成凭据代理的公网路径（hub 的公网入口，`/v1/proxy/` 由同一
   Ingress 转到凭据代理），上线后清空回默认的集群内地址。
3. hub 的环境里配上游 key（k8s Secret 挂载，读 `_FILE`）：`CCQUOTA_MATERIALS_OPENROUTER_KEY[_FILE]`
   （gpt-image、gemini-image 共用）、`CCQUOTA_MATERIALS_ARK_KEY[_FILE]`（seedream）。没配的驱动在页面
   上显示「未配置」，选不了。`codex-image` 不用 key。
4. 灌事实库（仓外那份 JSON）：
   `jq -n --rawfile v facts.json '{key:"fleet.materials.facts",value:$v}' | curl -fsS -X PUT -H "Authorization: Bearer $ADMIN" --data @- <hub>/v1/fleet/settings`，
   或把文件挂进 hub 容器、设 `CCQUOTA_MATERIALS_FACTS_FILE`。
5. 设 `fleet.materials.org = <org>`（`PUT /v1/fleet/settings`）。清空即关。
6. 可选：`fleet.materials.seedream_usd`（每张 Seedream 的美元价）、`fleet.materials.seedream_model`（换成方舟上
   已开通的型号）、`fleet.materials.default_driver`、`fleet.task_runner.bucket`（存图）。

## 二期：代码排版、渲染服务、对话改

一期的成品是图片模型一口气画出来的，中文字、二维码、价格常常走样。二期把字交给代码：hub 直接调文案模型写
HTML/CSS，集群内的渲染服务把它渲成 PNG，图片模型（要的时候）只画一张不带字的主体或底图。渲染服务没开
（`fleet.materials.render_url` = `off`，或连不上）时整页退回一期，字节不变。

### 三种出法

每次生成选一种，默认「自动」（`mode` 不传或 `auto`）：

| `mode` | 做法 | 调图片模型 |
|---|---|---|
| `code` 纯代码 | 自包含 HTML/CSS（可内联 SVG），渲成 PNG | 否 |
| `mix` 代码+图 | 图片模型只画无字主体/背景；字、logo、二维码、数据全在代码里 | 1 次 |
| `image` 纯图 | 一期的做法（整张由图片模型画），仍走渲染出成品 | 1 次 |
| `auto` 自动 | 文案模型按场景和主题从上面三种挑一种 | 看挑的 |

每个场景有自己的偏好（群/朋友圈/小红书偏 `mix`，公众号封面和贴图偏 `code`），写在
`materials_packs.go` 的 `Design`。`auto` 遇到当天图片额度用完，降到 `code` 并在回复里说明。

### 渲染服务

`ccquota materials-render`（同一个 hub 镜像，`deploy/k8s/base/materials-render.yaml`）：headless
Chromium，`POST /render {html,width,height}` → PNG + 每个元素的真实位置（`DOMSnapshot`）。

- 字体：思源黑体、思源宋体（Noto CJK，Alpine 包）与阿里巴巴普惠体 3.0（Dockerfile `fonts` 阶段，按 sha256
  钉住），都可商用；文案模型只许用这三族。
- JS 关（`Emulation.setScriptExecutionDisabled`），文档另包一层 CSP（`img-src data:` 等）。除文档本身外的
  每个请求都被 `Fetch.failRequest` 掐掉，DNS 全部解析失败；图片（配图、二维码、logo）由 hub 先换成
  `data:` 再交给它——所以它只能拿到 hub 的物料资产，别的什么都拿不到。
- 尺寸逐像素等于场景尺寸，截图 scale 1；页面预览和下载是同一张 PNG。
- 网络照 #6042：NetworkPolicy 只放 `app: ccquota-hub` 进 8790，出口全关（`egress: []`）。ACK 的 flannel
  不执行 NetworkPolicy，所以另有可选 Secret `materials-render`（键 `secret`）：两边都挂上后，hub 带
  `HMAC-SHA256(secret, "materials-render/v1")` 的 bearer，服务端不对就 401。没有 Secret ⇒ 不验。
- hub-deploy 不等它的 rollout：它起不来只是物料台退回一期，hub 照常。kind overlay 不部署它。
- 镜像因 Chromium + 字体变大（几百 MB 量级）。

### 数字只从事实库来

模型写的 HTML 里，价格、数据、链接一律写占位符，hub 渲染前填值（HTML 转义）：

`{{fact:positioning}}` `{{fact:prices.N}}` `{{fact:selling_points.N}}` `{{fact:cases.N}}` `{{fact:url}}`
`{{brand}}` `{{asset:bg}}`（配图）`{{asset:qr}}`（hub 用 `fact:url` 现做的二维码）

不认识的占位符、以及 HTML 正文里出现但事实库（所选产品 + 品牌）里没有的数字，都由检查报出来。

### 确定性检查与一轮自动修

渲染时量出每个元素和每段文字的真实矩形，按场景的数值查（`materials_render.go` 的 `materialCheck`，不靠
模型判断）：`overflow` / `clipped` 文字溢出或被裁 · `font_small` 低于场景最小字号（标题 `MinTitle`、正文
`MinText`）· `safe_margin` 出安全边距 · `overlap_qr` / `overlap_mark` 文字压二维码或 logo · `qr_small` /
`missing_qr` · `missing_title` · `stray_number` 事实库外的数字 · `unknown_placeholder`。

二维码跟着线走：场景本身要二维码，或这一版所基于的上一版有二维码（`materialWantQR`），就必须有、且不小于
场景下限（`materialQRMin`：没设 `QRMin` 的场景取短边 22%、不低于 160px）——贴图号「改成朋友圈尺寸」不会把它丢掉。

有问题 ⇒ 把问题清单（带坐标）发回文案模型修**一轮**，再渲染；还有问题就照样出图，问题列在页面上
（`checks` 字段，JSON）。

### 对话改与版本

一件成品一条线（`thread` = 第一版的 id），每说一句话出新一版（`version` v1、v2…，`parent` 指上一版），
可以对比、退回。模型先给改动分类（`change`）：

- `text` / `style` / `layout`：只改 HTML，重渲，不调图片模型（`gpt-6-sol` 时实测 22–24 秒，几乎全是文案模型重写整页 HTML 的时间——约 1200 token；默认改成 Astra 6.3 高推理后的耗时见「文案模型」）；
- `image`：换主体/画面，才调图片模型（`code` 的线因此转成 `mix`）；
- `size`：换场景尺寸（「同一套改成朋友圈尺寸」），代码自适应，配图沿用；
- 退回（`revert`）：复制那一版的 HTML 和图，不调任何模型。

回复写在体检之前，所以修过一轮时，回复后面补一句「体检后自动修正：…」（`materialFixedNote`），不让「二维码仍在
右下角」这种话和成品对不上。某一轮没做成（例如图片额度用完）时，页面停在最后一个做成的版本上，对比也拿它比。

历史、用量、每人每日图片额度照旧；**只有真调了图片模型才计额度**：新列 `images`（老行默认 1），
`MaterialsCounted` 按它求和。用量里没调图片模型的件归到 driver `html`（「代码排版（未调图片模型）」）。

### 接口（二期新增）

- `POST /v1/materials/generate` 多 `mode`（`auto|code|mix|image`，不认识 ⇒ 400 `unknown_mode`）；`from`
  指向二期的件 ⇒ 用新 `driver` 重画那条线的配图（`no_picture` / `daily_limit`）。
- `POST /v1/materials/revise` `{id, message, driver?}`（1–500 字）→ 新一版，异步，和 generate 一样轮询。
  拒绝：`render_off` · `text_off` · `not_found` · `not_revisable`（一期的件）· `not_done` · `busy`（409，
  这条线上一句还没改完）。
- `POST /v1/materials/revert` `{id}` → 新一版，同步。
- `GET /v1/materials/thread/<thread>` → 这条线的全部版本。
- `GET /v1/materials/<id>/asset?part=bg` → 这一版用的配图。
- `GET /v1/materials/config` 多 `render`（渲染服务可用）和 `modes`。

### 实测

`tokenledger/hub/api/materials_live_test.go`（build tag `materialslive`，CI 不跑）用 hub 自己的代码、真
Codex 订阅（经本人的凭据代理）和真 Chromium 跑五个场景 + 两轮对话，把每一版的 PNG、配图和记录写到
`MATERIALS_LIVE_OUT`。用法见文件头；事实库用一份虚构的，真的那份不进仓库、不进 PR。

### 二期没做（接口已留）

品牌套件、模板库、上传参考图、一套多尺寸、视频。`materialPack.Design`、`materialCopy.Mode`、
`thread` / `parent` 是它们的落脚点。

## 不在一期

视频（异步任务 + 回存）、参考图与品牌套件、Agent 模式（`POST /v1/svc/runs` 一句话出全渠道一套）、
定时出稿、存成活页 / 接运营台排期。
