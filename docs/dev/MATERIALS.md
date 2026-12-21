# 快速物料台（一期）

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
   凭据代理（`fleet.materials.credproxy_url`）调 Codex（默认，`fleet.materials.codex_model` =
   `gpt-6-sol`）或 Claude，按人记账（`pool_usage`，worker `materials/<id>`），用完即吊销。
   稿子里出现事实表和主题里都没有的数字 → 打回重写一次，再出现就拒绝。
   - Claude 这条是裸 `POST /v1/messages`：**Claude 订阅不接**（2026-12-21 生产实测 429，同账号的
     Claude Code 流量同时 200），只有 API key 来源能答。所以默认 `text_engine = codex`；不靠伪装成
     Claude Code 去绕。
   - Codex 的型号必须是 ChatGPT 账号的 Codex 目录里有的（`GET /v1/proxy/codex/models`）：原默认
     `gpt-5.5` 回 400 `model_not_found … not supported when using Codex with a ChatGPT account`。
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

## 不在一期

视频（异步任务 + 回存）、参考图与品牌套件、Agent 模式（`POST /v1/svc/runs` 一句话出全渠道一套）、
定时出稿、存成活页 / 接运营台排期。
