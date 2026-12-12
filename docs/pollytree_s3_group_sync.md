# PollyTree 多组 S3 同步开发设计

第一版只实现两个 S3 V2 仓库间的单分支快进。A 组的 pollyd 共用仓库 A，B 组的 pollyd 共用仓库 B。组内继续使用已有的 S3 挂载、条件提交和 CID 增量刷新。组间通过两个 pollyd 的认证 Polly-Link HTTP 接口，由运维按需发起 `A/orders:main → B/orders:main`。A 和 B 各有自己的 `HEAD`，可用同一个桶的不同前缀，也可用不同桶。

`pollyd` 挂载配置和 `s3-import` 沿用现有实现。组间同步使用 `polly sync push/pull --config ... --route ...` 和独立的同步路由 TOML。[现有 S3 配置和启动步骤](pollytree_s3.md#配置和路由)

## 两组的 pollyd 配置

A 组每台机器的 `/etc/pollyd/pollyd.toml` 使用以下配置。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[s3]
uri = "s3://polly-prod/group-a"
region = "ap-southeast-1"
databases = ["orders"]
cache_dir = "/var/cache/pollyd/s3"
peer_config = "/etc/polly/polly-sync.toml"
peer_name = "group_a"
```

B 组每台机器的 `/etc/pollyd/pollyd.toml` 使用以下配置。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[s3]
uri = "s3://polly-prod/group-b"
region = "ap-southeast-1"
databases = ["orders"]
cache_dir = "/var/cache/pollyd/s3"
peer_config = "/etc/polly/polly-sync.toml"
peer_name = "group_b"
```

每组先确保自己的前缀中已经存在 `orders` 的库名绑定。导入前先放好下节的路由文件，或在导入专用配置里省略 `peer_config` 和 `peer_name`。初次部署可以用同一份停写的本地快照，分别在两组执行 `pollyd s3-import --config /etc/pollyd/pollyd.toml --database orders --from /srv/polly/orders`。这样两组的 `main` 从同一个提交开始。若 B 已有库，先确认其 `main` 是 A 的祖先。同名库以及从相同初始快照派生的仓库 ID 可以相同，仓库身份以 S3 服务、桶、前缀和绑定解析得到的仓库 ID 一起判断。

本部署通过 `s3-import` 为每组建立共享库名绑定，使组内使用独立 Meta 的节点都能发现同一个仓库。S3 API 的 `CreateBucket` 在接收请求的 Meta 下登记库名。[Bucket 生命周期](pollytree_s3_api.md#bucket-生命周期)

每台节点执行 `pollyd --config /etc/pollyd/pollyd.toml`，使用本机 Meta 和缓存，以及本组前缀的读写凭证。只在对外承担同步的节点配置 `peer_config` 和 `peer_name`；同步端必须启用 PollyHub 认证。跨主机在各节点前配置 HTTPS 入口，保留授权头并使用可信 CA 证书。本地验收可用回环 HTTP。B 完成一次组间同步后，组内节点在新事务检查本组 `HEAD` 时追上，已经开启的事务继续使用原快照。[组内部署、Meta 和授权](pollytree_s3.md#部署两台-pollyd-共享一个-aws-s3-仓库)

## 同步路由和命令

同步 CLI 和两个同步端部署同一份 `/etc/polly/polly-sync.toml`。S3 地址仅配置在各自的 `pollyd.toml`，同步路由使用 Polly-Link 地址。

```toml
version = 2

[repositories.group_a]
url = "https://polly-a.example.com"
database = "orders"
token_env = "POLLY_A_TOKEN"

[repositories.group_b]
url = "https://polly-b.example.com"
database = "orders"
token_env = "POLLY_B_TOKEN"

[routes.orders_main]
source = "group_a"
source_branch = "main"
target = "group_b"
target_branch = "main"
allow_create_target_branch = false
```

在两个同步节点上分别给有 `orders` 管理权限的服务账号签发 PollyHub bearer token。从各节点的 `postgres` 管理库用该账号执行 `CREATE TOKEN group_sync UNTIL '<未来的 UTC 时间>'`，将返回值交给密钥系统。A 节点环境传入面向 B 的 `POLLY_B_TOKEN`，B 节点传入面向 A 的 `POLLY_A_TOKEN`。运维进程发起 PUSH 时只需要能访问 A 的凭证，发起 PULL 时只需要能访问 B 的凭证。账号、token 和数据库授权由各组分别管理。组间节点只使用本组的 S3 凭证。

配置校验拒绝未知字段、未定义仓库、无效库名或分支名、同址同库的源和目标，以及同一配置中相反方向的路由。Polly-Link 用路由摘要核对操作涉及的两个库名、地址和分支，配置不一致时拒绝同步。目标库名绑定须预先存在。`allow_create_target_branch` 只允许创建尚不存在的目标分支，已有分支须满足快进条件。

```sh
# 从 A 侧发起，将 A/orders:main 推到 B/orders:main
polly sync push --config /etc/polly/polly-sync.toml --route orders_main

# 从 B 侧发起，从 A/orders:main 拉到 B/orders:main
polly sync pull --config /etc/polly/polly-sync.toml --route orders_main
```

两条命令都执行配置中的 `source → target`。PUSH 把源叫作本端，PULL 把目标叫作本端。PUSH 请求先到 A 的 pollyd，再由 A 通知 B 执行指定路由。PULL 直接请求 B。两种操作都由 B 通过 Polly-Link 向 A 拉取对象，并在自己的 S3 上执行快进。命令结果应包含路由、固定的源提交、B 同步前后的提交、传输的节点和提交数，以及 `applied`、`up_to_date`、`target_ahead` 或失败原因。相同源提交的重复同步应返回 `up_to_date`。

## 从源快照计算差异并发布

1. **固定源快照。** 解析两边的库名绑定并读取各自的 `HEAD`。本次操作以 A 的不可变清单和指定分支提交为准，包括本次操作内的重试。A 可以继续接受写入。
2. **判断目标能否快进。** 两个分支头相同则结束。这个命令以分支推进为入口，同一个分支头上的独立 catalog 变更不会触发同步。B 的分支头是固定源提交的祖先时继续。B 已包含该源提交且分支头更远时，返回 `target_ahead`。双方分叉则返回 `40001`，等待显式合并后重跑。目标分支不存在时按路由设置处理。
3. **选择真正缺失的 CID。** 从固定的源提交遍历提交父链、数据树和虚拟根，用 B 的完整 V2 CID 索引检查存在性。B 的其他分支已有的 CID 也可复用。遍历会从 B 读取已有对象的结构和引用，A 的 CID 载荷只在 B 缺少该对象时读取并传输。B 前缀中已上传但未发布的对象也可在核对摘要后复用。相同类型和 CID 在两个索引中对应不同摘要时，报数据完整性错误。
4. **复制对象和必需元数据。** B 通过认证 Polly-Link 请求 A 提供缺失对象，核对类型、CID 和 SHA-256，再向本组的 S3 条件 `PUT`。补齐源分支引用的 Markdown 原文和清单，以及同步提交引用的 S3 API 对象内容，包括 multipart 清单和分片。同路径不同内容且无法安全合并时中止。两组各自保留上传会话和完成回执。Catalog 采用现有导入规则，双方一致时复用，空目标按规则导入，其他差异报冲突。两边任一 catalog 含 SQL sequence 时首版拒绝同步，避免把各自推进的计数器合到一起。Meta、账号和授权仍由各组管理。[现有 catalog 导入规则](../storage/repository_sql_ops.v)
5. **发布目标快照。** 从 B 的最新清单和索引出发，合入已校验的 CID 对象、必要元数据以及更新后的目标分支头。与分支头对应的 `repo.meta` 和分支 journal 文件必须和新清单一致。新清单使用 B 的仓库 ID，其父清单指向 B 本次读取的清单。全部对象、索引和文件就绪后写入新清单，再用该次读取的 ETag 条件写 B 的 `HEAD`。B 的其他分支和默认分支设置从最新目标快照保留。[CID 增量和对象校验](../storage/s3_cids.v) · [S3 条件发布](../storage/s3_publication.v)

## 目标并发写入

开始同步时读到的 B 分支头只用于第一次尝试。每次发布都用本轮读到的 B 仓库 ETag。条件写入失败后，重新读 B、检查分支关系和依赖，并从最新 B 清单生成下一次候选。上传过的不可变对象可按摘要复用。

| 发布前 B 发生的变化 | 同步行为 |
| --- | --- |
| 只有其他分支更新，目标分支仍可快进 | 重新核对 catalog、Markdown 和其他依赖。兼容时保留 B 的新分支和索引状态，并重建候选清单后重试。 |
| 目标分支推进到了源提交的另一个祖先 | 用新的目标分支头重做快进和依赖检查，再尝试更新到同一个固定源提交。 |
| 另一次操作已将目标推进到同一个源提交，或推进到了它的后代 | 分别返回 `up_to_date` 或 `target_ahead`，保留目标分支头。 |
| 目标分支产生了源历史之外的提交 | 返回 `40001` 并显示两边的提交 CID。由运维显式合并，再次发起同步。 |
| 目标分支被删除或改名 | 本次操作返回 `40001`。即使配置允许首次创建，也不在重试中重建曾经存在的分支。 |
| Catalog 或 Markdown 发生了冲突变更 | 报告冲突，保留 B 的现有清单。等待用户处理后重新发起同步。 |

条件冲突采用有限次数退避重试，耗尽后返回 `40001`。若同步先赢得 B 的 `HEAD`，此前基于旧快照的 B 组 SQL 写入仍按现有提交规则检测版本冲突。若写 `HEAD` 时响应丢失，使用本次发布 ID 在 B 的清单链中确认结果，无法确认则返回 `40003`，避免把未知结果当作已失败并直接覆盖。传输中断时，已上传但尚未发布的对象不会被读者看到，后续同步可复用这些对象。[现有 SQL 提交冲突检测](../storage/s3_checkout.v) · [发布结果确认](../storage/s3_publication.v)

## 实现和验收

- `cmd/polly` 解析 TOML 路由并用 Polly-Link 发起操作。要发布的配置和仓库授权由两个 `pollyd` 各自校验。
- `storage/s3_sync.v` 实现跨仓库快进，使用 PollySync 兼容的提交和节点编码、V2 CID 索引以及 S3 的条件发布和结果确认。B 的 SQL 写入权限和事务语义继续走原入口。
- MinIO 验收用两个前缀、每组至少两台 pollyd。核对组内可见性、PUSH 与 PULL 的方向、重复调用零 CID 传输、跨分支复用已存在 CID，以及 B 组任一节点在新事务中读到同步结果。
- MinIO 脚本还验证普通对象和 multipart 对象通过 Polly-Link 同步，删除提交同步后目标分支看不到该对象，通过历史提交仍能下载。
- MinIO 脚本用测试屏障停在读取 B 的 ETag 与写 `HEAD` 之间，验证目标分支和其他分支的并发写入。它还验证清单发布失败后重试复用 CID，以及双向配置和 sequence 库被拒绝。发布响应丢失的结果确认由现有 S3 发布单测覆盖。

使用已构建的 `build/polly` 和 `build/pollyd`，在本地准备两个凭证独立的 MinIO 服务并在两边预建同名测试桶。脚本从 `POLLY_SMOKE_A_S3_ENDPOINT`、`POLLY_SMOKE_B_S3_ENDPOINT` 读取两个地址，从 `POLLY_SMOKE_{A,B}_AWS_ACCESS_KEY_ID` 和 `POLLY_SMOKE_{A,B}_AWS_SECRET_ACCESS_KEY` 注入各组测试凭证，并使用 `POLLY_SMOKE_S3_BUCKET` 指定桶。每个服务节点只收到所属组的 S3 凭证，CLI 进程只收到 HTTP token。脚本记录 Polly-Link 读请求、S3 对象 GET/PUT 和目标 HEAD 的条件冲突。

```sh
python3 scripts/pgwire_s3_group_sync.py
```
