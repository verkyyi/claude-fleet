# deploy/k8s/credgate — 凭据网关核心（远程接法）

> 本目录只有与环境无关的 `base/` 和一个示例覆盖层 `example/`。部署自己的覆盖层（命名空间、
> 镜像仓库、核心 id、证书签发者）放在部署自己的仓库里，和 `overlays/prod` 一样
> （[../README.md](../README.md)「The deployment's own overlays live in a private repo」）。
> 下文的命名空间一律写 `fleet-hub`，换成你的。

凭据网关核心（credgate core）是把「凭据与记账」从 hub 里划出来的那一块
（设计：仓库的 `docs/dev/CRED-GATEWAY.md`）。默认它**内嵌**在 hub 进程里；这里的清单把它作为
**独立服务**跑起来——同一个 `ccquota` 二进制、同一个镜像，子命令 `ccquota credgate serve`
（§5.1），不加新镜像。打开远程接法以后，保险箱 key、通行证 key 只在核心上，hub 不再持有
任何凭据；hub 和中心代理带着各自的调用方 key 和声明来调核心。

```
base/      与环境无关：Deployment（1 副本、Recreate）、Service（只 ClusterIP，443 → 8790）、PVC（SQLite）
example/   部署覆盖层的样子：命名空间、镜像仓库、核心 id、cert-manager 证书、NetworkPolicy
```

**应用这里的清单不改变任何正在跑的东西**：hub 一直用内嵌核心，直到它的环境里出现
`CCQUOTA_FLEET_CREDGATE_URL`；中心代理一直问 hub，直到它的 `CCQUOTA_CREDPROXY_HUB_URL` 改指核心。
`hub-deploy` 从不应用本目录（它只渲染 `overlays/prod`），这里的清单只由人 apply。

## 它依赖什么

- **自己的库，绝不是 hub 的**（清单第 1 步）。默认 SQLite：`CCQUOTA_CREDGATE_DB=/data/credgate.db`，
  在 PVC `ccquota-credgate-data` 上（5Gi，单写者，所以 `Recreate`）。
  - **Postgres**：在核心自己的环境里设 `CCQUOTA_DB_URL`（`postgres://…`，一个**新库**、自己的账号，
    不和 hub 共用），去掉 PVC 和 `data` 卷。覆盖层里大致是：

    ```yaml
    patches:
      - patch: |-
          apiVersion: apps/v1
          kind: Deployment
          metadata: {name: ccquota-credgate}
          spec:
            template:
              spec:
                containers:
                  - name: credgate
                    env:
                      - name: CCQUOTA_DB_URL
                        valueFrom: {secretKeyRef: {name: ccquota-credgate-db, key: db-url}}
                      - {name: CCQUOTA_CREDGATE_DB, $patch: delete}
                    volumeMounts:
                      - {name: data, mountPath: /data, $patch: delete}
                volumes:
                  - {name: data, $patch: delete}
      - patch: |-
          $patch: delete
          apiVersion: v1
          kind: PersistentVolumeClaim
          metadata: {name: ccquota-credgate-data}
    ```

    换了 Postgres 也仍是 **1 副本**（见下「为什么一个副本」）。
- **密钥**：Secret `ccquota-credgate`（人建，值不进仓库），由 Deployment 按键名 `secretKeyRef` 引用：

  | 键 | 变量 | 必需 |
  |---|---|---|
  | `kms-key-id` | `CCQUOTA_FLEET_CRED_KMS_KEY_ID` | 和 `cred-key` 二选一（KMS 还要它自己的身份变量，和 hub 今天一样） |
  | `cred-key` | `CCQUOTA_FLEET_CRED_KEY` | 和 `kms-key-id` 二选一 |
  | `session-cred-key` | `CCQUOTA_FLEET_SESSION_CRED_KEY` | 是（缺了 pod 不起） |
  | `session-cred-key-prev` | `CCQUOTA_FLEET_SESSION_CRED_KEY_PREV` | 轮换期 |
  | `relay-sign-key` / `relay-sign-key-prev` | `CCQUOTA_FLEET_RELAY_SIGN_KEY[_PREV]` | 用 frl2 / fcp-h2 时 |

  两个保险箱键都没有时核心照样起，日志说 `credential vault off`——那样的核心什么都给不了，
  第 4 步看日志时要确认。
