module main

import json2
import pollylink
import storage

struct S3SyncCommandResult {
	route     string
	operation string
	result    storage.S3BranchSyncResult
}

fn (cli PollyDbCli) run_s3_branch_sync(operation string) ! {
	mut flags := map[string]string{}
	for i := 1; i < cli.args.len; i += 2 {
		flag := cli.args[i]
		if flag !in ['--config', '--route'] || flag in flags || i + 1 == cli.args.len
			|| cli.args[i + 1] == '' || cli.args[i + 1].starts_with('--') {
			return error('S3 sync requires --config PATH and --route NAME')
		}
		flags[flag] = cli.args[i + 1]
	}
	if flags.len != 2 {
		return error('S3 sync requires --config PATH and --route NAME')
	}
	config := pollylink.read_s3_sync_config(flags['--config'])!
	name := flags['--route']
	route := config.routes[name] or { return error('unknown S3 sync route ${name}') }
	endpoint := config.repositories[if operation == 'push' { route.source } else { route.target }]
	result := endpoint.run_s3_sync(operation, name, config.route_digest(name)) or {
		if err.code() > 0 {
			return error_with_code('S3 sync ${name} [${err.code()}]: ${err.msg()}', err.code())
		}
		return err
	}
	if cli.json_output {
		println(json2.encode(S3SyncCommandResult{ route: name, operation: operation, result: result }))
		return
	}
	println(cli_render_fields('S3 Sync ${operation}', [
		CliField{'route', name},
		CliField{'status', result.status},
		CliField{'source_commit', result.source_commit},
		CliField{'target_before', result.target_before},
		CliField{'target_after', result.target_after},
		CliField{'nodes_copied', result.nodes_copied.str()},
		CliField{'commits_copied', result.commits_copied.str()},
	]))
}
