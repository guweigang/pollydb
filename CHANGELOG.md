# PollyDB 更新日志

## [v0.3.0](docs/releases/v0.3.0.md)

- 新增版本化行引用、按提交读取行和行历史查询。支持 `SELECT … FOR UPDATE`、`SERIALIZABLE`、JSONB 和可写 CTE。
- 跨库同步支持预览表结构与数据差异。PollyHub 支持独立 Fork、跨库 PR、Issues 与通知。
- 新增 `polly compact`，优化增量索引、审计写入、热点行锁和内存回收。
- 自托管 PollyHub 的用户请先阅读版本说明中的状态迁移步骤。

## [v0.2.0](docs/releases/v0.2.0.md)

- Meta 统一管理多库，支持挂载、归档、恢复、克隆和按库存储策略。
- 拆分 PollyHub 与 Studio，新增多库授权、协作审查、PR 命令行和签名 Webhook。
- **不兼容变更** 删除 TOML 顶层数据库挂载列表。升级前请按版本说明迁移。

## [v0.1.0](docs/releases/v0.1.0.md)

新增 Studio、原生 BLOB 和 S3 混合存储，修复二级索引键冲突并优化 SQL 查询。