- **TLS 证书**：Secret `ccquota-credgate-tls`（`tls.crt` / `tls.key` / `ca.crt`），见下「TLS」。
- `CCQUOTA_FLEET_OAUTH_REFRESH_VIA` 写死 `direct`：远程核心不支持 `node`（§5.6），配了会拒绝启动。
- 核心自己读池子额度（兄弟 PR 加的 `CCQUOTA_CREDGATE_QUOTA=direct`、`CCQUOTA_CREDGATE_QUOTA_INTERVAL`）
  在 `deployment.yaml` 里留了注释掉的两行；镜像带上它之后再打开。`relay` 在核心上被拒。

### TLS：为什么是核心自己起 HTTPS

- `credgate serve` 绑非本机地址而不带 TLS 就**拒绝启动**（`credgateListenPlan`：调用方 key 和声明是
  bearer 材料）。pod 里只绑 `127.0.0.1` 的话 Service 又连不到它。
- 支持的两种对外接法：自己起 TLS（`--tls-cert/--tls-key`），或 `CCQUOTA_CREDGATE_BEHIND_TLS=1` +
  `CCQUOTA_CREDGATE_TRUSTED_PROXIES=<前置 TLS 代理的 CIDR>`。集群内 ClusterIP Service 前面**没有**
  终结 TLS 的东西（Ingress 只管集群外进来的流量，核心又不该有 Ingress）；硬塞一个 sidecar 代理，
  `TRUSTED_PROXIES` 就只能写 `127.0.0.1/32`，正是清单第 9 步说的「和调用方同一网段时调用方自己写
  `X-Forwarded-Proto` 就能绕过」那种情况。而且 hub 本身也拒绝一个不在本机的 `http://` 核心地址
  （`credvault.CoreURLOK`）。
- 所以选**核心自己起 HTTPS**：`CCQUOTA_CREDGATE_LISTEN=0.0.0.0:8790`、
  `CCQUOTA_CREDGATE_TLS_CERT=/secrets/tls/tls.crt`、`_TLS_KEY=/secrets/tls/tls.key`，Service `443 → 8790`。
  调用方地址是 `https://ccquota-credgate.fleet-hub.svc`。
- 证书由一个**私有 CA** 签，名字是 Service 的集群内名字（`ccquota-credgate`、
  `ccquota-credgate.fleet-hub.svc`、`…svc.cluster.local`）。`example/certificate.yaml` 用 cert-manager；
  没有 cert-manager 时用 openssl 手签（私钥只在本机临时目录，用完删）：

  ```sh
  d=$(mktemp -d); ns=fleet-hub; cd "$d"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
    -subj /CN=credgate-ca -keyout ca.key -out ca.crt
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=ccquota-credgate \
    -keyout tls.key -out tls.csr
  printf 'subjectAltName=DNS:ccquota-credgate,DNS:ccquota-credgate.%s.svc,DNS:ccquota-credgate.%s.svc.cluster.local\n' "$ns" "$ns" > ext
  openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -extfile ext -out tls.crt
  kubectl -n "$ns" create secret generic ccquota-credgate-tls --from-file=tls.crt --from-file=tls.key --from-file=ca.crt
  cd - && rm -rf "$d"
  ```

- **调用方怎么信它**：hub 和中心代理都是 Go，用系统根证书。把 `ca.crt`（只有 CA 的公钥证书，
  不是秘密）挂进它们的 pod，再设 `SSL_CERT_DIR=/etc/ssl/certs:/etc/credgate-ca`——Go 在 Linux 上读
  这几个目录里的证书**加上**系统默认的证书文件，所以访问上游（Anthropic、OpenAI……）的信任不变。
- 核心只在启动时读证书：证书续期后要 `kubectl -n fleet-hub rollout restart deploy/ccquota-credgate`
  （示例证书一年、提前 30 天续，期间重启一次即可）。kubelet 的 HTTPS 探针不校验证书，`/healthz` 不要 key。

### 为什么一个副本

- SQLite 文件在 RWO 盘上是单写者，两个 pod 同时打开就是坏库——所以 `replicas: 1` + `Recreate`。
- 换了 Postgres 也一样只跑一个：核心有一部分状态在进程内存里（被拒文档在已签出通行证上的暂挂，
  `gw.HoldStale`；重放表每个调用方的份额只每分钟按库对齐一次）。多副本以后再说。
- 没有 PodDisruptionBudget：一个副本时 `minAvailable: 1` 会挡住每一次节点排空。核心重启的那几秒，
  hub 的调用答 503 后重试，中心代理用缓存撑（`--stale`），和 hub 自己重启时一样。

