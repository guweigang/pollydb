# PollyTree S3 后端开发设计

本文定义 `pollyd` 的首版 S3 后端。当前支持本地库导入、按库发现、启动恢复、事务级快照刷新、PostgreSQL 读写、序列取值和分支管理。SQL 写入与分支变更在私有工作目录中执行，经 S3 条件发布后才生效。各库的提交由各自的 `HEAD` 串行化。

一个 `pollyd` 可以同时托管本地 `pollytree`、S3 `pollytree`、`file` 和 `memory` 库。S3 按 PostgreSQL 数据库名启用。两个 `pollyd` 可以连接到同一个 S3 仓库，各自接受 SQL 读写，通过该仓库的 `HEAD` 确认提交。本文聚焦 AWS S3 和 `pollytree` 引擎。

首版后端的兼容目标是 AWS S3。阿里云 OSS 暂不纳入首版。其官方文档说明 `PutObject` 不支持 `If-Match` 和 `If-None-Match`，首版协议分别依赖这两个条件来更新已有 `HEAD` 和创建库名绑定。[阿里云 OSS 条件写入说明](https://www.alibabacloud.com/help/en/oss/user-guide/0017-00000245)

S3 传输复用 V 标准库 `net.s3` 的 SigV4、对象路径和 `ListObjectsV2`。`HEAD` 等条件请求通过 `net.s3.sign_request` 和 `net.http` 保留 ETag、`304`、`412` 和其他状态，并关闭 PUT 的连接池自动重放。[V 标准库 `net.s3`](https://modules.vlang.io/net.s3.html)

## 首版交付范围

首版约定的 S3 存储、S3 客户端 API 和组间同步功能已实现。部署时可以按需启用。

| 场景 | 能力与配置 |
| --- | --- |
| 多台 `pollyd` 共享一个 S3 仓库 | 通过 `[s3]` 或 CLI 按库名或 `*` 选择 PollyTree 库。支持本地库导入、冷启动恢复、已有缓存按缺失 CID 追赶、SQL 事务、序列和分支操作。各节点用仓库的条件 `HEAD` 提交。[部署步骤](#部署两台-pollyd-共享一个-aws-s3-仓库) |
| S3 客户端访问 PollyTree | 启用 `[s3_api]`，用独立的 SigV4 入口访问本地或 S3 后端的库。支持对象读写与列举、条件写、单个及批量删除、预签名 URL、multipart 续传、临时块回收、流式传输和独立凭据轮换。Meta 模式支持创建、查询区域及删除托管 bucket。[S3 API 部署指南](pollytree_s3_api.md) · [Multipart 设计与测试](pollytree_s3_multipart.md) |
| 两组 `pollyd` 各用一个 S3 仓库 | 通过两端 `pollyd` 的 Polly-Link 执行单向、单分支快进 PUSH/PULL。每组仅访问自己的 S3 仓库，目标仓库通过条件发布处理并发写入。[两组配置与命令](pollytree_s3_group_sync.md) |

S3 API 首版使用 path-style 地址。Multipart 分片支持固定 `Content-Length` 的流式上传，下载支持流式响应和 Range。单次 PUT 上限 8 MiB，multipart 单片上限 128 MiB，完整对象上限 5 GiB。AWS `aws-chunked` 逐块签名、Bucket Policy、ACL 和 S3 版本控制配置留待后续。

### MinIO 验收记录

| 场景 | 验证内容 |
| --- | --- |
| 共享仓库 | 空缓存启动、已有缓存只下载缺失节点和提交、双节点写冲突保留已提交的数据、并发取号和分支可见性。[导入与恢复测试](../scripts/pgwire_s3_seed.py) |
| 组间快进 | PUSH/PULL 通过 Polly-Link 传输目标缺失的 CID，重复同步复用已有数据，目标分支的并发提交得到保留。[组间同步测试](../scripts/pgwire_s3_group_sync.py) |
| 对象与 multipart | 条件写、预签名 URL、批量删除、跨节点列举和续传、Complete 响应丢失后重试返回同一提交 CID、删除后历史对象仍可读。[对象 API 测试](../scripts/pgwire_s3_api.py) · [Multipart 测试](../scripts/pgwire_s3_multipart.py) |
| 运维与 bucket | 288 MiB 对象下载与 Range、在线轮换与吊销凭据、过期暂存块回收及历史分片保留、并发建桶、空桶删除保护、重启恢复和同名重建。[运维测试](../scripts/pgwire_s3_ops.py) · [Bucket 测试](../scripts/pgwire_s3_buckets.py) |

## 部署两台 pollyd 共享一个 AWS S3 仓库

这个部署示例让 `polly-a` 和 `polly-b` 同时服务生产 `orders` 库。两台节点使用同一个 AWS S3 桶、前缀和库名，因此读写同一个仓库 ID 和 `HEAD`。Meta、授权和缓存保存在各自节点上。

### 1. 在两台节点部署同一份 TOML

将以下配置保存为两台节点各自的 `/etc/pollyd/pollyd.toml`。把桶名、前缀和区域替换成实际值，并在两台节点保持一致。示例中的缓存路径相同，但分别位于两台主机的本地磁盘。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[s3]
uri = "s3://polly-prod/production"
region = "ap-southeast-1"
databases = ["orders"]
cache_dir = "/var/cache/pollyd/s3"
```

预先创建 S3 桶，并让 `pollyd` 运行用户能写入本地 Meta 和缓存目录。通过服务环境注入 `AWS_ACCESS_KEY_ID`、`AWS_SECRET_ACCESS_KEY` 和临时凭证所需的 `AWS_SESSION_TOKEN`。两个进程都需要读写上述 S3 前缀。AWS 部署使用区域端点的默认解析，省略 `[s3].endpoint`。

### 2. 一次性导入已有的 orders 库

正式切换前暂停本地 `orders` 的写入。在能访问源目录 `/srv/polly/orders` 的机器上，使用同一份 TOML 和 AWS 凭证执行一次导入。两个 `pollyd` 启动时都会通过 S3 上的 `orders` 库名绑定找到该仓库。记录导入输出中的仓库 ID，供核对启动结果。

```sh
pollyd s3-import --config /etc/pollyd/pollyd.toml \
  --database orders --from /srv/polly/orders
```

### 3. 分别启动并授权

在 A 和 B 上用服务运行用户执行。每台节点使用自己的 `/var/lib/pollyd/meta`。如果某台节点曾将同名 `orders` 登记为本地库，使用新的 Meta 目录完成切换。对新 Meta 目录初始化一次管理员，后续重启直接执行启动命令。`auth-bootstrap` 从标准输入读取密码，示例由挂载的密钥文件提供。

```sh
export POLLYTREE_META_DIR=/var/lib/pollyd/meta
pollyd auth-bootstrap admin < /run/secrets/pollyd-admin-password
pollyd --config /etc/pollyd/pollyd.toml
```

启动后，在**每台节点**连接 `postgres` 管理库，创建或核对应用账号 `orders_app`，再授予访问权。示例为应用读写授权。S3 导入只带仓库数据，PollyHub 账号、权限和分支保护需要在两个节点分别配置一致。[PollyHub 账号与授权](authorization.md)

```sh
psql -h 127.0.0.1 -p 5432 -U admin -d postgres
```

```sql
GRANT WRITER ON DATABASE orders TO orders_app;
```

### 4. 核对两个节点，再切换客户端

在两台主机分别用应用账号查询 `orders` 的分支头，确认都读到了导入后的版本。然后在 A 对业务允许的测试记录提交一次写入，在 B 上开启新事务读取该记录。把客户端切换到这两个实例后，保持旧本地库的写入口关闭。

```sh
psql -h 127.0.0.1 -p 5432 -U orders_app -d orders \
  -c 'SELECT branch_name, head_commit FROM POLLY_BRANCHES() ORDER BY branch_name;'
```

当前 PostgreSQL 监听固定在 `127.0.0.1`。应用部署在其他机器时，通过部署环境已有的代理访问节点。也可在验收时从运维机器分别建立 SSH 转发，再用本地端口 `15432` 和 `25432` 连接两个节点。[PostgreSQL 监听实现](../pollypg/server.v)

```sh
ssh -N -L 15432:127.0.0.1:5432 polly-a
# 在另一个终端运行
ssh -N -L 25432:127.0.0.1:5432 polly-b
```

## 配置和路由

### TOML 与 CLI

`pollyd --config ./pollyd.toml` 显式加载配置文件。只有监听和 S3 配置时，沿用 Meta 自动发现模式。

```toml
pg_port = 5432
http_addr = "127.0.0.1:19191"

[s3]
uri = "s3://polly-prod/production"
region = "ap-southeast-1"
databases = ["orders", "inventory"]
cache_dir = "/var/cache/pollyd/s3"
```

`databases = "*"` 选择 `pollytree` 库。在 Meta 模式下，启动时枚举 S3 前缀中的共享库名绑定。用 `s3-import` 导入新库后，重启节点即可发现它。命令行支持逗号分隔名单和带引号的 `'*'`。

```sh
pollyd --s3-uri s3://polly-prod/production \
  --s3-region ap-southeast-1 \
  --s3-databases orders,inventory \
  --s3-cache-dir /var/cache/pollyd/s3

pollyd --config ./pollyd.toml --pg-port 15432 --s3-databases '*'
```

显式挂载模式可将上述 TOML 的 S3 名单改为 `databases = ["orders"]`，再加入以下条目。示例假设 `orders` 已在 S3 导入或创建。`inventory` 使用本地路径。

```toml
[[databases]]
name = "orders"
engine = "pollytree"

[[databases]]
name = "inventory"
engine = "pollytree"
path = "./data/inventory"

[[databases]]
name = "archive"
engine = "file"
path = "./data/archive.pollydb"

[[databases]]
name = "scratch"
engine = "memory"
```

对应的 CLI 条目为 `--db orders=pollytree`、`--db inventory=pollytree:./data/inventory`、`--db archive=file:./data/archive.pollydb` 和 `--db scratch=memory`。S3 挂载从远端绑定确定仓库位置，本地 `pollytree` 和 `file` 仍要求路径。

| 配置项 | 合并与校验规则 |
| --- | --- |
| 优先级 | 显式 CLI 参数 > TOML > 内置默认值。两个解析器先保留字段是否出现，合并后统一应用默认值和校验。 |
| 库选择器 | CLI 整体替换 TOML 的 `[s3].databases`。校验空条目、重复库名和 `*` 混搭名单。显式名单中的已知 `file` 或 `memory` 库报配置错误。 |
| 显式挂载列表 | 提供一组 `--db` 时整体替换 TOML 的 `[[databases]]`。同一来源的重复库名报错。`*` 在此模式下只选择显式挂载的 `pollytree` 库。 |
| 路径 | TOML 相对路径以文件所在目录为基准，CLI 相对路径以进程启动目录为基准。S3 缓存按部署前缀与仓库 ID 隔离。 |
| S3 必填项 | 选择器启用 S3 时要求 `uri`、`region` 和 `cache_dir`。未配置 S3 选择器时使用本地后端。 |
| 启动模式 | 保留现有单库、`--db` 和 Meta 启动方式。S3 库名选择器用于 `--db` 和 Meta 模式。校验模式冲突和未知 TOML 字段。 |

两个节点配置相同的 S3 URI 和库选择器，分别使用各自的缓存目录。当前从 `AWS_ACCESS_KEY_ID`、`AWS_SECRET_ACCESS_KEY` 和可选的 `AWS_SESSION_TOKEN` 读取凭证。自动角色发现和凭证刷新留待后续接入。首次安全挂载 S3 库时仍需在各节点配置 PollyHub 授权，授权记录绑定稳定的远端仓库身份。

### 本地验证

在 `[s3]` 中设置 `endpoint = "http://127.0.0.1:9000"`，或传入 `--s3-endpoint http://127.0.0.1:9000`，即可指向本地测试服务。该选项仅允许回环地址。服务需要提供带条件头的 PUT、GET 和 `ListObjectsV2`。MinIO 可作为候选，部署的具体版本应验证两个并发 `If-Match` 请求只有一个成功。[MinIO 条件写入](https://www.min.io/blog/leading-the-way-minios-conditional-write-feature-for-modern-data-workloads)

本仓库的烟测默认使用回环 S3 模拟服务，通过真实 CLI 导入，并用两个独立节点验证显式挂载、通配符恢复、同分支并发提交、事务回滚和跨节点读取。需要已构建的 `build/polly`、`build/pollyd` 和 `psql`。

```sh
make polly pollyd
python3 scripts/pgwire_s3_seed.py
```

测试 MinIO 时，先创建临时桶，再设置 `POLLY_SMOKE_S3_ENDPOINT`、`POLLY_SMOKE_S3_BUCKET` 和测试凭证 `AWS_ACCESS_KEY_ID`、`AWS_SECRET_ACCESS_KEY`。每次运行会使用该桶内独立的随机前缀。脚本记录实际的 S3 GET，逐项比对空缓存启动和已有缓存刷新、重启时读取的节点和提交。

已在 MinIO `RELEASE.2025-09-07T16-13-09Z` 验证同一行的并发更新。两个事务从相同分支版本开始，其中一个提交成功，另一个收到 `40001`。失败方重试后，两次更新均可读，第三个空缓存节点也恢复到了相同结果。

同一端到端测试验证两个节点并发取得 16 个不重复的号码、回滚后的号码仍被消耗、过期的 `ALTER SEQUENCE` 提交被拒绝，以及跨节点的分支创建、切换、改名、合并与删除。第三个空缓存节点恢复了合并后的数据并续接序列。

### 解析库的位置

- **打开已有库。** 显式名单直接查询同名 S3 绑定，Meta 模式下的 `*` 枚举远端绑定。S3 名单可以预先包含尚未创建的库。已声明的挂载缺少远端绑定时，该库不可用。
- **创建库。** 通过 `s3-import` 发布初始快照时，以 `If-None-Match: *` 创建共享库名绑定。S3 API 的 `CreateBucket` 则将托管库名绑定登记在当前 Meta 中，由该 Meta 管理。命中 S3 选择器的 PostgreSQL `CREATE DATABASE … ENGINE pollytree` 返回 `0A000`。[Bucket 生命周期](pollytree_s3_api.md#bucket-生命周期)
- **处理重名和切换。** 已有数据的本地库被选中、但缺少对应迁移记录时，报告需要迁移。远端发现遇到同名本地库时，要求验证仓库身份后才能挂载。已经迁移的库在取消选择后也不能自动用旧本地目录继续写。单库挂载失败或 S3 暂时不可用时，其余本地库仍可服务。

## 对象布局与迁移

```text
<prefix>/databases/<database-name>.json
<prefix>/repos/<repository-id>/HEAD
<prefix>/repos/<repository-id>/manifests/<digest>.json
<prefix>/repos/<repository-id>/objects/<digest>
```

库名绑定保存仓库 ID。`HEAD` 指向一份不可变清单，清单记录格式版本、发布 ID、父清单、默认分支和分支头、catalog、sequence 状态，以及定位 CID 和 Markdown 对象所需的索引。对象包含现有格式的节点和提交、catalog、Markdown 原文等权威数据。V2 索引记录节点和提交的 CID 到 S3 对象摘要的映射，载荷沿用 Polly-Sync 的编码，每个 CID 对应一个对象。索引覆盖完整的仓库历史和虚拟根，冷启动直接读取当前清单，无需重放历史发布。

使用 `pollyd s3-import --config ./pollyd.toml --database orders --from /srv/polly/orders` 导入。命令在仓库锁下暂存数据文件，只在暂存副本上重放 journal，再按 CID 上传节点和提交，catalog、分支和 tag 引用、sequence 及 Markdown 沿用文件分片。相同快照可重复导入，同名不同快照报冲突。正式切换前暂停源库写入，在新节点恢复验证后关闭源库写入口。

## 新节点启动与追赶

1. 解析库名绑定，取得稳定仓库 ID，读取并校验 `HEAD` 和清单。
2. 对照 V2 清单的 CID 索引和本地已验证的缓存，用 Polly-Sync 写入缺失的节点和提交。空缓存会下载完整的 CID 集合。有缓存的节点刷新或重启时，只请求缺失的 CID 对象，并复用内容未变的元数据文件。恢复在暂存目录完成，校验通过后原子发布缓存目录。
3. 每笔新 SQL 事务读取 `HEAD`。ETag 未变时沿用当前缓存，变化时恢复对应快照。已开始的事务继续使用固定的快照。写事务使用独立工作目录，回滚时丢弃本地变更。

V1 文件分片仓库仍可挂载。升级所有共享该仓库的 pollyd 后，下一次通过工作副本发布的写事务会写入 V2 索引。旧版 pollyd 只支持 V1。

后台可按库轮询预热缓存。S3 事件可在后续版本用于提前刷新，通知可能重复或延迟。跨节点可见性以新事务直接校验的 S3 `HEAD` 为准。[S3 条件读取](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-reads.html) · [S3 一致性](https://aws.amazon.com/s3/consistency/) · [S3 事件投递](https://docs.aws.amazon.com/AmazonS3/latest/userguide/EventNotifications.html)

## 双节点提交协议

1. 在事务固定的快照上执行 SQL。提交时收集写入、catalog 变更和校验依赖。依赖包含目标分支、catalog，以及操作实际校验过的其他分支和 sequence 修订。
2. 将不可变对象上传完成。读取当前 `HEAD`，校验事务依赖，基于当前清单生成新清单。用读取到的 ETag 执行 `PutObject(HEAD, If-Match)`。成功后才向客户端确认 `COMMIT`。各库有独立的 `HEAD`，不同库可以并行发布。
3. 当前以仓库级 ETag 判断冲突。遇到并发序列推进时，检查事务依赖的计数器并保留最新计数器，再尝试发布。分支头、catalog 或对象索引已变时返回 `40001`，由客户端重试整个事务。
4. 发布请求超时或断连时，使用同一个发布 ID，通过当前 `HEAD` 可达的清单链确认结果。仅上传了清单的请求仍可能没有提交。能够确定已发布时按成功处理，仍无法判定时返回 `40003`。S3 不可达时无法确认新提交，新事务也无法验证快照。运行时角色只需读取和写入所需前缀，首版保留已发布对象和清单历史。[S3 条件写入](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html) · [PostgreSQL 错误码](https://www.postgresql.org/docs/current/errcodes-appendix.html)

已提交序列的取值独立于行事务。S3 后端校验当前 catalog 中的序列身份，从最新计数器计算下一值，然后条件发布计数器。只有确认发布后才返回号码。条件冲突可重新读取并重试，发布结果未知时返回 `40003`。行事务回滚仍消耗已经发布的号码。取值沿用现有步长、边界及 `CYCLE` 语义。[S3 序列路径](../storage/s3_sequence.v) · [计数器编码与步进](../storage/sql_sequence.v)

分支创建、切换、改名、合并与删除使用同一快照协议。切换时重新读取远端 `HEAD`，写操作在条件发布成功后才更新连接的当前分支。[SQL 分支入口](../pollysql/branch.v)

## 实施模块与顺序

| 阶段 | 模块和交付 |
| --- | --- |
| 1. 统一配置和路由 | 在 [`cmd/pollyd`](../cmd/pollyd/main.v) 增加 TOML、CLI、合并和校验，将同一个库后端解析器接到 [`--db`](../cmd/pollyd/databases.v)、[Meta 打开与建库](../cmd/pollyd/catalog.v)。[`pollymeta`](../pollymeta/registry.v) 记录远端身份和位置，认证与授权使用对应的数据库 ID。 |
| 2. 导入和启动 | 增加 S3 读取、条件写入、CID 对象和快照缓存。以现有 [`storage/sync.v`](../storage/sync.v) 的 CID 增量逻辑和编码为基础，补齐 [`Markdown`](../storage/markdown_store.v) 对象及其它权威元数据的导入和恢复。 |
| 3. 统一发布 | 在 [`storage/backend_interfaces.v`](../storage/backend_interfaces.v)、[`engine.v`](../storage/engine.v) 和 [`repository.v`](../storage/repository.v) 抽出快照读取与条件发布边界。本地使用现有 journal，S3 使用 `HEAD`。[`pollysql`](../pollysql/connection.v) 接入事务、catalog 读取与写入、分支操作和 sequence。 |
| 4. 切断本地写入旁路 | 核对 [`HTTP 路由`](../cmd/pollyd/http.v)、[`仓库操作`](../storage/repository_sql_ops.v)、本地 CLI 和派生索引任务。组间 Polly-Link 快进和 S3 API 对象写入使用远端发布协议。未接入该协议的写操作须明确拒绝。 |

## 验收

| 场景 | 预期 |
| --- | --- |
| CLI 和 TOML 等价，启动混合库 | 同一组 `orders`、`inventory`、`archive`、`scratch` 分别路由到 S3 `pollytree`、本地 `pollytree`、`file`、`memory`。覆盖配置优先级、相对路径及重复名单。 |
| 通配符和库名绑定 | `*` 只选择 `pollytree`。经 `s3-import` 发布的共享绑定可被另一节点重启发现。同名并发导入只发布一个有效绑定。已有本地库缺少迁移记录时不能默认为空远端库。 |
| 空缓存加入和重启 | B 从 S3 打开 catalog、当前分支、Markdown 和历史提交。A 在 B 启动期间提交，B 可在打开一致快照后追到最新版本。 |
| 跨节点可见性和冲突 | A 成功 `COMMIT` 后，B 的下一笔事务读到新值。已经开启的事务保留原快照。双写同一分支时没有覆盖提交，写不同库时可以并行发布。 |
| DDL、分支和 sequence | DDL 与分支头同时生效。两节点并发取同一非循环 sequence 的值无重复，行事务回滚不回退已提交的计数器推进。 |
| 故障与权限 | 模拟上传后断连、`HEAD` 更新响应丢失、S3 不可达和缓存损坏。无半提交、无静默回退到本地写入，未获授权的用户无法通过远端发现访问库。 |

双节点验证记录冷启动耗时、缓存命中与未命中时的读写延迟，以及同库竞争下的 `40001` 比例。仓库级 `HEAD` 是首版的提交串行点，实测结果用于判断是否需要调整发布粒度。

## 组间同步

两个独立 S3 仓库可以通过 `polly sync push` / `pull` 单向快进。部署、TOML 路由和并发发布协议见[多组 S3 同步开发设计](pollytree_s3_group_sync.md)。
