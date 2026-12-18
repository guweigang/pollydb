BEGIN;
INSERT INTO docs (id,title,body) VALUES
(1,'版本数据库入门','# 版本数据库入门

PollyDB 为每次数据修改保留一条 **提交记录**。

## 试试看

- 编辑这段 Markdown
- 提交后打开 History
- 对比修改前后的版本

关键词：版本管理 数据库 history database'),
(2,'发布说明','# 发布说明

## 本周计划

1. 校对商品价格
2. 在分支测试促销方案
3. 审阅差异后合并

> 先预览变更，再发布。

关键词：发布 促销 release roadmap'),
(3,'搜索指南','# 搜索指南

使用 **全文搜索** 查找 Markdown 正文。可以同时输入多个关键词。

## 示例

`release roadmap` 可以找到发布说明。

关键词：搜索 文档 search markdown');
COMMIT MESSAGE '添加 Markdown 入门文档';
BEGIN;
UPDATE docs SET body='# 发布说明

## 本周计划

1. 校对商品价格
2. 在分支测试促销方案
3. 审阅差异后合并

## 更新

无线耳机促销已通过审核，周五发布。

> 可以在历史快照中查看发布前的计划。

关键词：发布 促销 release roadmap' WHERE id=2;
COMMIT MESSAGE '补充促销发布计划';