## 版本：hub 和核心同一个 tag；中心代理不低于下限

**hub 和核心一起发、同一个镜像 tag（同一个提交），绝不单独滚其中一个**。老核心没有 `gw.HoldStale`，
暂挂不生效（hub 每趟打一行 WARNING）。核心就是 hub 的镜像（发布列车里 `hub-deploy` 构建、
推送的那个 `prod-<sha7>`），所以「同一版本」就是「同一个 tag」。

**中心代理只要不低于下限**，不必和核心同一个 tag：下限是认 `retryable` 的版本（`credproxy.Resolution.Retryable`，
claude-fleet#5921 第二轮核对之后的修法）。核心对「现在答不了、等一下」的回答（今天是暂挂 `credgate_stale`）
都带 `retryable: true`，够下限的代理不管认不认得那个错误码，一律答 503 + `Retry-After` 让调用方重试；
只有没有这个功能的老代理（下限之前）才会把它答成 403。
下限的判据：代理的镜像 `prod-<sha7>` 的提交**包含 claude-fleet#5923 的合并提交**
（`git merge-base --is-ancestor <#5923 的合并提交> <sha7>` 为真；这也是 credproxy 有 `Resolution.Retryable` 的那一版）。
切换用的 tag 一定满足：窗口脚本先查盒子的检出含这个 PR 才开始，核心的 tag 就是那趟列车的。所以集群外的代理（深圳那份）在切换时换到
不低于下限的 tag 以后，之后列车再升 hub 和核心，它落后几个版本也不会把等一下答成拒绝；人方便时用同一条命令
跟上即可（[`overlays/ack-sz-cn/README.md`](../overlays/ack-sz-cn/README.md)「切到核心」）。集群内的代理照旧由列车
自动跟 hub。

应用时把占位 tag 钉成 hub 当前的 tag（和中心代理的做法完全一样）：

```sh
ns=fleet-hub
tag=$(kubectl -n $ns get deploy ccquota-hub -o jsonpath='{.spec.template.spec.containers[?(@.name=="ccquota")].image}'); tag=${tag##*:}
kubectl kustomize <你的覆盖层>/credgate | sed "s#:set-by-hub-deploy\$#:$tag#" | kubectl apply -f -
kubectl -n $ns rollout status deploy/ccquota-credgate
```

之后每次 hub 发布，核心和中心代理跟着换成同一个镜像
（`kubectl -n $ns set image deploy/ccquota-credgate credgate=<hub 的新镜像>`，中心代理同理）。
`hub-deploy` 今天只自动跟中心代理（`../credproxy/README.md`「之后」），**不跟核心**；所以远程接法
打开期间，每次 hub 发布都要人把核心一起换上——在这条变成自动之前，这是开远程接法的代价之一。
AWS k3s 盒子上这一条是自动的（下面「AWS k3s 盒子」）：`bootstrap.sh` 在 hub 的镜像变了时先把核心换上去。
核心是 1 副本、`Recreate`，**每换一次镜像就有几秒没有核心**：hub 的调用答 503 后重试（推送下一趟补上），
中心代理靠缓存撑过去（`--stale`），已签出的通行证照用——和 hub 自己滚动时一样；新会话第一次签发通行证
可能慢几秒。镜像没变的 apply（换模板镜像、重跑）不动核心。

## 首次上线（人做，一次）——对照 §7 ⑤b「第一次在内部环境打开远程接法」的 10 步

只在内部环境做，按顺序；任何一步不对就停，照第 10 步退回。

1. **核心的库**：SQLite 用 base 的 PVC；Postgres 先建一个新库和账号，`db-url` 写进 Secret
   `ccquota-credgate-db`，覆盖层照上面的补丁改。
2. **核心的密钥**：建 Secret `ccquota-credgate`。值从本机生成直接进 Secret，不进仓库、不进命令行参数：

   ```sh
   ns=fleet-hub
   kubectl -n $ns create secret generic ccquota-credgate \
     --from-file=cred-key=<(openssl rand -base64 32) \
     --from-file=session-cred-key=<(openssl rand -base64 32)
   ```

   打开远程接法用的是**和 hub 今天同一把**保险箱 key 和通行证 key 时（数据要搬过来，第 6 步），
   从 hub 的 Secret 原样抄过来（参考 `../credproxy/README.md` 的 `get secret … | python3 … | kubectl apply`
   写法），别重新生成。KMS 时写 `kms-key-id` 并给核心 pod 配 KMS 身份。
