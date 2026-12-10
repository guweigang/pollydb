module pollymeta

import pollyhub
import vsql

struct ManagementView {
	name    string
	source  string
	columns string
}

// List only operational metadata. Credential verifiers, token digests and
// storage locations never enter a virtual SQL source.
const management_views = [
	ManagementView{'databases', database_table, 'id VARCHAR(4096), pg_oid BIGINT, owner_user_id VARCHAR(4096), engine VARCHAR(4096), default_branch VARCHAR(4096), state VARCHAR(4096), created_at BIGINT, is_system BOOLEAN'},
	ManagementView{'database_names', names_table, 'id VARCHAR(4096), name VARCHAR(4096)'},
	ManagementView{'database_heads', heads_table, 'id VARCHAR(4096), database_id VARCHAR(4096), branch VARCHAR(4096), commit_cid VARCHAR(4096)'},
	ManagementView{'database_changes', change_table, 'id VARCHAR(4096), database_id VARCHAR(4096), branch VARCHAR(4096), operation VARCHAR(4096), commit_cid VARCHAR(4096), parent_cid VARCHAR(4096), author VARCHAR(4096), message VARCHAR(4096), write_count BIGINT, occurred_at BIGINT, recorded_at BIGINT'},
	ManagementView{'roles', users_table, 'user_id VARCHAR(4096), pg_oid BIGINT, user_name VARCHAR(4096), login_enabled BOOLEAN, is_sysadmin BOOLEAN'},
	ManagementView{'memberships', memberships_table, 'database_id VARCHAR(4096), user_id VARCHAR(4096), role VARCHAR(4096)'},
	ManagementView{'branch_policies', policies_table, 'database_id VARCHAR(4096), branch_name VARCHAR(4096), write_mode VARCHAR(4096)'},
	ManagementView{'tokens', tokens_table, 'user_id VARCHAR(4096), token_name VARCHAR(4096), expires_at TIMESTAMP WITH TIME ZONE, revoked BOOLEAN'},
	ManagementView{'audit', audit_table, 'event_id VARCHAR(4096), occurred_at_ns BIGINT, user_id VARCHAR(4096), actor_name VARCHAR(4096), database_id VARCHAR(4096), branch_name VARCHAR(4096), operation VARCHAR(4096), protocol VARCHAR(4096), allowed BOOLEAN'},
]

// register_management_views installs the instance management views in postgres.
// An absent actor denotes the daemon's explicit local-trust mode.
pub fn (registry Registry) register_management_views(mut db vsql.Connection, actor ?pollyhub.User) ! {
	listed := if user := actor { user.sysadmin } else { true }
	for view in management_views {
		name := 'public.polly_meta_${view.name}'
		source := 'public.polly_meta_source_${view.name}'
		fields := view.columns.split(', ').map(it.all_before(' '))
		db.register_private_virtual_table('CREATE TABLE ${source} (${view.columns})',
			fn [registry, actor, view, fields] (mut table vsql.VirtualTable) ! {
				registry.read_management_view(view, fields, actor, mut table)!
				table.done()
			})!
		db.register_builtin_view(name, 'SELECT ${fields.join(', ')} FROM ${source}', {}, listed)!
	}
}

fn (registry Registry) read_management_view(view ManagementView, fields []string, actor ?pollyhub.User, mut table vsql.VirtualTable) ! {
	mut guard := registry.acquire()!
	defer { release(mut guard) }
	if view.source == audit_table {
		registry.flush_audit_locked()!
	}
	mut db := registry.open_store()!
	defer { db.close_without_checkpoint() }
	session := read_session(mut db)!
	if user := actor {
		denied := error_with_code('PollyHub system administrator privileges are required',
			vsql.sqlstate_to_int('42501'))
		row := session.get_row(mut db, users_table, user.id.bytes()) or { return denied }
		if row.data.get('user_name')! as string != user.name
			|| !(row.data.get('login_enabled')! as bool)
			|| !(row.data.get('is_sysadmin')! as bool) {
			return denied
		}
	}
	spec := db.table_spec(view.source)!
	columns := fields.map(spec.table.column(it)!)
	for row in session.scan_table(mut db, view.source, 0)! {
		mut values := []vsql.Value{cap: columns.len}
		for column in columns {
			values << column.sql_scalar_value(row.data.get(column.name)!)!
		}
		table.next_values(values)
	}
}
