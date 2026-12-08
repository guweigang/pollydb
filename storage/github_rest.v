module storage

import json2
import net.http
import net.urllib
import os
import strconv
import time

const github_repo_owner = 'pollytree'

struct GitHubRepoOwner {
	login string
}

struct GitHubRepository {
	name           string
	full_name      string
	owner          GitHubRepoOwner
	private        bool
	default_branch string
	url            string
	branches_url   string
	commits_url    string
}

struct GitHubCommitRef {
	sha string
	url string
}

struct GitHubBranch {
	name      string
	commit    GitHubCommitRef
	protected bool
}

struct GitHubTreeRef {
	sha string
}

struct GitHubCommitAuthor {
	name string
	date string
}

struct GitHubCommitDetails {
	author    GitHubCommitAuthor
	committer GitHubCommitAuthor
	message   string
	tree      GitHubTreeRef
}

struct GitHubCommit {
	sha     string
	url     string
	commit  GitHubCommitDetails
	parents []GitHubCommitRef
}

struct GitHubGitCommit {
	sha       string
	url       string
	author    GitHubCommitAuthor
	committer GitHubCommitAuthor
	message   string
	tree      GitHubTreeRef
	parents   []GitHubCommitRef
}

struct GitHubReference {
	ref    string
	url    string
	object GitHubReferenceObject
}

struct GitHubReferenceObject {
	sha  string
	url  string
	kind string @[json: 'type']
}

struct GitHubCreateReference {
	ref string
	sha string
}

// handle_github_repository_request serves GitHub REST repository resources over PollyTree.
pub fn handle_github_repository_request(root_dir string, default_branch string, req http.Request) http.Response {
	handler := PollyLinkSidecarHandler{ root_dir: root_dir, default_branch: default_branch }
	return handler.github_repository(req, '')
}

// handle_mounted_github_repository_request binds a process-local name to a repository root.
pub fn handle_mounted_github_repository_request(root_dir string, default_branch string, name string, req http.Request) http.Response {
	handler := PollyLinkSidecarHandler{ root_dir: root_dir, default_branch: default_branch }
	return handler.github_repository(req, name)
}

fn github_json(status http.Status, body string) http.Response {
	mut response := json_ok(body)
	response.set_status(status)
	return response
}

fn github_error(status http.Status, message string) http.Response {
	return github_json(status, json2.encode({
		'message':           message
		'documentation_url': 'https://docs.github.com/rest'
		'status':            status.int().str()
	}))
}

fn github_repository_name(root_dir string, name string) !string {
	// Only names already published by the repository registry are routable.
	if name == '' || name.starts_with('.') || name.contains_any('/\\') {
		return error('invalid repository')
	}
	names := list_sidecar_repositories(root_dir)!
	if '.' in names && name == os.base(os.real_path(root_dir)) {
		return '.'
	}
	if name in names {
		return name
	}
	return error('unknown repository')
}

fn github_pagination(url string) !(int, int) {
	mut page := 1
	mut size := 30
	for key in ['page', 'per_page'] {
		raw := sidecar_query_value(url, key)
		if raw == '' {
			continue
		}
		value := strconv.atoi(raw)!
		if value < 1 || (key == 'per_page' && value > 100) || value > 1000000 {
			return error('invalid ${key}')
		}
		if key == 'page' { page = value } else { size = value }
	}
	return (page - 1) * size, size
}

