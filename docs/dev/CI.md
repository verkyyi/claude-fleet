# CI：开 PR、列车、每晚各跑什么

一个 PR 能不能合，只看一项检查：**「CI 结论」**（issue #4815，EPIC #4810 C5）。它也是 `master` 上唯一必过的一项。

## 三层分工

| 什么时候 | 跑什么 | 谁决定跑哪些 | 跳过算什么 |
|---|---|---|---|
| 开 PR（`.github/workflows/ci.yml`） | 这次改动碰得到的检查：相关的 shell 自测、改到的那几块 Go（块内只测受影响的包）、相关的端到端 | `bin/ci-plan.sh all`，结果在 run 的 `ci-plan` 产物里 | 通过——由「CI 结论」统一判 |
| 合并后的列车（`release-train.yml`） | PR 上没证明过的自测（`bin/fleet-train-reuse.sh` 复用 PR 的绿），再发布 | `run-selftests.sh --changed <stable> --proven` | 复用的算过，没复用的照跑 |
| 发布后 15 分钟（`release-watch.yml`，列车 `next` 挪了 stable 就派，自己一条道） | `bin/fleet-release-watch.py`：读入口 `/v1/fleet/release/health`（金丝雀 `fleet.release_canary` 拦住、机器回滚这一版、入口 5xx）并探 `/healthz`；出问题 ⇒ `fleet-release-rollback.sh <stable> --since <上一版>` 整版回退 + 通知（#4915，BREAK-IT `release-bad-spreads`） | 不挑 | — |
| 发布后（`release-images.yml`，列车 `next` 派发，自己一条道，不占列车车道） | 挪了 stable ⇒ `what=node`：AWS 节点镜像在 GitHub 的 ubuntu-24.04 上构建、直推 ECR、再动 AWS 模板；深圳的 ACR 那份（node tools → node image，fleet-ack）异步、可晚可红，最新者胜、`fleet-train-superseded.sh --past` 只前进；本趟部署了入口且 `HUB_MIRROR_ACR=1` ⇒ `what=hub-acr`：已部署的 `prod-<sha7>` 复制到 ACR（大陆副本比发布晚几分钟，红了只在那次运行里红）（BREAK-IT `train-image-holds-lane`） | 不挑 | — |
| 每晚（北京 06:17） | 全部：Linux 全量自测（`selftests-nightly.yml`，stable，GitHub 自带的 ubuntu-24.04；当晚的数存成 artifact `selftests-baseline`）、Mac 全量（`selftests-macos.yml`）；`ci-nightly.yml`（master）把 `ci.yml` 能调的每一项都整项跑一遍——Go 四块 `-race -count=1`（不读测试缓存）+ Postgres 全部分片、task-acceptance / client-e2e（Linux + macOS）/ fleet-hub-mcp / browser-attachment / hub-rolling / shellcheck 全树 …（不含 oss-scan：它只看 PR 的 diff） | 不挑，全跑 | 没有跳过；红了就是那次运行红（GitHub 的失败通知 + 运行摘要），不开单（#4900） |

拿不准就跑：base 解析不了、git 或 `go list` 出错、`tokenledger/` 下认不出的路径、改了 `bin/ci-plan.sh` 或 `ci.yml` 本身——一律全跑（EPIC #4810 共同约定 7）。

主 BREAK-IT 自测（`fleet-break-it-selftest.sh`，36 片、全部约 1400 s）在 PR 上按演练挑片（`run-selftests.sh --changed <base> --by-drill`，`ci.yml` 的 plan / 记录、`selftests.yml` 的分片三处一样）：改到的文件只选点名它的演练（演练本体、它上面的注释、它调的帮手、头部表里它那一行）所在的片，BREAK-IT 行 / 耗时行改了选那个演练的片，顶层代码选全部片；选法对照主文件自己 `BREAK_LIST=1` 的切片，不一致就红（BREAK-IT `breakit-drill-unselected`）。表 ⇔ 演练的锁步检查是 `fleet-break-it-lint-selftest.sh`，每个 PR 都跑。列车、夜里全量不带 `--by-drill`，照旧跑全部片；改了规划器（`run-selftests.sh`、`ci-plan.sh`、`ci.yml`、`selftests*.yml`、`fleet-break-it-select.py` / `-part.py`）跑全量。

## 每晚：跳过的有没有漏

