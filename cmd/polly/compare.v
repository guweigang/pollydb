module main

import json2
import net.http
import net.urllib
import storage

struct CliCompareMessage {
	message string
}

struct CliCompareCommit {
	sha    string
	commit CliCompareMessage
}

struct CliCompareResult {
	status            string
	ahead_by          int
	behind_by         int
	merge_base_commit CliCompareCommit
	commits           []CliCompareCommit
}

fn (cli PollyDbCli) run_compare(remote bool) ! {
	usage := 'polly compare [root_dir] BASE...HEAD [--json] or polly remote compare REPO_URL BASE...HEAD [--json]'
	if (remote && cli.args.len != 4) || (!remote && cli.args.len !in [2, 3]) { return error(usage) }
	refs := cli.args.last().split('...')
	if refs.len != 2 || !refs.all(storage.valid_branch_name(it)) { return error(usage) }
	mut body := ''
	if remote {
		url := cli.args[2].trim_right('/')
		endpoint := urllib.parse(url)!
		if endpoint.scheme !in ['http', 'https'] || endpoint.host == '' || endpoint.raw_query != '' || endpoint.fragment != '' {
			return error(usage)
		}
		mut header := http.Header{}
		token := cli_sidecar_auth_token()
		if token != '' {
			if endpoint.scheme != 'https' && endpoint.hostname() !in ['127.0.0.1', 'localhost',
				'::1'] {
				return error('Use HTTPS for authenticated remote comparisons')
			}
			header.add(.authorization, 'Bearer ' + token)
		}
		response := http.fetch(
			url:            url + '/compare/' + urllib.path_escape(refs[0]) + '...' + urllib.path_escape(refs[1]) + '?per_page=100'
			header:         header
			allow_redirect: false
		)!
		if response.status_code != 200 {
			return error('Comparison failed (HTTP ${response.status_code})')
		}
		body = response.body
	} else {
		root := if cli.args.len == 3 { cli.args[1] } else { '.' }
		if !cli_has_repository(root) && !cli_has_repository_layout(root) {
			return error('Repository not found')
		}
		mut repo := open_cli_persistent_repo(root)!
		defer { repo.close() or {} }
		body = repo.compare_refs(refs[0], refs[1], '', 0, 100)!
	}
	result := json2.decode[CliCompareResult](body)!
	if result.status !in ['ahead', 'behind', 'diverged', 'identical'] {
		return error('Invalid comparison response')
	}
	if cli.json_output {
		println(body)
		return
	}
	println('${refs[1]} vs ${refs[0]}: ${result.status} (+${result.ahead_by} / -${result.behind_by})')
	println('merge base: ${result.merge_base_commit.sha}')
	for c in result.commits {
		println(c.sha.limit(12) + ' ' + c.commit.message.all_before('\n'))
	}
	if result.ahead_by > result.commits.len {
		println('Showing first ${result.commits.len} of ${result.ahead_by} commits')
	}
}