fn (handler PollyLinkSidecarHandler) github_repository(req http.Request, root_alias string) http.Response {
	path := req.url.all_before('?')
	parts := path.split('/')
	if parts.len < 4 || parts[1] != 'repos' || parts[2] != github_repo_owner {
		return github_error(.not_found, 'Not Found')
	}
	name := urllib.path_unescape(parts[3]) or { return github_error(.not_found, 'Not Found') }
	identity := handler.request_identity(req) or {
		return github_error(.unauthorized, 'Bad credentials')
	}
	repo_name := if root_alias != '' {
		if name != root_alias || !os.exists(sidecar_repo_meta_path(handler.root_dir)) {
			return github_error(.not_found, 'Not Found')
		}
		'.'
	} else {
		github_repository_name(handler.root_dir, name) or {
			return github_error(.not_found, 'Not Found')
		}
	}
	create_ref := req.method == .post && parts.len == 6 && parts[4..] == ['git', 'refs']
	update_ref := req.method == .patch && parts.len >= 8 && parts[4..7] == ['git', 'refs', 'heads']
	write := create_ref || update_ref
	if req.method != .get && !write {
		return github_error(.not_found, 'Not Found')
	}
	action := if create_ref {
		'github_create_reference'
	} else if update_ref {
		'github_update_reference'
	} else {
		'github_repository_read'
	}
	handler.enforce_rate_limit(identity, action, repo_name, '') or {
		return github_error(.too_many_requests, err.msg())
	}
	authorize_pollyhub_repo_access(handler.root_dir, identity, repo_name, if write {
		.writer
	} else {
		.reader
	}) or {
		handler.audit(identity, action, repo_name, '', false, err.msg())
		return github_error(.not_found, 'Not Found')
	}
	repo_root := sidecar_repo_root_dir(handler.root_dir, repo_name)
	mut repo := PersistentRepository.open_default(repo_root, handler.default_branch) or {
		return github_error(.not_found, 'Not Found')
	}
	defer {
		repo.close() or {}
	}
	base := '/repos/${github_repo_owner}/${urllib.path_escape(name)}'
	response := if create_ref {
		handler.github_create_ref(mut repo, repo_name, base, req.data)
	} else if update_ref {
		branch_name := urllib.path_unescape(parts[7..].join('/')) or { return github_error(.not_found, 'Reference does not exist') }
		handler.github_update_ref(mut repo, repo_name, base, branch_name, req.data)
	} else {
		handler.github_read_repo(mut repo, repo_name, name, base, parts[4..], req.url, identity.auth_enabled)
	}
	handler.audit(identity, action, repo_name, '', response.status_code < 400, response.status_code.str())
	return response
}

fn (handler PollyLinkSidecarHandler) github_read_repo(mut repo PersistentRepository, repo_name string, name string, base string, path []string, url string, private_repo bool) http.Response {
	if path.len == 0 {
		return github_json(.ok, json2.encode(GitHubRepository{
			name:           name
			full_name:      '${github_repo_owner}/${name}'
			owner:          GitHubRepoOwner{ login: github_repo_owner }
			private:        private_repo
			default_branch: repo.repo.default_branch
			url:            base
			branches_url:   base + '/branches{/branch}'
			commits_url:    base + '/commits{/sha}'
		}))
	}
	if path[0] == 'branches' {
		if path.len > 1 {
			branch_name := urllib.path_unescape(path[1..].join('/')) or { return github_error(.not_found, 'Branch not found') }
			branch := repo.branch(branch_name) or { return github_error(.not_found, 'Branch not found') }
			return github_json(.ok, json2.encode(handler.github_branch(repo_name, base, repo.repo.default_branch, branch)))
		}
		skip, limit := github_pagination(url) or { return github_error(.unprocessable_entity, 'Invalid pagination') }
		mut result := []GitHubBranch{}
		for name_in_repo in repo.branch_names_committed() {
			branch := repo.branch(name_in_repo) or { continue }
			result << handler.github_branch(repo_name, base, repo.repo.default_branch, branch)
		}
		return github_json(.ok, json2.encode(result[if skip < result.len {
			skip
		} else {
			result.len
		}..if skip + limit < result.len { skip + limit } else { result.len }]))
	}
	if path[0] == 'commits' {
		if path.len > 1 {
			target := urllib.path_unescape(path[1..].join('/')) or { return github_error(.not_found, 'Commit not found') }
			commit := github_resolve_commit(mut repo, target) or { return github_error(.not_found, 'Commit not found') }
			return github_json(.ok, json2.encode(github_commit(base, commit)))
		}
		skip, limit := github_pagination(url) or { return github_error(.unprocessable_entity, 'Invalid pagination') }
		requested := urllib.query_unescape(sidecar_query_value(url, 'sha')) or { return github_error(.not_found, 'Commit not found') }
		target := if requested == '' { repo.repo.default_branch } else { requested }
		head := github_resolve_commit(mut repo, target) or {
			return github_error(.conflict, 'Git Repository is empty or the commit was not found.')
		}
		commits := github_commit_history(mut repo, head, base, skip, limit) or {
			return github_error(.internal_server_error, 'Unable to read commit history')
		}
		return github_json(.ok, json2.encode(commits))
	}
	if path.len == 3 && path[0] == 'git' && path[1] == 'commits' {
		commit := repo.commit_store.get(path[2]) or { return github_error(.not_found, 'Commit not found') }
		details := github_commit(base, commit)
		return github_json(.ok, json2.encode(GitHubGitCommit{
			sha:       details.sha
			url:       base + '/git/commits/' + details.sha
			author:    details.commit.author
			committer: details.commit.committer
			message:   details.commit.message
			tree:      details.commit.tree
			parents:   details.parents
		}))
	}
	if path.len >= 4 && path[0] == 'git' && path[1] in ['ref', 'refs'] && path[2] == 'heads' {
		branch_name := urllib.path_unescape(path[3..].join('/')) or { return github_error(.not_found, 'Reference does not exist') }
		branch := repo.branch(branch_name) or { return github_error(.not_found, 'Reference does not exist') }
		if branch.commit_cid != '' {
			return github_json(.ok, json2.encode(github_reference(base, branch)))
		}
	}
	return github_error(.not_found, 'Not Found')
}

