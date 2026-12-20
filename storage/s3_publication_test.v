module storage

import crypto.sha256
import json2
import os
import rand

struct TestS3PublicationStore {
mut:
	objects            map[string][]u8
	lose_head_response bool
	fail_before_head   bool
	manifest_reads     int
}

fn (mut store TestS3PublicationStore) get(key string, if_none_match string) !S3ObjectRead {
	if key.contains('/manifests/') {
		store.manifest_reads++
	}
	data := store.objects[key] or { return S3ObjectRead{ status: .missing } }
	etag := sha256.sum(data).hex()
	if etag == if_none_match {
		return S3ObjectRead{ status: .not_modified }
	}
	return S3ObjectRead{
		status: .found
		etag:   etag
		data:   data
	}
}

fn (mut store TestS3PublicationStore) put(key string, data []u8, if_match string) !S3WriteStatus {
	if current := store.objects[key] {
		if if_match == '' || sha256.sum(current).hex() != if_match {
			return .condition_failed
		}
	} else if if_match != '' {
		return .condition_failed
	}
	if key.ends_with('/HEAD') && store.fail_before_head {
		return error('request timed out')
	}
	store.objects[key] = data.clone()
	if key.ends_with('/HEAD') && store.lose_head_response {
		return error('response lost')
	}
	return .written
}

fn test_s3_publication_prevents_stale_head_updates_and_reuses_snapshot() ! {
	mut store := TestS3PublicationStore{}
	publisher := S3RepositoryPublisher.new('orders')!
	object := publisher.upload_object(mut store, 'catalog bytes'.bytes())!
	assert publisher.read_object(mut store, object)! == 'catalog bytes'.bytes()
	publisher.publish(mut store, none, S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'first'
		}
		catalog:        object
	})!
	base := publisher.read_snapshot(mut store, none)!
	reads := store.manifest_reads
	cached := publisher.read_snapshot(mut store, base)!
	assert cached.etag == base.etag
	assert reads == store.manifest_reads
	winner := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'winner'
		}
		catalog:        object
	}
	publisher.publish(mut store, base, winner)!
	publisher.publish(mut store, base, S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'loser'
		}
		catalog:        object
	}) or {
		assert err.code() == 40001
		latest := publisher.read_snapshot(mut store, base)!
		assert latest.manifest.branches['main'] == 'winner'
		assert latest.manifest.parent == base.digest
		return
	}
	assert false, 'stale HEAD was accepted'
}

fn test_s3_publication_resolves_lost_response_only_if_head_references_manifest() ! {
	mut store := TestS3PublicationStore{ lose_head_response: true }
	publisher := S3RepositoryPublisher.new('orders')!
	update := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': ''
		}
	}
	publication := publisher.publish(mut store, none, update)!
	base := publisher.read_snapshot(mut store, none)!
	assert base.manifest.publication_id == publication.publication_id
	store.fail_before_head = true
	publisher.publish(mut store, base, update) or {
		assert err.code() == 40003
		latest := publisher.read_snapshot(mut store, base)!
		assert latest.digest == base.digest
		assert store.objects.keys().filter(it.contains('/manifests/')).len == 2
		return
	}
	assert false, 'an unreachable manifest was reported as published'
}

fn test_s3_database_binding_publishes_only_initialized_repository_and_is_idempotent() ! {
	mut store := TestS3PublicationStore{}
	first := S3RepositoryPublisher.new('first')!
	second := S3RepositoryPublisher.new('second')!
	mut missing := false
	first.bind_database(mut store, 'orders') or {
		assert err.code() == 404
		missing = true
	}
	assert missing
	update := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': ''
		}
	}
	first.publish(mut store, none, update)!
	second.publish(mut store, none, update)!
	first.bind_database(mut store, 'orders')!
	first.bind_database(mut store, 'orders')!
	second.bind_database(mut store, 'orders') or {
		assert err.code() == 409
		binding := lookup_s3_database(mut store, 'orders')!
		assert binding.repository_id == 'first'
		return
	}
	assert false, 'an existing name was rebound to a different repository'
}

