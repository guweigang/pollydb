module storage

import json2
import net.http
import os
import rand

fn test_github_ref_creation_and_fast_forward() ! {
	root := os.join_path(os.temp_dir(), 'polly-github-rest-${rand.uuid_v4()}')
	os.mkdir_all(root)!
	defer {
		os.rmdir_all(root) or {}
	}
	repo_path := os.join_path(root, 'test')
	mut repo := PersistentRepository.init(repo_path, 'main')!
	first := Tree.build([KVPair{ key: 'id'.bytes(), value: '1'.bytes() }], ChunkConfig{})!
	second := Tree.build([KVPair{ key: 'id'.bytes(), value: '2'.bytes() }], ChunkConfig{})!
	one := repo.commit_to_branch('main', first, CommitMeta{ author: 'test', timestamp: 1 })!
	two := repo.commit_to_branch('main', second, CommitMeta{ author: 'test', timestamp: 2 })!
	repo.close()!
	base := '/repos/pollytree/test'
	resp := handle_github_repository_request(root, 'main', http.Request{ url: base + '/commits?per_page=1' })
	assert resp.status_code == 200
	rows := json2.decode[[]GitHubCommit](resp.body)!
	assert rows.len == 1
	assert rows[0].sha == two.snapshot.commit.cid

	create := handle_github_repository_request(root, 'main', http.Request{
		method: .post
		url:    base + '/git/refs'
		data:   json2.encode(GitHubCreateReference{ ref: 'refs/heads/topic', sha: one.snapshot.commit.cid })
	})
	assert create.status_code == 201
	for pair, expected in {'topic...main':'ahead', 'main...topic':'behind', 'main...main':'identical'} {
		response := handle_github_repository_request(root, 'main', http.Request{ url: base + '/compare/' + pair })
		assert response.status_code == 200
		comparison := json2.decode[GitHubComparison](response.body)!
		assert comparison.status == expected
		if expected == 'ahead' {
			assert comparison.commits[0].sha == two.snapshot.commit.cid
			assert comparison.merge_base_commit.sha == one.snapshot.commit.cid
		}
	}
	for cid in [two.snapshot.commit.cid, one.snapshot.commit.cid] {
		update := handle_github_repository_request(root, 'main', http.Request{
			method: .patch
			url:    base + '/git/refs/heads/topic'
			data:   json2.encode(GitHubUpdateReference{ sha: cid })
		})
		assert update.status_code == if cid == two.snapshot.commit.cid { 200 } else { 422 }
	}
	ref := handle_github_repository_request(root, 'main', http.Request{ url: base + '/git/ref/heads/topic' })
	assert json2.decode[GitHubReference](ref.body)!.object.sha == two.snapshot.commit.cid

	init_pollyhub_governance(root, 'test-admin', 'fixture-token')!
	anonymous := handle_github_repository_request(root, 'main', http.Request{ url: base })
	assert anonymous.status_code == 401
	authenticated := handle_github_repository_request(root, 'main', http.Request{
		url:    base
		header: http.new_header(key: .authorization, value: 'Bearer fixture-token')
	})
	assert authenticated.status_code == 200
}
