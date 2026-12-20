module main

import json2
import net.http
import net.urllib
import os

struct PrRef {
	sha string
}

struct PrAuthor {
	login string
}

struct PrInfo {
	id        string
	title     string
	status    string
	user      PrAuthor
	version   int
	head      PrRef
	base      PrRef
	conflicts int
}

struct PrCount {
	total int
}

struct PrTable {
	name        string
	source      PrCount
	target      PrCount
	unavailable bool
}

struct PrDiff {
	pull   PrInfo
	tables []PrTable
}

struct PrApproval {
	sha      string
	base_sha string
	version  int
}

struct PrEvent {
	event    string
	sha      string
	base_sha string
	version  int
	body     string
	table    string
	key      string
	field    string
	thread   string
	side     string
	page     int
	choices  map[string]string
}

const pr_comments = ['comment', 'reply', 'resolve', 'reopen-thread']
const pr_reviews = ['close', 'approve', 'request-changes', 'reject', 'withdraw', 'resubmit', 'reopen']

struct PrClient {
	url   string
	token string
}

fn (client PrClient) request(method http.Method, path string, data string) !string {
	mut header := http.new_header(key: .authorization, value: 'Bearer ' + client.token)
	header.add(.content_type, 'application/json')
	response := http.fetch(
		url:            client.url + '/pulls' + path
		method:         method
		header:         header
		data:           data
		allow_redirect: false
	)!
	if response.status_code !in [200, 201] {
		detail := json2.decode[CliCompareMessage](response.body) or { CliCompareMessage{} }
		return error('PR HTTP ${response.status_code}: ' + pr_line(detail.message))
	}
	return response.body
}

fn pr_line(value string) string {
	return value.runes().filter(it >= 32 && (it < 127 || it >= 160)).string()
}

fn (item PrInfo) summary() string {
	return '${item.id.limit(12)}  ${item.status}  ${pr_line(item.user.login)}  ${pr_line(item.title)}  (conflicts: ${item.conflicts})'
}

