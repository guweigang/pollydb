CREATE TABLE actors (id BIGINT PRIMARY KEY, display_name VARCHAR(80), kind VARCHAR(16));
CREATE TABLE channels (id BIGINT PRIMARY KEY, channel_name VARCHAR(80));
CREATE TABLE conversations (id BIGINT PRIMARY KEY, channel_id BIGINT, subject VARCHAR(160));
CREATE TABLE topics (id BIGINT PRIMARY KEY, title VARCHAR(160));
CREATE TABLE topic_links (topic_id BIGINT, conversation_id BIGINT, PRIMARY KEY(topic_id, conversation_id));
CREATE TABLE threads (id BIGINT PRIMARY KEY, conversation_id BIGINT, root_id BIGINT, title VARCHAR(160));
CREATE TABLE messages (
    id BIGINT PRIMARY KEY, conversation_id BIGINT NOT NULL,
    actor_id BIGINT NOT NULL, reply_to BIGINT, reply_ref VARCHAR(512),
    body VARCHAR(2000) NOT NULL
);
BEGIN;
INSERT INTO actors VALUES (1,'我','human'),(2,'陈晓','human'),(3,'许宁','human'),(4,'日历助手','bot');
INSERT INTO channels VALUES (1,'Discord'),(2,'邮件');
INSERT INTO conversations VALUES (1,1,'周末聚餐'),(2,2,'餐厅预订确认');
INSERT INTO topics VALUES (1,'十二月聚会');
INSERT INTO topic_links VALUES (1,1),(1,2);
INSERT INTO threads VALUES (1,1,3,'交通与集合');
INSERT INTO messages VALUES (1,1,1,NULL,NULL,'12 月 20 日晚上七点，大家在湖畔餐厅见？'),
    (2,2,2,NULL,NULL,'餐厅回复说 20 日包间已满，25 日还有一间能坐八人的。');
COMMIT;
