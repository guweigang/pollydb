# PollyTree S3 后端开发设计

本文定义 `pollyd` 的首版 S3 后端，供实现和验收使用。文中的 CLI、TOML 字段和导入命令是拟议接口。

一个 `pollyd` 可以同时托管本地 `pollytree`、S3 `pollytree`、`file` 和 `memory` 库。S3 按 PostgreSQL 数据库名启用。两个 `pollyd` 可以连接到同一个 S3 仓库，各自接受 SQL 读写，通过该仓库的 `HEAD` 确认提交。本文聚焦 AWS S3 和 `pollytree` 引擎。

首版后端的兼容目标是 AWS S3。阿里云 OSS 暂不纳入首版。其官方文档说明 `PutObject` 不支持 `If-Match` 和 `If-None-Match`，首版协议分别依赖这两个条件来更新已有 `HEAD` 和创建库名绑定。[阿里云 OSS 条件写入说明](https://www.alibabacloud.com/help/en/oss/user-guide/0017-00000245)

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

`databases = "*"` 选择所有 `pollytree` 库，包括之后创建的库。命令行支持逗号分隔名单和带引号的 `'*'`。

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

两个节点配置相同的 S3 URI 和库选择器，分别使用各自的缓存目录。AWS 凭证由实例角色或标准凭证链提供。Meta 系统库、维护库和 PollyHub 认证数据由现有部署管理。首次挂载 S3 库时仍需为该库配置本地授权，授权记录绑定稳定的远端仓库身份。

### 解析库的位置

- **打开已有库。** 显式名单直接查询同名 S3 绑定，Meta 模式下的 `*` 枚举远端绑定。S3 名单可以预先包含尚未创建的库。已声明的挂载缺少远端绑定时，该库不可用。
- **创建库。** `CREATE DATABASE … ENGINE pollytree` 在 Meta 模式按同一选择器决定后端。创建 S3 库时先写好初始快照和 `HEAD`，最后以 `If-None-Match: *` 发布库名绑定。两个节点同时创建同名库时只有一个绑定会成功。绑定确认后再完成本地 Meta 登记，登记失败可根据已发布绑定重新发现。显式挂载模式仍以配置声明的库名为服务范围。
- **处理重名和切换。** 已有数据的本地库被选中、但缺少对应迁移记录时，报告需要迁移。远端发现遇到同名本地库时，要求验证仓库身份后才能挂载。已经迁移的库在取消选择后也不能自动用旧本地目录继续写。单库挂载失败或 S3 暂时不可用时，其余本地库仍可服务。

## 对象布局与迁移

```text
<prefix>/databases/<database-name>.json
<prefix>/repos/<repository-id>/HEAD
<prefix>/repos/<repository-id>/manifests/<publication-id>.json
<prefix>/repos/<repository-id>/objects/<digest>
```

库名绑定保存仓库 ID。`HEAD` 指向一份不可变清单，清单记录格式版本、发布 ID、父清单、默认分支和分支头、catalog、sequence 状态，以及定位 CID 和 Markdown 对象所需的索引。对象包含现有格式的节点和提交、catalog、Markdown 原文等权威数据。节点和提交可批量打包。对象索引应支持从当前清单定位所需对象，冷启动无需逐个重放历史发布。FTS 等可重建索引和本地 checkpoint journal 属于本地缓存实现。

迁移由单独的管理命令执行，例如 `pollyd s3-import --config ./pollyd.toml --database orders --from /srv/polly/orders`。暂停源库写入并读取一致快照，导入分支及可达历史、catalog、sequence、Markdown 等权威数据。保留的 tag 引用也必须纳入可达性计算。校验远端快照可打开后发布绑定，登记迁移结果，再切换连接。导入重试须能识别已经发布的同一仓库，遇到不同仓库的同名绑定则报冲突。迁移结束后保持源库写入口关闭，避免旧路径继续接受写入。

## 新节点启动与追赶

1. 解析库名绑定，取得稳定仓库 ID，读取并校验 `HEAD` 和清单。
2. 固定该清单中的快照，复用已校验的本地对象，批量拉取缺项并校验摘要。当前分支和 catalog 可用后开放该库的 SQL 连接，历史对象按需补齐。
3. 每笔新事务对该库的 `HEAD` 做条件读取。ETag 未变时沿用缓存，版本变化时补齐对象并为新事务固定新快照。已开始的事务继续使用原快照。同进程的并发拉取可以合并，同一个缓存目录由一个进程管理。

后台可按库轮询预热缓存。S3 事件可在后续版本用于提前刷新，通知可能重复或延迟。跨节点可见性以新事务直接校验的 S3 `HEAD` 为准。[S3 条件读取](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-reads.html) · [S3 一致性](https://aws.amazon.com/s3/consistency/) · [S3 事件投递](https://docs.aws.amazon.com/AmazonS3/latest/userguide/EventNotifications.html)

## 双节点提交协议

1. 在事务固定的快照上执行 SQL。提交时收集写入、catalog 变更和校验依赖。依赖包含目标分支、catalog，以及操作实际校验过的其他分支和 sequence 修订。
2. 将不可变对象上传完成。读取当前 `HEAD`，校验事务依赖，基于当前清单生成新清单。用读取到的 ETag 执行 `PutObject(HEAD, If-Match)`。成功后才向客户端确认 `COMMIT`。各库有独立的 `HEAD`，不同库可以并行发布。
3. `If-Match` 冲突后刷新清单。目标分支或其他校验依赖已变时返回 `40001`，由客户端重试整个事务。只有无关状态变化时，才可以基于新清单重新校验并尝试发布原变更。重试须有上限。
4. 发布请求超时或断连时，使用同一个发布 ID，通过当前 `HEAD` 可达的清单链确认结果。仅上传了清单的请求仍可能没有提交。能够确定已发布时按成功处理，仍无法判定时返回 `40003`。S3 不可达时无法确认新提交，新事务也无法验证快照。运行时角色只需读取和写入所需前缀，首版保留已发布对象和清单历史。[S3 条件写入](https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-writes.html) · [PostgreSQL 错误码](https://www.postgresql.org/docs/current/errcodes-appendix.html)

现有 `nextval()` 对已提交 sequence 的推进独立于行事务。S3 后端也需要通过条件发布单独推进计数器，使两个节点取值时保留现有的递增、回滚和 `CYCLE` 语义。行事务在提交时从最新清单保留无关 sequence 的推进，并继续检查 `ALTER SEQUENCE` 等操作依赖的计数器修订。DDL 与分支元数据变更同样通过清单发布，避免 catalog 和分支头分别生效。[现有 sequence 路径](../storage/sql_sequence.v)

## 实施模块与顺序

| 阶段 | 模块和交付 |
| --- | --- |
| 1. 统一配置和路由 | 在 [`cmd/pollyd`](../cmd/pollyd/main.v) 增加 TOML、CLI、合并和校验，将同一个库后端解析器接到 [`--db`](../cmd/pollyd/databases.v)、[Meta 打开与建库](../cmd/pollyd/catalog.v)。[`pollymeta`](../pollymeta/registry.v) 记录远端身份和位置，认证与授权使用对应的数据库 ID。 |
| 2. 导入和启动 | 增加 S3 读取、条件写入、对象包和快照缓存。以现有 [`storage/sync.v`](../storage/sync.v) 的 CID 增量逻辑和编码为基础，补齐 [`Markdown`](../storage/markdown_store.v) 对象及其它权威元数据的导入和恢复。 |
| 3. 统一发布 | 在 [`storage/backend_interfaces.v`](../storage/backend_interfaces.v)、[`engine.v`](../storage/engine.v) 和 [`repository.v`](../storage/repository.v) 抽出快照读取与条件发布边界。本地使用现有 journal，S3 使用 `HEAD`。[`pollysql`](../pollysql/connection.v) 接入事务、catalog 读取与写入、分支操作和 sequence。 |
| 4. 切断本地写入旁路 | 核对 [`HTTP 路由`](../cmd/pollyd/http.v)、[`仓库操作`](../storage/repository_sql_ops.v)、本地 CLI 和派生索引任务。S3 模式优先交付 PostgreSQL，尚未经远端发布入口的 Polly-Link、GitHub 写操作及 tag、remote 修改须明确拒绝。 |

## 验收

| 场景 | 预期 |
| --- | --- |
| CLI 和 TOML 等价，启动混合库 | 同一组 `orders`、`inventory`、`archive`、`scratch` 分别路由到 S3 `pollytree`、本地 `pollytree`、`file`、`memory`。覆盖配置优先级、相对路径及重复名单。 |
| 通配符和新建库 | `*` 只选择 `pollytree`，新建库可被另一节点发现。同名并发建库只出现一个有效绑定。已有本地库缺少迁移记录时不能默认为空远端库。 |
| 空缓存加入和重启 | B 从 S3 打开 catalog、当前分支、Markdown 和历史提交。A 在 B 启动期间提交，B 可在打开一致快照后追到最新版本。 |
| 跨节点可见性和冲突 | A 成功 `COMMIT` 后，B 的下一笔事务读到新值。已经开启的事务保留原快照。双写同一分支时没有覆盖提交，写不同库时可以并行发布。 |
| DDL、分支和 sequence | DDL 与分支头同时生效。两节点并发取同一非循环 sequence 的值无重复，行事务回滚不回退已提交的计数器推进。 |
| 故障与权限 | 模拟上传后断连、`HEAD` 更新响应丢失、S3 不可达和缓存损坏。无半提交、无静默回退到本地写入，未获授权的用户无法通过远端发现访问库。 |

双节点验证记录冷启动耗时、缓存命中与未命中时的读写延迟，以及同库竞争下的 `40001` 比例。仓库级 `HEAD` 是首版的提交串行点，实测结果用于判断是否需要调整发布粒度。
