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
| `GET /v1/materials/config` | 场景包登记表、`facts_configured` · `brand` · 产品事实库（每条带出处）、驱动（是否已配 key）、今日额度 |
| `POST /v1/materials/generate` | `{pack, product, topic, driver}` 新出一件；`{from, driver}` 用同一份文案换模型重出。202 + 一条 running 记录；要 `X-Fleet-Webchat: 1` |
| `GET /v1/materials/item/<id>` | 读一件（页面每 2 秒读一次直到结束） |
| `GET /v1/materials/history` | 本人的历史，新的在前 |
| `GET /v1/materials/asset/<id>` | 图片字节（同源，画布可读）；`?download=1` 下载 |

拒绝都带 `code`：`unknown_pack` · `unknown_product` · `invalid_topic` · `unknown_driver`（认不出的驱动名
明着报错，不回落）· `driver_off`（该驱动的上游 key 没配）· `text_off` · `facts_missing`（422）·
`facts_unset`（503，事实库未配置）· `daily_limit`（429，说清今天用了几张、几点恢复）。

## 一件成品怎么出来

1. **事实**（事实库，每条带出处 —— 见下「事实库」）。场景包的每一段声明它需要哪类事实
   （定位 · 卖点 · 价格 · 案例 · 官网链接）；缺事实的那一段**不生成**，并在结果里写明缺什么。
   连「一句话定位」都没有的产品整件不生成。
2. **文案**：hub 给本人签一张模型通行证（与共享任务执行器同一台「机器」，订阅策略一致），经集群
   凭据代理（`fleet.materials.credproxy_url`）调 Claude 或 Codex，按人记账（`pool_usage`，
   worker `materials/<id>`），用完即吊销。稿子里出现事实表和主题里都没有的数字 → 打回重写一次，
   再出现就拒绝。
3. **出图**：一个模型一个驱动（`materials_drivers.go`），统一「提示词 + 尺寸 → 图片」。首批三个，
   2026-12-21 对照厂商模型列表定型号：`openai/gpt-image-2`、`google/gemini-3.1-flash-image`
   （OpenRouter `POST /api/v1/images`），`doubao-seedream-5-5-261028`（方舟
   `POST /api/v3/images/generations`，`watermark:false` 必带）。出图提示词是无字版。
4. **回存**：图片放 hub 的存储桶（`fleet.task_runner.bucket`，键 `materials/<id>.<ext>`），没桶时
   ≤ 6 MB 的存在数据库里；厂商直链会过期，从不保存直链。
5. **排版**：标题、副标题、品牌署名（事实库的 `brand`）、二维码（需要的包，用产品官网链接）由页面在画布上合成，
   下载成品是合成后的 PNG；原图另有下载。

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
「快速物料台」卡片（按模型的件数与成本），文案的 token 也计入本人的用量。

## 打开它（需要人做）

1. 建组织：`POST /v1/fleet/orgs`（管理员）`{"org_id":"<org>","name":"<名字>","kind":"customer"}`，
   再把成员放进去（`POST /v1/fleet/orgs/members` `{"principal":…,"org_id":"<org>","org_role":"member"}`，或管理后台
   的组织页）。`allow_platform_pool` 保持默认 true，成员照旧能用平台订阅池；注意换组织后，组织级预算按新组织算。
2. hub 的环境里配上游 key（k8s Secret 挂载，读 `_FILE`）：`CCQUOTA_MATERIALS_OPENROUTER_KEY[_FILE]`
   （gpt-image、gemini-image 共用）、`CCQUOTA_MATERIALS_ARK_KEY[_FILE]`（seedream）。没配的驱动在页面
   上显示「未配置」，选不了。
3. 灌事实库（仓外那份 JSON）：
   `jq -n --rawfile v facts.json '{key:"fleet.materials.facts",value:$v}' | curl -fsS -X PUT -H "Authorization: Bearer $ADMIN" --data @- <hub>/v1/fleet/settings`，
   或把文件挂进 hub 容器、设 `CCQUOTA_MATERIALS_FACTS_FILE`。
4. 设 `fleet.materials.org = <org>`（`PUT /v1/fleet/settings`）。清空即关。
5. 可选：`fleet.materials.seedream_usd`（每张 Seedream 的美元价）、`fleet.task_runner.bucket`（存图）。

## 不在一期

视频（异步任务 + 回存）、参考图与品牌套件、Agent 模式（`POST /v1/svc/runs` 一句话出全渠道一套）、
定时出稿、存成活页 / 接运营台排期。