`ci-nightly.yml`（#4816）把每一项整项跑一遍，`汇总` 一步把各项结果列进运行摘要；`selftests-nightly.yml` 跑 Linux 全量自测。红了就是那次运行红——GitHub 的失败通知就是提醒，不开单（#4900 去掉了 #3871 / #4816 的漏测自动开单）。要查一个红测试是不是哪次合并没选中：在那次合并 M 上问 `run-selftests.sh --changed <M^> --list-only`（自测）或 `bin/ci-plan.sh go <M^>` / `bin/ci-plan.sh <检查> <M^>`（Go 和检查）；修法是在测试里点名它读的文件。

## 基础设施的红：PR 门重跑一次

`selftests.yml` 给分片传 `retry_infra: '1'`（`run-selftests.sh --retry-infra 1`）：一个红了的测试，只有它**自己的输出**里有 runner 的那几句——tmux `new-session` 起不来、`server exited unexpectedly`、`create window failed: fork failed`，或网络取不到（`Could not resolve host`、`Temporary failure in name resolution`、`fatal: unable to access 'https://`、curl 6 / 35）——才单独再跑一次，重跑的结果就是结论，前面留一行 `INFRA-RETRY <测试> … <那一行>`，摘要列出重跑过的。断言的红、超时从不重跑；只一次。列车有自己的 `--retry-red`（两者同在时这个不做事），每晚不重跑（BREAK-IT `pr-infra-retry-hides-red`）。Go 测试没有这种重跑：它们的红都是测试自己的。

## 「CI 结论」怎么判

`ci.yml` 先跑 `plan`，再按计划调用各检查（每个检查是自己的工作流，`workflow_call`），最后 `CI 结论` 这一项 `needs` 全部、`if: always()`：

- `plan` 必须成功；
- 计划选中的检查必须 `success`；
- 没选中的必须是 `skipped`（被跳过 = 通过）；
- 任何 `failure` / `cancelled` 都是红。

它自己不跑测试，只读 `needs`，所以它坏的概率很小；万一坏了挡住所有 PR，管理员可以在 ruleset 里临时去掉这项必过。

`bin/fleet-pr-verdict.sh`（执行会话合并前读的门）优先读「CI 结论」：有它就以它为准——它绿了，别处还在跑的检查不再拖住；它还没出结果就是 PENDING；别的检查红了照样 FAILING（早报红）。没有它（`ci.yml` 之前开的分支）就照旧逐项判。

## 每个检查的触发规则

规则只在 `bin/ci-plan.sh` 的 `check_rules` 里一处（各工作流不再写 `paths:`）：

| 检查（键） | 工作流 | 什么改动会跑 |
|---|---|---|
| `selftests` | `selftests.yml` | `bin/ hooks/ conf/ launchd/ systemd/ .claude-plugin/ commands/ skills/ shell/ extras/ mod/`、`fleet.conf.example`、`docs/dev/BREAK-IT.md`、它和 `selftests-shards.yml`；跑哪些测试再由 `run-selftests.sh --changed --by-drill` 选 |
| `shellcheck` | `shellcheck.yml` | `bin/ hooks/ shell/ extras/`、`.shellcheckrc`、`.shellcheck-version` |
| `tokenledger` | `tokenledger.yml` | 碰到任一 Go 块（见下节） |
| `task_acceptance` | `task-acceptance.yml` | `tokenledger/`、`extras/web-console/`；`bin/` 里的改动要被它的入口文件点名才跑 |
| `client_e2e` | `client-e2e.yml` | `tokenledger/`；`bin/ shell/ conf/` 里的改动要被入口文件点名 |
| `fleet_hub_mcp` | `fleet-hub.yml` | `requirements-mcp.txt`；`bin/fleet*` 要被入口文件点名 |
| `browser_attachment` | `browser-attachment.yml` | Go 里只认它守的那几条路（#4919）：附件 / 终端 / 聊天的 hub、节点文件（`*attach* *chat* *term*`、`pty*`、`relay.go` 等）、`shared/control` 里的 `control.go` 与附件 / 终端 / 聊天消息、`shared/attachment hubwire`、联调 harness 与 `*browser*` 测试、各模块的 `go.mod/go.sum`、`go.work`；外加 web 终端那几个脚本、`extras/browser-transport/ web-console/ web-chat/ui/`。认不出的 `tokenledger/` 路径照跑 |
| `hub_rolling` | `hub-rolling.yml` | 发布物与 hub 启动（#4919）：`deploy/k8s/`、`.github/actions/hub-release/`、`tokenledger/Dockerfile`、客户端打包（`fleet-client-pack.sh`、`hub/api/fleetclient/`）、`hub/cmd/ hub/leader/`、就绪 / 关停（`server.go deploy_probe.go`）、迁移（`store/migrations.go schema.sql pg*.go store.go`）、`go.mod/go.sum`、`go.work`。认不出的 `tokenledger/` 路径照跑 |
| `hub_deploy_check` | `hub-deploy-check.yml` | `deploy/k8s/`、`.github/actions/hub-*`、`hub-deploy.yml` |
| `cluster_perms` | `cluster-perms.yml` | 集群那几处 `deploy/k8s/*` 与相关脚本 |
| `native_claude_worktree` / `native_managed_hooks` | 同名 | 各自列出的脚本与 hooks |
| `node_join` | `node-join.yml` | `fleet-node-join.sh` 与 hub 的 join 代码 |
| `oss_scan` | `oss-scan.yml` | 任何改动 |
| `web_chat_ui` / `web_console` | 同名 | 各自的前端目录与主题 |

