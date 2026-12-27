module pollysql

import os
import time

fn test_versioned_directory() ! {
	root := os.join_path(os.temp_dir(), 'polly-dir-${os.getpid()}-${time.now().unix_nano()}')
	defer { os.rmdir_all(root) or {} }
	mut db := create_database(root, CreateOptions{})!
	defer { db.close() }
	db.query_script("CREATE TABLE dirs (id BIGINT PRIMARY KEY, up_id BIGINT, label VARCHAR(20));
	INSERT INTO dirs VALUES (1,3,'root'),(2,1,'old'),(3,2,'leaf'),(4,1,'peer');")!
	mut log := db.query("SELECT commit_cid FROM POLLY_LOG('main',1)")!
	first := (log.next() or { panic('head') }).get_string('COMMIT_CID')!
	db.query_script("CREATE TABLE pins (id BIGINT PRIMARY KEY, target VARCHAR(512));
	INSERT INTO pins VALUES(1,REF(dirs,2,'${first}'));")!
	db.query_script("CREATE BRANCH fork FROM main; UPDATE dirs SET label='new' WHERE id=2;
	UPDATE dirs SET label='other' WHERE id=4; DELETE FROM dirs WHERE id=2;")!
	log = db.query("SELECT commit_cid FROM POLLY_LOG('main',1)")!
	last := (log.next() or { panic('head') }).get_string('COMMIT_CID')!
	mut rows := db.query("SELECT label FROM POLLY_ROW_AT('dirs','32','${first}')")!
	assert (rows.next() or { panic('missing') }).get_string('LABEL')! == 'old'
	rows = db.query('SELECT target FROM pins')!
	token := (rows.next() or { panic('missing pin') }).get_string('TARGET')!
	rows = db.query("SELECT label FROM DEREF('${token}')")!
	assert (rows.next() or { panic('lost reference') }).get_string('LABEL')! == 'old'
	rows = db.query("SELECT label FROM DEREF(REF(dirs,2,'${first}'))")!
	assert (rows.next() or { panic('inline reference') }).get_string('LABEL')! == 'old'
	rows = db.query("SELECT operation FROM POLLY_HISTORY('${token}',10)")!
	assert (rows.next() or { panic('history') }).get_string('OPERATION')! == 'INSERT'
	rows = db.query("SELECT label FROM POLLY_ROW_AT('dirs','32','${last}')")!
	assert rows.next() == none
	rows = db.query("SELECT operation FROM POLLY_HISTORY('dirs','32','${last}',10)")!
	mut ops := []string{}
	for row in rows { ops << row.get_string('OPERATION')! }
	assert ops == ['DELETE', 'UPDATE', 'INSERT']
	rows = db.query("SELECT operation FROM POLLY_HISTORY('dirs','32','${first}',1)")!
	assert (rows.next() or { panic('insert') }).get_string('OPERATION')! == 'INSERT'
	assert rows.next() == none
	rows = db.query("SELECT node_id, depth FROM POLLY_DESCENDANTS('dirs','up_id',1,'${first}',8)")!
	mut ids := []string{}
	for row in rows { ids << row.get_string('NODE_ID')! + ':' + row.get_int('DEPTH')!.str() }
	assert ids == ['2:1', '4:1', '3:2']
	rows = db.query("SELECT node_id FROM POLLY_DESCENDANTS('dirs','up_id',1,'${first}',1)")!
	mut count := 0
	for _ in rows { count++ }
	assert count == 2
	rows = db.query("SELECT node_id FROM POLLY_DESCENDANTS('dirs','up_id',99,'${first}',1)")!
	assert rows.next() == none
	for expr in ["POLLY_DESCENDANTS('dirs','up_id',1,'${first}',0)",
		"POLLY_HISTORY('dirs','32','${first}',1001)", "POLLY_ROW_AT('dirs','gg','${first}')"] {
		db.query('SELECT * FROM ' + expr) or { continue }
		assert false
	}
}
