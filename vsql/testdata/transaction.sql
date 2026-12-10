START TRANSACTION;
COMMIT;
-- msg: START TRANSACTION
-- msg: COMMIT

START TRANSACTION;
ROLLBACK;
-- msg: START TRANSACTION
-- msg: ROLLBACK

START TRANSACTION;
START TRANSACTION;
-- msg: START TRANSACTION
-- error 25001: invalid transaction state: active sql transaction

START TRANSACTION;
COMMIT;
COMMIT;
-- msg: START TRANSACTION
-- msg: COMMIT
-- error 2D000: invalid transaction termination

COMMIT;
-- error 2D000: invalid transaction termination

START TRANSACTION;
COMMIT;
ROLLBACK;
-- msg: START TRANSACTION
-- msg: COMMIT
-- error 2D000: invalid transaction termination

ROLLBACK;
-- error 2D000: invalid transaction termination

CREATE TABLE foo (b BOOLEAN);
INSERT INTO foo (b) VALUES (123, 456);
SELECT * FROM foo;
-- msg: CREATE TABLE 1
-- error 42601: syntax error: INSERT has more values than columns

START TRANSACTION;
CREATE TABLE foo (b BOOLEAN);
INSERT INTO foo (b) VALUES (123, 456);
SELECT * FROM foo;
-- msg: START TRANSACTION
-- msg: CREATE TABLE 1
-- error 42601: syntax error: INSERT has more values than columns
-- error 25P02: transaction is aborted, commands ignored until end of transaction block