fn (handler PollyLinkSidecarHandler) github_branch(repo_name string, base string, default_branch string, branch Branch) GitHubBranch {
	policy := pollyhub_repo_policy(handler.root_dir, repo_name) or { PollyHubRepoPolicy{ allow_push_to_default: true } }
	protected_branch := if branch_policy := find_pollyhub_branch_policy(handler.root_dir, repo_name, branch.name) {
		!branch_policy.allow_push || branch_policy.require_auto_merge
	} else {
		branch.name == default_branch && (!policy.allow_push_to_default || policy.require_auto_merge)
	}
	return GitHubBranch{ name: branch.name, commit: github_commit_ref(base, branch.commit_cid), protected: protected_branch }
}

fn github_commit_ref(base string, cid string) GitHubCommitRef {
	return GitHubCommitRef{ sha: cid, url: base + '/commits/' + cid }
}

fn github_reference(base string, branch Branch) GitHubReference {
	return GitHubReference{
		ref:    'refs/heads/' + branch.name
		url:    base + '/git/ref/heads/' + urllib.path_escape(branch.name)
		object: GitHubReferenceObject{
			sha:  branch.commit_cid
			url:  base + '/git/commits/' + branch.commit_cid
			kind: 'commit'
		}
	}
}

fn github_commit(base string, commit Commit) GitHubCommit {
	author := GitHubCommitAuthor{ name: commit.meta.author, date: time.unix(commit.meta.timestamp).format_rfc3339() }
	return GitHubCommit{
		sha:     commit.cid
		url:     base + '/commits/' + commit.cid
		commit:  GitHubCommitDetails{ author: author, committer: author, message: commit.meta.message, tree: GitHubTreeRef{ sha: commit.root_cid } }
		parents: commit.parent_cids.map(github_commit_ref(base, it))
	}
}

fn github_resolve_commit(mut repo PersistentRepository, target string) !Commit {
	if branch := repo.branch(target) {
		return repo.commit_store.get(branch.commit_cid)
	}
	return repo.commit_store.get(target)
}