fn test_s3_v1_repository_mounts_and_upgrades_on_checkout_publication() ! {
	temp := os.join_path(os.vtmp_dir(), 'polly-s3-upgrade-${rand.uuid_v4()}')
	cleanup := s3_cache_path(temp)!
	defer { os.rmdir_all(cleanup) or {} }
	source := os.join_path(temp, 'source')
	cache := os.join_path(temp, 'cache', 'nested'.repeat(12))
	first_tree := Tree.build([KVPair{ key: 'key'.bytes(), value: 'before'.bytes() }],
		ChunkConfig.default())!
	mut local := PersistentRepository.init(source, 'main')!
	initial := local.commit_to_branch('main', first_tree, CommitMeta{ timestamp: 1 })!
	local.close()!
	replay_checkpoint_journal(source)!
	index := index_s3_seed(source, 1)!
	encoded := json2.encode(S3LegacySeedIndex{ format_version: 1, files: index.files }).bytes()
	id := sha256.hexhash('orders\x00' + sha256.sum(encoded).hex())
	publisher := S3RepositoryPublisher.new(id)!
	mut store := TestS3PublicationStore{}
	catalog, digest := upload_s3_seed(mut store, publisher, source, index, encoded,
		map[string]bool{}, S3SeedIndex{})!
	publisher.publish(mut store, none, S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': initial.snapshot.commit.cid
		}
		catalog:        catalog
		object_index:   digest
	})!
	publisher.bind_database(mut store, 'orders')!
	assert import_s3_repository(mut store, 'orders', source)! == id

	mut remote := S3MountedRepository.new(id, cache, store)!
	before, root := remote.refresh(none)!
	assert remote.read_seed_index(before)!.format_version == 1
	assert repository_commits_path(root).len > 260
	assert initial.snapshot.commit.cid in s3_cid_inventory(repository_commits_path(root), .commit)!
	checkout := remote.checkout(root)!
	assert initial.snapshot.commit.cid in s3_cid_inventory(repository_commits_path(checkout), .commit)!
	assert first_tree.root.cid in s3_cid_inventory(repository_nodes_path(checkout), .node)!
	mut write := PersistentRepository.open_default(checkout, 'main')!
	new_tree := Tree.build([KVPair{ key: 'key'.bytes(), value: 'after'.bytes() }],
		ChunkConfig.default())!
	update := write.commit_to_branch('main', new_tree, CommitMeta{ timestamp: 2 })!
	write.close()!
	remote.publish_checkout(checkout, before, map[string][]u8{})!
	// The previous daemon only cached the v1 directory.
	os.rm(os.join_path(os.dir(root), 'last-restored'))!
	after, fresh := remote.refresh(before)!
	current := remote.read_seed_index(after)!
	assert current.format_version == s3_cid_index_version
	assert initial.snapshot.commit.cid in current.commits
	assert update.snapshot.commit.cid in current.commits
	assert first_tree.root.cid in current.nodes
	assert new_tree.root.cid in current.nodes
	mut recovered := PersistentRepository.open_default(fresh, 'main')!
	defer { recovered.close() or {} }
	assert recovered.head()!.commit_cid == update.snapshot.commit.cid
}

fn test_s3_sync_preserves_historical_native_blobs_without_s3_keys() ! {
	temp := os.join_path(os.vtmp_dir(), 'polly-sync-blob-${rand.uuid_v4()}')
	cleanup := s3_cache_path(temp)!
	defer { os.rmdir_all(cleanup) or {} }
	root := os.join_path(temp, 'repo')
	mut db := PersistentDatabase.init(root, 'main')!
	db.register_table(TypedTableSpec.new(TableDef.new('assets', [
		ColumnDef.new('id', .i64_, false)!,
		ColumnDef.new('content', .blob_, true)!,
	], ['id'])!, [])!)!
	db.close()!
	mut target := TestS3PublicationStore{}
	id := import_s3_repository(mut target, 'assets', root)!
	mut writer := PersistentDatabase.open(root, 'main')!
	session := writer.open_session('main')!
	mut row := TypedRowData.new()
	row.set('id', i64(1))
	mut refs := []BlobRef{}
	for data in ['first'.bytes(), 'next'.bytes()] {
		ref := writer.blob_store().put(data)!
		refs << ref
		row.set('content', ref)
		session.put_row(mut writer, 'assets', '1'.bytes(), row, ChunkConfig.default(), CommitMeta{})!
	}
	writer.close()!
	mut source := TestS3PublicationStore{}
	import_s3_repository(mut source, 'assets', root)!
	result := sync_s3_branch(mut source, mut target, S3BranchSyncOptions{
		source_database: 'assets'
		target_database: 'assets'
		source_branch: 'main'
		target_branch: 'main'
		allow_create_target: true
	})!
	assert result.status == 'applied'
	cache := os.join_path(temp, 'cache', 'nested'.repeat(12))
	mut remote := S3MountedRepository.new(id, cache, target)!
	head, checkout := remote.refresh(none)!
	assert blob_path(checkout, refs[0].digest).len > 260
	assert os.base(os.dir(checkout)) == id
	assert os.base(checkout) == head.digest
	_, cached := remote.refresh(head)!
	assert cached == checkout
	transaction := remote.checkout(cached)!
	assert BlobStore.new(transaction).get(refs[0])! == 'first'.bytes()
	assert BlobStore.new(transaction).get(refs[1])! == 'next'.bytes()
	store := BlobStore.new(checkout)
	assert store.get(refs[0])! == 'first'.bytes()
	assert store.get(refs[1])! == 'next'.bytes()
}

fn test_s3_cache_paths_preserve_volume_and_resolve_relative_components() ! {
	$if windows {
		assert s3_cache_path('C:/cache/tmp/../repo')! == r'\\?\C:\cache\repo'
		assert s3_cache_path(r'\\server\share\cache')! == r'\\?\UNC\server\share\cache'
		path := s3_cache_path('cache')!
		assert path.starts_with(r'\\?\')
		assert s3_cache_path(path)! == path
	} $else {
		assert s3_cache_path('cache')! == 'cache'
	}
}