3. **监听和 TLS**：建 `ccquota-credgate-tls`（上面「TLS」），覆盖层里把 `CCQUOTA_CREDGATE_ID` 设成核心 id。
   监听是 `0.0.0.0:8790` + 自带 TLS，不用前置代理，所以 `CCQUOTA_CREDGATE_TRUSTED_PROXIES` /
   `_PROXY_HEADER` 不设。借别处来源且出借方在内网时设 `CCQUOTA_CREDGATE_REMOTE_ALLOW`。
4. **起核心**：照上面「版本」应用。`kubectl -n $ns logs deploy/ccquota-credgate` 应有
   `core <id> listening on 0.0.0.0:8790` 和 `credential vault on`，没有「多个全范围调用方」的 WARNING。
5. **调用方**（在核心的 pod 里跑；`CCQUOTA_CREDGATE_DB` / `CCQUOTA_DB_URL` 已在它的环境里）。
   声明私钥写到 pod 的 `/tmp`，流式取出直接进 Secret，再删掉；调用方 key 只显示一次，同样直接进 Secret：

   ```sh
   x() { kubectl -n $ns exec deploy/ccquota-credgate -- ccquota credgate "$@"; }
   # hub：全范围、除 pass:self 外的 11 个 scope（§7 ⑤b 第 5 步）
   pub=$(x keygen --out /tmp/hub.seed)
   x caller add --id hub --full-range \
     --scopes pass:mint,lease,usage:write,proxy,relay,budget:read,budget:write,policy:write,ledger:read,sources:admin,events:read \
     --public-key "$pub"
   kubectl -n $ns create secret generic ccquota-credgate-hub \
     --from-file=sign-key=<(kubectl -n $ns exec deploy/ccquota-credgate -- cat /tmp/hub.seed) \
     --from-file=core-key=<(x key mint --caller hub) \
     --from-file=seal-key=<(openssl rand -base64 32)
   kubectl -n $ns exec deploy/ccquota-credgate -- rm -f /tmp/hub.seed
   # 中心代理：窄调用方，只有 proxy
   pub=$(x keygen --out /tmp/proxy.seed)
   x caller add --id credproxy --scopes proxy --public-key "$pub"
   # 中心代理在它自己的命名空间（AWS k3s 盒子是 fleet-workers）——Secret 放那里，组件从那里读
   pns=fleet-workers
   kubectl -n $pns create secret generic ccquota-credgate-credproxy \
     --from-file=claims-key=<(kubectl -n $ns exec deploy/ccquota-credgate -- cat /tmp/proxy.seed) \
     --from-file=core-key=<(x key mint --caller credproxy)
   kubectl -n $ns exec deploy/ccquota-credgate -- rm -f /tmp/proxy.seed
   x caller list   # 全范围的只有 hub 一个
   # 核心的 CA（公钥证书，不是秘密）给 hub 和代理挂：两个命名空间各一份 ConfigMap，键 ca.crt。
   # 只取 ca.crt —— cert-manager 的 CA Secret 里还有 CA 的私钥，绝不复制它
   kubectl -n $ns get secret ccquota-credgate-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/credgate-ca.crt
   for n in $ns $pns; do
     kubectl -n $n create configmap ccquota-credgate-ca --from-file=ca.crt=/tmp/credgate-ca.crt \
       --dry-run=client -o yaml | kubectl apply -f -
   done
   rm -f /tmp/credgate-ca.crt
   ```

   `seal-key` 是 hub 自己的封存 key（第 7 步），新生成、不能是保险箱 key。
6. **数据搬进核心**：搬运工具属于 P2；在那之前只用一套新开的内部环境，不搬生产数据（§7 ⑤b 第 6 步）。
7. **hub**：改 hub 的覆盖层（下面「切到远程：hub」），先在 hub 的环境里跑
   `ccquota credgate seal-probe`，在核心的 pod 里跑 `ccquota credgate seal-check --probe <那一行>`，
   答「不是保险箱的 key」（退出码 0）才往下。**先起核心，再重启 hub。**
8. **中心代理**：改它的覆盖层（下面「切到远程：中心代理」），重启。
9. **核对**：照 §7 ⑤b 第 9 步逐条做。**第一次打开之前必须做完**：告警接好（下面「告警」）、
   三者同一个版本、§5.8 里没划掉的条目清空。
10. **回到内嵌**：见下「回到内嵌」。

## 切到远程：配置清单

### hub（`ccquota-hub` 的环境，部署覆盖层里改）