fn github_commit_history(mut repo PersistentRepository, head Commit, base string, skip int, limit int) ![]GitHubCommit {
	mut result := []GitHubCommit{cap: limit}
	mut queue := [head]
	mut seen := {
		head.cid: true
	}
	mut index := 0
	for queue.len > 0 && result.len < limit {
		queue.sort(a.meta.timestamp < b.meta.timestamp)
		commit := queue.pop()
		if index >= skip {
			result << github_commit(base, commit)
		}
		index++
		for parent in commit.parent_cids {
			if parent !in seen {
				seen[parent] = true
				queue << repo.commit_store.get(parent)!
			}
		}
	}
	return result
}

fn (handler PollyLinkSidecarHandler) github_create_ref(mut repo PersistentRepository, repo_name string, base string, body string) http.Response {
	payload := json2.decode[GitHubCreateReference](body) or { return github_error(.unprocessable_entity, 'Invalid request body') }
	if !payload.ref.starts_with('refs/heads/') || payload.sha == '' {
		return github_error(.unprocessable_entity, 'Expected a branch ref and commit sha')
	}
	branch_name := payload.ref.all_after('refs/heads/')
	if !github_valid_branch(branch_name) || repo.repo.has_branch(branch_name) {
		return github_error(.unprocessable_entity, 'Invalid reference or reference already exists')
	}
	if handler.github_branch(repo_name, base, repo.repo.default_branch, Branch{ name: branch_name }).protected {
		return github_error(.forbidden, 'Protected branch')
	}
	_ = repo.commit_store.get(payload.sha) or { return github_error(.unprocessable_entity, 'Unknown commit sha') }
	branch := repo.create_branch(branch_name, payload.sha) or {
		return github_error(.conflict, err.msg())
	}
	return github_json(.created, json2.encode(github_reference(base, branch)))
}

struct GitHubUpdateReference {
	sha   string
	force bool
}

fn github_valid_branch(name string) bool {
	if name == '' || name == '@' || name.ends_with('.') || name.contains('..')
		|| name.contains('@{') || name.contains_any(' ~^:?*[\\') {
		return false
	}
	for ch in name.bytes() {
		if ch < 32 || ch == 127 {
			return false
		}
	}
	for part in name.split('/') {
		if part == '' || part.starts_with('.') || part.ends_with('.lock') {
			return false
		}
	}
	return true
}

fn (handler PollyLinkSidecarHandler) github_update_ref(mut repo PersistentRepository, repo_name string, base string, branch_name string, body string) http.Response {
	payload := json2.decode[GitHubUpdateReference](body) or {
		return github_error(.unprocessable_entity, 'Invalid request body')
	}
	branch := repo.branch(branch_name) or {
		return github_error(.not_found, 'Reference does not exist')
	}
	if handler.github_branch(repo_name, base, repo.repo.default_branch, branch).protected {
		return github_error(.forbidden, 'Protected branch')
	}
	head := repo.commit_store.get(payload.sha) or {
		return github_error(.unprocessable_entity, 'Unknown commit sha')
	}
	if !payload.force {
		ancestor := github_commit_is_ancestor(mut repo, branch.commit_cid, head) or {
			return github_error(.internal_server_error, 'Unable to read commit history')
		}
		if !ancestor {
			return github_error(.unprocessable_entity, 'Update is not a fast forward')
		}
	}
	updated := repo.compare_and_swap_branch_head(branch_name, branch.commit_cid, head.cid) or {
		return github_error(.conflict, err.msg())
	}
	return github_json(.ok, json2.encode(github_reference(base, updated)))
}

fn github_commit_is_ancestor(mut repo PersistentRepository, ancestor string, head Commit) !bool {
	if ancestor == '' {
		return true
	}
	mut queue := [head.cid]
	mut seen := {
		head.cid: true
	}
	for queue.len > 0 {
		cid := queue.pop()
		if cid == ancestor {
			return true
		}
		commit := repo.commit_store.get(cid)!
		for parent in commit.parent_cids {
			if parent !in seen {
				seen[parent] = true
				queue << parent
			}
		}
	}
	return false
}
