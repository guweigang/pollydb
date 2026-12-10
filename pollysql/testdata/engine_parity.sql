CREATE SCHEMA inventory;
SET SCHEMA 'INVENTORY';
CREATE SEQUENCE ids START WITH 10;
CREATE TABLE stock (
    id BIGINT PRIMARY KEY,
    code VARCHAR(12) UNIQUE NOT NULL,
    qty BIGINT DEFAULT 2 CHECK (qty >= 0)
);
CREATE TABLE items (
    id BIGINT PRIMARY KEY,
    stock_id BIGINT REFERENCES stock(id) ON UPDATE CASCADE ON DELETE CASCADE
);
CREATE INDEX stock_lookup ON stock (qty, code);
INSERT INTO stock (id, code) VALUES (NEXT VALUE FOR ids, 'first') RETURNING id, code, qty;
INSERT INTO items VALUES (1, 10);
ALTER TABLE stock ADD COLUMN note VARCHAR(12) DEFAULT 'new';
INSERT INTO stock (id, code, qty) SELECT id + 1, 'second', qty + 1 FROM stock WHERE id = 10;
INSERT INTO stock (id, code, qty) VALUES (11, 'second', 6)
    ON CONFLICT (id) DO UPDATE SET qty = excluded.qty RETURNING id, qty;
MERGE INTO stock AS t USING (VALUES (11, 'second', 7), (12, 'third', 4)) AS s(id, code, qty)
    ON t.id = s.id
    WHEN MATCHED THEN UPDATE SET qty = s.qty
    WHEN NOT MATCHED THEN INSERT (id, code, qty) VALUES (s.id, s.code, s.qty);
CREATE VIEW available AS SELECT id, code, qty, note FROM stock WHERE qty >= 2;
BEGIN;
UPDATE stock SET id = 20 WHERE id = 10 RETURNING id;
SELECT stock_id FROM items WHERE id = 1;
ALTER TABLE stock ADD COLUMN scratch BIGINT;
ROLLBACK;
SELECT stock_id FROM items WHERE id = 1;
BEGIN;
DELETE FROM stock WHERE id = 12 RETURNING id;
UPDATE stock SET qty = 3 WHERE id = 10 RETURNING id, qty;
COMMIT;
SELECT id, code, qty, note FROM available ORDER BY id;
SELECT id FROM stock WHERE qty = 7 AND code = 'second';
DROP INDEX stock_lookup;
CREATE TABLE scratch (id BIGINT PRIMARY KEY);
DROP TABLE scratch;
WITH totals AS (
    SELECT note, SUM(qty) AS total FROM stock GROUP BY note HAVING SUM(qty) >= 10
)
SELECT note, total, RANK() OVER (ORDER BY total DESC) AS row_rank FROM totals;
CREATE SEQUENCE scratch_ids;
ALTER SEQUENCE scratch_ids RESTART WITH 50;
VALUES NEXT VALUE FOR scratch_ids;
DROP SEQUENCE scratch_ids;
CREATE VIEW scratch_view AS SELECT id FROM stock;
DROP VIEW scratch_view;
CREATE SCHEMA scratch_schema;
DROP SCHEMA scratch_schema RESTRICT;
