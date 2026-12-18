BEGIN;
CREATE TABLE shipments (id BIGINT PRIMARY KEY, payload VARCHAR(4096));
INSERT INTO shipments (id,payload) VALUES
(101,'{"customer":{"name":"林晓","city":"杭州"},"delivery":{"status":"备货中","express":false},"items":[{"sku":"A-01","quantity":2}]}'),
(102,'{"customer":{"name":"苏青","city":"深圳"},"delivery":{"status":"已签收","express":true},"items":[{"sku":"B-02","quantity":1}]}'),
(103,'{"customer":{"name":"陈晨","city":"上海"},"delivery":{"status":"备货中","express":false},"items":[{"sku":"C-03","quantity":3}]}');
INSERT INTO docs(id,title,body) VALUES (4,'订单查询笔记','# 订单查询笔记

## 准备数据

阅读 [Python 文档](https://docs.python.org/)。

```python
print("PollyDB")
```');
COMMIT MESSAGE '添加订单 JSON 和 Markdown 查询笔记';
BEGIN;
UPDATE shipments SET payload='{"customer":{"name":"林晓","city":"杭州"},"delivery":{"status":"运输中","express":true},"items":[{"sku":"A-01","quantity":2}]}' WHERE id=101;
UPDATE docs SET body='# 订单查询笔记

## 准备数据

阅读 [Python 文档](https://docs.python.org/)。

```python
print("PollyDB")
```

## 核对物流

参考 [示例代码](https://github.com/)。

```sql
SELECT id FROM shipments;
```' WHERE id=4;
COMMIT MESSAGE '发出订单 101，补充物流查询示例';
