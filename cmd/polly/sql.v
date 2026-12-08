module main

import io
import json2
import rand
import os
import pollymeta
import pollysql
import vsql

fn sql_engine_args(args []string) !(pollysql.Engine, []string) {
	mut engine := pollysql.Engine.pollytree
	mut explicit := false
	mut remaining := []string{}
	mut i := 0
	for i < args.len {
		arg := args[i]
		i++
		if arg == '--engine' || arg.starts_with('--engine=') {
			if explicit {
				return error('specify --engine once')
			}
			explicit = true
			mut name := arg.all_after('=')
			if arg == '--engine' {
				if i == args.len {
					return error('--engine requires pollytree, file, or memory')
				}
				name = args[i]
				i++
			}
			engine = pollysql.parse_engine(name)!
			continue
		}
		remaining << arg
	}
	return engine, remaining
}

fn sql_script(args []string) string {
	return if args.len > 0 { args.join(' ') } else { os.get_raw_stdin().bytestr() }
}

fn (cli PollyDbCli) run_memory_sql(args []string) ! {
	mut connection := pollysql.create_database('', pollysql.CreateOptions{ engine: .memory })!
	defer {
		connection.close()
	}
	cli.run_registered_sql(mut connection, 'memory', '', 'main', 'main', sql_script(args), true)!
}

fn (cli PollyDbCli) run_sql() ! {
	engine, args := sql_engine_args(cli.args)!
	if engine == .memory {
		return cli.run_memory_sql(args[1..])
	}
	if engine == .file {
		if args.len < 2 {
			return error('file engine requires a database path')
		}
		mut connection := pollysql.open_file_database(args[1])!
		defer {
			connection.close()
		}
		return cli.run_registered_sql(mut connection, 'file', args[1], '', '', sql_script(args[2..]), false)
	}
	request := PollyDbCli{ args: args, json_output: cli.json_output }
	ctx := request.resolve_db_context(1, true)!
	mut connection := pollysql.open(ctx.root_dir, ctx.default_branch, ctx.branch)!
	defer {
		connection.close()
	}
	cli.run_registered_sql(mut connection, 'pollytree', ctx.root_dir, ctx.default_branch,
		ctx.branch, sql_script(args[ctx.next_idx..]), false)!
}

fn (cli PollyDbCli) run_registered_sql(mut connection vsql.Connection, engine string, location string, default_branch string, branch string, script string, created bool) ! {
	registry := pollymeta.open_default() or {
		eprintln('Meta registry is unavailable: ${err.msg()}')
		return cli.render_sql(mut connection, script)
	}
	if engine == 'pollytree' && registry.is_system_database(location) {
		return cli.render_sql(mut connection, script)
	}
	entry := registry.register(engine, location, default_branch, created) or {
		eprintln('Meta registration failed: ${err.msg()}')
		return cli.render_sql(mut connection, script)
	}
	cli.render_sql(mut connection, script) or {
		registry.finish_sql(entry, branch, connection.committed_write_count()) or {
			eprintln('Meta history could not be updated: ${err.msg()}')
		}
		return err
	}
	registry.finish_sql(entry, branch, connection.committed_write_count()) or {
		eprintln('SQL completed, but Meta history could not be updated: ${err.msg()}')
	}
}

fn (cli PollyDbCli) render_sql(mut connection vsql.Connection, script string) ! {
	if cli.json_output {
		return run_sql_json(mut connection, script)
	}
	mut results := connection.query_script(script)!
	if results.len == 0 {
		return error('sql requires <sql> or SQL on stdin')
	}
	for mut result in results {
		columns := result.columns.map(it.name.sub_entity_name)
		mut rendered := [][]string{}
		for row in result {
			mut cells := []string{cap: columns.len}
			for name in columns {
				cells << render_sql_value(row.get(name)!)
			}
			rendered << cells
		}
		println(cli_render_table(columns, rendered))
	}
}

fn run_sql_json(mut connection vsql.Connection, script string) ! {
	// Stage the JSON on disk so a late SQL error cannot leave partial JSON
	// on stdout. Only the current statement's row is encoded in memory.
	dir := os.join_path(os.temp_dir(), 'polly-sql-${rand.uuid_v4()}')
	os.mkdir(dir, mode: 0o700)!
	path := os.join_path(dir, 'result.json')
	defer {
		os.rm(path) or {}
		os.rmdir(dir) or {}
	}
	mut file := os.open_file(path, 'w+b', 0o600)!
	defer {
		file.close()
	}
	file.write_string('[')!
	mut first := true
	count := connection.query_script_each(script, fn [mut file, mut first] (mut cursor vsql.QueryCursor) ! {
		if !first {
			file.write_string(',')!
		}
		first = false
		write_sql_json_result(mut file, mut cursor)!
	})!
	if count == 0 {
		return error('sql requires <sql> or SQL on stdin')
	}
	file.write_string(']\n')!
	size := file.tell()!
	file.seek(0, .start)!
	mut out := os.stdout()
	io.copy_n(mut out, mut file, size)!
	out.flush()
}

fn write_sql_json_result(mut file os.File, mut cursor vsql.QueryCursor) ! {
	columns := cursor.columns.map(it.name.sub_entity_name)
	file.write_string('{"columns":${json2.encode(columns)},"rows":[')!
	mut first := true
	for {
		row, found := cursor.next()!
		if !found {
			break
		}
		if !first {
			file.write_string(',')!
		}
		first = false
		mut values := []?string{cap: columns.len}
		for name in columns {
			value := row.get(name)!
			values << if value.is_null { ?string(none) } else { ?string(render_sql_value(value)) }
		}
		file.write_string(json2.encode(values))!
	}
	file.write_string(']}')!
}

fn render_sql_value(value vsql.Value) string {
	if value.is_null {
		return value.str()
	}
	return match value.typ.typ {
		.is_real { value.f64_value().strsci(8) }
		.is_double_precision { value.f64_value().strsci(16) }
		.is_decimal, .is_numeric { value.fixed_point_text() }
		else { value.str() }
	}
}