fn (cli PollyDbCli) run_pr() ! {
	usage := 'polly pr list [--state open|closed|all] | create --title TITLE [--body TEXT] | diff ID [--table schema.table [--side source|target] [--page N]] | merge ID | view|comments|reviews ID | comment|reply|resolve|reopen-thread ID | approve|request-changes|reject|withdraw|resubmit|reopen ID  [--repo URL] [--json]'
	if cli.args.len < 2 || (cli.args[1] !in ['list', 'create', 'diff', 'merge', 'view', 'comments',
		'reviews']
		&& cli.args[1] !in pr_comments && cli.args[1] !in pr_reviews) {
		return error(usage)
	}
	action := cli.args[1]
	mut options := map[string]string{}
	mut id := ''
	mut i := 2
	for i < cli.args.len {
		arg := cli.args[i]
		i++
		if !arg.starts_with('--') {
			if id != '' { return error(usage) }
			id = arg
			continue
		}
		name := arg[2..]
		allowed := ((action in pr_comments || action in pr_reviews) && name in ['body', 'version'])
			|| (action == 'comment' && name in ['table', 'side', 'page', 'key', 'field'])
			|| (action in ['reply', 'resolve', 'reopen-thread'] && name == 'thread')
			|| (action == 'approve' && name == 'choices')
			|| name == 'repo' || (action == 'list' && name == 'state') || (action == 'create' && name in [
			'title',
			'body',
			'head',
			'sha',
		]) || (action == 'diff' && name in ['table', 'side', 'page'])
		if !allowed || name in options || i >= cli.args.len { return error(usage) }
		options[name] = cli.args[i]
		i++
	}
	if action !in ['list', 'create'] {
		if id.len < 8 || id.len > 64 || !id.bytes().all((it >= `0` && it <= `9`) || (it >= `a` && it <= `f`)) {
			return error(usage)
		}
	} else if id != '' {
		return error(usage)
	}
	if action == 'create' && options['title'].trim_space() == '' { return error(usage) }
	if action == 'diff' && ('side' in options || 'page' in options) && options['table'] == '' {
		return error(usage)
	}
	repo := (options['repo'] or { os.getenv('POLLY_REPO') }).trim_right('/')
	endpoint := urllib.parse(repo)!
	if endpoint.scheme !in ['http', 'https'] || endpoint.host == '' || endpoint.raw_query != '' || endpoint.fragment != '' || !endpoint.path.starts_with('/repos/pollytree/') || endpoint.path.split('/').len != 4 {
		return error('Set POLLY_REPO or --repo to the database URL ending in /repos/pollytree/DATABASE')
	}
	if endpoint.scheme != 'https' && endpoint.hostname() !in ['127.0.0.1', 'localhost', '::1'] {
		return error('Use HTTPS for remote repositories')
	}
	client := PrClient{ url: repo, token: cli_sidecar_auth_token() }
	if client.token == '' { return error('Set POLLYHUB_TOKEN') }
	options.delete('repo')
	mut result := ''
	match action {
		'list' {
			state := options['state'] or { 'open' }
			if state !in ['open', 'closed', 'all'] { return error(usage) }
			result = client.request(.get, '?state=' + state, '')!
		}
		'create' { result = client.request(.post, '', json2.encode(options))! }
		'diff' {
			mut query := []string{}
			for k, v in options { query << k + '=' + urllib.query_escape(v) }
			path := '/' + id + '/files' + if query.len > 0 { '?' + query.join('&') } else { '' }
			result = client.request(.get, path, '')!
		}
		'view', 'comments', 'reviews' {
			suffix := if action == 'view' { '' } else { '/' + action }
			result = client.request(.get, '/' + id + suffix, '')!
		}
		'merge' {
			current := json2.decode[PrInfo](client.request(.get, '/' + id, '')!)!
			if current.status != 'approved' {
				return error('Current revision must be approved in Studio')
			}
			if current.id.len != 64 || !current.id.starts_with(id) || current.head.sha.len != 64 || current.base.sha.len != 64 {
				return error('Invalid review response')
			}
			body := PrApproval{ sha: current.head.sha, base_sha: current.base.sha, version: current.version }
			result = client.request(.put, '/' + current.id + '/merge', json2.encode(body))!
		}
		else {
			if action in ['reply', 'comment', 'reject', 'request-changes'] && options['body'].trim_space() == '' {
				return error('Provide --body TEXT')
			}
			if action in ['reply', 'resolve', 'reopen-thread'] && options['thread'] == '' {
				return error('Provide --thread ID')
			}
			if action == 'comment' && (options['table'] == '' || options['key'] == '') {
				return error('Provide --table schema.table --key KEY --body TEXT')
			}
			current := json2.decode[PrInfo](client.request(.get, '/' + id, '')!)!
			if 'version' in options && options['version'] != current.version.str() {
				return error('Review version changed')
			}
			mut choices := map[string]string{}
			if 'choices' in options {
				choices = json2.decode[map[string]string](os.read_file(options['choices'])!)!
			}
			if action == 'approve' && choices.len != current.conflicts {
				return error('Supply one SOURCE or TARGET per conflict via --choices FILE')
			}
			event := PrEvent{
				event:    if action == 'reopen-thread' { 'reopen' } else { action }
				sha:      current.head.sha
				base_sha: current.base.sha
				version:  current.version
				body:     options['body']
				table:    options['table']
				key:      options['key']
				field:    options['field']
				thread:   options['thread']
				side:     options['side'] or { 'source' }
				page:     if 'page' in options { options['page'].int() } else { 1 }
				choices:  choices
			}
			suffix := if action in pr_comments { '/comments' } else { '/reviews' }
			result = client.request(.post, '/' + id + suffix, json2.encode(event))!
		}
	}
	if cli.json_output {
		println(result)
		return
	}
	if action in ['view', 'comments', 'reviews'] || action in pr_comments {
		println(json2.encode(json2.decode[json2.Any](result)!, prettify: true))
		return
	}
	if action == 'list' {
		items := json2.decode[[]PrInfo](result)!
		if items.len == 0 { println('No pull requests') }
		for item in items { println(item.summary()) }
	} else if action == 'diff' {
		if 'table' in options {
			println(json2.encode(json2.decode[json2.Any](result)!, prettify: true))
			return
		}
		diff := json2.decode[PrDiff](result)!
		println(diff.pull.summary())
		println('TABLE  SOURCE  TARGET')
		for t in diff.tables {
			println(pr_line(t.name) + if t.unavailable {
				'  unavailable'
			} else {
				'  ${t.source.total}  ${t.target.total}'
			})
		}
	} else {
		println(json2.decode[PrInfo](result)!.summary())
	}
}
