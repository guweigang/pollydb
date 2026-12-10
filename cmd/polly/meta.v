module main

import json2
import pollymeta
import time

fn register_initialized_db(engine string, location string, branch string, created bool) {
	registry := pollymeta.open_default() or {
		eprintln('Meta registry is unavailable: ${err.msg()}')
		return
	}
	if !registry.is_system_database(location) {
		_ = registry.register(engine, location, branch, created) or {
			eprintln('Database is ready, but Meta registration failed: ${err.msg()}')
			return
		}
	}
}

fn (cli PollyDbCli) run_meta() ! {
	registry := pollymeta.open_default()!
	command := cli.args[1] or { 'list' }
	match command {
		'path' {
			println(registry.root)
		}
		'list' {
			databases := registry.databases()!
			if cli.json_output {
				println(json2.encode(databases))
				return
			}
			mut rows := [][]string{}
			for db in databases {
				rows << [db.id, db.connection_name, db.engine, db.location, db.default_branch,
					db.state]
			}
			println(cli_render_table(['Database ID', 'Connection name', 'Engine', 'Location',
				'Default branch', 'State'],
				rows))
		}
		'history' {
			if cli.args.len != 3 {
				return error('usage: polly meta history <database_id>')
			}
			changes := registry.history(cli.args[2])!
			if cli.json_output {
				println(json2.encode(changes))
				return
			}
			mut rows := [][]string{}
			for event in changes {
				at := time.unix_nano(event.occurred_at).format_rfc3339()
				rows << [at, event.branch, event.operation, event.commit_cid, event.message]
			}
			println(cli_render_table(['Time', 'Branch', 'Operation', 'Commit', 'Message'], rows))
		}
		else {
			return error('usage: polly meta [path|list|history <database_id>]')
		}
	}
}
