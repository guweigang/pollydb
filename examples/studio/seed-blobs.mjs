// Pipe the SQL into a fresh local Studio sample repository once, after nodes.sql.
import {mark} from "../../pollydb-studio/brand.mjs";
const png=Buffer.from(mark.split(",")[1],"base64").toString("hex");
const note=version=>Buffer.from("PollyDB Studio\n\n这份文件保存在 BLOB 字段中。\n版本 "+version+" · "+(version===1?"初稿":"已发布")+"\n").toString("hex");
console.log(`BEGIN;
CREATE TABLE blob_assets (id INTEGER PRIMARY KEY, name VARCHAR(128) NOT NULL, content BLOB);
INSERT INTO blob_assets VALUES
(1,'pollydb-mark.png',X'${png}'),
(2,'release.txt',X'${note(1)}'),
(3,'empty.bin',X''),
(4,'pending.bin',NULL);
COMMIT MESSAGE '添加 PollyDB 标志和发布说明初稿';
BEGIN;
UPDATE blob_assets SET content=X'${note(2)}' WHERE id=2;
COMMIT MESSAGE '更新发布说明文件';`);