每个检查自己的工作流文件改了，它也跑；`ci-plan.sh` / `ci.yml` 改了，全部跑。

### Go：四块

`tokenledger/` 是四个模块（EPIC #4810）。`bin/ci-plan.sh go <base>` 先按目录选块，再在块内用 `go list -test` 只留「测试二进制依赖到改动包」的包：

| 改到 | 选中的块 |
|---|---|
| `shared/**` | shared · agent · hub · e2e |
| `agent/**` | agent · e2e |
| `hub/**` | hub · e2e |
| `e2e/**` | e2e |
| `go.work`、`Dockerfile`、`Makefile`、`test-quarantine.txt`、`tokenledger.yml`、`tokenledger-quarantine.sh`、`tokenledger-modules-selftest.sh`、`go-test-shard.sh` | 四块全选（不再收窄） |
| `bin/fleet-client-pack.sh`（hub 内嵌的客户端） | hub · e2e |
| 被 Go 测试执行的 `bin/` 脚本（`*_test.go` 里 `filepath.Join(…, "bin/<名>")` / `"bin", "<名>"`，或 `// drives: bin/<名>` 一行点名；issue #4944） | 那个测试所在的块，只收窄到它的包 |
| `README.md`、`docs/`、`notify/`、`test-durations*.txt`（只改发牌） | 不选 |
| `tokenledger/` 下别的路径 | 四块全选（拿不准） |

一块里没有一个包依赖到改动 ⇒ 这块也跳过。`hub/api` 被选中才跑它的 `api-K` 片（片数按耗时表定，见下节；含 Postgres 腿）；`hub/store` 被选中才跑 -race 的 `store-K` 片（`hub/store` 及其子包，按耗时发牌，#4817）；`hub/store`、`hub/leader` 被选中才跑 Postgres 的 `store-K` 片（store + leader 一起发牌，`store-1` 另跑迁移计时）；e2e 被选中才跑 Postgres 的 e2e 片；交叉编译 hub 块选中编 hub、agent 块选中编节点。gofmt / vet（只在选中的模块）/ 模块方向自测在 `lint` 一项里。

打印形如：

```
select: agent ← tokenledger/agent/cli/budget.go changed
skip: hub ← no changed file reaches it
skip: e2e ← tokenledger/agent/cli/budget.go changed (agent ⇒ e2e) — but none of its packages depends on a changed one
pkgs agent: github.com/verkyyi/claude-fleet/tokenledger/agent/cli
```

### Go：按耗时分片、用上次的结果（#4817，EPIC #4810 C7）

