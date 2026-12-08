module storage

import crypto.sha256
import json2
import os

fn fts_coverage_key(spec TypedTableSpec, index SchemaIndexDef) string {
	return sha256.hexhash(json2.encode([spec.table.storage_name(), json2.encode(index)]))
}

fn fts_coverage_query(spec TypedTableSpec, index SchemaIndexDef, branch string, head string) string {
	key := fts_coverage_key(spec, index)
	return 'select count(*) from pollydb_fts_coverage where index_key = ${sqlite_text(key)} and branch_name = ${sqlite_text(branch)} and commit_cid = ${sqlite_text(head)}'
}

pub fn fts_snapshot_index_ready(root_dir string, spec TypedTableSpec, index SchemaIndexDef, branch string, head string) !bool {
	if head == '' || !os.is_file(fts_sidecar_path(root_dir)) {
		return false
	}
	mut sidecar := open_fts_sidecar(root_dir)!
	defer {
		sidecar.close() or {}
	}
	return (sidecar.q_int(fts_coverage_query(spec, index, branch, head)) or { 0 }) == 1
}

// Check the coverage record and query the FTS table in the same SQLite snapshot.
pub fn fts_query_indexed_snapshot(root_dir string, spec TypedTableSpec, index SchemaIndexDef, branch string, head string, terms []string, limit int) !([]FtsSidecarHit, bool) {
	if head == '' || !os.is_file(fts_sidecar_path(root_dir)) {
		return []FtsSidecarHit{}, false
	}
	mut sidecar := open_fts_sidecar(root_dir)!
	defer {
		sidecar.close() or {}
	}
	sidecar.exec_none('begin')!
	defer {
		sidecar.exec_none('rollback') or {}
	}
	proven := sidecar.q_int(fts_coverage_query(spec, index, branch, head)) or { 0 }
	if proven != 1 {
		return []FtsSidecarHit{}, false
	}
	return fts_query_ranked(mut sidecar, spec, index, branch, terms, limit)!, true
}

pub fn fts_query_snapshot_rows(database &PersistentDatabase, spec TypedTableSpec, index SchemaIndexDef, rows []TypedSchemaRow, terms []string, limit int) ![]FtsSidecarHit {
	mut sidecar := open_sqlite_database(':memory:', true)!
	defer {
		sidecar.close() or {}
	}
	ensure_fts_sidecar_base(mut sidecar)!
	ensure_fts_sidecar_index_table(mut sidecar, spec, index)!
	table := sqlite_ident(fts_sidecar_table_name(spec.name(), index.name))
	stmt := sidecar.prepare('insert into ${table}(rowid, branch_name, row_pk, body) values (?, ?, ?, ?)')!
	defer {
		C.sqlite3_finalize(stmt)
	}
	sidecar.exec_none('begin')!
	for i, row in rows {
		body := fts_sidecar_document_text(database, spec.table, row, index)!
		if body.trim_space() != '' {
			fts_sidecar_insert_rowid_prepared(&sidecar, stmt, i64(i + 1), '', row.primary_key.hex(),
				body)!
		}
	}
	sidecar.exec_none('commit')!
	return fts_query_ranked(mut sidecar, spec, index, '', terms, limit)
}

fn fts_query_ranked(mut sidecar SqliteDatabase, spec TypedTableSpec, index SchemaIndexDef, branch string, terms []string, limit int) ![]FtsSidecarHit {
	table := sqlite_ident(fts_sidecar_table_name(spec.name(), index.name))
	match_query := terms.map('"${it.replace('"', '""')}"').join(' AND ')
	return sidecar.q_fts_hits('select row_pk, bm25(${table}) from ${table} where branch_name = ${sqlite_text(branch)} and body match ${sqlite_text(match_query)} order by 2, row_pk limit ${limit}')
}
