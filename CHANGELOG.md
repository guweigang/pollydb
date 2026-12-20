# PollyDB 更新日志

## [v0.2.0](docs/releases/v0.2.0.md)

- Meta 统一管理多库，支持挂载、归档、恢复、克隆和按库存储策略。
- 拆分 PollyHub 与 Studio，新增多库授权、协作审查、PR 命令行和签名 Webhook。
- **不兼容变更** 删除 TOML 顶层数据库挂载列表。升级前请按版本说明迁移。

## [v0.1.0](docs/releases/v0.1.0.md)

新增 Studio、原生 BLOB 和 S3 混合存储，修复二级索引键冲突并优化 SQL 查询。