- **耗时表**：`tokenledger/test-durations.txt`（-race 腿）和 `tokenledger/test-durations-pg.txt`（Postgres 腿），一行 `<秒>\t<包>.<测试>`，<包> 是 `tokenledger/` 下的导入路径（`hub/api.TestX`）。刷新：`bin/go-test-durations.sh [--pg] --run <ci.yml 的 run>`——读那次各片上传的 `go-log-*` / `pg-log-*`（`go test -v`），见到的测试取中位、没见到的留着、函数已删的去掉。
- **片数**：`bin/ci-plan.sh` 用 `bin/go-test-shard.sh count` 按表里 `hub/api` 的总秒数 ÷ 150（Postgres 腿 ÷ 120：它还要起数据库容器，每个测试复制库的开销在不同 runner 上差一倍）定 `api-K` 的个数、按 `hub/store` 的定 `store-K` 的个数，1..12；表里没有这个包就是 3（api）/ 1（store）。150 秒是一片测试本身的预算：加上建环境、`-race` 编译和存缓存约 1½ 分钟，整个 job 在 4 分钟内。两条腿各算各的（`go_api_shards` / `go_pg_api_shards` / `go_store_shards` / `go_pg_store_shards`），记在 `ci-plan` 产物里；片名单与片数出自同一个函数（`bin/ci-plan-selftest.sh` G，BREAK-IT `go-shard-parts-short`）。表要跟着测试变：旧表比实测少三分之一时，三片各跑 7–10 分钟（2026-12 实测），刷新后十片。
- **发牌**：每个 `api-K` / `store-K` 先 `go test -list`，再 `bin/go-test-shard.sh deal`——最长的先发、发进当前最轻的那片（和 `run-selftests.sh --shard` 同一算法），没有行的测试按这个包的中位数算。每片拿同一份列表算同一副牌，只留自己那份，所以 N 片的并集就是整个包（`bin/go-test-shard-selftest.sh` A，BREAK-IT `go-shard-drops-test`）。
- **每片的 summary**：测试数、预测（表）、实际（各测试秒数之和）、偏差、`go test` 墙钟，以及缓存读数。
- **缓存**：每个 job 自己的 `actions/cache`（键：腿 + 片组 + go.sum + OS + run；`api-1..N` 编的是同一个 `-race` 测试二进制，共用一份 `api`，只由 `api-1` 保存，`store-K` 同理），只在 PR 上恢复（同一 PR 上一次推送的，退到同一片最新的）——没改的包 `go test` 直接拿缓存里的结果（`ok … (cached)`），`-race` 的编译产物复用。PR 之外（手动、每晚）不恢复、`-count=1`，一律重新测。保存前 `bin/go-ci-cache.py prune` 删掉这次没用到的条目（仓库缓存上限 10 GB，早就满了），`report` 打印编译条目复用率和测试结果命中率。
- **Postgres 模板库**：`storetest.Open` / `OpenFleet`（hub/api、e2e）和 store 包的 `newStore` / `taskStore` 在 Postgres 腿上先 `store.PGTemplate`：每个测试二进制建一个迁移好的模板库，每个测试 `CREATE DATABASE … TEMPLATE` 一份，不再每个测试从空 schema 建表（原来每个 ~1.3 秒）。日志里 `pg leg: N test database(s) copied from a template, X s per test` 就是固定开销。
- **store 包自己的测试**：`newStore` / `taskStore` 同样从模板起——SQLite 是一份迁移好的文件按字节复制（store 包不能引 storetest），Postgres 是模板库。
- **交叉编译**：一个 job 编四个平台（两个一组并行），不再四个 job 各排一次队。

### 本仓库自己的 PR 上深圳集群（#4821，EPIC #4810 C18）