| 变量 | 值 |
|---|---|
| `CCQUOTA_FLEET_CREDGATE_URL` | `https://ccquota-credgate.fleet-hub.svc` |
| `CCQUOTA_FLEET_CREDGATE_KEY`（或 `_KEY_FILE`） | Secret `ccquota-credgate-hub` 的 `core-key`（hub 的调用方 key，`fgk_…`） |
| `CCQUOTA_FLEET_CREDGATE_SIGN_KEY`（或 `_SIGN_KEY_FILE`） | 同一 Secret 的 `sign-key`（hub 的 Ed25519 声明私钥种子） |
| `CCQUOTA_FLEET_CREDGATE_CALLER` | `hub`（默认就是） |
| `CCQUOTA_FLEET_CREDGATE_ID` | 核心的 id（和核心的 `CCQUOTA_CREDGATE_ID` 一样；默认 `credgate`） |
| `CCQUOTA_FLEET_HUB_SEAL_KEY`（或 `_FILE`） | 同一 Secret 的 `seal-key`（hub 自己的封存 key，32 字节，非全零，不是保险箱 key） |
| `CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW` | 可选，默认 `5m`：共用文档被核心拒绝多久之后经 hub 的调用 fail closed（§5.8 M1） |
| `CCQUOTA_FLEET_HUB_QUOTA` | `core`（兄弟 PR：远程 hub 上表示由核心读池子额度；远程 hub 上的 `direct` / `relay` 拒绝启动）。镜像还没有它时不设 |
| `SSL_CERT_DIR` | `/etc/ssl/certs:/etc/credgate-ca`，并把 ConfigMap `ccquota-credgate-ca`（键 `ca.crt`，第 5 步）只读挂到 `/etc/credgate-ca` |
| `CCQUOTA_FLEET_OAUTH_REFRESH_VIA` | 必须是 `direct` 或不设——今天 base 里是 `node`，远程 hub 会拒绝启动（§5.6），覆盖层里改掉 |

远程 hub 对核心的超时（租约 30 秒、其余 10 秒）和重试（2 次）写在代码里（`credgate.NewRemote`），
没有环境变量。

**从 hub 上拿掉**（它们只在核心上，§7 ⑤b 第 2 步）：保险箱 key（`CCQUOTA_FLEET_CRED_KEY_FILE` 及其
`cred-key` 卷、`CCQUOTA_FLEET_CRED_KEY`、`CCQUOTA_FLEET_CRED_KMS_KEY_ID`）、通行证 key
（`CCQUOTA_FLEET_SESSION_CRED_KEY[_PREV]`），用 fcp-h2 时的转发签名 key（`CCQUOTA_FLEET_RELAY_SIGN_KEY[_PREV]`）。
hub 的启动日志应说「the credential vault is the credential gateway core's … this hub holds no vault key」
「session passes are the credential gateway core's … this hub holds no pass key」和
「the credential gateway core runs on its own at …」。

### 中心代理（`ccquota-credproxy` 的环境）

| 变量 | 值 |
|---|---|
| `CCQUOTA_CREDPROXY_HUB_URL` | `https://ccquota-credgate.fleet-hub.svc`（改指核心） |
| `CCQUOTA_FLEET_CREDPROXY_TOKEN`（或 `_FILE`） | Secret `ccquota-credgate-credproxy` 的 `core-key`（代理在核心上的 `proxy` key，换掉指向 hub 时的 bearer） |
| `CCQUOTA_CREDPROXY_CLAIMS_KEY`（或 `_FILE`） | 同一 Secret 的 `claims-key`（代理的声明私钥种子） |
| `CCQUOTA_CREDPROXY_CALLER` | `credproxy` |
| `CCQUOTA_CREDPROXY_CORE_ID` | 核心的 id（默认 `credgate`） |
| `SSL_CERT_DIR` | 同 hub，挂代理自己命名空间里的 ConfigMap `ccquota-credgate-ca` |

三个签名变量都不设时代理还是指向 hub、只带 bearer，和今天逐字节一样（§5.4）。代理对每个回答缓存
最多 30 秒，核对时等够 30 秒再看。示例 `networkpolicy.yaml` 放行同一命名空间里 `app: ccquota-hub` 的 pod 和
`fleet-workers` 里 `app: ccquota-credproxy` 的 pod（只写 `podSelector` 指的是策略自己的命名空间，代理在别处就被挡）；
集群外的中心代理走下面的「对外入口」。

