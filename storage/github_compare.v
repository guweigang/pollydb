module storage

import json2
import net.http
import net.urllib

struct GitHubComparison {
	status            string
	ahead_by          int
	behind_by         int
	total_commits     int
	base_commit       GitHubCommit
	head_commit       GitHubCommit
	merge_base_commit GitHubCommit
	commits           []GitHubCommit
}

// Visit children before parents. A bit per tip lets us count each side
// once even when several merge parents lead to the same ancestor.
pub fn (mut repo PersistentRepository) compare_refs(base_ref string, head_ref string, prefix string, skip int, limit int) !string {
	if !valid_branch_name(base_ref) || !valid_branch_name(head_ref) {
		return error('Invalid comparison')
	}
	left := github_resolve_commit(mut repo, base_ref) or { return error('Unknown base') }
	right := github_resolve_commit(mut repo, head_ref) or { return error('Unknown head') }
	mut pending := [left.cid, right.cid]
	mut graph := map[string]Commit{}
	mut children := map[string]int{}
	for pending.len > 0 {
		id := pending.pop()
		if id in graph { continue }
		if graph.len >= 50000 { return error('History exceeds comparison limit') }
		c := repo.commit_store.get(id)!
		graph[id] = c
		for parent in c.parent_cids {
			children[parent]++
			pending << parent
		}
	}
	mut sides := map[string]int{}
	sides[left.cid] = 1
	sides[right.cid] |= 2
	for tip in [left.cid, right.cid] {
		if children[tip] == 0 && tip !in pending { pending << tip }
	}
	mut common := ''
	mut behind := 0
	mut ahead := []string{}
	for pending.len > 0 {
		id := pending.pop()
		side := sides[id]
		match side {
			1 { behind++ }
			2 { ahead << id }
			3 {
				if common == '' { common = id }
			}
			else { return error('Invalid history') }
		}
		for parent in graph[id].parent_cids {
			sides[parent] |= side
			children[parent]--
			if children[parent] == 0 { pending << parent }
		}
	}
	if common == '' { return error('No common ancestor') }
	status := if behind == 0 {
		if ahead.len == 0 { 'identical' } else { 'ahead' }
	} else if ahead.len == 0 {
		'behind'
	} else {
		'diverged'
	}
	mut commits := []GitHubCommit{}
	for i in skip .. skip + limit {
		if i >= ahead.len { break }
		commits << github_commit(prefix, graph[ahead[ahead.len - 1 - i]])
	}
	return json2.encode(GitHubComparison{
		status:            status
		ahead_by:          ahead.len
		behind_by:         behind
		total_commits:     ahead.len
		base_commit:       github_commit(prefix, left)
		head_commit:       github_commit(prefix, right)
		merge_base_commit: github_commit(prefix, graph[common])
		commits:           commits
	})
}

fn github_compare(mut repo PersistentRepository, prefix string, raw string, url string) http.Response {
	skip, limit := github_pagination(url) or { return github_error(.unprocessable_entity, 'Invalid pagination') }
	range := urllib.path_unescape(raw) or { return github_error(.bad_request, 'Invalid comparison') }
	refs := range.split('...')
	if refs.len != 2 { return github_error(.bad_request, 'Expected BASE...HEAD') }
	body := repo.compare_refs(refs[0], refs[1], prefix, skip, limit) or {
		match err.msg() {
			'Unknown base', 'Unknown head', 'No common ancestor' {
				return github_error(.not_found, err.msg())
			}
			'Invalid comparison', 'History exceeds comparison limit' {
				return github_error(.unprocessable_entity, err.msg())
			}
			else { return github_error(.internal_server_error, 'Cannot compare commits') }
		}
	}
	return github_json(.ok, body)
}