- **跑哪些**：tokenledger 的 lint、`-race` 测试各片、交叉编译，和自测分片。Postgres 腿留在 GitHub（服务容器要 Docker，runner pod 里没有）。
- **谁上**：只有 head 是本仓库分支、base 是 master 的 PR（不是 fork；叠在别的分支上的 PR 也不上——任务门只收进 master 的，`pr-pick --base`，BREAK-IT `pr-ack-stacked-base`）；fork 的、机器人的（`pr-pick --author/--actor`，作者或触发者以 `[bot]` 结尾）永远在 `ubuntu-24.04`。`ci.yml` 的 plan 里 `bin/fleet-train-runner.sh pr-pick` 决定，输出 `runs_on` 传给两个被调用的工作流；摘要写为什么。
- **集群在不在**：PR 读不到 runner 列表（runner 应用的密钥只给 master 的环境 `fleet-ack-probe`），所以 `fleet-ack-status.yml` 在 master 上跑列车同一个 `pick`，把答案（`ts=` + pick 的几行）存进 Actions 缓存 `fleet-ack-status-<run>`；plan 恢复最新那份，30 分钟内说「在」才上 fleet-ack，否则 `ubuntu-24.04`（BREAK-IT `pr-ack-down`）。「在」= 有在线的 fleet-ack runner，或一个都没注册但伸缩组的 listener 在线、在轮询（`minRunners` 0 的组闲时缩到 0 是空闲不是坏，BREAK-IT `ack-scaled-to-zero`）；组或 listener 没了 ⇒「不在」。**什么时候问**：GitHub 的定时只是尽力而为，`*/10` 实际一天约两次，最近一句永远过期；所以它也挂在每次 PR 门请求上（`workflow_run` 的 CI requested，只算本仓库分支，5 分钟内问过就不问），列车每次合并的 `Linux 选机器` 也存同一句（`fleet-ack-status-<run>-train`）；定时只是空闲时的兜底（BREAK-IT `pr-ack-status-starved`）。闲了 30 分钟以上之后的第一次推送仍可能读到过期、退回 GitHub。
- **机器那头**：任务开始钩子 `bin/fleet-ci-job-gate.sh` 设了 `CI_GATE_PR_WORKFLOWS=ci.yml` 才收 PR，且从事件文件核对 head 是本仓库、非 fork、base master、作者非 `[bot]`（BREAK-IT `ci-ack-pr-fork`）。镜像就是常驻的 Go 缓存：Go、模块和 `-race` 的编译产物都烤在 `fleet-ci-runner` 里，fleet-ack 上不跑 `setup-go`、不读写 Actions 缓存。
- **签出**：fleet-ack 上不做 GitHub 的 partial clone。分片的签出 `filter: ${{ runner.environment == 'github-hosted' && 'blob:none' || '' }}`——GitHub 自带的 runner 照旧 blobless（省 ~90 MB），自家 runner 一次全量拉取：blobless 克隆在 `git checkout` 时还要回 GitHub 取文件，这一步 actions/checkout 不重试，深圳一抖就 `could not fetch … from promisor remote`（2026-12-13，BREAK-IT `pr-ack-blobless-checkout`，它的 lint 查每个可能落到自家 runner 的 job）。
- **从镜像签出**：深圳到 GitHub 约一半的拉取会失败（2026-12-13：tokenledger 普通浅签出 80 个 job 红 42 个）。所以在自家 runner 上（`runner.environment != 'github-hosted'`），分片和 tokenledger 的 lint / test / cross-compile 签出前先跑「PR checkout on a runner of ours」：master 与历史从集群镜像（`FLEET_TRAIN_GIT_MIRROR`）blobless 拉一次、限时；镜像是 promisor，所以旧文件也从它取；被测提交（`github.sha`，PR 的 merge 提交）也从镜像按 id 拉：镜像每 ~15 s 扫一次开着的 PR 的 `refs/pull/*/merge`，还没到就每 5 s 再问、最多 5 分钟（镜像自己到 GitHub 的拉取也常卡 30 s 以上，新 PR 的 merge 实测约 135 s 才进镜像）；仍没有才从 GitHub 拉这一个提交，失败按 5/10/20/40 s 退避，最多 5 次。镜像不在、GitHub 一直不通或签出失败 ⇒ 清空工作区，照旧整份 `actions/checkout`。四份步骤逐字一致（BREAK-IT `pr-ack-github-fetch`）。
- **最近一句怎么存**：`workflow_run` 拿到的缓存令牌只读，那里存不进缓存。所以 PR 门请求时 `ask` job 只看最近一句旧没旧（超过 5 分钟），旧了就在 master 上 `workflow_dispatch` 本 workflow，由 `status` job 探测并存（BREAK-IT `pr-ack-status-readonly-cache`）。
- **开关**：仓库变量 `FLEET_PR_RUNNER=fleet-ack`；空 ⇒ 什么都不读、全在 `ubuntu-24.04`，和以前一字不差。打开前先把伸缩组换到带新钩子的镜像、加上 `CI_GATE_PR_WORKFLOWS`（`deploy/k8s/runners/README.md`），否则 PR 的 job 会被旧钩子拒掉。

## 怎么加一个新检查

1. 工作流的 `on:` 写 `workflow_call:`（要定时 / 手动跑再加 `schedule` / `workflow_dispatch`），**不要**写 `pull_request:`；它的 `concurrency` 组名写死自己的名字，不能用 `${{ github.workflow }}`（被调用时那是 `CI`）。它要的权限不能超过 `ci.yml` 顶上给的（`contents: read`、`actions: read`）。
2. `bin/ci-plan.sh`：键加进 `CHECKS`，`check_rules` 里写它的 `globs`（必要时 `paths` + `among`）。
3. `ci.yml`：`plan` 的 `outputs` 加一行；加一个调用它的 job（`if: needs.plan.outputs.<键> == 'true'`）；名字加进 `CI 结论` 的 `needs`。
4. `bin/ci-plan-selftest.sh` A 腿会核对这三处是否对齐、是否还有工作流自己挂在 `pull_request` 上。

## 守住它的东西

- `bin/ci-plan-selftest.sh`：三处对齐；四块映射与包级收窄（沙箱仓库）；拿不准就跑；「CI 结论」的判法。
- `docs/dev/BREAK-IT.md` 行 `module-skip-wrong`：映射漏一块时上面的自测当场红。
- `bin/fleet-pr-verdict-selftest.sh`：合并门优先读「CI 结论」。