### AWS k3s 盒子：一个开关，`CREDGATE_REMOTE`

盒子每趟列车都由 `deploy/aws/k3s-box/bootstrap.sh apply` 重新渲染公开的 `overlays/aws-k3s`，
还会把通行证 key 写进 `ccquota-site-env`——所以上面两张表**不能**只用 `kubectl set env` 改，
下一次合并就会退回内嵌（远程 hub 拒绝 `CCQUOTA_FLEET_HUB_QUOTA=direct`，起不来；代理指回 hub）。
盒子的 `deploy.env` 写 `CREDGATE_REMOTE=1`，`bootstrap.sh` 就改渲染
[`overlays/aws-k3s-credgate-remote`](../overlays/aws-k3s-credgate-remote/kustomization.yaml)
（`aws-k3s` 加上 [`components/credgate-remote`](../components/credgate-remote/kustomization.yaml)，
即上面两张表，key 都从下面这几个对象来，组件里没有一个值）：

- `fleet-hub/ccquota-credgate-hub`（`sign-key` · `core-key` · `seal-key`）、`fleet-workers/ccquota-credgate-credproxy`
  （`claims-key` · `core-key`）——首次上线第 5 步，中心代理那份在它自己的命名空间；
- `ConfigMap/ccquota-credgate-ca`（`ca.crt`），`fleet-hub` 和 `fleet-workers` 各一份（第 5 步末尾）；
- `fleet-hub/ccquota-site-env-remote`：远程 hub 自己的环境，`bootstrap.sh` 写；
- 核心用默认 id `credgate`（核心的覆盖层**不设** `CCQUOTA_CREDGATE_ID`；示例里的 `credgate-example` 在这里不能照抄），
  地址 `https://ccquota-credgate.fleet-hub.svc`。

开关**只在切换窗口第 4 步写、只由 R2 第 5 步撤**（[CREDGATE-CUTOVER.md](../../../docs/dev/CREDGATE-CUTOVER.md) B），
平时谁也不碰它；发布回滚（`fleet-hub-aws-deploy.sh` 把上一份 `deploy.env` 放回去）保留它当时的值。
开关开着时，一次 apply 按这个顺序：

1. **先查、什么都不写**（`credgate_check`）：核心 Ready；上面的 Secret / ConfigMap 都在；核心的证书按两个命名空间的
   CA 都能校验；hub 和代理的调用方 key 问 `/version` 读到的 id 都是 `credgate`；代理的 pod 从 `fleet-workers`
   连得上核心（`NetworkPolicy`）；`CREDGATE_ENTRY_HOST` 是个主机名时它的证书 Ready。任何一条不过就拒绝、点名，
   Secret 一个都没写。
2. **核心的镜像**（`credgate_core_image`）：不是 `HUB_IMAGE` 才换，等它滚完；起不来就拒绝，同样什么都没写。
3. **环境**：远程 hub 读它自己的 Secret `ccquota-site-env-remote`（`site.env` 去掉保险箱 / 通行证 / 转发签名 key，
   连同各自的 `_FILE`）。内嵌模板读的 `ccquota-site-env`、保险箱 key 的 `ccquota-fleet-cred-key` 都**不再改写、也不删**：
   一次被拒或做了一半的 apply 之后还是内嵌模板的 pod 照样拿得到它的 key，R1 / R2 退回时不用先补。切换观察期过了、
   确定不退了，人再把这两份里的 key 删掉（`SECRETS_DIR` 里的文件 R2 要用，一直留着）。
4. **先 hub、后代理**：除代理以外的全部先 apply，等 hub 滚完、每个副本的 `/healthz` 都是 `credgate_push=ok`、
   `failures=0`、`refused=0`（最多 3 分钟），再在一个 hub 副本里跑 `ccquota credgate svc-check`（每个在用的服务账号经 hub 自己的路由由核心答：签得出、续得了、resolve 得出 Codex、借得到；一个都没问到就不过，没有服务流量的 hub 在 `deploy.env` 写 `CREDGATE_SVC_ALLOW_NONE=1`；CREDGATE-CUTOVER.md A2 第 4 步；单独跑是 `bootstrap.sh credgate-svc-check`），**才** apply 代理。推送不正常或服务账号不通就停，代理留在原处——那就是 R1 的决定点。

**硬挡只在切换那一下**：上面第 1 步和第 4 步的「拒绝 / 停」只在**切换还没做完**或**窗口自己的 apply**
（`CREDGATE_WINDOW_APPLY=1`）时生效。「做完」只认一个标记：ConfigMap `fleet-hub/ccquota-credgate-switched`，只有一次**完整的**
硬切换（推送 `ok`、服务账号通、代理也换到核心）才写它；`CREDGATE_PROXY_HOLD=1` 停在 hub 之后、推送失败都不写；开关回 `0` 的 apply
删掉它。**不**看跑着的 hub 带没带 `CCQUOTA_FLEET_CREDGATE_URL`：失败的切换已经把带 URL 的 hub 滚出去了、`put_back`
又保留开关，重跑若按 URL 判断就会变软、把代理挪到推送没到的核心上，绕过 R1 的停点。切换做完以后的
普通发版，检查不过、推送不正常都**只打 WARN、照发**（代理也照滚）：否则核心一直拒某份文档、或核心挂了的时候，
修这个问题的 hub 版本会被 `put_back` 回滚、永远发不出去，每趟还把核心重启两次。那时靠的是 hub 自己的告警
（`credgate_push_failing` / `_refused`，上面「告警」）。缺对象（Secret / ConfigMap / 核心的 Deployment）任何时候都拒。

开关回 `0` 就是回内嵌（R2 第 5 步），`0` 时渲染、环境和一次 apply 逐字节照旧。BREAK-IT `credgate-remote-train-reverts`。

**冻结**：切换窗口期间（hub 缩到 0 到它用新环境起来）不许有任何 apply 把 hub 拉回来。`bootstrap.sh` 自己守着：
`/etc/fleet-core/credgate-window`（`CREDGATE_WINDOW`）存在、或 hub 的副本数是 0 时，**任何** apply 都拒绝
（开关是 0 也拒——窗口头几步开关还没写；`template` 子命令也拒），退出码 75；窗口自己的 apply 和 R1 / R2 带
`CREDGATE_WINDOW_APPLY=1`。这个变量（和 `CREDGATE_PROXY_HOLD`）**只认调用者的环境**，`deploy.env` 里写了也不算——
留在那里的一行不会把冻结永久关掉。列车撞上冻结时 `fleet-hub-aws-deploy.sh` 说「frozen, nothing deployed」、退出 3、
`deploy.env` 和检出原样放着，不回滚、不说 ROLLBACK FAILED。
列车那边怎么冻、怎么恢复见 CREDGATE-CUTOVER.md B「冻结」。

### 对外入口：集群外的中心代理（`CREDGATE_ENTRY_HOST`）

远程接法下 hub 对代理的 resolve 答 503，所以**集群外**的中心代理（深圳那份，
[`overlays/ack-sz-cn`](../overlays/ack-sz-cn/README.md)）也要改问核心。核心不开放给集群外的任何别的调用方，
只有一个入口 [`entry/`](entry/kustomization.yaml)：

- 独立的主机名（`CREDGATE_ENTRY_HOST`，盒子的 `deploy.env`），Let's Encrypt 证书；
- traefik 的 `IngressRoute` 只认 `POST` + 代理的四条精确路径（`/v1/fleet/credproxy/{resolve,rebind,fallback,usage}`），
  别的路径、`/healthz`、`/version`、每条 `/v1/gw/` 都没有路由（404）；限流按**调用方**分桶（`Authorization` 头；不带这个头的请求 traefik 自己答 500，到不了核心；每个调用方自己的 key：500/s，突发 1000——深圳整个集群从一个出口地址出来，按地址分桶会在高峰 429 真实流量），另有一道宽的按地址兜底（2000/s，突发 4000，挡换着假 key 刷新桶的），
  请求体 64 KiB 封顶（和核心自己的一样）；
- traefik 到核心再走一次 TLS，按核心的私有 CA、以集群内名字校验（`ServersTransport`）；
- 一条 `NetworkPolicy` 放 traefik 进核心的 8790，核心自己的策略不动；
- 后面还是核心自己的四道门：调用方 key、对方法 · 路径 · 请求体签名的声明、重放表、key 限流。
  集群外的代理是**单独的调用方** `credproxy-sz`（只有 `proxy`），自己的 key 和声明私钥，从不和集群内的代理共用。

`hub-deploy-check.yml` 守着：这是唯一一条进核心的路由，而且只有这四条路径。

**做法**（切换之前，开关还是 0）：

```sh
# 1. DNS：CREDGATE_ENTRY_HOST 解析到盒子的 traefik（证书走 HTTP-01，外面要能到它的 80 端口）
# 2. 盒子的 deploy.env 写 CREDGATE_ENTRY_HOST=<主机名>，跑一次 bootstrap.sh apply（只多出入口的几个对象），
#    等证书 Ready：
kubectl -n fleet-hub get certificate ccquota-credgate-entry
# 3. 核心上建深圳代理这个调用方（在核心的 pod 里，同第 5 步的写法）；Secret 建在深圳集群的 fleet-workers 里
pub=$(x keygen --out /tmp/proxy-sz.seed)
x caller add --id credproxy-sz --scopes proxy --public-key "$pub"
#    claims-key = /tmp/proxy-sz.seed 的内容、core-key = `x key mint --caller credproxy-sz` 的输出，
#    各自经标准输入直接进深圳集群的 Secret fleet-workers/ccquota-credgate-credproxy，不落盘、不进命令行参数；
#    然后删掉核心 pod 里的 /tmp/proxy-sz.seed
```

不需要集群外代理的部署写 `CREDGATE_ENTRY_HOST=none`；开关为 1 时这一项必须写（主机名或 `none`），免得忘了它。
从主机名改回 `none`（或删掉这一行）后，下一次 `bootstrap.sh apply` 会**删掉**入口的对象（标签
`app.kubernetes.io/part-of=ccquota-credgate-entry` 的 IngressRoute · Middleware · ServersTransport · Certificate ·
NetworkPolicy，和证书 Secret `ccquota-credgate-entry-tls`），不会留一条没人管的路由。
切换当天深圳那份代理怎么跟着换、怎么退回：CREDGATE-CUTOVER.md B 第 5 步、R2；深圳那边的命令在
[`overlays/ack-sz-cn/README.md`](../overlays/ack-sz-cn/README.md)「切到核心」。

### 告警（第一次打开之前必须接好）

§5.8 的检查项：hub 的 `/healthz` 在远程接法下多出 `credgate_push`（ok / behind）、
`credgate_push_failures`、`credgate_push_refused`、`credgate_push_behind_s`、
`credgate_push_refused_oldest_s`。代码只写出来，没有东西替你盯——至少盯：
`credgate_push_failures > 0`（核心不可达）、`credgate_push_refused > 0`（有文档核心不收，键名在 hub 日志的
WARNING 里）、`credgate_push_behind_s > 60`，以及
`credgate_push_refused_oldest_s` 接近 `CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW`。

hub 自己也把推送的问题推进它的告警通道（`GET /v1/fleet/fleet_alerts`，配了通知就推给管理员）：
`credgate_push_refused`（有文档被拒满 min(60 秒, 窗口 / 2)，一趟好的推送看到核心一份都不拒才撤）和
`credgate_push_failing`（推送连续失败满 2 分钟、或改动等了 2 分钟没推上去；好的一趟之后撤）、
`credgate_push_ingress`（核心前面的入口对某些键答 4xx 满 2 分钟，点名这些键；好的一趟、或连续 3 趟、95 秒没有只因入口失败的一趟时撤；和核心超时交替时两条都开着）。
阈值和理由见 `docs/dev/CRED-GATEWAY.md` 检查单第 9 步。告警通道要真能送到人（hub 的通知配好、
有人收）；只有 `/healthz` 被盯、或只有告警通道，都算接好的一半。没接好就不打开。

## 回到内嵌（清单第 10 步）

- hub：去掉 `CCQUOTA_FLEET_CREDGATE_URL`（连同 `_KEY`、`_CALLER`、`_SIGN_KEY`、`_ID`、`_REFUSED_WINDOW`），
  把保险箱 key、通行证 key 放回 hub 的环境，`CCQUOTA_FLEET_HUB_QUOTA` 回到原来的值。
- 中心代理：去掉 `CCQUOTA_CREDPROXY_CLAIMS_KEY`、`_CALLER`、`_CORE_ID`，`CCQUOTA_CREDPROXY_HUB_URL` 指回
  `http://ccquota-hub`，token 换回 Secret `ccquota` 的 `credproxy-token`。
- 先重启代理再重启 hub 都可以；hub 回到内嵌，读它自己的库。远程期间只写进核心库的数据要导回
  （§7 ⑤b 第 10 步列了按影响排的表；导回工具属于 P2，在那之前只在新开的内部环境里来回）。
- 核心本身可以留着不动（没人调它），或 `kubectl -n fleet-hub delete deploy/ccquota-credgate svc/ccquota-credgate`；
  PVC 留着，等确认不用再删。
